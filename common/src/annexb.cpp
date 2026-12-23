#include "tethercam/annexb.h"

namespace tethercam::annexb {
namespace {

constexpr uint8_t kStart[4] = {0, 0, 0, 1};

void Append(std::vector<uint8_t>& out, std::span<const uint8_t> nal) {
    out.insert(out.end(), kStart, kStart + 4);
    out.insert(out.end(), nal.begin(), nal.end());
}

// Reads an SPS payload bit by bit (H.264 7.3). Reading past the end sets `failed` and returns zeros.
struct BitReader {
    std::span<const uint8_t> data;
    size_t pos = 0;  // in bits
    bool failed = false;

    uint32_t Bit() {
        if (pos >= data.size() * 8) {
            failed = true;
            return 0;
        }
        const uint32_t bit = (data[pos / 8] >> (7 - pos % 8)) & 1;
        ++pos;
        return bit;
    }
    uint32_t Bits(int n) {
        uint32_t v = 0;
        for (int i = 0; i < n; ++i) v = (v << 1) | Bit();
        return v;
    }
    uint32_t Ue() {  // unsigned Exp-Golomb
        int zeros = 0;
        while (!Bit()) {
            if (failed || ++zeros > 31) {
                failed = true;
                return 0;
            }
        }
        return (uint32_t(1) << zeros) - 1 + Bits(zeros);
    }
};

struct BitWriter {
    std::vector<uint8_t> data;
    size_t count = 0;  // in bits

    void Bit(uint32_t bit) {
        if (count % 8 == 0) data.push_back(0);
        if (bit) data.back() |= static_cast<uint8_t>(0x80 >> (count % 8));
        ++count;
    }
    void Ue(uint32_t v) {
        const uint64_t code = uint64_t(v) + 1;
        int len = 0;
        while (code >> len) ++len;
        for (int i = 1; i < len; ++i) Bit(0);
        for (int i = len - 1; i >= 0; --i) Bit(uint32_t(code >> i) & 1);
    }
};

void SkipScalingList(BitReader& r, int size) {
    int last = 8, next = 8;
    for (int i = 0; i < size && !r.failed; ++i) {
        if (next != 0) {
            const uint32_t code = r.Ue();  // signed Exp-Golomb
            const int delta = (code & 1) ? int((code + 1) / 2) : -int(code / 2);
            next = ((last + delta) % 256 + 256) % 256;
        }
        if (next != 0) last = next;
    }
}

void SkipHrd(BitReader& r) {
    const uint32_t count = r.Ue() + 1;
    if (count > 32) {
        r.failed = true;
        return;
    }
    r.Bits(8);  // bit_rate_scale, cpb_size_scale
    for (uint32_t i = 0; i < count; ++i) {
        r.Ue();
        r.Ue();
        r.Bit();
    }
    r.Bits(20);  // four 5-bit lengths
}

// `nal` is a whole SPS NAL (header byte included). Empty on anything unexpected.
std::vector<uint8_t> RewriteSps(std::span<const uint8_t> nal) {
    // Remove the emulation prevention bytes (00 00 03 -> 00 00).
    std::vector<uint8_t> rbsp;
    int zeros = 0;
    for (size_t i = 1; i < nal.size(); ++i) {
        if (zeros >= 2 && nal[i] == 3) {
            zeros = 0;
            continue;
        }
        zeros = nal[i] == 0 ? zeros + 1 : 0;
        rbsp.push_back(nal[i]);
    }

    BitReader r{rbsp};
    const uint32_t profile = r.Bits(8);
    r.Bits(16);  // constraint flags, level
    r.Ue();      // seq_parameter_set_id
    if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 ||
        profile == 86 || profile == 118 || profile == 128 || profile == 138 || profile == 139 || profile == 134 ||
        profile == 135) {
        const uint32_t chroma = r.Ue();
        if (chroma == 3) r.Bit();
        r.Ue();  // bit depths
        r.Ue();
        r.Bit();
        if (r.Bit()) {  // seq_scaling_matrix_present_flag
            for (int i = 0; i < (chroma == 3 ? 12 : 8); ++i)
                if (r.Bit()) SkipScalingList(r, i < 6 ? 16 : 64);
        }
    }
    r.Ue();  // log2_max_frame_num_minus4
    const uint32_t poc_type = r.Ue();
    if (poc_type == 0) {
        r.Ue();
    } else if (poc_type == 1) {
        r.Bit();
        r.Ue();
        r.Ue();
        const uint32_t cycle = r.Ue();
        if (cycle > 255) return {};
        for (uint32_t i = 0; i < cycle; ++i) r.Ue();
    }
    const uint32_t ref_frames = r.Ue();
    r.Bit();  // gaps_in_frame_num_value_allowed_flag
    r.Ue();   // width
    r.Ue();   // height
    if (!r.Bit()) r.Bit();  // frame_mbs_only_flag, mb_adaptive_frame_field_flag
    r.Bit();                // direct_8x8_inference_flag
    if (r.Bit())            // frame_cropping_flag
        for (int i = 0; i < 4; ++i) r.Ue();

    const size_t vui_flag_pos = r.pos;
    const bool has_vui = r.Bit() != 0;
    size_t restriction_pos = 0;
    uint32_t mv_over = 1, bytes_denom = 2, bits_denom = 1, mv_h = 16, mv_v = 16;
    if (has_vui) {
        if (r.Bit() && r.Bits(8) == 255) r.Bits(32);  // aspect ratio
        if (r.Bit()) r.Bit();                         // overscan
        if (r.Bit()) {                                // video signal type
            r.Bits(4);
            if (r.Bit()) r.Bits(24);
        }
        if (r.Bit()) {  // chroma location
            r.Ue();
            r.Ue();
        }
        if (r.Bit()) {  // timing
            r.Bits(32);
            r.Bits(32);
            r.Bit();
        }
        const bool nal_hrd = r.Bit() != 0;
        if (nal_hrd) SkipHrd(r);
        const bool vcl_hrd = r.Bit() != 0;
        if (vcl_hrd) SkipHrd(r);
        if (nal_hrd || vcl_hrd) r.Bit();  // low_delay_hrd_flag
        r.Bit();                          // pic_struct_present_flag
        restriction_pos = r.pos;
        if (r.Bit()) {  // bitstream_restriction_flag: keep the limits, replace the frame counts
            mv_over = r.Bit();
            bytes_denom = r.Ue();
            bits_denom = r.Ue();
            mv_h = r.Ue();
            mv_v = r.Ue();
            r.Ue();
            r.Ue();
        }
    }
    if (r.failed || ref_frames > 16) return {};

    BitWriter w;
    BitReader copy{rbsp};
    const size_t keep = has_vui ? restriction_pos : vui_flag_pos;
    for (size_t i = 0; i < keep; ++i) w.Bit(copy.Bit());
    if (!has_vui) {
        w.Bit(1);                               // vui_parameters_present_flag
        for (int i = 0; i < 8; ++i) w.Bit(0);  // no other VUI fields
    }
    w.Bit(1);  // bitstream_restriction_flag
    w.Bit(mv_over);
    w.Ue(bytes_denom);
    w.Ue(bits_denom);
    w.Ue(mv_h);
    w.Ue(mv_v);
    w.Ue(0);           // max_num_reorder_frames
    w.Ue(ref_frames);  // max_dec_frame_buffering: no less than max_num_ref_frames
    w.Bit(1);          // rbsp_stop_one_bit

    std::vector<uint8_t> out{nal[0]};
    zeros = 0;
    for (uint8_t b : w.data) {
        if (zeros >= 2 && b <= 3) {
            out.push_back(3);
            zeros = 0;
        }
        out.push_back(b);
        zeros = b == 0 ? zeros + 1 : 0;
    }
    return out;
}

}  // namespace

std::vector<std::span<const uint8_t>> SplitNals(std::span<const uint8_t> d) {
    std::vector<std::span<const uint8_t>> nals;
    const size_t n = d.size();
    size_t i = 0;
    size_t start = SIZE_MAX;
    while (i + 2 < n) {
        if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
            if (start != SIZE_MAX) {
                size_t end = i;
                while (end > start && d[end - 1] == 0) --end;  // trailing zeros belong to the next start code
                if (end > start) nals.push_back(d.subspan(start, end - start));
            }
            i += 3;
            start = i;
        } else {
            ++i;
        }
    }
    if (start != SIZE_MAX && start < n) nals.push_back(d.subspan(start));
    return nals;
}

bool HasIdr(std::span<const uint8_t> au) {
    for (auto nal : SplitNals(au))
        if (NalType(nal) == 5) return true;
    return false;
}

std::vector<uint8_t> ExtractParameterSets(std::span<const uint8_t> au) {
    std::vector<uint8_t> out;
    for (auto nal : SplitNals(au))
        if (NalType(nal) == 7 || NalType(nal) == 8) Append(out, nal);
    return out;
}

std::vector<uint8_t> DisableReordering(std::span<const uint8_t> parameter_sets) {
    std::vector<uint8_t> out;
    for (auto nal : SplitNals(parameter_sets)) {
        const auto rewritten = NalType(nal) == 7 ? RewriteSps(nal) : std::vector<uint8_t>{};
        if (rewritten.empty()) Append(out, nal);
        else Append(out, rewritten);
    }
    return out;
}

std::vector<uint8_t> StripParameterSets(std::span<const uint8_t> au) {
    std::vector<uint8_t> out;
    for (auto nal : SplitNals(au))
        if (NalType(nal) != 7 && NalType(nal) != 8) Append(out, nal);
    return out;
}

std::vector<uint8_t> AvccToAnnexB(std::span<const uint8_t> avcc) {
    std::vector<uint8_t> out;
    out.reserve(avcc.size() + 16);
    size_t i = 0;
    while (i + 4 <= avcc.size()) {
        const uint32_t len = uint32_t(avcc[i]) << 24 | uint32_t(avcc[i + 1]) << 16 | uint32_t(avcc[i + 2]) << 8 | avcc[i + 3];
        i += 4;
        if (len > avcc.size() - i) break;
        Append(out, avcc.subspan(i, len));
        i += len;
    }
    return out;
}

}  // namespace tethercam::annexb
