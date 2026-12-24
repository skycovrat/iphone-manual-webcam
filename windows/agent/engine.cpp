#include "engine.h"

#include <windows.h>

#include <avrt.h>
#include <mfapi.h>
#include <mfidl.h>  // MFGetSystemTime lives here, not in mfapi.h

#include <algorithm>
#include <optional>
#include <chrono>
#include <cstdlib>
#include <format>
#include <limits>
#include <memory>

#include "tethercam/annexb.h"
#include "tethercam/image.h"
#include "tethercam/log.h"
#include "tethercam/media.h"
#include "tethercam/usbmux.h"
#include "tethercam/version.h"

namespace tethercam::agent {
namespace {

using Clock = std::chrono::steady_clock;

constexpr auto kSilenceTimeout = std::chrono::seconds(3);
constexpr auto kConsumerGrace = std::chrono::seconds(2);
constexpr auto kWifiRetry = std::chrono::seconds(3);
constexpr auto kUsbCheck = std::chrono::seconds(2);

// Host-clock timestamps in the Media Foundation time domain: anchored once per session, then
// advanced with the performance counter (the millisecond wall clock is too coarse at 60 fps).
struct HostClock {
    LARGE_INTEGER freq{}, base_qpc{};
    LONGLONG base_mf = 0;

    void Anchor() {
        base_mf = MFGetSystemTime();
        QueryPerformanceFrequency(&freq);
        QueryPerformanceCounter(&base_qpc);
    }
    int64_t Now() const {
        LARGE_INTEGER qpc;
        QueryPerformanceCounter(&qpc);
        return base_mf + (qpc.QuadPart - base_qpc.QuadPart) * 10'000'000 / freq.QuadPart;
    }
};

// Raises the media thread for the run: on a busy machine the decode and delivery loop otherwise
// loses its time slices to background work (the load-24 collapse before this was measurable).
class MmcssScope {
public:
    MmcssScope() {
        task_ = AvSetMmThreadCharacteristicsW(L"Capture", &index_);
        if (task_) AvSetMmThreadPriority(task_, AVRT_PRIORITY_HIGH);
        else SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL);
    }
    ~MmcssScope() {
        if (task_) AvRevertMmThreadCharacteristics(task_);
    }
    MmcssScope(const MmcssScope&) = delete;
    MmcssScope& operator=(const MmcssScope&) = delete;
    const char* Description() const { return task_ ? "MMCSS Capture (high)" : "above-normal priority"; }

private:
    HANDLE task_ = nullptr;
    DWORD index_ = 0;
};

// User choices that survive reconnects and restarts: HKCU\Software\Tethercam.
constexpr wchar_t kSettingsKey[] = L"Software\\Tethercam";

std::string ReadUserSetting(const wchar_t* name) {
    wchar_t buf[256];
    DWORD size = sizeof(buf);
    if (RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, name, RRF_RT_REG_SZ, nullptr, buf, &size) != ERROR_SUCCESS)
        return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, buf, -1, nullptr, 0, nullptr, nullptr);
    std::string s(size_t(n > 0 ? n - 1 : 0), '\0');
    if (n > 1) WideCharToMultiByte(CP_UTF8, 0, buf, -1, s.data(), n, nullptr, nullptr);
    return s;
}

void WriteUserSetting(const wchar_t* name, const std::string& value) {
    const int n = MultiByteToWideChar(CP_UTF8, 0, value.c_str(), -1, nullptr, 0);
    std::wstring w(size_t(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, value.c_str(), -1, w.data(), n);
    RegSetKeyValueW(HKEY_CURRENT_USER, kSettingsKey, name, REG_SZ, w.c_str(), DWORD(w.size() * sizeof(wchar_t)));
}

bool SleepUnless(const std::atomic<bool>& stop, int ms) {
    for (int t = 0; t < ms && !stop; t += 50) Sleep(50);
    return !stop;
}

}  // namespace

std::string Engine::ReadSetting(const wchar_t* name) const {
    return opt_.persist_settings ? ReadUserSetting(name) : std::string{};
}

void Engine::WriteSetting(const wchar_t* name, const std::string& value) const {
    if (opt_.persist_settings) WriteUserSetting(name, value);
}

void Engine::Start(std::function<void()> on_change) {
    on_change_ = std::move(on_change);
    stop_ = false;
    {
        std::lock_guard lock(mu_);
        preferred_camera_ = ReadSetting(L"Camera");
        snap_.mirror = ReadSetting(L"Mirror") == "1";
        snap_.rotation = static_cast<uint16_t>(std::atoi(ReadSetting(L"Rotation").c_str()) % 360);
        snap_.status_card = ReadSetting(L"StatusCard") == "1";
        const int quality = std::atoi(ReadSetting(L"Quality").c_str());
        snap_.quality = quality >= 0 && quality <= 4 ? proto::Quality(quality) : proto::Quality::Auto;
        quality_dirty_ = ReadSetting(L"QualityPending") == "1";
        mirror_dirty_ = ReadSetting(L"MirrorPending") == "1";
        options_dirty_ = mirror_dirty_.load();
        const std::string path = !opt_.pairing_file.empty() ? opt_.pairing_file
                                 : opt_.persist_settings    ? wifi::PairingStore::DefaultPath()
                                                            : std::string{};
        pairing_ = wifi::PairingStore(path);
        if (!pairing_.Load()) log::Warn("cannot read the Wi-Fi pairing file; starting without pairings");
        UpdateWifiSnapshotLocked();
    }
    thread_ = std::thread([this] { Run(); });
}

void Engine::StopThread() {
    stop_ = true;
    if (auto* l = live_link_.load()) l->Shutdown();
    if (thread_.joinable()) thread_.join();
}

void Engine::UpdateWifiSnapshotLocked() {
    const auto confirmed = pairing_.Confirmed();
    snap_.wifi_phone.clear();
    snap_.wifi_address.clear();
    if (confirmed.empty()) return;
    const auto& p = *confirmed.front();
    snap_.wifi_phone = p.name.empty() ? "iPhone" : p.name;
    snap_.wifi_address = !p.manual.empty() ? p.manual : p.address;
}

void Engine::SavePairingLocked() {
    if (!pairing_.Save()) log::Warn("cannot save the Wi-Fi pairing file");
}

void Engine::ForgetWifi() {
    {
        std::lock_guard lock(mu_);
        pairing_.ForgetAll();
        SavePairingLocked();
        UpdateWifiSnapshotLocked();
    }
    log::Info("Wi-Fi pairings forgotten");
    if (wifi_session_)
        if (auto* l = live_link_.load()) l->Shutdown();
    Notify();
}

void Engine::SetWifiAddress(const std::string& address) {
    {
        std::lock_guard lock(mu_);
        const auto confirmed = pairing_.Confirmed();
        if (confirmed.empty()) return;
        pairing_.SetManual(confirmed.front()->serial, address);
        SavePairingLocked();
        UpdateWifiSnapshotLocked();
    }
    Notify();
}

Snapshot Engine::Get() const {
    std::lock_guard lock(mu_);
    return snap_;
}

void Engine::SelectCamera(int camera_id) {
    {
        std::lock_guard lock(mu_);
        snap_.selected_camera = camera_id;
        RememberCameraLocked();
    }
    camera_dirty_ = true;
    Notify();
}

void Engine::RememberCameraLocked() {
    for (const auto& c : snap_.cameras) {
        if (c.camera_id == snap_.selected_camera) {
            preferred_camera_ = c.label;
            WriteSetting(L"Camera", c.label);
        }
    }
}

void Engine::SetMirror(bool mirror) {
    {
        std::lock_guard lock(mu_);
        snap_.mirror = mirror;
    }
    WriteSetting(L"Mirror", mirror ? "1" : "0");
    WriteSetting(L"MirrorPending", "1");
    mirror_dirty_ = true;
    options_dirty_ = true;
    Notify();
}

void Engine::SetRotation(uint16_t degrees) {
    {
        std::lock_guard lock(mu_);
        snap_.rotation = degrees;
    }
    WriteSetting(L"Rotation", std::to_string(degrees));
    options_dirty_ = true;
    Notify();
}

void Engine::SetQuality(proto::Quality quality) {
    if (uint8_t(quality) > uint8_t(proto::Quality::UHD60)) return;
    {
        std::lock_guard lock(mu_);
        snap_.quality = quality;
        WriteSetting(L"Quality", std::to_string(uint8_t(quality)));
        WriteSetting(L"QualityPending", "1");
        quality_dirty_ = true;
    }
    Notify();
}

void Engine::SetControls(const proto::CameraControls& controls) {
    {
        std::lock_guard lock(mu_);
        if (snap_.controls == controls) return;
        snap_.controls = controls;
        controls_dirty_ = true;
        controls_waiting_ = true;
    }
    Notify();
}

void Engine::FocusAt(uint16_t x, uint16_t y) {
    focus_point_.store(uint32_t(x) | (uint32_t(y) << 16));
    focus_dirty_ = true;
}

void Engine::SetStatusCard(bool on) {
    {
        std::lock_guard lock(mu_);
        snap_.status_card = on;
    }
    WriteSetting(L"StatusCard", on ? "1" : "0");
    Notify();
}

std::string Engine::StatusJson() const {
    std::lock_guard lock(mu_);
    return agent::StatusJson(snap_);
}

bool Engine::CopyPreview(image::Nv12Frame& out, uint64_t& seq) const {
    std::lock_guard lock(preview_mu_);
    if (preview_seq_ == seq || preview_.width == 0) return false;
    out = preview_;
    seq = preview_seq_;
    return true;
}

void Engine::Notify() {
    if (on_change_) on_change_();
}

void Engine::SetStatus(shm::AgentStatus s, const std::string& detail) {
    bool changed;
    {
        std::lock_guard lock(mu_);
        changed = snap_.status != s || snap_.detail != detail;
        if (snap_.status != s) log::Info("status: {}{}{}", StatusName(s), detail.empty() ? "" : " - ", detail);
        snap_.status = s;
        snap_.detail = detail;
    }
    if (shm_open_) {
        auto* h = static_cast<shm::Header*>(shm_.view);
        shm::Atomic(h->agent_status).store(static_cast<uint32_t>(s), std::memory_order_release);
    }
    if (changed) Notify();
}

Engine::Consumer Engine::TickShm() {
    Consumer c;
    if (!opt_.shared_memory) return c;
    const uint64_t now = GetTickCount64();
    if (!shm_open_ && now - last_shm_try_ >= 500) {
        last_shm_try_ = now;
        shm_open_ = shm::Open(shm_);
        const DWORD err = shm_open_ ? 0 : GetLastError();
        if (shm_open_) log::Info("virtual camera shared memory opened");
        else if (err != last_shm_error_ && err != ERROR_FILE_NOT_FOUND)
            log::Warn("cannot open the virtual camera's shared memory (error {})", err);
        last_shm_error_ = err;
    }
    if (!shm_open_) return c;
    auto* h = static_cast<shm::Header*>(shm_.view);
    shm::Atomic(h->agent_pid).store(GetCurrentProcessId(), std::memory_order_relaxed);
    const Snapshot snap = Get();
    shm::Atomic(h->agent_status).store(static_cast<uint32_t>(snap.status), std::memory_order_relaxed);
    shm::Atomic(h->placeholder_mode).store(snap.status_card ? 1u : 0u, std::memory_order_relaxed);
    shm::Atomic(h->agent_heartbeat_ms).store(now, std::memory_order_release);
    c.active = shm::Atomic(h->consumer_active).load(std::memory_order_acquire) != 0;
    c.format = {h->req_width, h->req_height, h->req_fps};
    char msg[sizeof(h->vcam_message)];
    std::memcpy(msg, h->vcam_message, sizeof(msg));
    msg[sizeof(msg) - 1] = 0;
    if (last_vcam_message_ != msg) {
        last_vcam_message_ = msg;
        if (!last_vcam_message_.empty()) log::Info("[vcam] {}", last_vcam_message_);
    }
    return c;
}

bool Engine::OpenLink(std::unique_ptr<Link>& out) {
    link_serial_.clear();
    if (!opt_.tcp.empty()) {
        const auto colon = opt_.tcp.rfind(':');
        net::Socket sock =
            net::ConnectTcp(opt_.tcp.substr(0, colon), static_cast<uint16_t>(std::atoi(opt_.tcp.c_str() + colon + 1)));
        if (!sock.Valid()) {
            SetStatus(shm::AgentStatus::NoDevice, "no device at " + opt_.tcp);
            return false;
        }
        sock.SetNoDelay();
        out = std::make_unique<PlainLink>(std::move(sock));
        link_serial_ = "tcp:" + opt_.tcp;  // stands in for USB, so fakephone can pair
        return true;
    }
    if (!opt_.wifi.empty()) return OpenWifi(out);
    const auto devices = usbmux::Client::ListDevices();
    bool any_usb = false;
    if (devices) {
        for (const auto& d : *devices) {
            // Apple's Wi-Fi sync entries (ConnectionType Network) can't reach our port; Wi-Fi goes
            // through our own encrypted transport instead.
            if (d.connection_type != "USB") continue;
            any_usb = true;
            net::Socket sock;
            const auto r = usbmux::Client::Connect(d.device_id, proto::kDevicePort, sock);
            if (r == usbmux::ConnectResult::Ok) {
                log::Info("connected to device {} ({}) over USB", d.device_id, d.serial);
                out = std::make_unique<PlainLink>(std::move(sock));
                link_serial_ = d.serial;
                return true;
            }
            SetStatus(shm::AgentStatus::AppNotOpen, usbmux::ToString(r));
        }
    }
    // USB wins (F12); with no phone on USB, a phone paired for Wi-Fi may be on the network.
    if (!any_usb && OpenWifi(out)) return true;
    if (!devices) SetStatus(shm::AgentStatus::NoUsbmuxd);
    else if (!any_usb) SetStatus(shm::AgentStatus::NoDevice);
    return false;
}

bool Engine::OpenWifi(std::unique_ptr<Link>& out) {
    const auto now = Clock::now();
    if (opt_.wifi.empty() && now - last_wifi_try_ < kWifiRetry) return false;
    std::vector<wifi::Candidate> candidates;
    wifi::HostId host;
    {
        std::lock_guard lock(mu_);
        if (pairing_.Confirmed().empty()) return false;
        host = pairing_.host_id();
        if (!discovery_ && opt_.wifi.empty()) discovery_ = wifi::StartDiscovery();
        const auto found = discovery_ ? discovery_->Found() : std::vector<wifi::Discovered>{};
        candidates = wifi::Candidates(pairing_, found, opt_.wifi);
    }
    last_wifi_try_ = now;
    for (const auto& c : candidates) {
        if (stop_) return false;
        TickShm();  // an absent phone costs up to a connect timeout per address
        net::Socket sock = net::ConnectTcp(c.host, c.port, 700);
        if (!sock.Valid()) continue;
        sock.SetNoDelay();
        auto link = wifi::ConnectHost(std::move(sock), host, c.phone.key, 2000);
        const std::string where = std::format("{} at {}:{}", c.phone.name, c.host, c.port);
        if (!link) {
            if (last_wifi_warning_ != where)
                log::Warn("{} refused the Wi-Fi connection (pairing forgotten on the iPhone, or Wireless off); "
                          "connect it by USB once to pair again", where);
            last_wifi_warning_ = where;
            continue;
        }
        last_wifi_warning_.clear();
        log::Info("connected to {} over Wi-Fi", where);
        out = std::move(link);
        return true;
    }
    if (!opt_.wifi.empty()) SetStatus(shm::AgentStatus::NoDevice, "no paired phone at " + opt_.wifi);
    return false;
}

void Engine::Run() {
    net::Init();
    media::MfScope mf;
    MmcssScope mmcss;
    log::Info("Tethercam agent {} started{}{}", Version(), opt_.tcp.empty() ? "" : " (TCP mode: " + opt_.tcp + ")",
              opt_.wifi.empty() ? "" : " (Wi-Fi: " + opt_.wifi + ")");
    log::Info("media thread: {}", mmcss.Description());
    while (!stop_) {
        TickShm();
        std::unique_ptr<Link> link;
        if (OpenLink(link)) {
            live_link_ = link.get();
            wifi_session_ = link->Encrypted();
            RunSession(*link);
            live_link_ = nullptr;
            wifi_session_ = false;
            link.reset();
            {
                std::lock_guard lock(mu_);
                snap_.cameras.clear();
                snap_.device_name.clear();
                snap_.transport.clear();
            }
            Notify();
            continue;
        }
        // Keep the heartbeat alive while waiting, so the camera shows the right placeholder.
        for (int i = 0; i < 4 && !stop_; ++i) {
            TickShm();
            SleepUnless(stop_, 250);
        }
    }
    if (shm_open_) {
        auto* h = static_cast<shm::Header*>(shm_.view);
        shm::Atomic(h->agent_status).store(static_cast<uint32_t>(shm::AgentStatus::None));
        shm::Atomic(h->agent_heartbeat_ms).store(0);
    }
    log::Info("agent stopped");
}

void Engine::RunSession(Link& link) {
    if (controls_waiting_) controls_dirty_ = true;
    auto send = [&](const proto::Message& m) { return link.SendAll(proto::Encode(m)); };
    const bool wifi = link.Encrypted();
    proto::Hello hello;
    hello.role = proto::Role::Host;
    hello.app_version = std::string(Version());
    hello.name = "Tethercam for Windows";
    hello.model = "Windows";
    if (!send(hello)) return;
    {
        std::lock_guard lock(mu_);
        snap_.transport = wifi ? "wifi" : "usb";
    }
    // Pairing happens only over USB (the trusted link): offer this phone's key every time. The phone
    // stores it if Wireless is on and answers WifiPaired; older apps ignore the message.
    if (!wifi && !link_serial_.empty()) {
        proto::WifiPair pair;
        {
            std::lock_guard lock(mu_);
            pair.host_id = pairing_.host_id();
            pair.key = pairing_.ForSerial(link_serial_).key;
        }
        pair.name = wifi::LocalHostName();
        if (!send(pair)) return;
    }
    SetStatus(shm::AgentStatus::Connected);

    proto::StreamParser parser;
    std::vector<uint8_t> buf(1 << 20);
    media::H264Decoder decoder;
    media::Nv12Scaler scaler;
    media::Nv12Scaler preview_scaler;
    uint32_t decoder_width = 0, decoder_height = 0, decoder_fps = 0;
    bool decoder_ready = false;
    proto::Codec decoder_codec = proto::Codec::H264;
    bool phone_has_hevc = false;
    bool hevc_failed = false;  // the decoder would not start: stay on H.264 for this session
    HostClock clock;
    clock.Anchor();
    std::vector<uint8_t> parameter_sets;
    bool waiting_for_key = true;
    uint64_t decoded_frames = 0;
    std::chrono::microseconds decode_time{};
    std::chrono::microseconds preview_time{}, output_time{};
    uint64_t output_frames = 0;
    std::optional<uint64_t> last_preview_pts, last_output_pts;
    auto decode_stats_start = Clock::now();
    // Latency diagnostics. Lag is arrival time minus the phone's capture time: the two clocks differ by a
    // fixed offset, so only the excess over the lowest value seen means anything (queueing before this PC).
    int64_t lag_floor = std::numeric_limits<int64_t>::max();
    int64_t lag_sum = 0, lag_max = 0, lag_count = 0;
    int64_t decoder_held = 0;  // access units fed to the decoder that have not come out yet
    image::Nv12Frame scaled;

    bool have_caps = false;
    bool streaming = false;       // we sent Start
    bool paused_on_phone = false;
    MediaFormat target;           // size the virtual camera asked for
    MediaFormat device_format;    // what we asked the phone for
    uint8_t camera_id = 0;
    auto last_rx = Clock::now();
    auto last_beat = Clock::now();
    // Notices a USB cable during a Wi-Fi session; polls on its own thread so the session never waits on usbmuxd.
    std::optional<usbmux::UsbWatch> usb_watch;
    if (wifi && opt_.wifi.empty()) usb_watch.emplace(kUsbCheck);
    auto consumer_gone_since = Clock::time_point{};
    auto window_start = Clock::now();
    uint64_t window_bytes = 0, window_frames = 0;
    uint64_t frame_counter = 0;

    auto choose_camera = [&]() -> const proto::Camera* {
        std::lock_guard lock(mu_);
        const proto::Camera* pick = nullptr;
        for (const auto& c : snap_.cameras)
            if (snap_.selected_camera == c.camera_id) pick = &c;
        if (!pick && !snap_.cameras.empty()) {
            // Default: the back wide camera, else the first one.
            for (const auto& c : snap_.cameras)
                if (c.lens == proto::Lens::Wide && c.position == proto::Position::Back) pick = &c;
            if (!pick) pick = &snap_.cameras.front();
            snap_.selected_camera = pick->camera_id;
        }
        return pick;
    };

    auto start_stream = [&](const MediaFormat& want) -> bool {
        const proto::Camera* cam = choose_camera();
        if (!cam) return false;
        MediaFormat chosen;
        const Snapshot s = Get();
        MediaFormat request = QualityFormat(s.quality, want);
        // Over Wi-Fi, Auto stays at 1080p (R11); an explicit preset is honoured.
        if (wifi && s.quality == proto::Quality::Auto && request.height > 1080)
            request = {1920, 1080, std::min<uint32_t>(request.fps, 60)};
        if (!ChooseDeviceFormat(cam->formats, request, chosen)) return false;
        camera_id = cam->camera_id;
        proto::SetFormat sf;
        sf.width = static_cast<uint16_t>(chosen.width);
        sf.height = static_cast<uint16_t>(chosen.height);
        sf.fps = static_cast<uint16_t>(chosen.fps);
        sf.bitrate_kbps = DefaultBitrateKbps(chosen.width, chosen.height, chosen.fps);
        // 4K uses HEVC when both ends can: the iPhone's H.264 encoder stops near 50 fps there.
        if (phone_has_hevc && !hevc_failed && chosen.width * chosen.height > 2560u * 1440u) {
            if (media::HevcDecoderAvailable())
                sf.codec = proto::Codec::Hevc;
            else
                log::Warn("no HEVC decoder on this PC, using H.264: install \"HEVC Video Extensions\"");
        }
        log::Info("codec: {}", sf.codec == proto::Codec::Hevc ? "HEVC" : "H.264");
        log::Info("requesting {} {}x{} @ {} ({} kbps) for a {}x{} @ {} consumer", cam->label, chosen.width,
                  chosen.height, chosen.fps, sf.bitrate_kbps, want.width, want.height, want.fps);
        proto::SetOptions opts{uint8_t(s.mirror), s.rotation, 0};
        device_format = chosen;
        target = want;
        waiting_for_key = true;
        // Stop first: avoid intermediate live reconfigurations for lens/options/format changes.
        return send(proto::Stop{}) && send(proto::SetCamera{camera_id}) && send(opts) && send(sf) && send(proto::Start{});
    };

    while (!stop_) {
        // 1. Read whatever the phone sent.
        const int w = link.WaitReadable(20);
        if (w < 0) break;
        if (w > 0) {
            const int n = link.RecvSome(buf);
            if (n <= 0) {
                log::Info("device disconnected");
                break;
            }
            last_rx = Clock::now();
            parser.Feed({buf.data(), size_t(n)});
        }
        proto::Message m;
        bool fatal = false;
        for (;;) {
            const auto r = parser.Next(m);
            if (r == proto::StreamParser::Result::NeedMore) break;
            if (r == proto::StreamParser::Result::Fatal) {
                log::Error("corrupt stream from device; reconnecting");
                fatal = true;
                break;
            }
            if (auto h = std::get_if<proto::Hello>(&m)) {
                log::Info("device: {} ({}), app {}, protocol {}-{}", h->name, h->model, h->app_version,
                          h->min_version, h->max_version);
                if (h->max_version < proto::kVersion || h->min_version > proto::kVersion) {
                    send(proto::Error{proto::ErrorCode::UnsupportedVersion, "protocol version mismatch"});
                    fatal = true;
                    break;
                }
                std::lock_guard lock(mu_);
                snap_.device_name = h->name;
            } else if (auto controls = std::get_if<proto::CameraControls>(&m)) {
                bool changed = false;
                {
                    std::lock_guard lock(mu_);
                    if (controls_waiting_ && snap_.controls == *controls && !controls_dirty_) {
                        controls_waiting_ = false;
                    } else if (!controls_waiting_ && !controls_dirty_ && !(snap_.controls == *controls)) {
                        snap_.controls = *controls;
                        changed = true;
                    }
                }
                if (changed) Notify();
            } else if (auto quality = std::get_if<proto::SetQuality>(&m)) {
                {
                    std::lock_guard lock(mu_);
                    // An explicit offline PC choice wins the next connection; otherwise use the phone.
                    if (!quality_dirty_) {
                        if (snap_.quality != quality->quality) camera_dirty_ = true;
                        snap_.quality = quality->quality;
                        WriteSetting(L"Quality", std::to_string(uint8_t(snap_.quality)));
                    }
                }
                Notify();
            } else if (auto opts = std::get_if<proto::SetOptions>(&m)) {
                // The phone's mirror (saved there, or toggled on the phone); rotation and dimming stay ours.
                // An offline PC choice wins the next connection, like quality.
                bool changed = false;
                {
                    std::lock_guard lock(mu_);
                    if (!mirror_dirty_ && snap_.mirror != (opts->mirror != 0)) {
                        snap_.mirror = opts->mirror != 0;
                        WriteSetting(L"Mirror", snap_.mirror ? "1" : "0");
                        changed = true;
                    }
                }
                if (changed) Notify();
            } else if (auto caps = std::get_if<proto::Caps>(&m)) {
                {
                    std::lock_guard lock(mu_);
                    snap_.cameras = caps->cameras;
                    // Restore the lens the user picked last time (by label: ids are per connection).
                    snap_.selected_camera = -1;
                    for (const auto& c : caps->cameras)
                        if (!preferred_camera_.empty() && c.label == preferred_camera_) snap_.selected_camera = c.camera_id;
                }
                for (const auto& c : caps->cameras) {
                    std::string list;
                    for (const auto& f : c.formats) list += std::format(" {}x{}@{}", f.width, f.height, f.max_fps);
                    log::Info("camera {} '{}':{}", c.camera_id, c.label, list);
                }
                phone_has_hevc = (caps->codecs & 2) != 0;
                have_caps = true;
                streaming = false;  // (re)start with the new capabilities if a consumer is waiting
                Notify();
            } else if (auto vc = std::get_if<proto::VideoConfig>(&m)) {
                if (!vc->width || !vc->height || !vc->fps) {
                    log::Warn("ignoring incomplete video configuration");
                    continue;
                }
                // Without this the decoder can sit on several frames at 4K, adding that much delay.
                const bool hevc = vc->codec == proto::Codec::Hevc;
                parameter_sets = hevc ? vc->parameter_sets : annexb::DisableReordering(vc->parameter_sets);
                if (!decoder_ready || decoder_codec != vc->codec || decoder_width != vc->width || decoder_height != vc->height ||
                    decoder_fps != vc->fps) {
                    decoder_ready = decoder.Init(vc->width, vc->height, vc->fps, opt_.prefer_hardware_decode, hevc);
                    decoder_codec = vc->codec;
                    if (!decoder_ready && hevc) {
                        hevc_failed = true;
                        camera_dirty_ = true;  // ask again, for H.264
                    }
                    decoder_width = vc->width;
                    decoder_height = vc->height;
                    decoder_fps = vc->fps;
                    decoder_held = 0;
                    if (decoder_ready && decoder.Device() && scaler.Init(decoder.Device()))
                        log::Info("GPU scaling available");
                    if (decoder_ready && decoder.Device()) preview_scaler.Init(decoder.Device());
                    last_preview_pts.reset();
                    last_output_pts.reset();
                }
                waiting_for_key = true;
                paused_on_phone = false;
                device_format = {vc->width, vc->height, vc->fps};
                log::Info("video: {}x{} @ {}", vc->width, vc->height, vc->fps);
            } else if (auto vf = std::get_if<proto::VideoFrame>(&m)) {
                ++window_frames;
                window_bytes += vf->data.size();
                const int64_t lag = std::chrono::duration_cast<std::chrono::microseconds>(
                                        Clock::now().time_since_epoch()).count() - int64_t(vf->pts_us);
                lag_floor = std::min(lag_floor, lag);
                lag_sum += lag;
                lag_max = std::max(lag_max, lag - lag_floor);
                ++lag_count;
                // Sent when this block ends, however it ends: the phone paces itself on these.
                const std::shared_ptr<void> ack(nullptr, [&, pts = vf->pts_us](void*) { send(proto::FrameAck{pts}); });
                if (!decoder_ready || !streaming) continue;
                if (waiting_for_key && !vf->IsKeyframe()) continue;
                waiting_for_key = false;
                std::vector<uint8_t> au;
                std::span<const uint8_t> input = vf->data;
                if (vf->IsKeyframe()) {
                    au = parameter_sets;
                    au.insert(au.end(), vf->data.begin(), vf->data.end());
                    input = au;
                }
                const auto decode_start = Clock::now();
                ++decoder_held;
                const bool ok = decoder.Decode(input, int64_t(vf->pts_us * 10), [&](const media::DecodedFrame& f, int64_t) {
                    ++decoded_frames;
                    --decoder_held;
                    const auto due = [&](const std::optional<uint64_t>& last, uint64_t interval) {
                        return !last || vf->pts_us < *last || vf->pts_us - *last + 1000 >= interval;
                    };
                    const auto preview_start = Clock::now();
                    // Above 1080p the preview runs at 30 fps: at 60 its readback alone limits the frame rate.
                    // While an app takes 4K from the virtual camera, 15 fps: both share this thread.
                    const bool feeding_4k = uint64_t(target.width) * target.height > 1920u * 1080u && shm_open_ &&
                        shm::Atomic(static_cast<shm::Header*>(shm_.view)->consumer_active).load(std::memory_order_acquire);
                    const uint64_t preview_interval =
                        feeding_4k ? 66666 :
                        uint64_t(f.display_width) * f.display_height > 1920u * 1080u ? 33333 : 16666;
                    if (preview_active_ && due(last_preview_pts, preview_interval)) {
                        last_preview_pts = vf->pts_us;
                        // Scale on the decoder GPU before downloading when possible. The preview
                        // must not force a full 4K readback for every decoded frame.
                        // Cap the LONG side at 1920: a portrait 4K frame limited by width alone is still
                        // 1920x3412, which took 45-120 ms per frame to scale and read back.
                        const uint32_t long_side = std::max(f.display_width, f.display_height);
                        const uint32_t limit = std::min<uint32_t>(1920, long_side);
                        uint32_t pw = long_side ?
                            static_cast<uint32_t>(uint64_t(f.display_width) * limit / long_side) & ~1u : 0;
                        uint32_t ph = long_side ?
                            static_cast<uint32_t>(uint64_t(f.display_height) * limit / long_side) & ~1u : 0;
                        auto store_preview = [&](const image::Nv12View& v) {
                            if (!v.y || !pw || !ph) return false;
                            std::lock_guard lock(preview_mu_);
                            if (preview_.width != pw || preview_.height != ph) preview_.Resize(pw, ph);
                            image::ScaleLetterbox(v, preview_);
                            ++preview_seq_;
                            return true;
                        };
                        if (pw && ph) {
                            bool stored = f.texture && preview_scaler.Ok() &&
                                          preview_scaler.Scale(f, pw, ph, store_preview);
                            if (!stored) store_preview(f.View());
                        }
                    }
                    preview_time += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - preview_start);
                    if (!shm_open_ || target.width == 0 || !target.fps ||
                        !shm::Atomic(static_cast<shm::Header*>(shm_.view)->consumer_active).load(std::memory_order_acquire) ||
                        !due(last_output_pts, 1000000 / target.fps)) return;
                    last_output_pts = vf->pts_us;
                    const auto output_start = Clock::now();
                    ++frame_counter;
                    const bool need_scale = f.display_width != target.width || f.display_height != target.height;
                    bool wrote = false;
                    if (need_scale && f.texture && scaler.Ok()) {
                        // Scale on the GPU; the one download goes straight into shared memory.
                        wrote = scaler.Scale(f, target.width, target.height, [&](const image::Nv12View& v) {
                            return shm::WriteFrame(shm_.view, v.width, v.height, v.y, v.y_pitch, v.uv, v.uv_pitch,
                                                   clock.Now());
                        });
                    }
                    if (!wrote) {
                        const image::Nv12View v = f.View();
                        if (!v.y) return;
                        if (!need_scale) {
                            wrote = shm::WriteFrame(shm_.view, v.width, v.height, v.y, v.y_pitch, v.uv, v.uv_pitch,
                                                    clock.Now());
                        } else {
                            scaled.Resize(target.width, target.height);
                            image::ScaleLetterbox(v, scaled);
                            const auto sv = scaled.View();
                            wrote = shm::WriteFrame(shm_.view, sv.width, sv.height, sv.y, sv.y_pitch, sv.uv, sv.uv_pitch,
                                                    clock.Now());
                        }
                    }
                    if (wrote) {
                        SetEvent(shm_.frame_ready);
                        ++output_frames;
                    }
                    output_time += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - output_start);
                });
                decode_time += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - decode_start);
                const auto stats_now = Clock::now();
                if (stats_now - decode_stats_start >= std::chrono::seconds(5)) {
                    const double seconds = std::chrono::duration<double>(stats_now - decode_stats_start).count();
                    log::Info("decoded {:.1f} fps, {:.1f} ms per frame including output",
                              decoded_frames / seconds, decoded_frames ? decode_time.count() / 1000.0 / decoded_frames : 0.0);
                    log::Info("preview {:.1f} ms/decoded frame, virtual camera {:.1f} fps, {:.1f} ms/output frame",
                              decoded_frames ? preview_time.count() / 1000.0 / decoded_frames : 0.0,
                              output_frames / seconds, output_frames ? output_time.count() / 1000.0 / output_frames : 0.0);
                    // The mean of the raw lag is taken against the final floor of this window.
                    log::Info("frame lag {:.0f} ms avg, {:.0f} ms max above the best seen; decoder holds {} frames",
                              lag_count ? (double(lag_sum) / double(lag_count) - double(lag_floor)) / 1000.0 : 0.0,
                              double(lag_max) / 1000.0, decoder_held);
                    lag_sum = lag_max = lag_count = 0;
                    decoded_frames = 0;
                    decode_time = {};
                    preview_time = {};
                    output_time = {};
                    output_frames = 0;
                    decode_stats_start = stats_now;
                }
                if (!ok) {
                    log::Warn("decode error; requesting keyframe");
                    waiting_for_key = true;
                    decoder.Flush();
                    decoder_held = 0;
                    send(proto::RequestKeyframe{});
                }
            } else if (auto dg = std::get_if<proto::Diagnostics>(&m)) {
                log::Info("iPhone: {}", dg->text);
            } else if (auto st = std::get_if<proto::Status>(&m)) {
                {
                    std::lock_guard lock(mu_);
                    if (snap_.thermal != st->thermal_state)
                        log::Info("iPhone thermal state {} -> {} (0 nominal, 1 fair, 2 serious, 3 critical), battery {}%",
                                  snap_.thermal, st->thermal_state, st->battery_percent);
                    snap_.thermal = st->thermal_state;
                    snap_.battery = st->battery_percent == 255 ? -1 : st->battery_percent;
                    snap_.charging = st->charging != 0;
                }
                if (st->camera_id != 255) {
                    // The lens may have been switched on the phone: follow and remember it.
                    bool changed = false;
                    {
                        std::lock_guard lock(mu_);
                        if (snap_.selected_camera != st->camera_id) {
                            snap_.selected_camera = st->camera_id;
                            RememberCameraLocked();
                            changed = true;
                        }
                    }
                    if (changed) {
                        camera_id = st->camera_id;
                        camera_dirty_ = true;
                        log::Info("lens changed on the iPhone to camera {}", camera_id);
                        Notify();
                    }
                }
            } else if (auto wp = std::get_if<proto::WifiPaired>(&m)) {
                if (wifi) continue;  // pairing is accepted over USB only
                bool changed = false;
                {
                    std::lock_guard lock(mu_);
                    changed = pairing_.Apply(link_serial_, *wp);
                    if (changed) {
                        SavePairingLocked();
                        UpdateWifiSnapshotLocked();
                    }
                }
                if (wp->status != proto::WifiPairStatus::Paired) log::Info("Wireless is off on the iPhone; not paired for Wi-Fi");
                else if (changed) log::Info("paired with {} for Wi-Fi ({}:{})", wp->name, wp->address, wp->port);
                if (changed) Notify();
            } else if (auto e = std::get_if<proto::Error>(&m)) {
                log::Warn("device error {}: {}", unsigned(e->code), e->message);
                if (e->code == proto::ErrorCode::CameraUnavailable || e->code == proto::ErrorCode::ThermalShutdown) {
                    paused_on_phone = true;
                }
            }
        }
        if (fatal) break;
        const auto now = Clock::now();
        if (now - last_rx > kSilenceTimeout) {
            log::Warn("no data from device for 3 s; reconnecting");
            break;
        }
        if (usb_watch && usb_watch->UsbSeen()) {
            log::Info("iPhone connected by USB; switching from Wi-Fi");
            break;
        }

        // 2. React to what the virtual camera's consumers want.
        if (have_caps) {
            if (controls_dirty_.exchange(false)) {
                const auto controls = Get().controls;
                if (!send(controls)) { controls_dirty_ = true; break; }
            }
            if (focus_dirty_.exchange(false)) {
                const uint32_t point = focus_point_.load();
                if (!send(proto::FocusPoint{uint16_t(point), uint16_t(point >> 16)})) break;
            }
            if (quality_dirty_) {
                const auto quality = Get().quality;
                // Socket writes must not hold the UI snapshot lock.
                if (!send(proto::SetQuality{quality})) break;
                {
                    std::lock_guard lock(mu_);
                    if (snap_.quality == quality) {
                        quality_dirty_ = false;
                        WriteSetting(L"QualityPending", "0");
                    }
                }
                camera_dirty_ = true;
            }
        }
        Consumer consumer = TickShm();
        if (!(consumer.active && consumer.format.width) && preview_active_) {
            consumer.active = true;  // only the preview window is watching
            consumer.format = {1920, 1080, 30};
        }
        if (have_caps) {
            if (consumer.active && consumer.format.width) {
                consumer_gone_since = {};
                const bool capture_changed = camera_dirty_.exchange(false);
                if (!streaming || capture_changed || !(consumer.format == target)) {
                    streaming = start_stream(consumer.format);
                    if (!streaming) {
                        log::Error("could not start the stream");
                        break;
                    }
                }
            } else if (streaming) {
                if (consumer_gone_since == Clock::time_point{}) consumer_gone_since = now;
                if (now - consumer_gone_since > kConsumerGrace) {
                    log::Info("no app is using the camera; stopping the iPhone camera");
                    send(proto::Stop{});
                    streaming = false;
                    target = {};
                }
            }
        }
        // After Caps: by then the phone has announced its saved mirror, so we never send a stale one.
        if (have_caps && options_dirty_.exchange(false)) {
            Snapshot s = Get();
            if (send(proto::SetOptions{uint8_t(s.mirror), s.rotation, 0}) && mirror_dirty_.exchange(false))
                WriteSetting(L"MirrorPending", "0");
        }

        // 3. Status and heartbeats.
        if (now - last_beat >= std::chrono::seconds(1)) {
            last_beat = now;
            send(proto::Heartbeat{uint64_t(
                std::chrono::duration_cast<std::chrono::microseconds>(now.time_since_epoch()).count())});
        }
        if (now - window_start >= std::chrono::seconds(1)) {
            const double dt = std::chrono::duration<double>(now - window_start).count();
            std::string detail;
            shm::AgentStatus st = shm::AgentStatus::Connected;
            if (paused_on_phone) st = shm::AgentStatus::PausedOnPhone;
            else if (streaming) {
                st = shm::AgentStatus::Streaming;
                detail = std::format("{}x{} @ {} fps, {:.1f} Mbps{}", device_format.width, device_format.height,
                                     static_cast<int>(window_frames / dt + 0.5), window_bytes * 8 / dt / 1e6,
                                     decoder_ready && !decoder.IsHardware() ? " (software decode)" : "");
            }
            {
                std::lock_guard lock(mu_);
                const bool live = st == shm::AgentStatus::Streaming && window_frames > 0;
                snap_.width = live ? device_format.width : 0;
                snap_.height = live ? device_format.height : 0;
                snap_.fps = live ? static_cast<uint32_t>(window_frames / dt + 0.5) : 0;
            }
            SetStatus(st, detail);
            window_start = now;
            window_bytes = window_frames = 0;
        }
    }
    if (streaming) send(proto::Stop{});
}

}  // namespace tethercam::agent
