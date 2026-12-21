#include "controls.h"
#include "engine.h"

#include <algorithm>
#include <cstdlib>
#include <cwchar>
#include <string>

namespace tethercam::agent {
namespace {
HWND controls_window = nullptr;
constexpr int exposure = 101, white = 102, flicker = 103, mode = 104, iso = 105, shutter = 106,
              ev = 107, kelvin = 108, tint = 109, radius = 110, feather = 111, apply = 112, autofocus = 113;
struct State {
    Engine* engine;
    proto::CameraControls shown;
};
void Add(HWND parent, const wchar_t* cls, const wchar_t* text, DWORD style, int x, int y, int w, int h, int id) {
    HWND child = CreateWindowExW(0, cls, text, WS_CHILD | WS_VISIBLE | style, x, y, w, h, parent,
                                 reinterpret_cast<HMENU>(INT_PTR(id)), GetModuleHandleW(nullptr), nullptr);
    SendMessageW(child, WM_SETFONT, WPARAM(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
}
void SetNumber(HWND w, int id, int value) {
    SetDlgItemTextW(w, id, std::to_wstring(value).c_str());
}
int Number(HWND w, int id, int low, int high) {
    wchar_t text[32]{};
    GetDlgItemTextW(w, id, text, 32);
    return std::clamp<int>(int(std::wcstol(text, nullptr, 10)), low, high);
}
void Display(HWND w, const proto::CameraControls& c) {
    CheckDlgButton(w, exposure, c.flags & 1 ? BST_CHECKED : BST_UNCHECKED);
    CheckDlgButton(w, white, c.flags & 2 ? BST_CHECKED : BST_UNCHECKED);
    SendDlgItemMessageW(w, flicker, CB_SETCURSEL, c.flicker == 50 ? 1 : c.flicker == 60 ? 2 : 0, 0);
    SendDlgItemMessageW(w, mode, CB_SETCURSEL, std::min<int>(c.blur_mode, 2), 0);
    SetNumber(w, iso, c.iso); SetNumber(w, shutter, c.shutter); SetNumber(w, ev, int(c.ev) - 20);
    SetNumber(w, kelvin, c.kelvin); SetNumber(w, tint, int(c.tint) - 100);
    SetNumber(w, radius, c.radius); SetNumber(w, feather, int(c.feather) + 1);
}
void ApplyControls(HWND w, State* state, bool refresh) {
    proto::CameraControls c;
    c.flags = (IsDlgButtonChecked(w, exposure) == BST_CHECKED ? 1 : 0) |
              (IsDlgButtonChecked(w, white) == BST_CHECKED ? 2 : 0);
    const auto f = SendDlgItemMessageW(w, flicker, CB_GETCURSEL, 0, 0);
    c.flicker = f == 1 ? 50 : f == 2 ? 60 : 0;
    c.blur_mode = uint8_t(std::clamp<int>(int(SendDlgItemMessageW(w, mode, CB_GETCURSEL, 0, 0)), 0, 2));
    c.iso = Number(w, iso, 25, 3200); c.shutter = Number(w, shutter, 15, 1000);
    c.ev = Number(w, ev, -20, 20) + 20; c.kelvin = Number(w, kelvin, 2500, 10000);
    c.tint = Number(w, tint, -100, 100) + 100; c.radius = Number(w, radius, 1, 30);
    c.feather = Number(w, feather, 1, 9) - 1;
    if (c.flicker && c.flicker != state->shown.flicker) {
        c.flags |= 1;
        c.shutter = c.flicker == 50 ? 100 : 120;
        refresh = true;
    }
    state->shown = c;
    state->engine->SetControls(c);
    if (refresh) Display(w, c);
}
LRESULT CALLBACK Proc(HWND w, UINT msg, WPARAM wp, LPARAM lp) {
    auto* state = reinterpret_cast<State*>(GetWindowLongPtrW(w, GWLP_USERDATA));
    if (msg == WM_CREATE) {
        auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
        state = new State{static_cast<Engine*>(cs->lpCreateParams), {}};
        SetWindowLongPtrW(w, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(state));
        Add(w, L"BUTTON", L"Ручная экспозиция", BS_AUTOCHECKBOX | WS_TABSTOP, 16, 12, 250, 24, exposure);
        Add(w, L"BUTTON", L"Ручной баланс белого", BS_AUTOCHECKBOX | WS_TABSTOP, 16, 40, 250, 24, white);
        const wchar_t* labels[] = {L"Мерцание", L"Размытие", L"ISO", L"Выдержка 1/", L"EV × 10",
                                  L"Температура K", L"Оттенок", L"Сила боке", L"Мягкость (1–9)"};
        const int ids[] = {flicker, mode, iso, shutter, ev, kelvin, tint, radius, feather};
        for (int i = 0; i < 9; ++i) {
            const int y = 72 + 30 * i;
            Add(w, L"STATIC", labels[i], 0, 16, y + 4, 145, 22, 0);
            if (i < 2) Add(w, L"COMBOBOX", L"", CBS_DROPDOWNLIST | WS_TABSTOP, 166, y, 150, 140, ids[i]);
            else Add(w, L"EDIT", L"", WS_BORDER | ES_AUTOHSCROLL | WS_TABSTOP, 166, y, 150, 24, ids[i]);
        }
        for (auto s : {L"Выкл", L"50 Hz", L"60 Hz"}) SendDlgItemMessageW(w, flicker, CB_ADDSTRING, 0, LPARAM(s));
        for (auto s : {L"Выкл", L"Люди", L"Объект"}) SendDlgItemMessageW(w, mode, CB_ADDSTRING, 0, LPARAM(s));
        Add(w, L"BUTTON", L"Применить", BS_PUSHBUTTON | WS_TABSTOP, 166, 352, 150, 30, apply);
        Add(w, L"BUTTON", L"Автофокус", BS_PUSHBUTTON | WS_TABSTOP, 16, 352, 130, 30, autofocus);
        state->shown = state->engine->Get().controls;
        Display(w, state->shown);
        SetTimer(w, 1, 200, nullptr);
        return 0;
    }
    if (state && msg == WM_TIMER) {
        if (wp == 2) { KillTimer(w, 2); ApplyControls(w, state, false); return 0; }
        auto current = state->engine->Get().controls;
        if (!(current == state->shown)) { state->shown = current; Display(w, current); }
        return 0;
    }
    if (state && msg == WM_COMMAND && LOWORD(wp) == autofocus) {
        state->engine->FocusAt(65535, 65535);
        return 0;
    }
    if (state && msg == WM_COMMAND && LOWORD(wp) == apply) {
        KillTimer(w, 2);
        ApplyControls(w, state, true);
        return 0;
    }
    if (state && msg == WM_COMMAND &&
        ((HIWORD(wp) == BN_CLICKED && (LOWORD(wp) == exposure || LOWORD(wp) == white)) ||
         HIWORD(wp) == CBN_SELCHANGE || HIWORD(wp) == EN_CHANGE)) {
        SetTimer(w, 2, 300, nullptr);
        return 0;
    }
    if (msg == WM_CLOSE) { DestroyWindow(w); return 0; }
    if (msg == WM_NCDESTROY) {
        KillTimer(w, 1); KillTimer(w, 2); delete state; controls_window = nullptr;
        SetWindowLongPtrW(w, GWLP_USERDATA, 0);
    }
    return DefWindowProcW(w, msg, wp, lp);
}
}
void ShowCameraControls(HWND owner, Engine& engine) {
    if (controls_window) { ShowWindow(controls_window, SW_SHOW); SetForegroundWindow(controls_window); return; }
    WNDCLASSW cls{};
    cls.lpfnWndProc = Proc; cls.hInstance = GetModuleHandleW(nullptr);
    cls.hCursor = LoadCursorW(nullptr, IDC_ARROW); cls.hbrBackground = HBRUSH(COLOR_WINDOW + 1);
    cls.lpszClassName = L"TethercamCameraControls";
    RegisterClassW(&cls);
    controls_window = CreateWindowExW(WS_EX_TOOLWINDOW, cls.lpszClassName, L"Настройки камеры",
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU, CW_USEDEFAULT, CW_USEDEFAULT, 350, 425,
        owner, nullptr, cls.hInstance, &engine);
    if (controls_window) ShowWindow(controls_window, SW_SHOW);
}
}
