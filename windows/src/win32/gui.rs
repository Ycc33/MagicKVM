use std::ffi::{c_void, OsString};
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, BOOL, ERROR_ALREADY_EXISTS, HANDLE, HWND, LPARAM, LRESULT, POINT,
    RECT, WPARAM,
};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, BitBlt, CreateCompatibleDC, CreateDIBSection, CreateFontW, DeleteDC, DeleteObject,
    DrawTextW, EndPaint, GdiFlush, InvalidateRect, SelectObject, SetBkMode, SetTextColor,
    UpdateWindow, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CLEARTYPE_QUALITY, DIB_RGB_COLORS,
    HFONT, HGDIOBJ, PAINTSTRUCT, SRCCOPY, TRANSPARENT,
};
use windows_sys::Win32::System::DataExchange::{
    AddClipboardFormatListener, CloseClipboard, GetClipboardData, OpenClipboard,
    RemoveClipboardFormatListener,
};
use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW};
use windows_sys::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
use windows_sys::Win32::System::Ole::{OleInitialize, CF_UNICODETEXT};
use windows_sys::Win32::System::Threading::CreateMutexW;
use windows_sys::Win32::UI::Controls::WM_MOUSELEAVE;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, RegisterHotKey, ReleaseCapture, SetCapture, SetFocus, TrackMouseEvent,
    UnregisterHotKey, MOD_ALT, MOD_CONTROL, TME_LEAVE, TRACKMOUSEEVENT,
};
use windows_sys::Win32::UI::Shell::{
    DragAcceptFiles, DragFinish, DragQueryFileW, SHBrowseForFolderW, SHGetPathFromIDListW,
    ShellExecuteW, Shell_NotifyIconW, BIF_NEWDIALOGSTYLE, BIF_RETURNONLYFSDIRS, BROWSEINFOW,
    HDROP, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AllowSetForegroundWindow, AppendMenuW, ChangeWindowMessageFilterEx, CreatePopupMenu,
    CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow, DispatchMessageW, FindWindowW,
    GetClientRect, GetCursorPos, GetMessageW, GetWindowThreadProcessId, IsIconic,
    IsWindowVisible, LoadCursorW, LoadIconW, PostMessageW, PostQuitMessage, RegisterClassW,
    SetCursor, SetForegroundWindow, SetWindowPos, ShowWindow, TrackPopupMenu, TranslateMessage,
    IDC_ARROW, IDC_HAND, IDC_IBEAM, IDI_APPLICATION, MF_SEPARATOR, MF_STRING, MINMAXINFO, MSG,
    MSGFLT_ALLOW, SWP_NOACTIVATE, SWP_NOZORDER, SW_HIDE, SW_RESTORE, SW_SHOW, SW_SHOWNOACTIVATE,
    TPM_BOTTOMALIGN, TPM_LEFTALIGN, WM_APP, WM_CHAR, WM_CLIPBOARDUPDATE, WM_CLOSE, WM_COMMAND,
    WM_CREATE, WM_DESTROY, WM_DISPLAYCHANGE, WM_DPICHANGED, WM_DROPFILES, WM_ERASEBKGND,
    WM_GETMINMAXINFO, WM_HOTKEY, WM_KEYDOWN, WM_LBUTTONDBLCLK, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_PAINT, WM_RBUTTONUP, WM_SETCURSOR, WM_SIZE, WNDCLASSW,
    WS_CAPTION, WS_CLIPCHILDREN, WS_MAXIMIZEBOX, WS_MINIMIZEBOX, WS_OVERLAPPED, WS_SYSMENU,
    WS_THICKFRAME,
};

use crate::canvas_ui::{BrandEmblemMode, PixelCanvas};
use crate::crypto::PeerPlatform;
use crate::peer::NetworkSessionState;
use crate::protocol::ScreenEdge;
use crate::transfer::{TransferDirection, TransferStatus};
use crate::win32::display;
use crate::win32::drop_overlay::EdgeDropOverlay;
use crate::win32::service::ServiceInstallState;
use crate::win32::{
    snipaste, KvmRole, UiSnapshot, WinCoordinator, WM_APP_ACTIVATE_INSTANCE,
    WM_APP_EDGE_DROP_FORCE_HIDE, WM_APP_EDGE_DROP_HIDE, WM_APP_EDGE_DROP_SHOW,
    WM_APP_SHOW_REMOTE_PIN, WM_APP_STATE_CHANGED, WM_APP_TRIGGER_SNIP,
};

const MAIN_WINDOW_CLASS: &str = "MagicKVMStudioConsoleClass";
const SINGLE_INSTANCE_MUTEX: &str = "Local\\MagicKVM_SingleInstance_Mutex";
const APP_VERSION_TAG: &str = concat!("v", env!("CARGO_PKG_VERSION"));

const WM_TRAY_ICON: u32 = WM_APP + 200;
const TRAY_ICON_ID: u32 = 1001;
const ID_HK_SNIP_CAA: i32 = 1;
const ID_HK_SNIP_F1: i32 = 2;

const ID_TRAY_SHOW: i32 = 901;
const ID_TRAY_SNIP: i32 = 902;
const ID_TRAY_CLOSE_PINS: i32 = 903;
const ID_TRAY_RETURN: i32 = 904;
const ID_TRAY_TOGGLE_LOG: i32 = 906;
const ID_TRAY_EXPORT_LOGS: i32 = 907;
const ID_TRAY_EXIT: i32 = 905;

// 暗色 Studio 主题色板（对齐 macOS v1.2.14）
const BG_WINDOW: u32 = 0x12141B;
const BG_CARD: u32 = 0x1A1D26;
const BG_CARD_ALT: u32 = 0x1F232E;
const BG_STAGE_TOP: u32 = 0x1D212B;
const BG_STAGE_BOT: u32 = 0x151821;
const BG_INPUT: u32 = 0x13161E;
const ACCENT_BLUE: u32 = 0x2F84F6;
const ACCENT_BLUE_HOVER: u32 = 0x459BFF;
const COLOR_GREEN: u32 = 0x34D399;
const COLOR_ORANGE: u32 = 0xF59E0B;
const COLOR_PURPLE: u32 = 0xC084FC;
const COLOR_RED: u32 = 0xF87171;
const TEXT_PRIMARY: u32 = 0xF2F5FA;
const TEXT_SECONDARY: u32 = 0x9CA3AF;
const TEXT_MUTED: u32 = 0x6B7280;

const DT_SINGLELINE: u32 = 0x0020;
const DT_VCENTER: u32 = 0x0004;
const DT_CENTER: u32 = 0x0001;
const DT_LEFT: u32 = 0x0000;
const DT_END_ELLIPSIS: u32 = 0x8000;
const DT_NOPREFIX: u32 = 0x0800;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FocusField {
    None,
    ManualIp,
    ManualPort,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CursorKind {
    Arrow,
    Hand,
    IBeam,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum UiAction {
    MainTab(usize),
    SubTab(usize),
    Snip,
    ClosePins,
    ReturnLocal,
    Disconnect,
    PairAccept,
    PairReject,
    ResetEdgeDefault,
    SetEdge(ScreenEdge),
    RefreshDiscovery,
    LanPrevPage,
    LanNextPage,
    ConnectDiscovered(usize),
    FocusIp,
    FocusPort,
    ConnectManual,
    ToggleF1,
    ToggleAutoPin,
    ToggleAutoSave,
    ToggleArchive,
    ToggleClipboard,
    ToggleSmartKeys,
    ToggleAutoReconnect,
    ToggleEdgeDrop,
    ToggleSeamlessDragRelay,
    ToggleDiagnosticLog,
    ExportLogs,
    OpenLogDir,
    InstallInputService,
    UninstallInputService,
    RefreshInputService,
    SyncClipboard,
    OpenShotDir,
    ResetShotDir,
    ChangeShotDir,
    OpenDropDir,
    ResetDropDir,
    ChangeDropDir,
    SendFiles,
    SendFolder,
    ClearTransfers,
    CopyLocalIp,
    RemoveTrusted(String),
}

#[derive(Clone)]
struct HitRegion {
    rect: RECT,
    action: UiAction,
    cursor: CursorKind,
}

#[derive(Clone)]
enum DragKind {
    GridPeer,
    DiscoveredPeer {
        index: usize,
        name: String,
        is_windows: bool,
        is_connected: bool,
    },
}

struct DragState {
    kind: DragKind,
    start_x: i32,
    start_y: i32,
    cur_x: i32,
    cur_y: i32,
    active: bool,
}

#[derive(Clone, Copy)]
struct GridCellRect {
    col: usize,
    row: usize,
    rect: RECT,
}

struct FontSet {
    #[allow(dead_code)]
    dpi: u32,
    title: HFONT,
    section: HFONT,
    body: HFONT,
    body_bold: HFONT,
    caption: HFONT,
    small: HFONT,
    mono: HFONT,
    code_lg: HFONT,
}

impl FontSet {
    unsafe fn create(dpi: u32) -> Self {
        let s = (dpi as f32 / 96.0).max(1.0);
        let mk = |pt: f32, weight: i32, face: &str| -> HFONT {
            let h = -(pt * s).round() as i32;
            let w = to_w(face);
            CreateFontW(
                h,
                0,
                0,
                0,
                weight,
                0,
                0,
                0,
                1,
                0,
                0,
                CLEARTYPE_QUALITY as u32,
                0,
                w.as_ptr(),
            )
        };
        Self {
            dpi,
            title: mk(19.0, 700, "Microsoft YaHei UI"),
            section: mk(14.0, 600, "Microsoft YaHei UI"),
            body: mk(13.0, 400, "Microsoft YaHei UI"),
            body_bold: mk(13.0, 600, "Microsoft YaHei UI"),
            caption: mk(11.5, 400, "Microsoft YaHei UI"),
            small: mk(10.5, 600, "Microsoft YaHei UI"),
            mono: mk(12.5, 500, "Consolas"),
            code_lg: mk(26.0, 700, "Consolas"),
        }
    }

    unsafe fn destroy(&mut self) {
        for f in [
            self.title,
            self.section,
            self.body,
            self.body_bold,
            self.caption,
            self.small,
            self.mono,
            self.code_lg,
        ] {
            if !f.is_null() {
                let _ = DeleteObject(f as _);
            }
        }
    }
}

struct TextCmd {
    text: String,
    rect: RECT,
    color_rgb: u32,
    font_kind: FontKind,
    flags: u32,
}

#[derive(Clone, Copy)]
enum FontKind {
    Title,
    Section,
    Body,
    BodyBold,
    Caption,
    Small,
    Mono,
    CodeLg,
}

struct GuiState {
    #[allow(dead_code)]
    hwnd: HWND,
    coord: Arc<WinCoordinator>,
    overlay: EdgeDropOverlay,
    dpi: u32,
    fonts: FontSet,
    active_tab: usize,
    active_subtab: usize,
    manual_ip: String,
    manual_port: String,
    focus: FocusField,
    hover_x: i32,
    hover_y: i32,
    mouse_tracked: bool,
    hits: Vec<HitRegion>,
    grid_cells: Vec<GridCellRect>,
    peer_card_rect: Option<RECT>,
    discovered_drag_rects: Vec<(RECT, usize, String, bool, bool)>,
    drag: Option<DragState>,
    lan_page: usize,
    transfer_scroll: i32,
    trusted_scroll: i32,
    f1_hotkey_registered: bool,
    copied_ip_feedback: bool,
}

unsafe impl Send for GuiState {}
unsafe impl Sync for GuiState {}

static GUI_STATE: OnceLock<std::sync::Mutex<Option<GuiState>>> = OnceLock::new();

struct SingleInstanceGuard(HANDLE);

impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

pub fn run_gui() {
    let mutex_name = to_w(SINGLE_INSTANCE_MUTEX);
    let cls_name = to_w(MAIN_WINDOW_CLASS);
    let mutex_handle = unsafe { CreateMutexW(std::ptr::null(), 0, mutex_name.as_ptr()) };
    if !mutex_handle.is_null() && unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
        unsafe {
            let _ = CloseHandle(mutex_handle);
            let mut existing = std::ptr::null_mut();
            for attempt in 0..5 {
                existing = FindWindowW(cls_name.as_ptr(), std::ptr::null());
                if !existing.is_null() || attempt == 4 {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            if !existing.is_null() {
                let mut existing_pid: u32 = 0;
                let _ = GetWindowThreadProcessId(existing, &mut existing_pid);
                if existing_pid != 0 {
                    let _ = AllowSetForegroundWindow(existing_pid);
                }
                let _ = PostMessageW(existing, WM_APP_ACTIVATE_INSTANCE, 0, 0);
            }
        }
        return;
    }
    let _single_instance_guard = SingleInstanceGuard(mutex_handle);

    unsafe {
        let _ = OleInitialize(std::ptr::null());
    }

    let coord = match WinCoordinator::create() {
        Ok(c) => c,
        Err(e) => {
            show_error_box(&format!("MagicKVM 启动失败：{e}"));
            return;
        }
    };

    let coord_drop = Arc::clone(&coord);
    let coord_relay = Arc::clone(&coord);
    let overlay = EdgeDropOverlay::create(
        Arc::new(move |paths| {
            coord_drop.send_files(paths);
        }),
        Arc::new(move |paths, edge| {
            coord_relay.handle_relay_drag_enter(paths, edge);
        }),
    );

    let hmod = unsafe { GetModuleHandleW(std::ptr::null()) };
    let win_title = to_w("MagicKVM — 多设备跨屏控制 · 截图标注 · 文件直传");

    unsafe {
        let wc = WNDCLASSW {
            style: 0x0008, // CS_DBLCLKS
            lpfnWndProc: Some(main_wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hmod,
            hIcon: load_app_icon(hmod),
            hCursor: LoadCursorW(std::ptr::null_mut(), IDC_ARROW),
            hbrBackground: std::ptr::null_mut(),
            lpszMenuName: std::ptr::null(),
            lpszClassName: cls_name.as_ptr(),
        };
        RegisterClassW(&wc);

        let init_dpi = display::system_dpi();
        let s = (init_dpi as f32 / 96.0).max(1.0);
        let win_w = (980.0 * s).round() as i32;
        let win_h = (740.0 * s).round() as i32;
        let primary = coord.display.primary_bounds();
        let pos_x = (primary.x + (primary.width - win_w as f64) * 0.5).max(primary.x + 20.0) as i32;
        let pos_y = (primary.y + (primary.height - win_h as f64) * 0.5).max(primary.y + 20.0) as i32;

        let style = WS_OVERLAPPED
            | WS_CAPTION
            | WS_SYSMENU
            | WS_MINIMIZEBOX
            | WS_MAXIMIZEBOX
            | WS_THICKFRAME
            | WS_CLIPCHILDREN;

        let hwnd = CreateWindowExW(
            0,
            cls_name.as_ptr(),
            win_title.as_ptr(),
            style,
            pos_x,
            pos_y,
            win_w,
            win_h,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            hmod,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            coord.shutdown();
            return;
        }

        // 允许普通权限的二次启动实例向已提权主窗口发送单实例前置激活消息
        let _ = ChangeWindowMessageFilterEx(
            hwnd,
            WM_APP_ACTIVATE_INSTANCE,
            MSGFLT_ALLOW,
            std::ptr::null_mut(),
        );
        enable_dark_window_frame(hwnd);
        DragAcceptFiles(hwnd, 1);
        let _ = RegisterHotKey(hwnd, ID_HK_SNIP_CAA, MOD_CONTROL | MOD_ALT, 0x41);

        let actual_dpi = display::window_dpi(hwnd);
        let fonts = FontSet::create(actual_dpi);
        let state = GuiState {
            hwnd,
            coord: Arc::clone(&coord),
            overlay,
            dpi: actual_dpi,
            fonts,
            active_tab: 0,
            active_subtab: 0,
            manual_ip: String::new(),
            manual_port: "52525".to_string(),
            focus: FocusField::None,
            hover_x: -1000,
            hover_y: -1000,
            mouse_tracked: false,
            hits: Vec::new(),
            grid_cells: Vec::new(),
            peer_card_rect: None,
            discovered_drag_rects: Vec::new(),
            drag: None,
            lan_page: 0,
            transfer_scroll: 0,
            trusted_scroll: 0,
            f1_hotkey_registered: false,
            copied_ip_feedback: false,
        };

        let cell = GUI_STATE.get_or_init(|| std::sync::Mutex::new(None));
        *cell.lock().unwrap() = Some(state);

        coord.set_ui_hwnd(hwnd);
        let _ = AddClipboardFormatListener(hwnd);
        add_tray_icon(hwnd);
        sync_f1_hotkey(hwnd);

        let _ = ShowWindow(hwnd, SW_SHOW);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        let _ = UnregisterHotKey(hwnd, ID_HK_SNIP_CAA);
        let _ = UnregisterHotKey(hwnd, ID_HK_SNIP_F1);
        remove_tray_icon(hwnd);
        coord.shutdown();
        if let Some(mut st) = cell.lock().unwrap().take() {
            st.fonts.destroy();
            st.overlay.hide();
        }
    }
}

unsafe fn enable_dark_window_frame(hwnd: HWND) {
    let dll_name = to_w("dwmapi.dll");
    let hmod = LoadLibraryW(dll_name.as_ptr());
    if hmod.is_null() {
        return;
    }
    type DwmSetWindowAttributeFn = unsafe extern "system" fn(HWND, u32, *const c_void, u32) -> i32;
    let proc = GetProcAddress(hmod, b"DwmSetWindowAttribute\0".as_ptr());
    if let Some(raw_fn) = proc {
        let f: DwmSetWindowAttributeFn = std::mem::transmute(raw_fn);
        let dark: u32 = 1;
        // DWMWA_USE_IMMERSIVE_DARK_MODE (20) & legacy (19)
        let _ = f(hwnd, 20, &dark as *const u32 as *const c_void, 4);
        let _ = f(hwnd, 19, &dark as *const u32 as *const c_void, 4);
        // DWMWA_WINDOW_CORNER_PREFERENCE (33) = DWMWCP_ROUND (2)
        let round: u32 = 2;
        let _ = f(hwnd, 33, &round as *const u32 as *const c_void, 4);
    }
}

unsafe fn sync_f1_hotkey(hwnd: HWND) {
    let Some(cell) = GUI_STATE.get() else { return };
    let mut guard = cell.lock().unwrap();
    let Some(st) = guard.as_mut() else { return };
    let want = st.coord.snapshot().f1_screenshot_enabled;
    if want && !st.f1_hotkey_registered {
        st.f1_hotkey_registered = RegisterHotKey(hwnd, ID_HK_SNIP_F1, 0, 0x70) != 0;
    } else if !want && st.f1_hotkey_registered {
        let _ = UnregisterHotKey(hwnd, ID_HK_SNIP_F1);
        st.f1_hotkey_registered = false;
    }
}

unsafe extern "system" fn main_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_CREATE => 0,
        WM_ERASEBKGND => 1,
        WM_CLIPBOARDUPDATE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    st.coord.on_local_clipboard_changed();
                }
            }
            0
        }
        WM_APP_STATE_CHANGED => {
            sync_f1_hotkey(hwnd);
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_APP_EDGE_DROP_SHOW => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    if let Some((edge, cursor_pos, remote_name, use_seamless_relay)) = st.coord.edge_drop_context() {
                        if use_seamless_relay {
                            st.overlay.show_relay_sensor(edge, cursor_pos, &st.coord.display);
                        } else {
                            st.overlay.show(edge, cursor_pos, &st.coord.display, &remote_name);
                        }
                    }
                }
            }
            0
        }
        WM_APP_EDGE_DROP_HIDE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    st.overlay.hide_if_not_hovered();
                }
            }
            0
        }
        WM_APP_EDGE_DROP_FORCE_HIDE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    st.overlay.hide();
                }
            }
            0
        }
        WM_APP_SHOW_REMOTE_PIN => {
            if let Some(cell) = GUI_STATE.get() {
                let pending_ctx = {
                    let guard = cell.lock().unwrap();
                    guard.as_ref().map(|st| {
                        (
                            Arc::clone(&st.coord),
                            st.coord.take_pending_remote_pins(),
                            st.coord.display.primary_bounds(),
                        )
                    })
                };
                // 必须在释放 GUI_STATE 锁后再创建贴图窗口，避免同步回调重入导致死锁
                if let Some((coord, items, bounds)) = pending_ctx {
                    for png in items {
                        snipaste::show_pinned_from_png(
                            &png,
                            None,
                            None,
                            bounds,
                            coord.make_snip_callbacks(),
                        );
                    }
                }
            }
            0
        }
        WM_APP_TRIGGER_SNIP | WM_HOTKEY => {
            trigger_snip_from_ui(hwnd, false);
            0
        }
        WM_APP_ACTIVATE_INSTANCE => {
            if IsIconic(hwnd) != 0 {
                let _ = ShowWindow(hwnd, SW_RESTORE);
            } else {
                let _ = ShowWindow(hwnd, SW_SHOW);
            }
            let _ = SetForegroundWindow(hwnd);
            0
        }
        WM_DISPLAYCHANGE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    st.coord.display.refresh();
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_DPICHANGED => {
            let new_dpi = (wparam & 0xFFFF) as u32;
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    if new_dpi >= 96 && new_dpi != st.dpi {
                        st.dpi = new_dpi;
                        st.fonts.destroy();
                        st.fonts = FontSet::create(new_dpi);
                    }
                }
            }
            let suggested = lparam as *const RECT;
            if !suggested.is_null() {
                let r = &*suggested;
                let _ = SetWindowPos(
                    hwnd,
                    std::ptr::null_mut(),
                    r.left,
                    r.top,
                    r.right - r.left,
                    r.bottom - r.top,
                    SWP_NOZORDER | SWP_NOACTIVATE,
                );
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_GETMINMAXINFO => {
            let mmi = lparam as *mut MINMAXINFO;
            if !mmi.is_null() {
                let dpi = GUI_STATE
                    .get()
                    .and_then(|c| c.lock().unwrap().as_ref().map(|st| st.dpi))
                    .unwrap_or_else(|| display::system_dpi());
                let s = (dpi as f32 / 96.0).max(1.0);
                (*mmi).ptMinTrackSize.x = (860.0 * s).round() as i32;
                (*mmi).ptMinTrackSize.y = (660.0 * s).round() as i32;
            }
            0
        }
        WM_SIZE => {
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_PAINT => {
            paint_main_window(hwnd);
            0
        }
        WM_SETCURSOR => {
            if (lparam & 0xFFFF) as u32 == 1 {
                let cursor_kind = GUI_STATE
                    .get()
                    .and_then(|c| c.lock().unwrap().as_ref().map(|st| current_cursor_kind(st)))
                    .unwrap_or(CursorKind::Arrow);
                let idc = match cursor_kind {
                    CursorKind::Arrow => IDC_ARROW,
                    CursorKind::Hand => IDC_HAND,
                    CursorKind::IBeam => IDC_IBEAM,
                };
                SetCursor(LoadCursorW(std::ptr::null_mut(), idc));
                return 1;
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_MOUSEMOVE => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let mut need_track = false;
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    st.hover_x = x;
                    st.hover_y = y;
                    if !st.mouse_tracked {
                        st.mouse_tracked = true;
                        need_track = true;
                    }
                    if let Some(d) = st.drag.as_mut() {
                        d.cur_x = x;
                        d.cur_y = y;
                        if !d.active && ((x - d.start_x).abs() > 6 || (y - d.start_y).abs() > 6) {
                            d.active = true;
                        }
                    }
                }
            }
            if need_track {
                let mut tme = TRACKMOUSEEVENT {
                    cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                    dwFlags: TME_LEAVE,
                    hwndTrack: hwnd,
                    dwHoverTime: 0,
                };
                let _ = TrackMouseEvent(&mut tme);
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_MOUSELEAVE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    st.mouse_tracked = false;
                    st.hover_x = -1000;
                    st.hover_y = -1000;
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_LBUTTONDOWN => {
            let _ = SetFocus(hwnd);
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let mut started_drag = false;
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    st.hover_x = x;
                    st.hover_y = y;
                    // 检查是否按在对端显示器卡片或局域网发现芯片上准备拖拽
                    if st.active_tab == 0 && st.active_subtab == 0 {
                        let hit_btn = hit_action_at(&st.hits, x, y);
                        if hit_btn.is_none() {
                            if let Some(pr) = st.peer_card_rect {
                                if pt_in_rect(&pr, x, y) {
                                    st.drag = Some(DragState {
                                        kind: DragKind::GridPeer,
                                        start_x: x,
                                        start_y: y,
                                        cur_x: x,
                                        cur_y: y,
                                        active: false,
                                    });
                                    started_drag = true;
                                }
                            }
                            if !started_drag {
                                for (r, idx, name, is_win, is_conn) in &st.discovered_drag_rects {
                                    if pt_in_rect(r, x, y) {
                                        st.drag = Some(DragState {
                                            kind: DragKind::DiscoveredPeer {
                                                index: *idx,
                                                name: name.clone(),
                                                is_windows: *is_win,
                                                is_connected: *is_conn,
                                            },
                                            start_x: x,
                                            start_y: y,
                                            cur_x: x,
                                            cur_y: y,
                                            active: false,
                                        });
                                        started_drag = true;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if started_drag {
                SetCapture(hwnd);
            }
            0
        }
        WM_LBUTTONUP => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let _ = ReleaseCapture();

            let mut drag_drop_result: Option<(DragKind, ScreenEdge)> = None;
            let mut clicked_action: Option<UiAction> = None;

            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    if let Some(d) = st.drag.take() {
                        if d.active {
                            if let Some(edge) = edge_for_drop_point(&st.grid_cells, x, y) {
                                drag_drop_result = Some((d.kind, edge));
                            }
                        } else {
                            // 未拖动则作为普通点击处理；已连接的设备不再重复触发连入
                            if let DragKind::DiscoveredPeer { index, is_connected, .. } = d.kind {
                                if !is_connected {
                                    clicked_action = Some(UiAction::ConnectDiscovered(index));
                                }
                            }
                        }
                    } else {
                        clicked_action = hit_action_at(&st.hits, x, y);
                        if !matches!(clicked_action, Some(UiAction::FocusIp) | Some(UiAction::FocusPort)) {
                            st.focus = FocusField::None;
                        }
                    }
                }
            }

            if let Some((kind, edge)) = drag_drop_result {
                if let Some(coord) = get_coord() {
                    coord.set_edge_towards_peer(edge);
                    if let DragKind::DiscoveredPeer { index, is_connected, .. } = kind {
                        if !is_connected {
                            coord.connect_discovered(index);
                        }
                    }
                }
            } else if let Some(act) = clicked_action {
                execute_action(hwnd, act);
            }

            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_LBUTTONDBLCLK => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            // 双击 5×3 网格空位直接将对端摆到该方位
            let target_edge = GUI_STATE.get().and_then(|c| {
                let g = c.lock().unwrap();
                let st = g.as_ref()?;
                if st.active_tab == 0 && st.active_subtab == 0 {
                    edge_for_drop_point(&st.grid_cells, x, y)
                } else {
                    None
                }
            });
            if let Some(edge) = target_edge {
                if let Some(coord) = get_coord() {
                    coord.set_edge_towards_peer(edge);
                }
                let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            }
            0
        }
        WM_MOUSEWHEEL => {
            let delta = ((wparam >> 16) as u16 as i16) as i32;
            let step = if delta > 0 { -1 } else { 1 };
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    if st.active_tab == 0 && st.active_subtab == 0 {
                        if step < 0 {
                            st.lan_page = st.lan_page.saturating_sub(1);
                        } else {
                            st.lan_page = st.lan_page.saturating_add(1);
                        }
                    } else if st.active_tab == 2 {
                        st.transfer_scroll = (st.transfer_scroll + step).max(0);
                    } else if st.active_tab == 3 {
                        st.trusted_scroll = (st.trusted_scroll + step).max(0);
                    }
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_KEYDOWN => {
            let vk = wparam as u16;
            let ctrl = (GetKeyState(0x11) as u16 & 0x8000) != 0;
            let mut trigger_connect = false;
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    if st.focus != FocusField::None {
                        match vk {
                            0x08 => {
                                // Backspace
                                match st.focus {
                                    FocusField::ManualIp => { st.manual_ip.pop(); }
                                    FocusField::ManualPort => { st.manual_port.pop(); }
                                    FocusField::None => {}
                                }
                            }
                            0x09 => {
                                // Tab
                                st.focus = match st.focus {
                                    FocusField::ManualIp => FocusField::ManualPort,
                                    FocusField::ManualPort => FocusField::ManualIp,
                                    FocusField::None => FocusField::None,
                                };
                            }
                            0x0D => {
                                // Enter
                                trigger_connect = true;
                            }
                            0x1B => {
                                // Esc
                                st.focus = FocusField::None;
                            }
                            0x56 if ctrl => {
                                // Ctrl+V 粘贴
                                if let Some(pasted) = read_clipboard_text_simple(hwnd) {
                                    let cleaned = pasted.trim();
                                    match st.focus {
                                        FocusField::ManualIp => {
                                            if let Some((h, p)) = cleaned.split_once(':') {
                                                st.manual_ip = h.trim().chars().take(64).collect();
                                                let digits: String = p.chars().filter(|c| c.is_ascii_digit()).take(5).collect();
                                                if !digits.is_empty() {
                                                    st.manual_port = digits;
                                                }
                                            } else {
                                                st.manual_ip.push_str(&cleaned.chars().filter(|c| !c.is_control()).take(64).collect::<String>());
                                            }
                                        }
                                        FocusField::ManualPort => {
                                            let digits: String = cleaned.chars().filter(|c| c.is_ascii_digit()).take(5).collect();
                                            if !digits.is_empty() {
                                                st.manual_port = digits;
                                            }
                                        }
                                        FocusField::None => {}
                                    }
                                }
                            }
                            0x41 if ctrl => {
                                // Ctrl+A 清空方便重输
                                match st.focus {
                                    FocusField::ManualIp => st.manual_ip.clear(),
                                    FocusField::ManualPort => st.manual_port.clear(),
                                    FocusField::None => {}
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            if trigger_connect {
                execute_action(hwnd, UiAction::ConnectManual);
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            0
        }
        WM_CHAR => {
            let ch = char::from_u32(wparam as u32);
            if let Some(c) = ch {
                if !c.is_control() {
                    if let Some(cell) = GUI_STATE.get() {
                        if let Some(st) = cell.lock().unwrap().as_mut() {
                            match st.focus {
                                FocusField::ManualIp => {
                                    if st.manual_ip.len() < 64
                                        && (c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == ':')
                                    {
                                        st.manual_ip.push(c);
                                    }
                                }
                                FocusField::ManualPort => {
                                    if st.manual_port.len() < 5 && c.is_ascii_digit() {
                                        st.manual_port.push(c);
                                    }
                                }
                                FocusField::None => {}
                            }
                        }
                    }
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
            }
            0
        }
        WM_DROPFILES => {
            let hdrop = wparam as HDROP;
            let count = DragQueryFileW(hdrop, u32::MAX, std::ptr::null_mut(), 0);
            let mut paths = Vec::new();
            for i in 0..count {
                let len = DragQueryFileW(hdrop, i, std::ptr::null_mut(), 0);
                if len > 0 {
                    let mut buf = vec![0u16; len as usize + 1];
                    let copied = DragQueryFileW(hdrop, i, buf.as_mut_ptr(), buf.len() as u32);
                    if copied > 0 {
                        paths.push(PathBuf::from(OsString::from_wide(&buf[..copied as usize])));
                    }
                }
            }
            DragFinish(hdrop);
            if !paths.is_empty() {
                if let Some(coord) = get_coord() {
                    coord.send_files(paths);
                }
            }
            0
        }
        WM_COMMAND => {
            let cmd_id = (wparam & 0xFFFF) as i32;
            match cmd_id {
                ID_TRAY_SHOW => {
                    let _ = ShowWindow(hwnd, SW_RESTORE);
                    let _ = SetForegroundWindow(hwnd);
                }
                ID_TRAY_SNIP => trigger_snip_from_ui(hwnd, false),
                ID_TRAY_CLOSE_PINS => snipaste::close_all_pinned_windows(),
                ID_TRAY_RETURN => {
                    if let Some(c) = get_coord() {
                        c.force_return_local_control(None);
                    }
                }
                ID_TRAY_TOGGLE_LOG => {
                    if let Some(c) = get_coord() {
                        let next = !c.snapshot().diagnostic_logging_enabled;
                        c.set_diagnostic_logging_enabled(next);
                    }
                }
                ID_TRAY_EXPORT_LOGS => {
                    if let Some(c) = get_coord() {
                        export_logs_and_reveal(hwnd, &c);
                    }
                }
                ID_TRAY_EXIT => {
                    let _ = DestroyWindow(hwnd);
                }
                _ => {}
            }
            0
        }
        WM_TRAY_ICON => {
            let evt = (lparam & 0xFFFF) as u32;
            if evt == WM_LBUTTONDBLCLK {
                let _ = ShowWindow(hwnd, SW_RESTORE);
                let _ = SetForegroundWindow(hwnd);
            } else if evt == WM_RBUTTONUP {
                show_tray_menu(hwnd);
            }
            0
        }
        WM_CLOSE => {
            let _ = ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_DESTROY => {
            let _ = RemoveClipboardFormatListener(hwnd);
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn get_coord() -> Option<Arc<WinCoordinator>> {
    GUI_STATE
        .get()
        .and_then(|c| c.lock().unwrap().as_ref().map(|st| Arc::clone(&st.coord)))
}

unsafe fn execute_action(hwnd: HWND, action: UiAction) {
    let Some(cell) = GUI_STATE.get() else { return };
    let coord = match get_coord() {
        Some(c) => c,
        None => return,
    };

    match action {
        UiAction::MainTab(idx) => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.active_tab = idx.min(3);
                st.focus = FocusField::None;
                st.copied_ip_feedback = false;
            }
        }
        UiAction::SubTab(idx) => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.active_subtab = idx.min(2);
                st.focus = FocusField::None;
            }
        }
        UiAction::Snip => trigger_snip_from_ui(hwnd, true),
        UiAction::ClosePins => snipaste::close_all_pinned_windows(),
        UiAction::ReturnLocal => coord.force_return_local_control(None),
        UiAction::Disconnect => coord.disconnect(),
        UiAction::PairAccept => coord.respond_to_pairing(true),
        UiAction::PairReject => coord.respond_to_pairing(false),
        UiAction::ResetEdgeDefault => coord.set_edge_towards_peer(ScreenEdge::Right),
        UiAction::SetEdge(edge) => coord.set_edge_towards_peer(edge),
        UiAction::RefreshDiscovery => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.lan_page = 0;
            }
            coord.refresh_network_discovery();
        }
        UiAction::LanPrevPage => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.lan_page = st.lan_page.saturating_sub(1);
            }
        }
        UiAction::LanNextPage => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.lan_page = st.lan_page.saturating_add(1);
            }
        }
        UiAction::ConnectDiscovered(idx) => coord.connect_discovered(idx),
        UiAction::FocusIp => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.focus = FocusField::ManualIp;
            }
        }
        UiAction::FocusPort => {
            if let Some(st) = cell.lock().unwrap().as_mut() {
                st.focus = FocusField::ManualPort;
            }
        }
        UiAction::ConnectManual => {
            let (ip, port) = {
                let g = cell.lock().unwrap();
                g.as_ref()
                    .map(|st| (st.manual_ip.clone(), st.manual_port.clone()))
                    .unwrap_or_default()
            };
            if !ip.trim().is_empty() {
                coord.connect_manual(&ip, &port);
            }
        }
        UiAction::ToggleF1 => {
            let next = !coord.snapshot().f1_screenshot_enabled;
            coord.set_f1_screenshot_enabled(next);
            sync_f1_hotkey(hwnd);
        }
        UiAction::ToggleAutoPin => {
            let next = !coord.snapshot().auto_pin_remote_screenshot;
            coord.set_auto_pin_remote_screenshot(next);
        }
        UiAction::ToggleAutoSave => {
            let next = !coord.snapshot().auto_save_screenshot;
            coord.set_auto_save_screenshot(next);
        }
        UiAction::ToggleArchive => {
            let next = !coord.snapshot().archive_incoming_screenshot;
            coord.set_archive_incoming_screenshot(next);
        }
        UiAction::ToggleClipboard => {
            let next = !coord.snapshot().clipboard_sync_enabled;
            coord.set_clipboard_sync_enabled(next);
        }
        UiAction::ToggleSmartKeys => {
            let next = !coord.snapshot().smart_modifier_mapping;
            coord.set_smart_modifier_mapping(next);
        }
        UiAction::ToggleAutoReconnect => {
            let next = !coord.snapshot().auto_reconnect_enabled;
            coord.set_auto_reconnect_enabled(next);
        }
        UiAction::ToggleEdgeDrop => {
            let next = !coord.snapshot().edge_drop_enabled;
            coord.set_edge_drop_enabled(next);
        }
        UiAction::ToggleSeamlessDragRelay => {
            let next = !coord.snapshot().seamless_drag_relay_enabled;
            coord.set_seamless_drag_relay_enabled(next);
        }
        UiAction::ToggleDiagnosticLog => {
            let next = !coord.snapshot().diagnostic_logging_enabled;
            coord.set_diagnostic_logging_enabled(next);
        }
        UiAction::ExportLogs => {
            export_logs_and_reveal(hwnd, &coord);
        }
        UiAction::OpenLogDir => {
            let dir = coord.logs_dir();
            let _ = std::fs::create_dir_all(&dir);
            let op = to_w("open");
            let path_w = to_w(&dir.to_string_lossy());
            ShellExecuteW(hwnd, op.as_ptr(), path_w.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOW);
        }
        UiAction::InstallInputService => coord.install_or_update_input_service(hwnd),
        UiAction::UninstallInputService => coord.uninstall_input_service(hwnd),
        UiAction::RefreshInputService => coord.refresh_input_service_status(true),
        UiAction::SyncClipboard => coord.sync_clipboard_now(),
        UiAction::OpenShotDir => {
            let dir = coord.snapshot().screenshot_save_dir;
            let _ = std::fs::create_dir_all(&dir);
            let op = to_w("open");
            let path_w = to_w(&dir.to_string_lossy());
            ShellExecuteW(hwnd, op.as_ptr(), path_w.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOW);
        }
        UiAction::ResetShotDir => coord.reset_screenshot_directory(),
        UiAction::ChangeShotDir => {
            if let Some(folder) = pick_folder_dialog(hwnd, "选择截图保存目录") {
                coord.set_screenshot_save_directory(folder);
            }
        }
        UiAction::OpenDropDir => {
            let dir = coord.snapshot().drop_dir;
            let _ = std::fs::create_dir_all(&dir);
            let op = to_w("open");
            let path_w = to_w(&dir.to_string_lossy());
            ShellExecuteW(hwnd, op.as_ptr(), path_w.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOW);
        }
        UiAction::ResetDropDir => coord.reset_drop_directory(),
        UiAction::ChangeDropDir => {
            if let Some(folder) = pick_folder_dialog(hwnd, "选择接收文件保存目录") {
                coord.set_drop_directory(folder);
            }
        }
        UiAction::SendFiles => {
            let files = pick_files_dialog(hwnd);
            if !files.is_empty() {
                coord.send_files(files);
            }
        }
        UiAction::SendFolder => {
            if let Some(folder) = pick_folder_dialog(hwnd, "选择要发送的文件夹") {
                coord.send_files(vec![folder]);
            }
        }
        UiAction::ClearTransfers => coord.clear_completed_transfers(),
        UiAction::CopyLocalIp => {
            let snap = coord.snapshot();
            if let Some(ip) = snap.local_ips.first() {
                let text = if let Some(port) = snap.listening_port {
                    format!("{ip}:{port}")
                } else {
                    ip.to_string()
                };
                coord.copy_local_text_to_clipboard(&text);
                if let Some(st) = cell.lock().unwrap().as_mut() {
                    st.copied_ip_feedback = true;
                }
            }
        }
        UiAction::RemoveTrusted(dev_id) => coord.remove_trusted_peer(&dev_id),
    }
}

// MARK: - 现代暗色 Studio 自绘主渲染引擎（对齐 macOS v1.2.14）

unsafe fn paint_main_window(hwnd: HWND) {
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let hdc = BeginPaint(hwnd, &mut ps);

    let mut rc: RECT = std::mem::zeroed();
    let _ = GetClientRect(hwnd, &mut rc);
    let w = (rc.right - rc.left).max(1);
    let h = (rc.bottom - rc.top).max(1);

    let Some(cell) = GUI_STATE.get() else {
        EndPaint(hwnd, &ps);
        return;
    };
    let mut guard = cell.lock().unwrap();
    let Some(st) = guard.as_mut() else {
        EndPaint(hwnd, &ps);
        return;
    };

    let snap = st.coord.snapshot();
    let scale = (st.dpi as f32 / 96.0).max(1.0);
    let mut canvas = PixelCanvas::new(w, h);
    canvas.clear(BG_WINDOW);

    st.hits.clear();
    st.grid_cells.clear();
    st.peer_card_rect = None;
    st.discovered_drag_rects.clear();
    let mut texts: Vec<TextCmd> = Vec::with_capacity(96);

    let px = (18.0 * scale).round() as i32;
    let mut cur_y = (14.0 * scale).round() as i32;
    let content_w = (w - px * 2).max(200);

    // 1. 顶部品牌与状态横幅（Header Banner）
    let header_h = (68.0 * scale).round() as i32;
    draw_header_banner(
        &mut canvas,
        &mut texts,
        st,
        &snap,
        px,
        cur_y,
        content_w,
        header_h,
        scale,
    );
    cur_y += header_h + (10.0 * scale).round() as i32;

    // 2. 条件配对确认卡（AwaitingPairing 时自动在顶栏下方高亮浮现）
    if let NetworkSessionState::AwaitingPairing {
        ref remote_device_id,
        ref remote_name,
        remote_platform,
        ref pairing_code,
        local_accepted,
        remote_accepted,
        ..
    } = snap.session_state
    {
        let pair_h = (82.0 * scale).round() as i32;
        draw_pairing_banner(
            &mut canvas,
            &mut texts,
            st,
            px,
            cur_y,
            content_w,
            pair_h,
            scale,
            remote_device_id,
            remote_name,
            remote_platform,
            pairing_code,
            local_accepted,
            remote_accepted,
        );
        cur_y += pair_h + (10.0 * scale).round() as i32;
    }

    // 3. 四大主分页磨砂轨道
    let nav_h = (40.0 * scale).round() as i32;
    draw_main_tab_bar(&mut canvas, &mut texts, st, px, cur_y, content_w, nav_h, scale);
    cur_y += nav_h + (12.0 * scale).round() as i32;

    // 4. 分页主体内容区
    let avail_h = (h - cur_y - (14.0 * scale).round() as i32).max(160);
    match st.active_tab {
        0 => draw_tab_layout_and_peers(&mut canvas, &mut texts, st, &snap, px, cur_y, content_w, avail_h, scale),
        1 => draw_tab_screenshot(&mut canvas, &mut texts, st, &snap, px, cur_y, content_w, avail_h, scale),
        2 => draw_tab_files(&mut canvas, &mut texts, st, &snap, px, cur_y, content_w, avail_h, scale),
        _ => draw_tab_security(&mut canvas, &mut texts, st, &snap, px, cur_y, content_w, avail_h, scale),
    }

    // 5. 若正在拖拽显示器，在最顶层绘制跟随鼠标的半透明 Studio Display 虚影
    if let Some(ref d) = st.drag {
        if d.active {
            let (label, is_win) = match &d.kind {
                DragKind::GridPeer => {
                    let (n, is_w) = current_peer_summary(&snap);
                    (n, is_w)
                }
                DragKind::DiscoveredPeer { name, is_windows, .. } => (name.clone(), *is_windows),
            };
            let gw = (128.0 * scale).round();
            let gh = (76.0 * scale).round();
            let gx = d.cur_x as f32 - gw * 0.5;
            let gy = d.cur_y as f32 - gh * 0.5;
            canvas.fill_rrect(gx, gy, gw, gh, 10.0 * scale, 0x1E2536, 0.90);
            canvas.stroke_rrect(gx, gy, gw, gh, 10.0 * scale, 1.4, ACCENT_BLUE, 0.92);
            canvas.draw_studio_display(
                d.cur_x as f32,
                gy + 8.0 * scale,
                46.0 * scale,
                is_win,
                true,
                false,
                0.95,
            );
            texts.push(TextCmd {
                text: label,
                rect: make_rect(
                    gx as i32 + 6,
                    (gy + gh - 22.0 * scale) as i32,
                    gw as i32 - 12,
                    (18.0 * scale) as i32,
                ),
                color_rgb: TEXT_PRIMARY,
                font_kind: FontKind::Small,
                flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            });
        }
    }

    // 6. 写入顶向下 DIBSection，叠加 ClearType 文本，一次性 BitBlt 上屏
    let mem_dc = CreateCompatibleDC(hdc);
    let mut bmi: BITMAPINFO = std::mem::zeroed();
    bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    let mut bits: *mut c_void = std::ptr::null_mut();
    let hbm = CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut bits, std::ptr::null_mut(), 0);
    if !hbm.is_null() && !bits.is_null() {
        let old_bm = SelectObject(mem_dc, hbm as HGDIOBJ);
        let dst = std::slice::from_raw_parts_mut(bits as *mut u8, canvas.bgra.len());
        dst.copy_from_slice(&canvas.bgra);

        SetBkMode(mem_dc, TRANSPARENT as i32);
        for cmd in &texts {
            let font = match cmd.font_kind {
                FontKind::Title => st.fonts.title,
                FontKind::Section => st.fonts.section,
                FontKind::Body => st.fonts.body,
                FontKind::BodyBold => st.fonts.body_bold,
                FontKind::Caption => st.fonts.caption,
                FontKind::Small => st.fonts.small,
                FontKind::Mono => st.fonts.mono,
                FontKind::CodeLg => st.fonts.code_lg,
            };
            let old_f = SelectObject(mem_dc, font as HGDIOBJ);
            SetTextColor(mem_dc, rgb_to_colorref(cmd.color_rgb));
            let mut wtxt: Vec<u16> = cmd.text.encode_utf16().collect();
            let mut r = cmd.rect;
            DrawTextW(mem_dc, wtxt.as_mut_ptr(), wtxt.len() as i32, &mut r, cmd.flags);
            SelectObject(mem_dc, old_f);
        }

        let _ = GdiFlush();
        BitBlt(hdc, 0, 0, w, h, mem_dc, 0, 0, SRCCOPY);
        SelectObject(mem_dc, old_bm);
        let _ = DeleteObject(hbm as _);
    }
    DeleteDC(mem_dc);
    EndPaint(hwnd, &ps);
}

#[allow(clippy::too_many_arguments)]
fn draw_header_banner(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    canvas.fill_rrect(x as f32, y as f32, w as f32, h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, h as f32, 14.0 * s, 1.0, 0xFFFFFF, 0.085);

    let (emblem_mode, status_rgb, status_title, status_sub) = header_status_info(snap);
    let emb_size = 44.0 * s;
    let emb_x = x as f32 + 14.0 * s;
    let emb_y = y as f32 + (h as f32 - emb_size) * 0.5;
    canvas.draw_brand_hero_emblem(emb_x, emb_y, emb_size, status_rgb, emblem_mode);

    let text_x = (emb_x + emb_size + 14.0 * s) as i32;
    let title_y = y + (11.0 * s) as i32;
    texts.push(TextCmd {
        text: "MagicKVM".into(),
        rect: make_rect(text_x, title_y, (108.0 * s) as i32, (24.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Title,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    // 右侧操作按钮从右向左排布（先计算右侧左边界，避免窄窗口下状态胶囊越界重叠）
    let mut rx = x + w - (14.0 * s) as i32;
    let btn_h = (32.0 * s) as i32;
    let btn_y = y + (h - btn_h) / 2;

    let is_busy = matches!(
        snap.session_state,
        NetworkSessionState::Connecting { .. }
            | NetworkSessionState::AwaitingPairing { .. }
            | NetworkSessionState::Connected { .. }
    );
    if is_busy {
        let bw = (88.0 * s) as i32;
        rx -= bw;
        let r = make_rect(rx, btn_y, bw, btn_h);
        let label = if matches!(snap.session_state, NetworkSessionState::Connected { .. }) {
            "断开连接"
        } else {
            "取消连接"
        };
        draw_pill_button(canvas, texts, st, r, label, PillTone::DangerSubtle, s, UiAction::Disconnect);
        rx -= (8.0 * s) as i32;
    }

    if snap.kvm_role != KvmRole::Idle {
        let bw = (146.0 * s) as i32;
        rx -= bw;
        let r = make_rect(rx, btn_y, bw, btn_h);
        draw_pill_button(canvas, texts, st, r, "切回本机 Ctrl+Alt+Esc", PillTone::Orange, s, UiAction::ReturnLocal);
        rx -= (8.0 * s) as i32;
    }

    let snip_w = (148.0 * s) as i32;
    rx -= snip_w;
    let snip_r = make_rect(rx, btn_y, snip_w, btn_h);
    draw_pill_button(canvas, texts, st, snip_r, "立即截图 Ctrl+Alt+A", PillTone::Accent, s, UiAction::Snip);

    // 版本号小胶囊
    let ver_x = text_x + (108.0 * s) as i32;
    let ver_y = y + (13.0 * s) as i32;
    let ver_h = (22.0 * s) as i32;
    let ver_w = ((APP_VERSION_TAG.chars().count() as f32 * 7.4 + 16.0) * s).clamp(54.0 * s, 96.0 * s) as i32;
    canvas.fill_rrect(ver_x as f32, ver_y as f32, ver_w as f32, ver_h as f32, ver_h as f32 * 0.5, 0xFFFFFF, 0.065);
    canvas.stroke_rrect(ver_x as f32, ver_y as f32, ver_w as f32, ver_h as f32, ver_h as f32 * 0.5, 0.8, 0xFFFFFF, 0.12);
    texts.push(TextCmd {
        text: APP_VERSION_TAG.into(),
        rect: make_rect(ver_x, ver_y, ver_w, ver_h),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Small,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    // 状态胶囊
    let pill_x = ver_x + ver_w + (8.0 * s) as i32;
    let pill_y = y + (13.0 * s) as i32;
    let max_pill_w = (rx - pill_x - (12.0 * s) as i32).max((72.0 * s) as i32);
    let pill_w = ((status_title.chars().count() as f32 * 11.5 + 28.0) * s)
        .clamp(76.0 * s, 260.0 * s)
        .min(max_pill_w as f32) as i32;
    let pill_h = (22.0 * s) as i32;
    canvas.fill_rrect(pill_x as f32, pill_y as f32, pill_w as f32, pill_h as f32, pill_h as f32 * 0.5, status_rgb, 0.16);
    canvas.stroke_rrect(pill_x as f32, pill_y as f32, pill_w as f32, pill_h as f32, pill_h as f32 * 0.5, 0.9, status_rgb, 0.35);
    canvas.fill_circle(pill_x as f32 + 10.0 * s, pill_y as f32 + pill_h as f32 * 0.5, 3.3 * s, status_rgb, 1.0);
    texts.push(TextCmd {
        text: status_title,
        rect: make_rect(pill_x + (18.0 * s) as i32, pill_y, pill_w - (24.0 * s) as i32, pill_h),
        color_rgb: status_rgb,
        font_kind: FontKind::Small,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let sub_w = (rx - text_x - (12.0 * s) as i32).max(120);
    texts.push(TextCmd {
        text: status_sub,
        rect: make_rect(text_x, y + (40.0 * s) as i32, sub_w, (18.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });
}

#[allow(clippy::too_many_arguments)]
fn draw_pairing_banner(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
    remote_id: &str,
    remote_name: &str,
    remote_platform: PeerPlatform,
    code: &str,
    local_accepted: bool,
    remote_accepted: bool,
) {
    canvas.fill_rrect(x as f32, y as f32, w as f32, h as f32, 13.0 * s, 0x1A2538, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, h as f32, 13.0 * s, 1.1, ACCENT_BLUE, 0.55);

    let lx = x + (16.0 * s) as i32;
    texts.push(TextCmd {
        text: format!("安全配对确认 — {} ({})", remote_name, remote_platform.display_name()),
        rect: make_rect(lx, y + (12.0 * s) as i32, w - (280.0 * s) as i32, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });
    let short_id: String = remote_id.chars().take(8).collect();
    let hint = if local_accepted && !remote_accepted {
        "本机已同意，正在等待对方设备上点击确认…".to_string()
    } else if remote_accepted {
        format!("对方已同意配对，请核对 6 位安全码一致后点击信任（{short_id}）")
    } else {
        format!("请核对两台设备上显示的 6 位安全配对码完全一致（{short_id}）")
    };
    texts.push(TextCmd {
        text: hint,
        rect: make_rect(lx, y + (42.0 * s) as i32, w - (360.0 * s) as i32, (20.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    // 右侧大号 6 位安全码 + 按钮
    let code_w = (124.0 * s) as i32;
    let code_h = (42.0 * s) as i32;
    let code_x = x + w - code_w - (242.0 * s) as i32;
    let code_y = y + (h - code_h) / 2;
    canvas.fill_rrect(code_x as f32, code_y as f32, code_w as f32, code_h as f32, 10.0 * s, ACCENT_BLUE, 0.16);
    canvas.stroke_rrect(code_x as f32, code_y as f32, code_w as f32, code_h as f32, 10.0 * s, 0.9, ACCENT_BLUE, 0.40);
    texts.push(TextCmd {
        text: code.to_string(),
        rect: make_rect(code_x, code_y, code_w, code_h),
        color_rgb: 0x60A5FA,
        font_kind: FontKind::CodeLg,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    let btn_h = (32.0 * s) as i32;
    let btn_y = y + (h - btn_h) / 2;
    let rej_w = (72.0 * s) as i32;
    let rej_x = x + w - (14.0 * s) as i32 - rej_w;
    draw_pill_button(
        canvas,
        texts,
        st,
        make_rect(rej_x, btn_y, rej_w, btn_h),
        "拒绝",
        PillTone::DangerSubtle,
        s,
        UiAction::PairReject,
    );
    if !local_accepted {
        let acc_w = (140.0 * s) as i32;
        let acc_x = rej_x - (8.0 * s) as i32 - acc_w;
        draw_pill_button(
            canvas,
            texts,
            st,
            make_rect(acc_x, btn_y, acc_w, btn_h),
            "确认配对并记住",
            PillTone::Accent,
            s,
            UiAction::PairAccept,
        );
    }
}

fn draw_main_tab_bar(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    canvas.fill_rrect(x as f32, y as f32, w as f32, h as f32, 11.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, h as f32, 11.0 * s, 0.9, 0xFFFFFF, 0.08);

    let tabs = [
        ("屏幕布局与设备", 148.0),
        ("截图标注", 104.0),
        ("文件传输与存储", 144.0),
        ("安全与信任设备", 144.0),
    ];
    let mut tx = x + (5.0 * s) as i32;
    let ty = y + (4.0 * s) as i32;
    let th = h - (8.0 * s) as i32;
    for (idx, (label, base_w)) in tabs.iter().enumerate() {
        let tw = (*base_w * s) as i32;
        let r = make_rect(tx, ty, tw, th);
        let selected = st.active_tab == idx;
        let hovered = pt_in_rect(&r, st.hover_x, st.hover_y);
        if selected {
            canvas.fill_rrect(r.left as f32, r.top as f32, tw as f32, th as f32, 8.0 * s, ACCENT_BLUE, 0.22);
            canvas.stroke_rrect(r.left as f32, r.top as f32, tw as f32, th as f32, 8.0 * s, 0.9, ACCENT_BLUE, 0.48);
        } else if hovered {
            canvas.fill_rrect(r.left as f32, r.top as f32, tw as f32, th as f32, 8.0 * s, 0xFFFFFF, 0.06);
        }
        texts.push(TextCmd {
            text: (*label).into(),
            rect: r,
            color_rgb: if selected { TEXT_PRIMARY } else { TEXT_SECONDARY },
            font_kind: if selected { FontKind::BodyBold } else { FontKind::Body },
            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
        st.hits.push(HitRegion {
            rect: r,
            action: UiAction::MainTab(idx),
            cursor: CursorKind::Hand,
        });
        tx += tw + (6.0 * s) as i32;
    }
}

// MARK: - 分页 0：屏幕布局与设备（5×3 可视化拖拽矩阵 + 局域网发现 + 手动 IP）

#[allow(clippy::too_many_arguments)]
fn draw_tab_layout_and_peers(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    // 顶部子导航轨道：显示器拓扑 | 热键配置 | 协同高级
    let sub_h = (34.0 * s) as i32;
    let sub_track_w = (316.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, sub_track_w as f32, sub_h as f32, 9.5 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, sub_track_w as f32, sub_h as f32, 9.5 * s, 0.8, 0xFFFFFF, 0.08);
    let sub_labels = ["显示器拓扑", "热键配置", "协同高级"];
    let mut sx = x + (4.0 * s) as i32;
    let sb_w = (sub_track_w - (16.0 * s) as i32) / 3;
    for (idx, lbl) in sub_labels.iter().enumerate() {
        let r = make_rect(sx, y + (3.0 * s) as i32, sb_w, sub_h - (6.0 * s) as i32);
        let sel = st.active_subtab == idx;
        let hov = pt_in_rect(&r, st.hover_x, st.hover_y);
        if sel {
            canvas.fill_rrect(r.left as f32, r.top as f32, sb_w as f32, (r.bottom - r.top) as f32, 7.0 * s, 0xFFFFFF, 0.12);
            canvas.stroke_rrect(r.left as f32, r.top as f32, sb_w as f32, (r.bottom - r.top) as f32, 7.0 * s, 0.8, 0xFFFFFF, 0.16);
        } else if hov {
            canvas.fill_rrect(r.left as f32, r.top as f32, sb_w as f32, (r.bottom - r.top) as f32, 7.0 * s, 0xFFFFFF, 0.05);
        }
        texts.push(TextCmd {
            text: (*lbl).into(),
            rect: r,
            color_rgb: if sel { TEXT_PRIMARY } else { TEXT_SECONDARY },
            font_kind: if sel { FontKind::BodyBold } else { FontKind::Caption },
            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
        st.hits.push(HitRegion {
            rect: r,
            action: UiAction::SubTab(idx),
            cursor: CursorKind::Hand,
        });
        sx += sb_w + (4.0 * s) as i32;
    }

    if st.active_subtab == 0 {
        let is_conn = matches!(snap.session_state, NetworkSessionState::Connected { .. });
        let rst_w = (96.0 * s) as i32;
        let rst_r = make_rect(x + w - rst_w, y + (3.0 * s) as i32, rst_w, sub_h - (6.0 * s) as i32);
        draw_pill_button(canvas, texts, st, rst_r, "默认放右侧", PillTone::Subtle, s, UiAction::ResetEdgeDefault);

        let badge_w = (98.0 * s) as i32;
        let badge_r = make_rect(rst_r.left - badge_w - (8.0 * s) as i32, y + (4.0 * s) as i32, badge_w, sub_h - (8.0 * s) as i32);
        canvas.fill_rrect(badge_r.left as f32, badge_r.top as f32, badge_w as f32, (badge_r.bottom - badge_r.top) as f32, 13.0 * s, BG_CARD, 1.0);
        canvas.stroke_rrect(badge_r.left as f32, badge_r.top as f32, badge_w as f32, (badge_r.bottom - badge_r.top) as f32, 13.0 * s, 0.8, 0xFFFFFF, 0.09);
        canvas.fill_circle(
            badge_r.left as f32 + 12.0 * s,
            (badge_r.top + badge_r.bottom) as f32 * 0.5,
            3.3 * s,
            if is_conn { COLOR_GREEN } else { TEXT_MUTED },
            1.0,
        );
        texts.push(TextCmd {
            text: format!("在线 {} 台", if is_conn { 1 } else { 0 }),
            rect: make_rect(badge_r.left + (20.0 * s) as i32, badge_r.top, badge_w - (24.0 * s) as i32, badge_r.bottom - badge_r.top),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Caption,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
    }

    let body_y = y + sub_h + (10.0 * scale_of(st)) as i32;
    let body_h = (h - sub_h - (10.0 * s) as i32).max(160);

    match st.active_subtab {
        0 => draw_subtab_topology(canvas, texts, st, snap, x, body_y, w, body_h, s),
        1 => draw_subtab_hotkeys(canvas, texts, st, snap, x, body_y, w, s),
        _ => draw_subtab_advanced(canvas, texts, st, snap, x, body_y, w, s),
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_subtab_topology(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    let lan_h = (152.0 * s) as i32;
    let stage_h = (h - lan_h - (12.0 * s) as i32).max((260.0 * s) as i32);

    // 1. 5×3 空间矩阵舞台
    canvas.fill_rrect_vgrad(x as f32, y as f32, w as f32, stage_h as f32, 16.0 * s, BG_STAGE_TOP, BG_STAGE_BOT, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, stage_h as f32, 16.0 * s, 1.0, 0xFFFFFF, 0.11);

    texts.push(TextCmd {
        text: "拖动显示器排布多机桌面空间方位".into(),
        rect: make_rect(x, y + (10.0 * s) as i32, w, (20.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    texts.push(TextCmd {
        text: "按住对端屏幕（或下方局域网设备）拖到本机左 / 右 / 上 / 下格位，鼠标划过相邻边缘即刻跨屏".into(),
        rect: make_rect(x, y + (32.0 * s) as i32, w, (18.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    let pad = (14.0 * s) as i32;
    let mat_x = x + pad;
    let mat_y = y + (56.0 * s) as i32;
    let mat_w = w - pad * 2;
    let mat_h = (stage_h - (68.0 * s) as i32).max((180.0 * s) as i32);
    canvas.fill_rrect(mat_x as f32, mat_y as f32, mat_w as f32, mat_h as f32, 12.0 * s, 0x0E1016, 0.78);
    canvas.stroke_rrect(mat_x as f32, mat_y as f32, mat_w as f32, mat_h as f32, 12.0 * s, 0.8, 0xFFFFFF, 0.08);

    let cell_gap = (6.0 * s) as i32;
    let inner_pad = (8.0 * s) as i32;
    let cw = (mat_w - inner_pad * 2 - cell_gap * 4) / 5;
    let ch = (mat_h - inner_pad * 2 - cell_gap * 2) / 3;

    let (peer_col, peer_row) = match snap.edge_towards_peer {
        ScreenEdge::Left => (1usize, 1usize),
        ScreenEdge::Right => (3, 1),
        ScreenEdge::Top => (2, 0),
        ScreenEdge::Bottom => (2, 2),
    };
    let is_connected = matches!(snap.session_state, NetworkSessionState::Connected { .. });
    let (peer_name, peer_is_win) = current_peer_summary(snap);

    let drag_target_edge = st.drag.as_ref().filter(|d| d.active).and_then(|d| {
        edge_for_raw_pos(mat_x + inner_pad, mat_y + inner_pad, cw, ch, cell_gap, d.cur_x, d.cur_y)
    });

    for row in 0..3usize {
        for col in 0..5usize {
            let cx = mat_x + inner_pad + (col as i32) * (cw + cell_gap);
            let cy = mat_y + inner_pad + (row as i32) * (ch + cell_gap);
            let cr = make_rect(cx, cy, cw, ch);
            st.grid_cells.push(GridCellRect { col, row, rect: cr });

            let is_local = col == 2 && row == 1;
            let is_peer = col == peer_col && row == peer_row;
            let is_hov = pt_in_rect(&cr, st.hover_x, st.hover_y);
            let is_drag_target = drag_target_edge.map(|e| {
                let (tc, tr) = edge_to_cell(e);
                tc == col && tr == row
            }).unwrap_or(false);

            let (bg_rgb, bg_a, border_rgb, border_a) = if is_drag_target {
                (ACCENT_BLUE, 0.28, ACCENT_BLUE, 0.90)
            } else if is_local {
                (ACCENT_BLUE, if is_hov { 0.18 } else { 0.12 }, ACCENT_BLUE, 0.50)
            } else if is_peer && is_connected {
                (COLOR_GREEN, if is_hov { 0.14 } else { 0.09 }, COLOR_GREEN, 0.45)
            } else if is_peer {
                (0xFFFFFF, if is_hov { 0.09 } else { 0.055 }, 0xFFFFFF, 0.18)
            } else {
                (0xFFFFFF, if is_hov { 0.045 } else { 0.022 }, 0xFFFFFF, if is_hov { 0.14 } else { 0.055 })
            };
            canvas.fill_rrect(cx as f32, cy as f32, cw as f32, ch as f32, 10.0 * s, bg_rgb, bg_a);
            canvas.stroke_rrect(
                cx as f32,
                cy as f32,
                cw as f32,
                ch as f32,
                10.0 * s,
                if is_drag_target { 1.5 } else { 0.9 },
                border_rgb,
                border_a,
            );

            if is_local {
                let disp_w = (48.0 * s).min((cw as f32) * 0.42);
                canvas.draw_studio_display(
                    cx as f32 + cw as f32 * 0.5,
                    cy as f32 + (8.0 * s),
                    disp_w,
                    true,
                    true,
                    true,
                    1.0,
                );
                texts.push(TextCmd {
                    text: snap.local_device_name.clone(),
                    rect: make_rect(cx + 6, cy + ch - (38.0 * s) as i32, cw - 12, (16.0 * s) as i32),
                    color_rgb: TEXT_PRIMARY,
                    font_kind: FontKind::Small,
                    flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
                });
                let (local_badge, badge_rgb) = match snap.kvm_role {
                    KvmRole::ControllingPeer(_) => ("本机主控", ACCENT_BLUE),
                    KvmRole::ControlledByPeer(_) => ("本机被控", COLOR_PURPLE),
                    KvmRole::Idle => ("本机", ACCENT_BLUE),
                };
                let cap_w = (58.0 * s) as i32;
                let cap_h = (16.0 * s) as i32;
                let cap_x = cx + (cw - cap_w) / 2;
                let cap_y = cy + ch - (20.0 * s) as i32;
                canvas.fill_rrect(cap_x as f32, cap_y as f32, cap_w as f32, cap_h as f32, cap_h as f32 * 0.5, badge_rgb, 0.80);
                texts.push(TextCmd {
                    text: local_badge.into(),
                    rect: make_rect(cap_x, cap_y, cap_w, cap_h),
                    color_rgb: 0xFFFFFF,
                    font_kind: FontKind::Small,
                    flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                });
            } else if is_peer {
                st.peer_card_rect = Some(cr);
                let disp_w = (48.0 * s).min((cw as f32) * 0.42);
                canvas.draw_studio_display(
                    cx as f32 + cw as f32 * 0.5,
                    cy as f32 + (8.0 * s),
                    disp_w,
                    peer_is_win,
                    is_connected,
                    false,
                    1.0,
                );
                texts.push(TextCmd {
                    text: peer_name.clone(),
                    rect: make_rect(cx + 6, cy + ch - (38.0 * s) as i32, cw - 12, (16.0 * s) as i32),
                    color_rgb: TEXT_PRIMARY,
                    font_kind: FontKind::Small,
                    flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
                });

                let cap_w = (88.0 * s).min((cw - 14) as f32) as i32;
                let cap_h = (17.0 * s) as i32;
                let cap_x = cx + (cw - cap_w) / 2;
                let cap_y = cy + ch - (21.0 * s) as i32;
                let cap_r = make_rect(cap_x, cap_y, cap_w, cap_h);
                if is_connected {
                    if is_hov {
                        canvas.fill_rrect(cap_x as f32, cap_y as f32, cap_w as f32, cap_h as f32, cap_h as f32 * 0.5, COLOR_RED, 0.24);
                        texts.push(TextCmd {
                            text: "断开连接".into(),
                            rect: cap_r,
                            color_rgb: COLOR_RED,
                            font_kind: FontKind::Small,
                            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                        });
                        st.hits.push(HitRegion {
                            rect: cap_r,
                            action: UiAction::Disconnect,
                            cursor: CursorKind::Hand,
                        });
                    } else {
                        canvas.fill_rrect(cap_x as f32, cap_y as f32, cap_w as f32, cap_h as f32, cap_h as f32 * 0.5, COLOR_GREEN, 0.18);
                        let plat_lbl = if peer_is_win { "在线 · Win" } else { "在线 · macOS" };
                        texts.push(TextCmd {
                            text: plat_lbl.into(),
                            rect: cap_r,
                            color_rgb: COLOR_GREEN,
                            font_kind: FontKind::Small,
                            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                        });
                    }
                } else {
                    canvas.fill_rrect(cap_x as f32, cap_y as f32, cap_w as f32, cap_h as f32, cap_h as f32 * 0.5, 0xFFFFFF, 0.08);
                    let lbl = if !snap.discovered_peers.is_empty() { "点击连入" } else { "待连接 · 可拖" };
                    texts.push(TextCmd {
                        text: lbl.into(),
                        rect: cap_r,
                        color_rgb: if !snap.discovered_peers.is_empty() { 0x60A5FA } else { TEXT_SECONDARY },
                        font_kind: FontKind::Small,
                        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                    });
                    if !snap.discovered_peers.is_empty() {
                        st.hits.push(HitRegion {
                            rect: cap_r,
                            action: UiAction::ConnectDiscovered(0),
                            cursor: CursorKind::Hand,
                        });
                    }
                }
            } else {
                // 空槽位显示柔和 + 号，提示可拖拽至此或双击放置
                let plus_a = if is_drag_target { 0.85 } else if is_hov { 0.35 } else { 0.09 };
                let mx = cx as f32 + cw as f32 * 0.5;
                let my = cy as f32 + ch as f32 * 0.5;
                canvas.draw_line_aa(mx - 6.0 * s, my, mx + 6.0 * s, my, 1.3 * s, 0xFFFFFF, plus_a);
                canvas.draw_line_aa(mx, my - 6.0 * s, mx, my + 6.0 * s, 1.3 * s, 0xFFFFFF, plus_a);
            }
        }
    }

    // 2. 底部局域网发现设备与手动 IP 直连卡片
    let lan_y = y + stage_h + (12.0 * s) as i32;
    canvas.fill_rrect(x as f32, lan_y as f32, w as f32, lan_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, lan_y as f32, w as f32, lan_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let lx = x + (14.0 * s) as i32;
    let ly = lan_y + (10.0 * s) as i32;
    let avail_w = (w - (28.0 * s) as i32).max(200);
    let chip_gap = (10.0 * s) as i32;
    let min_chip_w = (284.0 * s) as i32;
    let cols = ((avail_w + chip_gap) / (min_chip_w + chip_gap).max(1)).clamp(1, 4) as usize;
    let total_peers = snap.discovered_peers.len();
    let total_pages = total_peers.div_ceil(cols).max(1);
    st.lan_page = st.lan_page.min(total_pages - 1);

    let ref_w = (76.0 * s) as i32;
    let ref_x = x + w - (14.0 * s) as i32 - ref_w;
    let mut header_right = ref_x - (8.0 * s) as i32;
    draw_pill_button(
        canvas,
        texts,
        st,
        make_rect(ref_x, ly - 2, ref_w, (24.0 * s) as i32),
        "刷新发现",
        PillTone::Subtle,
        s,
        UiAction::RefreshDiscovery,
    );

    if total_pages > 1 {
        let nav_w = (26.0 * s) as i32;
        let page_lbl_w = (44.0 * s) as i32;
        let next_x = header_right - nav_w;
        draw_pill_button(
            canvas,
            texts,
            st,
            make_rect(next_x, ly - 2, nav_w, (24.0 * s) as i32),
            "›",
            PillTone::Subtle,
            s,
            UiAction::LanNextPage,
        );
        let lbl_x = next_x - page_lbl_w - (4.0 * s) as i32;
        texts.push(TextCmd {
            text: format!("{}/{}", st.lan_page + 1, total_pages),
            rect: make_rect(lbl_x, ly - 2, page_lbl_w, (24.0 * s) as i32),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Small,
            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
        let prev_x = lbl_x - nav_w - (4.0 * s) as i32;
        draw_pill_button(
            canvas,
            texts,
            st,
            make_rect(prev_x, ly - 2, nav_w, (24.0 * s) as i32),
            "‹",
            PillTone::Subtle,
            s,
            UiAction::LanPrevPage,
        );
        header_right = prev_x - (10.0 * s) as i32;
    }

    texts.push(TextCmd {
        text: "局域网发现设备（点击连入，或拖至上方网格任意方位）".into(),
        rect: make_rect(lx, ly, (header_right - lx).max(120), (20.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::BodyBold,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let chip_y = ly + (28.0 * s) as i32;
    let chip_h = (50.0 * s) as i32;
    if snap.discovered_peers.is_empty() {
        let empty_r = make_rect(lx, chip_y, avail_w, chip_h);
        canvas.fill_rrect(empty_r.left as f32, empty_r.top as f32, avail_w as f32, chip_h as f32, 9.0 * s, 0xFFFFFF, 0.03);
        texts.push(TextCmd {
            text: "暂未扫描到其他在线 MagicKVM 设备，请确认同一局域网，或直接使用下方手动 IP 直连。".into(),
            rect: make_rect(empty_r.left + 12, empty_r.top, avail_w - 24, chip_h),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Caption,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        });
    } else {
        let page_start = st.lan_page * cols;
        let page_end = (page_start + cols).min(total_peers);
        let chip_w = ((avail_w - chip_gap * ((cols as i32) - 1)) / (cols as i32)).max(min_chip_w);
        let mut cx = lx;
        for idx in page_start..page_end {
            let peer = &snap.discovered_peers[idx];
            let r = make_rect(cx, chip_y, chip_w, chip_h);
            let is_this_conn = match &snap.session_state {
                NetworkSessionState::Connected { remote_device_id, remote_name, .. } => {
                    peer.device_id.as_deref() == Some(remote_device_id.as_str()) || peer.device_name == *remote_name
                }
                _ => false,
            };
            let hov = pt_in_rect(&r, st.hover_x, st.hover_y);
            canvas.fill_rrect(r.left as f32, r.top as f32, chip_w as f32, chip_h as f32, 10.0 * s, BG_CARD_ALT, if hov { 1.0 } else { 0.85 });
            canvas.stroke_rrect(
                r.left as f32,
                r.top as f32,
                chip_w as f32,
                chip_h as f32,
                10.0 * s,
                0.9,
                if is_this_conn { COLOR_GREEN } else { 0xFFFFFF },
                if is_this_conn { 0.42 } else if hov { 0.22 } else { 0.10 },
            );

            canvas.draw_studio_display(
                r.left as f32 + 22.0 * s,
                r.top as f32 + 11.0 * s,
                26.0 * s,
                peer.platform == PeerPlatform::Windows,
                is_this_conn,
                false,
                1.0,
            );
            let text_left = r.left + (42.0 * s) as i32;
            let btn_w = (54.0 * s) as i32;
            let text_w = (chip_w - (48.0 * s) as i32 - btn_w - (8.0 * s) as i32).max(100);
            texts.push(TextCmd {
                text: peer.device_name.clone(),
                rect: make_rect(text_left, r.top + (7.0 * s) as i32, text_w, (18.0 * s) as i32),
                color_rgb: TEXT_PRIMARY,
                font_kind: FontKind::BodyBold,
                flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            });
            texts.push(TextCmd {
                text: format!("{} · {}", peer.platform.display_name(), peer.addr.ip()),
                rect: make_rect(text_left, r.top + (26.0 * s) as i32, text_w, (16.0 * s) as i32),
                color_rgb: TEXT_SECONDARY,
                font_kind: FontKind::Small,
                flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            });

            let br = make_rect(r.right - btn_w - (8.0 * s) as i32, r.top + (13.0 * s) as i32, btn_w, (24.0 * s) as i32);
            if is_this_conn {
                canvas.fill_rrect(br.left as f32, br.top as f32, btn_w as f32, 24.0 * s, 12.0 * s, COLOR_GREEN, 0.18);
                texts.push(TextCmd {
                    text: "已连接".into(),
                    rect: br,
                    color_rgb: COLOR_GREEN,
                    font_kind: FontKind::Small,
                    flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                });
            } else {
                draw_pill_button(canvas, texts, st, br, "连入", PillTone::Accent, s, UiAction::ConnectDiscovered(idx));
            }

            st.discovered_drag_rects.push((r, idx, peer.device_name.clone(), peer.platform == PeerPlatform::Windows, is_this_conn));
            cx += chip_w + chip_gap;
        }
    }

    // 手动 IP 直连行
    let div_y = chip_y + chip_h + (10.0 * s) as i32;
    canvas.draw_line_aa(lx as f32, div_y as f32, (x + w - (14.0 * s) as i32) as f32, div_y as f32, 1.0, 0xFFFFFF, 0.08);

    let row_y = div_y + (10.0 * s) as i32;
    let row_h = (32.0 * s) as i32;
    texts.push(TextCmd {
        text: "手动 IP 直连".into(),
        rect: make_rect(lx, row_y, (86.0 * s) as i32, row_h),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    let ip_x = lx + (92.0 * s) as i32;
    let ip_w = (288.0 * s) as i32;
    let ip_r = make_rect(ip_x, row_y, ip_w, row_h);
    draw_text_input(
        canvas,
        texts,
        st,
        ip_r,
        &st.manual_ip.clone(),
        "对方局域网 IP（如 192.168.1.25）",
        st.focus == FocusField::ManualIp,
        false,
        s,
        UiAction::FocusIp,
    );

    let colon_x = ip_x + ip_w + (4.0 * s) as i32;
    texts.push(TextCmd {
        text: ":".into(),
        rect: make_rect(colon_x, row_y, (12.0 * s) as i32, row_h),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Mono,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    let port_x = colon_x + (14.0 * s) as i32;
    let port_w = (74.0 * s) as i32;
    let port_r = make_rect(port_x, row_y, port_w, row_h);
    draw_text_input(
        canvas,
        texts,
        st,
        port_r,
        &st.manual_port.clone(),
        "52525",
        st.focus == FocusField::ManualPort,
        true,
        s,
        UiAction::FocusPort,
    );

    let conn_x = port_x + port_w + (10.0 * s) as i32;
    let conn_w = (96.0 * s) as i32;
    let ip_empty = st.manual_ip.trim().is_empty();
    draw_pill_button(
        canvas,
        texts,
        st,
        make_rect(conn_x, row_y, conn_w, row_h),
        "连接设备",
        if ip_empty { PillTone::Subtle } else { PillTone::Accent },
        s,
        UiAction::ConnectManual,
    );

    if let Some(ref notice) = snap.last_notice {
        let nx = conn_x + conn_w + (14.0 * s) as i32;
        let nw = (x + w - (14.0 * s) as i32 - nx).max(0);
        if nw > 80 {
            texts.push(TextCmd {
                text: notice.clone(),
                rect: make_rect(nx, row_y, nw, row_h),
                color_rgb: 0x93C5FD,
                font_kind: FontKind::Caption,
                flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            });
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_subtab_hotkeys(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    s: f32,
) {
    let card1_h = (205.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let lx = x + (16.0 * s) as i32;
    let mut cy = y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "全局热键与截屏触发".into(),
        rect: make_rect(lx, cy, w - 32, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    cy += (34.0 * s) as i32;

    draw_keycap_setting_row(canvas, texts, lx, cy, w - (32.0 * s) as i32, s, "紧急切回本机控制", "在任意被控屏上按下即可立刻中断跨屏并返回本机桌面", "Ctrl + Alt + Esc");
    cy += (46.0 * s) as i32;
    draw_keycap_setting_row(canvas, texts, lx, cy, w - (32.0 * s) as i32, s, "默认区域截图标注热键", "全局随时按下即可冻屏框选、自动捕获应用窗口与标注", "Ctrl + Alt + A");
    cy += (50.0 * s) as i32;
    draw_toggle_row(
        canvas,
        texts,
        st,
        lx,
        cy,
        w - (32.0 * s) as i32,
        s,
        "同时启用 F1 一键快速截图",
        "主机与受控从机按下 F1 均可直接在当前屏幕触发截图",
        snap.f1_screenshot_enabled,
        UiAction::ToggleF1,
    );

    let card2_y = y + card1_h + (12.0 * s) as i32;
    let card2_h = (170.0 * s) as i32;
    canvas.fill_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);
    let mut gy = card2_y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "截图标注画布快捷键速查".into(),
        rect: make_rect(lx, gy, w - 32, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    gy += (32.0 * s) as i32;
    for (k, desc) in [
        ("Shift 拖拽 / 滚轮", "Shift 画严格水平/垂直/45° 直线与正方形；文字输入时滚轮实时调节字号"),
        ("C / 右键", "C 复制指针所在像素 #RRGGBB 色值；右键退出当前绘图工具或取消截图"),
        ("T 或 F3", "将选区置顶贴在桌面（贴图上滚轮缩放 25%–300%，右键调节透明度）"),
        ("Enter / Ctrl+Enter", "Enter 复制高清截图到剪贴板；Ctrl+Enter 直接发送至对端桌面贴图"),
    ] {
        let kw = (138.0 * s) as i32;
        let kh = (22.0 * s) as i32;
        canvas.fill_rrect(lx as f32, gy as f32, kw as f32, kh as f32, 6.0 * s, 0xFFFFFF, 0.07);
        texts.push(TextCmd {
            text: k.into(),
            rect: make_rect(lx, gy, kw, kh),
            color_rgb: TEXT_PRIMARY,
            font_kind: FontKind::Small,
            flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
        texts.push(TextCmd {
            text: desc.into(),
            rect: make_rect(lx + kw + (12.0 * s) as i32, gy, w - kw - (56.0 * s) as i32, kh),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Caption,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        });
        gy += (29.0 * s) as i32;
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_subtab_advanced(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    s: f32,
) {
    let card_h = (280.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, w as f32, card_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, card_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let lx = x + (16.0 * s) as i32;
    let row_w = w - (32.0 * s) as i32;
    let mut cy = y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "跨屏协同与系统行为".into(),
        rect: make_rect(lx, cy, row_w, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    cy += (36.0 * s) as i32;

    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "自动同步剪贴板（文本 / 高清截图 / 文件）",
        "支持 Win+V 剪贴板历史防回环去重，跨屏或复制后自动互通",
        snap.clipboard_sync_enabled,
        UiAction::ToggleClipboard,
    );
    cy += (50.0 * s) as i32;

    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "Mac ↔ Windows 自动互映 ⌘ Command 与 Ctrl 快捷键",
        "跨系统操控时自动保持一致的复制 / 粘贴 / 全选肌肉记忆",
        snap.smart_modifier_mapping,
        UiAction::ToggleSmartKeys,
    );
    cy += (50.0 * s) as i32;

    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "断线后自动重连（网络恢复或对端上线自动拉回）",
        "采用事件驱动 + 指数退避（2s → 4s → 8s → 15s），零常驻空转",
        snap.auto_reconnect_enabled,
        UiAction::ToggleAutoReconnect,
    );
    cy += (56.0 * s) as i32;

    canvas.draw_line_aa(lx as f32, cy as f32, (lx + row_w) as f32, cy as f32, 1.0, 0xFFFFFF, 0.08);
    cy += (14.0 * s) as i32;

    texts.push(TextCmd {
        text: "快捷跨屏方位切换".into(),
        rect: make_rect(lx, cy, (140.0 * s) as i32, (30.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::BodyBold,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    let mut ex = lx + (150.0 * s) as i32;
    for (edge, lbl) in [
        (ScreenEdge::Left, "放左侧"),
        (ScreenEdge::Right, "放右侧"),
        (ScreenEdge::Top, "放上方"),
        (ScreenEdge::Bottom, "放下方"),
    ] {
        let bw = (72.0 * s) as i32;
        let tone = if snap.edge_towards_peer == edge { PillTone::Accent } else { PillTone::Subtle };
        draw_pill_button(canvas, texts, st, make_rect(ex, cy, bw, (30.0 * s) as i32), lbl, tone, s, UiAction::SetEdge(edge));
        ex += bw + (8.0 * s) as i32;
    }
}

// MARK: - 分页 1：截图标注

#[allow(clippy::too_many_arguments)]
fn draw_tab_screenshot(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    _h: i32,
    s: f32,
) {
    let lx = x + (16.0 * s) as i32;
    let row_w = w - (32.0 * s) as i32;

    let card1_h = (224.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let mut cy = y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "1:1 高清无损截图标注与桌面贴图".into(),
        rect: make_rect(lx, cy, row_w - (290.0 * s) as i32, (24.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    let btn_w = (154.0 * s) as i32;
    draw_pill_button(
        canvas, texts, st,
        make_rect(x + w - (16.0 * s) as i32 - btn_w, cy - 2, btn_w, (30.0 * s) as i32),
        "立即截图 Ctrl+Alt+A", PillTone::Accent, s, UiAction::Snip,
    );
    if snap.pinned_count > 0 {
        let pw = (118.0 * s) as i32;
        draw_pill_button(
            canvas, texts, st,
            make_rect(x + w - (24.0 * s) as i32 - btn_w - pw, cy - 2, pw, (30.0 * s) as i32),
            &format!("关闭贴图 ({})", snap.pinned_count), PillTone::Subtle, s, UiAction::ClosePins,
        );
    }

    cy += (42.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "按 F1 一键触发区域截图",
        "支持 1:1 原生高分屏物理像素抓屏、窗口自动捕获与鼠标滚轮实时调文字字号",
        snap.f1_screenshot_enabled, UiAction::ToggleF1,
    );
    cy += (50.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "收到对端局域网直享截图时自动弹出桌面置顶贴图",
        "贴图窗口支持滚轮 25%–300% 缩放与右键调节透明度",
        snap.auto_pin_remote_screenshot, UiAction::ToggleAutoPin,
    );
    cy += (50.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "收到对端共享截图时自动归档保存到下方截图目录",
        "同时以无损 PNG 优先格式写入本机系统剪贴板",
        snap.archive_incoming_screenshot, UiAction::ToggleArchive,
    );

    let card2_y = y + card1_h + (12.0 * s) as i32;
    let card2_h = (158.0 * s) as i32;
    canvas.fill_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let mut sy = card2_y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "截图保存方式与默认位置".into(),
        rect: make_rect(lx, sy, row_w, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    sy += (34.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, sy, row_w, s,
        "点击保存 / 按 Ctrl+S 时直接一键自动保存到默认截图目录",
        "关闭时每次保存都会弹出系统“另存为”窗口",
        snap.auto_save_screenshot, UiAction::ToggleAutoSave,
    );
    sy += (52.0 * s) as i32;

    draw_path_bar(
        canvas,
        texts,
        st,
        lx,
        sy,
        row_w,
        s,
        &snap.screenshot_save_dir.to_string_lossy(),
        UiAction::OpenShotDir,
        UiAction::ResetShotDir,
        UiAction::ChangeShotDir,
    );
}

// MARK: - 分页 2：文件传输与存储

#[allow(clippy::too_many_arguments)]
fn draw_tab_files(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    let lx = x + (16.0 * s) as i32;
    let row_w = w - (32.0 * s) as i32;

    let card1_h = (182.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let mut cy = y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "文件接收目录与边缘拖拽投送".into(),
        rect: make_rect(lx, cy, row_w, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    cy += (30.0 * s) as i32;
    draw_path_bar(
        canvas,
        texts,
        st,
        lx,
        cy,
        row_w,
        s,
        &snap.drop_dir.to_string_lossy(),
        UiAction::OpenDropDir,
        UiAction::ResetDropDir,
        UiAction::ChangeDropDir,
    );
    cy += (44.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "跨屏无缝接力拖拽文件",
        "拖着文件穿过边缘自动传至对端，浮出随手拖拽卡片并写入剪贴板 Ctrl+V（同时保留副本）",
        snap.seamless_drag_relay_enabled, UiAction::ToggleSeamlessDragRelay,
    );
    cy += (44.0 * s) as i32;
    draw_toggle_row(
        canvas, texts, st, lx, cy, row_w, s,
        "开启屏幕边缘拖拽热区浮窗投送",
        "关闭无缝接力或连接旧版设备时，靠近边缘自动弹出投送条",
        snap.edge_drop_enabled, UiAction::ToggleEdgeDrop,
    );

    let card2_y = y + card1_h + (12.0 * s) as i32;
    let card2_h = (h - card1_h - (12.0 * s) as i32).max((240.0 * s) as i32);
    canvas.fill_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let ty = card2_y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "局域网极速文件传输（SHA-256 校验）".into(),
        rect: make_rect(lx, ty, (300.0 * s) as i32, (24.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    let mut rx = x + w - (16.0 * s) as i32;
    let bh = (28.0 * s) as i32;
    let b_folder_w = (106.0 * s) as i32;
    rx -= b_folder_w;
    draw_pill_button(canvas, texts, st, make_rect(rx, ty - 2, b_folder_w, bh), "发送文件夹…", PillTone::Subtle, s, UiAction::SendFolder);
    rx -= (8.0 * s) as i32;
    let b_file_w = (98.0 * s) as i32;
    rx -= b_file_w;
    draw_pill_button(canvas, texts, st, make_rect(rx, ty - 2, b_file_w, bh), "发送文件…", PillTone::Accent, s, UiAction::SendFiles);
    rx -= (8.0 * s) as i32;
    let b_clip_w = (90.0 * s) as i32;
    rx -= b_clip_w;
    draw_pill_button(canvas, texts, st, make_rect(rx, ty - 2, b_clip_w, bh), "同步剪贴板", PillTone::Subtle, s, UiAction::SyncClipboard);

    // 虚线拖拽投送舱
    let drop_y = ty + (36.0 * s) as i32;
    let drop_h = (66.0 * s) as i32;
    canvas.fill_rrect(lx as f32, drop_y as f32, row_w as f32, drop_h as f32, 11.0 * s, 0xFFFFFF, 0.025);
    canvas.draw_dashed_rrect(lx as f32, drop_y as f32, row_w as f32, drop_h as f32, 11.0 * s, 1.3, 0xFFFFFF, 0.22);
    texts.push(TextCmd {
        text: "可直接将文件或文件夹拖入此窗口任意区域，或拖向跨屏边缘松手即发".into(),
        rect: make_rect(lx, drop_y, row_w, drop_h),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Body,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });

    // 传输记录列表
    let list_hdr_y = drop_y + drop_h + (10.0 * s) as i32;
    texts.push(TextCmd {
        text: format!("传输记录（{} 条）", snap.transfers.len()),
        rect: make_rect(lx, list_hdr_y, (160.0 * s) as i32, (20.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    if !snap.transfers.is_empty() {
        let cw = (82.0 * s) as i32;
        draw_pill_button(
            canvas, texts, st,
            make_rect(x + w - (16.0 * s) as i32 - cw, list_hdr_y - 2, cw, (22.0 * s) as i32),
            "清空已完成", PillTone::Subtle, s, UiAction::ClearTransfers,
        );
    }

    let mut ry = list_hdr_y + (26.0 * s) as i32;
    let max_y = card2_y + card2_h - (12.0 * s) as i32;
    let row_h = (48.0 * s) as i32;
    let max_scroll = snap.transfers.len().saturating_sub(1) as i32;
    st.transfer_scroll = st.transfer_scroll.clamp(0, max_scroll);
    for rec in snap.transfers.iter().skip(st.transfer_scroll as usize) {
        if ry + row_h > max_y {
            break;
        }
        canvas.fill_rrect(lx as f32, ry as f32, row_w as f32, row_h as f32, 9.0 * s, BG_CARD_ALT, 1.0);
        canvas.stroke_rrect(lx as f32, ry as f32, row_w as f32, row_h as f32, 9.0 * s, 0.7, 0xFFFFFF, 0.08);

        let dir_tag = if rec.direction == TransferDirection::Sending { "发送" } else { "接收" };
        let dir_col = if rec.direction == TransferDirection::Sending { 0x60A5FA } else { COLOR_GREEN };
        texts.push(TextCmd {
            text: format!("[{dir_tag}] {}", rec.title),
            rect: make_rect(lx + (10.0 * s) as i32, ry + (6.0 * s) as i32, row_w - (180.0 * s) as i32, (18.0 * s) as i32),
            color_rgb: TEXT_PRIMARY,
            font_kind: FontKind::BodyBold,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        });
        texts.push(TextCmd {
            text: format!("{} / {}", format_bytes(rec.completed_bytes), format_bytes(rec.total_bytes)),
            rect: make_rect(lx + row_w - (168.0 * s) as i32, ry + (6.0 * s) as i32, (158.0 * s) as i32, (18.0 * s) as i32),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Mono,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });

        match &rec.status {
            TransferStatus::InProgress => {
                let bar_y = (ry + (30.0 * s) as i32) as f32;
                let bar_w = (row_w - (20.0 * s) as i32) as f32;
                let bar_h = 6.0 * s;
                canvas.fill_rrect((lx + (10.0 * s) as i32) as f32, bar_y, bar_w, bar_h, bar_h * 0.5, 0xFFFFFF, 0.10);
                let fill_w = (bar_w * rec.fraction_completed() as f32).max(bar_h);
                canvas.fill_rrect((lx + (10.0 * s) as i32) as f32, bar_y, fill_w, bar_h, bar_h * 0.5, dir_col, 0.95);
            }
            TransferStatus::Completed => {
                texts.push(TextCmd {
                    text: "传输完成（已写入剪贴板并完成 SHA-256 校验）".into(),
                    rect: make_rect(lx + (10.0 * s) as i32, ry + (25.0 * s) as i32, row_w - 20, (16.0 * s) as i32),
                    color_rgb: COLOR_GREEN,
                    font_kind: FontKind::Small,
                    flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
                });
            }
            TransferStatus::Failed(reason) => {
                texts.push(TextCmd {
                    text: format!("失败：{reason}"),
                    rect: make_rect(lx + (10.0 * s) as i32, ry + (25.0 * s) as i32, row_w - 20, (16.0 * s) as i32),
                    color_rgb: COLOR_RED,
                    font_kind: FontKind::Small,
                    flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
                });
            }
        }
        ry += row_h + (7.0 * s) as i32;
    }
}

// MARK: - 分页 3：安全与信任设备

#[allow(clippy::too_many_arguments)]
fn draw_tab_security(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    snap: &UiSnapshot,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    s: f32,
) {
    let lx = x + (16.0 * s) as i32;
    let row_w = w - (32.0 * s) as i32;

    let card1_h = (114.0 * s) as i32;
    canvas.fill_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, w as f32, card1_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let ty = y + (12.0 * s) as i32;
    texts.push(TextCmd {
        text: "本机网络节点信息".into(),
        rect: make_rect(lx, ty, (260.0 * s) as i32, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    let cp_w = (96.0 * s) as i32;
    draw_pill_button(
        canvas, texts, st,
        make_rect(x + w - (16.0 * s) as i32 - cp_w, ty - 2, cp_w, (26.0 * s) as i32),
        if st.copied_ip_feedback { "已复制地址" } else { "复制地址" },
        PillTone::Subtle, s, UiAction::CopyLocalIp,
    );

    // 三列 Bento 指标卡
    let met_y = ty + (30.0 * s) as i32;
    let met_h = (58.0 * s) as i32;
    let gap = (10.0 * s) as i32;
    let mw = (row_w - gap * 2) / 3;
    let port_str = snap.listening_port.map(|p| p.to_string()).unwrap_or_else(|| "未启动".into());
    let ips_str = if snap.local_ips.is_empty() {
        "无活跃局域网".into()
    } else {
        snap.local_ips.iter().map(|ip| ip.to_string()).collect::<Vec<_>>().join(" · ")
    };
    let metrics = [
        ("本机名称", snap.local_device_name.as_str(), FontKind::BodyBold),
        ("TCP 监听端口", port_str.as_str(), FontKind::Mono),
        ("局域网 IPv4 地址", ips_str.as_str(), FontKind::Mono),
    ];
    for (idx, (k, v, fk)) in metrics.iter().enumerate() {
        let mx = lx + (idx as i32) * (mw + gap);
        canvas.fill_rrect(mx as f32, met_y as f32, mw as f32, met_h as f32, 10.0 * s, BG_CARD_ALT, 1.0);
        canvas.stroke_rrect(mx as f32, met_y as f32, mw as f32, met_h as f32, 10.0 * s, 0.8, 0xFFFFFF, 0.08);
        texts.push(TextCmd {
            text: (*k).into(),
            rect: make_rect(mx + (12.0 * s) as i32, met_y + (8.0 * s) as i32, mw - 24, (16.0 * s) as i32),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Small,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
        texts.push(TextCmd {
            text: (*v).into(),
            rect: make_rect(mx + (12.0 * s) as i32, met_y + (26.0 * s) as i32, mw - 24, (22.0 * s) as i32),
            color_rgb: TEXT_PRIMARY,
            font_kind: *fk,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        });
    }

    // 系统级输入服务卡片（解决 UAC 弹窗、管理员窗口及锁屏鼠标控制）
    let card_gap = (8.0 * s) as i32;
    let svc_y = y + card1_h + card_gap;
    let svc_h = (98.0 * s) as i32;
    canvas.fill_rrect(x as f32, svc_y as f32, w as f32, svc_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, svc_y as f32, w as f32, svc_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let sy = svc_y + (12.0 * s) as i32;
    texts.push(TextCmd {
        text: "系统级输入服务（UAC / 管理员窗口 / 锁屏控制）".into(),
        rect: make_rect(lx, sy, row_w - (250.0 * s) as i32, (20.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::BodyBold,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let (svc_dot_color, svc_status_text) = if snap.input_service_busy {
        (COLOR_ORANGE, "状态：正在等待管理员授权并配置…")
    } else {
        match snap.input_service_state {
            ServiceInstallState::RunningAndConnected => (COLOR_GREEN, "状态：已启用（SYSTEM 代理已连接）"),
            ServiceInstallState::RunningNotConnected => (COLOR_ORANGE, "状态：服务运行中，管道待重连"),
            ServiceInstallState::InstalledStopped => (COLOR_ORANGE, "状态：已安装但未启动"),
            ServiceInstallState::NotInstalled => (TEXT_MUTED, "状态：未安装（普通权限模式）"),
        }
    };
    let status_w = (232.0 * s) as i32;
    canvas.fill_circle(
        (x + w - (16.0 * s) as i32 - status_w) as f32,
        sy as f32 + 10.0 * s,
        4.0 * s,
        svc_dot_color,
        0.95,
    );
    texts.push(TextCmd {
        text: svc_status_text.into(),
        rect: make_rect(
            x + w - (16.0 * s) as i32 - status_w + (10.0 * s) as i32,
            sy,
            status_w - (10.0 * s) as i32,
            (20.0 * s) as i32,
        ),
        color_rgb: svc_dot_color,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let (sub_text, sub_color) = match &snap.input_service_notice {
        Some((true, msg)) => (msg.as_str(), COLOR_RED),
        Some((false, msg)) if snap.input_service_busy => (msg.as_str(), COLOR_ORANGE),
        Some((false, msg)) => (msg.as_str(), COLOR_GREEN),
        None => (
            "将服务安装至 Program Files 并以 LocalSystem 权限注入输入，解决 UAC 安全桌面及提权弹窗下鼠标失效问题。",
            TEXT_SECONDARY,
        ),
    };
    texts.push(TextCmd {
        text: sub_text.into(),
        rect: make_rect(lx, sy + (22.0 * s) as i32, row_w, (18.0 * s) as i32),
        color_rgb: sub_color,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let svc_btn_y = sy + (46.0 * s) as i32;
    let svc_btn_h = (28.0 * s) as i32;
    if snap.input_service_busy {
        texts.push(TextCmd {
            text: "请在弹出的 UAC 对话框中确认授权，操作完成后将自动连接…".into(),
            rect: make_rect(lx, svc_btn_y, row_w, svc_btn_h),
            color_rgb: COLOR_ORANGE,
            font_kind: FontKind::Caption,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
    } else {
        let mut bx = lx;
        let ref_w = (90.0 * s) as i32;
        match snap.input_service_state {
            ServiceInstallState::NotInstalled => {
                let inst_w = (156.0 * s) as i32;
                draw_pill_button(
                    canvas, texts, st,
                    make_rect(bx, svc_btn_y, inst_w, svc_btn_h),
                    "安装系统输入服务", PillTone::Accent, s, UiAction::InstallInputService,
                );
                bx += inst_w + (10.0 * s) as i32;
            }
            ServiceInstallState::InstalledStopped | ServiceInstallState::RunningNotConnected => {
                let start_w = (140.0 * s) as i32;
                draw_pill_button(
                    canvas, texts, st,
                    make_rect(bx, svc_btn_y, start_w, svc_btn_h),
                    "启动 / 修复服务", PillTone::Accent, s, UiAction::InstallInputService,
                );
                bx += start_w + (10.0 * s) as i32;
            }
            ServiceInstallState::RunningAndConnected => {
                let upd_w = (146.0 * s) as i32;
                draw_pill_button(
                    canvas, texts, st,
                    make_rect(bx, svc_btn_y, upd_w, svc_btn_h),
                    "更新 / 重装服务", PillTone::Subtle, s, UiAction::InstallInputService,
                );
                bx += upd_w + (10.0 * s) as i32;
            }
        }
        draw_pill_button(
            canvas, texts, st,
            make_rect(bx, svc_btn_y, ref_w, svc_btn_h),
            "刷新状态", PillTone::Subtle, s, UiAction::RefreshInputService,
        );
        bx += ref_w + (10.0 * s) as i32;
        if snap.input_service_state != ServiceInstallState::NotInstalled {
            let uninst_w = (96.0 * s) as i32;
            draw_pill_button(
                canvas, texts, st,
                make_rect(bx, svc_btn_y, uninst_w, svc_btn_h),
                "卸载服务", PillTone::DangerSubtle, s, UiAction::UninstallInputService,
            );
        }
    }

    // 诊断日志与性能排查卡片
    let diag_y = svc_y + svc_h + card_gap;
    let diag_h = (100.0 * s) as i32;
    canvas.fill_rrect(x as f32, diag_y as f32, w as f32, diag_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, diag_y as f32, w as f32, diag_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let dy = diag_y + (10.0 * s) as i32;
    draw_toggle_row(
        canvas,
        texts,
        st,
        lx,
        dy,
        row_w,
        s,
        "启用诊断日志记录（默认关闭 · 按天自动清理）",
        "排查从机卡顿或断连时开启，每 60 秒记录轻量性能摘要，自动清理 24 小时前旧日志（不记按键与剪贴板内容）",
        snap.diagnostic_logging_enabled,
        UiAction::ToggleDiagnosticLog,
    );

    let btn_y = dy + (46.0 * s) as i32;
    let btn_h = (28.0 * s) as i32;
    let exp_w = (154.0 * s) as i32;
    let dir_w = (112.0 * s) as i32;
    draw_pill_button(
        canvas,
        texts,
        st,
        make_rect(lx, btn_y, exp_w, btn_h),
        "导出诊断日志 (.zip)",
        PillTone::Accent,
        s,
        UiAction::ExportLogs,
    );
    draw_pill_button(
        canvas,
        texts,
        st,
        make_rect(lx + exp_w + (10.0 * s) as i32, btn_y, dir_w, btn_h),
        "打开日志目录",
        PillTone::Subtle,
        s,
        UiAction::OpenLogDir,
    );
    texts.push(TextCmd {
        text: if snap.diagnostic_logging_enabled {
            "状态：记录中（每天自动清理）".into()
        } else {
            "状态：已关闭（零后台开销）".into()
        },
        rect: make_rect(
            lx + exp_w + dir_w + (24.0 * s) as i32,
            btn_y,
            row_w - exp_w - dir_w - (24.0 * s) as i32,
            btn_h,
        ),
        color_rgb: if snap.diagnostic_logging_enabled {
            COLOR_GREEN
        } else {
            TEXT_SECONDARY
        },
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    // 已信任设备列表卡
    let card2_y = diag_y + diag_h + card_gap;
    let card2_h = (h - card1_h - svc_h - diag_h - card_gap * 3).max((130.0 * s) as i32);
    canvas.fill_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, BG_CARD, 1.0);
    canvas.stroke_rrect(x as f32, card2_y as f32, w as f32, card2_h as f32, 14.0 * s, 0.9, 0xFFFFFF, 0.085);

    let mut cy = card2_y + (14.0 * s) as i32;
    texts.push(TextCmd {
        text: "已信任设备列表（Curve25519 + Ed25519 公钥指纹免确认重连）".into(),
        rect: make_rect(lx, cy, row_w, (22.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Section,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    cy += (34.0 * s) as i32;

    if snap.trusted_peers.is_empty() {
        canvas.fill_rrect(lx as f32, cy as f32, row_w as f32, 46.0 * s, 10.0 * s, 0xFFFFFF, 0.03);
        texts.push(TextCmd {
            text: "暂无已信任设备。首次配对通过 6 位安全确认码后会自动保存公钥指纹。".into(),
            rect: make_rect(lx + 14, cy, row_w - 28, (46.0 * s) as i32),
            color_rgb: TEXT_SECONDARY,
            font_kind: FontKind::Caption,
            flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        });
    } else {
        let max_y = card2_y + card2_h - (12.0 * s) as i32;
        let row_h = (48.0 * s) as i32;
        let max_scroll = snap.trusted_peers.len().saturating_sub(1) as i32;
        st.trusted_scroll = st.trusted_scroll.clamp(0, max_scroll);
        for peer in snap.trusted_peers.iter().skip(st.trusted_scroll as usize) {
            if cy + row_h > max_y {
                break;
            }
            canvas.fill_rrect(lx as f32, cy as f32, row_w as f32, row_h as f32, 10.0 * s, BG_CARD_ALT, 1.0);
            canvas.stroke_rrect(lx as f32, cy as f32, row_w as f32, row_h as f32, 10.0 * s, 0.8, 0xFFFFFF, 0.08);
            canvas.fill_circle(lx as f32 + 18.0 * s, cy as f32 + row_h as f32 * 0.5, 4.5 * s, COLOR_GREEN, 0.9);
            texts.push(TextCmd {
                text: peer.device_name.clone(),
                rect: make_rect(lx + (34.0 * s) as i32, cy + (6.0 * s) as i32, row_w - (160.0 * s) as i32, (18.0 * s) as i32),
                color_rgb: TEXT_PRIMARY,
                font_kind: FontKind::BodyBold,
                flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            });
            let short_peer_id: String = peer.device_id.chars().take(12).collect();
            texts.push(TextCmd {
                text: format!("指纹 ID: {short_peer_id}…"),
                rect: make_rect(lx + (34.0 * s) as i32, cy + (25.0 * s) as i32, row_w - (160.0 * s) as i32, (16.0 * s) as i32),
                color_rgb: TEXT_SECONDARY,
                font_kind: FontKind::Mono,
                flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
            });
            let rm_w = (82.0 * s) as i32;
            draw_pill_button(
                canvas, texts, st,
                make_rect(lx + row_w - rm_w - (10.0 * s) as i32, cy + (10.0 * s) as i32, rm_w, (28.0 * s) as i32),
                "取消信任", PillTone::DangerSubtle, s, UiAction::RemoveTrusted(peer.device_id.clone()),
            );
            cy += row_h + (8.0 * s) as i32;
        }
    }
}

// MARK: - 通用 UI 控件绘制辅助

#[derive(Clone, Copy)]
enum PillTone {
    Accent,
    Orange,
    Subtle,
    DangerSubtle,
}

#[allow(clippy::too_many_arguments)]
fn draw_pill_button(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    rect: RECT,
    label: &str,
    tone: PillTone,
    s: f32,
    action: UiAction,
) {
    let w = (rect.right - rect.left) as f32;
    let h = (rect.bottom - rect.top) as f32;
    let hov = pt_in_rect(&rect, st.hover_x, st.hover_y);
    let r = 8.5 * s;

    let (bg_rgb, bg_a, bd_rgb, bd_a, txt_rgb) = match tone {
        PillTone::Accent => (
            if hov { ACCENT_BLUE_HOVER } else { ACCENT_BLUE },
            1.0,
            0xFFFFFF,
            0.22,
            0xFFFFFF,
        ),
        PillTone::Orange => (COLOR_ORANGE, if hov { 1.0 } else { 0.90 }, 0xFFFFFF, 0.22, 0xFFFFFF),
        PillTone::Subtle => (
            0xFFFFFF,
            if hov { 0.13 } else { 0.07 },
            0xFFFFFF,
            if hov { 0.22 } else { 0.11 },
            TEXT_PRIMARY,
        ),
        PillTone::DangerSubtle => (
            if hov { COLOR_RED } else { 0xFFFFFF },
            if hov { 0.20 } else { 0.06 },
            if hov { COLOR_RED } else { 0xFFFFFF },
            if hov { 0.45 } else { 0.10 },
            if hov { COLOR_RED } else { TEXT_SECONDARY },
        ),
    };
    canvas.fill_rrect(rect.left as f32, rect.top as f32, w, h, r, bg_rgb, bg_a);
    canvas.stroke_rrect(rect.left as f32, rect.top as f32, w, h, r, 0.85, bd_rgb, bd_a);
    texts.push(TextCmd {
        text: label.to_string(),
        rect,
        color_rgb: txt_rgb,
        font_kind: FontKind::Small,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    st.hits.push(HitRegion {
        rect,
        action,
        cursor: CursorKind::Hand,
    });
}

#[allow(clippy::too_many_arguments)]
fn draw_text_input(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    rect: RECT,
    value: &str,
    placeholder: &str,
    focused: bool,
    centered: bool,
    s: f32,
    action: UiAction,
) {
    let w = (rect.right - rect.left) as f32;
    let h = (rect.bottom - rect.top) as f32;
    canvas.fill_rrect(rect.left as f32, rect.top as f32, w, h, 8.0 * s, BG_INPUT, 1.0);
    canvas.stroke_rrect(
        rect.left as f32,
        rect.top as f32,
        w,
        h,
        8.0 * s,
        if focused { 1.3 } else { 0.85 },
        if focused { ACCENT_BLUE } else { 0xFFFFFF },
        if focused { 0.85 } else { 0.13 },
    );
    let is_placeholder = value.is_empty() && !focused;
    let shown = if is_placeholder {
        placeholder.to_string()
    } else if focused {
        format!("{value}|")
    } else {
        value.to_string()
    };
    let align = if centered { DT_CENTER } else { DT_LEFT };
    texts.push(TextCmd {
        text: shown,
        rect: make_rect(rect.left + (9.0 * s) as i32, rect.top, (w as i32) - (18.0 * s) as i32, h as i32),
        color_rgb: if is_placeholder { TEXT_MUTED } else { TEXT_PRIMARY },
        font_kind: if is_placeholder { FontKind::Caption } else { FontKind::Mono },
        flags: align | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });
    st.hits.push(HitRegion {
        rect,
        action,
        cursor: CursorKind::IBeam,
    });
}

#[allow(clippy::too_many_arguments)]
fn draw_toggle_row(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    x: i32,
    y: i32,
    w: i32,
    s: f32,
    title: &str,
    subtitle: &str,
    is_on: bool,
    action: UiAction,
) {
    let sw_w = (36.0 * s) as i32;
    let sw_h = (20.0 * s) as i32;
    let sw_x = x + w - sw_w;
    let sw_y = y + (8.0 * s) as i32;
    let hit_r = make_rect(x, y, w, (38.0 * s) as i32);
    let hov = pt_in_rect(&hit_r, st.hover_x, st.hover_y);

    texts.push(TextCmd {
        text: title.to_string(),
        rect: make_rect(x, y, w - sw_w - (14.0 * s) as i32, (20.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::BodyBold,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });
    texts.push(TextCmd {
        text: subtitle.to_string(),
        rect: make_rect(x, y + (20.0 * s) as i32, w - sw_w - (14.0 * s) as i32, (16.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    canvas.draw_toggle_switch(sw_x as f32, sw_y as f32, s, is_on, hov);
    st.hits.push(HitRegion {
        rect: make_rect(sw_x - 6, sw_y - 6, sw_w + 12, sw_h + 12),
        action,
        cursor: CursorKind::Hand,
    });
}

#[allow(clippy::too_many_arguments)]
fn draw_keycap_setting_row(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    x: i32,
    y: i32,
    w: i32,
    s: f32,
    title: &str,
    subtitle: &str,
    keycap: &str,
) {
    let kw = (138.0 * s) as i32;
    let kh = (26.0 * s) as i32;
    let kx = x + w - kw;
    let ky = y + (5.0 * s) as i32;
    texts.push(TextCmd {
        text: title.to_string(),
        rect: make_rect(x, y, w - kw - (14.0 * s) as i32, (20.0 * s) as i32),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::BodyBold,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
    texts.push(TextCmd {
        text: subtitle.to_string(),
        rect: make_rect(x, y + (20.0 * s) as i32, w - kw - (14.0 * s) as i32, (16.0 * s) as i32),
        color_rgb: TEXT_SECONDARY,
        font_kind: FontKind::Caption,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });
    canvas.fill_rrect(kx as f32, ky as f32, kw as f32, kh as f32, 7.0 * s, 0xFFFFFF, 0.08);
    canvas.stroke_rrect(kx as f32, ky as f32, kw as f32, kh as f32, 7.0 * s, 0.8, 0xFFFFFF, 0.14);
    texts.push(TextCmd {
        text: keycap.to_string(),
        rect: make_rect(kx, ky, kw, kh),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Mono,
        flags: DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
    });
}

#[allow(clippy::too_many_arguments)]
fn draw_path_bar(
    canvas: &mut PixelCanvas,
    texts: &mut Vec<TextCmd>,
    st: &mut GuiState,
    x: i32,
    y: i32,
    w: i32,
    s: f32,
    path_str: &str,
    act_open: UiAction,
    act_reset: UiAction,
    act_change: UiAction,
) {
    let bh = (30.0 * s) as i32;
    let b3_w = (88.0 * s) as i32;
    let b2_w = (76.0 * s) as i32;
    let b1_w = (76.0 * s) as i32;
    let gap = (8.0 * s) as i32;
    let path_w = (w - b1_w - b2_w - b3_w - gap * 3).max(120);

    canvas.fill_rrect(x as f32, y as f32, path_w as f32, bh as f32, 8.0 * s, BG_INPUT, 1.0);
    canvas.stroke_rrect(x as f32, y as f32, path_w as f32, bh as f32, 8.0 * s, 0.8, 0xFFFFFF, 0.10);
    texts.push(TextCmd {
        text: path_str.to_string(),
        rect: make_rect(x + (10.0 * s) as i32, y, path_w - (20.0 * s) as i32, bh),
        color_rgb: TEXT_PRIMARY,
        font_kind: FontKind::Mono,
        flags: DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
    });

    let mut bx = x + path_w + gap;
    draw_pill_button(canvas, texts, st, make_rect(bx, y, b1_w, bh), "打开目录", PillTone::Subtle, s, act_open);
    bx += b1_w + gap;
    draw_pill_button(canvas, texts, st, make_rect(bx, y, b2_w, bh), "恢复默认", PillTone::Subtle, s, act_reset);
    bx += b2_w + gap;
    draw_pill_button(canvas, texts, st, make_rect(bx, y, b3_w, bh), "更改目录…", PillTone::Accent, s, act_change);
}

// MARK: - 状态与几何辅助

fn header_status_info(snap: &UiSnapshot) -> (BrandEmblemMode, u32, String, String) {
    match &snap.kvm_role {
        KvmRole::ControllingPeer(name) => (
            BrandEmblemMode::ControllingPeer,
            ACCENT_BLUE,
            format!("正在控制 {name}"),
            "当前键盘与鼠标已无缝切换至对端电脑，按 Ctrl+Alt+Esc 可随时强制切回本机".into(),
        ),
        KvmRole::ControlledByPeer(name) => (
            BrandEmblemMode::ControlledByPeer,
            COLOR_PURPLE,
            format!("正被 {name} 控制"),
            "远端键鼠操控本机中；按 F1 或 Ctrl+Alt+A 可在本机直接截图".into(),
        ),
        KvmRole::Idle => match &snap.session_state {
            NetworkSessionState::Connected { remote_name, remote_platform, .. } => (
                BrandEmblemMode::Connected,
                COLOR_GREEN,
                format!("已连接：{} ({})", remote_name, remote_platform.display_name()),
                format!(
                    "拖动下方显示器摆好位置后，把鼠标滑向{}边缘即可丝滑跨屏并自动互通剪贴板",
                    snap.edge_towards_peer.display_name()
                ),
            ),
            NetworkSessionState::Connecting { target_name } => (
                BrandEmblemMode::Connecting,
                COLOR_ORANGE,
                format!("连接中：{target_name}"),
                "正在交换 Curve25519 会话密钥与 Ed25519 身份指纹…".into(),
            ),
            NetworkSessionState::AwaitingPairing { remote_name, .. } => (
                BrandEmblemMode::Connecting,
                COLOR_ORANGE,
                format!("等待配对：{remote_name}"),
                "请核对下方 6 位安全配对码一致后点击「确认配对并记住」".into(),
            ),
            NetworkSessionState::Error(err) => (
                BrandEmblemMode::Error,
                COLOR_RED,
                "连接异常".into(),
                err.clone(),
            ),
            NetworkSessionState::Idle => (
                BrandEmblemMode::Disconnected,
                TEXT_SECONDARY,
                "等待连接".into(),
                "点击下方局域网设备一键连入，或直接拖入上方 5×3 网格设定左右/上下跨屏位置".into(),
            ),
        },
    }
}

fn current_peer_summary(snap: &UiSnapshot) -> (String, bool) {
    match &snap.session_state {
        NetworkSessionState::Connected { remote_name, remote_platform, .. }
        | NetworkSessionState::AwaitingPairing { remote_name, remote_platform, .. } => {
            (remote_name.clone(), *remote_platform == PeerPlatform::Windows)
        }
        _ => {
            if let Some(first) = snap.discovered_peers.first() {
                (first.device_name.clone(), first.platform == PeerPlatform::Windows)
            } else {
                ("对端电脑".into(), false)
            }
        }
    }
}

fn edge_to_cell(edge: ScreenEdge) -> (usize, usize) {
    match edge {
        ScreenEdge::Left => (1, 1),
        ScreenEdge::Right => (3, 1),
        ScreenEdge::Top => (2, 0),
        ScreenEdge::Bottom => (2, 2),
    }
}

fn edge_for_drop_point(cells: &[GridCellRect], x: i32, y: i32) -> Option<ScreenEdge> {
    for c in cells {
        if pt_in_rect(&c.rect, x, y) {
            if c.col == 2 && c.row == 1 {
                return None;
            }
            let dx = c.col as i32 - 2;
            let dy = c.row as i32 - 1;
            if dx.abs() >= dy.abs() {
                return Some(if dx < 0 { ScreenEdge::Left } else { ScreenEdge::Right });
            } else {
                return Some(if dy < 0 { ScreenEdge::Top } else { ScreenEdge::Bottom });
            }
        }
    }
    None
}

fn edge_for_raw_pos(x0: i32, y0: i32, cw: i32, ch: i32, gap: i32, x: i32, y: i32) -> Option<ScreenEdge> {
    if x < x0 || y < y0 {
        return None;
    }
    let col = ((x - x0) / (cw + gap).max(1)) as usize;
    let row = ((y - y0) / (ch + gap).max(1)) as usize;
    if col >= 5 || row >= 3 || (col == 2 && row == 1) {
        return None;
    }
    let dx = col as i32 - 2;
    let dy = row as i32 - 1;
    if dx.abs() >= dy.abs() {
        Some(if dx < 0 { ScreenEdge::Left } else { ScreenEdge::Right })
    } else {
        Some(if dy < 0 { ScreenEdge::Top } else { ScreenEdge::Bottom })
    }
}

fn hit_action_at(hits: &[HitRegion], x: i32, y: i32) -> Option<UiAction> {
    for h in hits.iter().rev() {
        if pt_in_rect(&h.rect, x, y) {
            return Some(h.action.clone());
        }
    }
    None
}

fn current_cursor_kind(st: &GuiState) -> CursorKind {
    for h in st.hits.iter().rev() {
        if pt_in_rect(&h.rect, st.hover_x, st.hover_y) {
            return h.cursor;
        }
    }
    if let Some(pr) = st.peer_card_rect {
        if pt_in_rect(&pr, st.hover_x, st.hover_y) {
            return CursorKind::Hand;
        }
    }
    for (r, _, _, _, _) in &st.discovered_drag_rects {
        if pt_in_rect(r, st.hover_x, st.hover_y) {
            return CursorKind::Hand;
        }
    }
    CursorKind::Arrow
}

fn scale_of(st: &GuiState) -> f32 {
    (st.dpi as f32 / 96.0).max(1.0)
}

fn make_rect(x: i32, y: i32, w: i32, h: i32) -> RECT {
    RECT {
        left: x,
        top: y,
        right: x + w,
        bottom: y + h,
    }
}

fn pt_in_rect(r: &RECT, x: i32, y: i32) -> bool {
    x >= r.left && x <= r.right && y >= r.top && y <= r.bottom
}

fn rgb_to_colorref(rgb: u32) -> u32 {
    let r = (rgb >> 16) & 0xFF;
    let g = (rgb >> 8) & 0xFF;
    let b = rgb & 0xFF;
    (b << 16) | (g << 8) | r
}

unsafe fn read_clipboard_text_simple(hwnd: HWND) -> Option<String> {
    if OpenClipboard(hwnd) == 0 {
        return None;
    }
    let h = GetClipboardData(CF_UNICODETEXT as u32);
    let out = if !h.is_null() {
        let ptr = GlobalLock(h as _) as *const u16;
        if !ptr.is_null() {
            let max_u16 = GlobalSize(h as _) / 2;
            let slice = std::slice::from_raw_parts(ptr, max_u16);
            let nul = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
            let s = String::from_utf16_lossy(&slice[..nul]);
            let _ = GlobalUnlock(h as _);
            Some(s)
        } else {
            None
        }
    } else {
        None
    };
    let _ = CloseClipboard();
    out
}

// MARK: - 系统托盘、文件对话框与截图触发

unsafe fn export_logs_and_reveal(hwnd: HWND, coord: &Arc<WinCoordinator>) {
    if let Ok(zip_path) = coord.export_diagnostic_logs() {
        let op = to_w("open");
        let app = to_w("explorer.exe");
        let args = to_w(&format!("/select,\"{}\"", zip_path.to_string_lossy()));
        ShellExecuteW(
            hwnd,
            op.as_ptr(),
            app.as_ptr(),
            args.as_ptr(),
            std::ptr::null(),
            SW_SHOW,
        );
    }
}

unsafe fn show_tray_menu(hwnd: HWND) {
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return;
    }
    let diag_on = get_coord()
        .map(|c| c.snapshot().diagnostic_logging_enabled)
        .unwrap_or(false);
    let s1 = to_w("打开 MagicKVM 主控制台");
    let s_snip = to_w("区域截图标注 (Ctrl+Alt+A)");
    let s_pins = to_w("关闭全部贴图");
    let s2 = to_w("切回本机控制 (Ctrl+Alt+Esc)");
    let s_log_toggle = to_w(if diag_on { "关闭诊断日志" } else { "开启诊断日志" });
    let s_log_export = to_w("导出诊断日志 (.zip)...");
    let s3 = to_w("退出 MagicKVM");
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_SHOW as usize, s1.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_SNIP as usize, s_snip.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_CLOSE_PINS as usize, s_pins.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_RETURN as usize, s2.as_ptr());
    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_TOGGLE_LOG as usize, s_log_toggle.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_EXPORT_LOGS as usize, s_log_export.as_ptr());
    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_EXIT as usize, s3.as_ptr());

    let mut pt = POINT { x: 0, y: 0 };
    let _ = GetCursorPos(&mut pt);
    let _ = SetForegroundWindow(hwnd);
    let _ = TrackPopupMenu(menu, TPM_LEFTALIGN | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, std::ptr::null());
    let _ = DestroyMenu(menu);
}

unsafe fn add_tray_icon(hwnd: HWND) {
    let hmod = GetModuleHandleW(std::ptr::null());
    let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
    nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ICON_ID;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = WM_TRAY_ICON;
    nid.hIcon = load_app_icon(hmod);
    let tip = to_w(&format!("MagicKVM {APP_VERSION_TAG} — 多设备跨屏控制 · 截图标注 · 文件直传"));
    let len = tip.len().min(nid.szTip.len().saturating_sub(1));
    nid.szTip[..len].copy_from_slice(&tip[..len]);
    nid.szTip[len] = 0;
    let _ = Shell_NotifyIconW(NIM_ADD, &nid);
}

unsafe fn load_app_icon(
    hmod: windows_sys::Win32::Foundation::HMODULE,
) -> windows_sys::Win32::UI::WindowsAndMessaging::HICON {
    let embedded = LoadIconW(hmod, 1usize as *const u16);
    if !embedded.is_null() {
        embedded
    } else {
        LoadIconW(std::ptr::null_mut(), IDI_APPLICATION)
    }
}

unsafe fn remove_tray_icon(hwnd: HWND) {
    let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
    nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ICON_ID;
    let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
}

#[repr(C)]
struct OpenFileNameW {
    l_struct_size: u32,
    hwnd_owner: HWND,
    h_instance: *mut c_void,
    lpstr_filter: *const u16,
    lpstr_custom_filter: *mut u16,
    n_max_cust_filter: u32,
    n_filter_index: u32,
    lpstr_file: *mut u16,
    n_max_file: u32,
    lpstr_file_title: *mut u16,
    n_max_file_title: u32,
    lpstr_initial_dir: *const u16,
    lpstr_title: *const u16,
    flags: u32,
    n_file_offset: u16,
    n_file_extension: u16,
    lpstr_def_ext: *const u16,
    l_cust_data: isize,
    lpfn_hook: *const c_void,
    lp_template_name: *const u16,
    pv_reserved: *mut c_void,
    dw_reserved: u32,
    flags_ex: u32,
}

#[link(name = "comdlg32")]
extern "system" {
    fn GetOpenFileNameW(ofn: *mut OpenFileNameW) -> BOOL;
}

unsafe fn pick_files_dialog(hwnd: HWND) -> Vec<PathBuf> {
    const OFN_ALLOWMULTISELECT: u32 = 0x0000_0200;
    const OFN_EXPLORER: u32 = 0x0008_0000;
    const OFN_FILEMUSTEXIST: u32 = 0x0000_1000;
    const OFN_NOCHANGEDIR: u32 = 0x0000_0008;

    let mut buf = vec![0u16; 32768];
    let title = to_w("选择要发送的文件（支持多选）");
    let filter = to_w("所有文件 (*.*)\0*.*\0");
    let mut ofn: OpenFileNameW = std::mem::zeroed();
    ofn.l_struct_size = std::mem::size_of::<OpenFileNameW>() as u32;
    ofn.hwnd_owner = hwnd;
    ofn.lpstr_filter = filter.as_ptr();
    ofn.lpstr_file = buf.as_mut_ptr();
    ofn.n_max_file = buf.len() as u32;
    ofn.lpstr_title = title.as_ptr();
    ofn.flags = OFN_ALLOWMULTISELECT | OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR;

    if GetOpenFileNameW(&mut ofn) == 0 {
        return Vec::new();
    }

    let mut parts: Vec<String> = Vec::new();
    let mut start = 0usize;
    while start < buf.len() {
        let Some(end_rel) = buf[start..].iter().position(|&c| c == 0) else {
            break;
        };
        if end_rel == 0 {
            break;
        }
        parts.push(String::from_utf16_lossy(&buf[start..start + end_rel]));
        start += end_rel + 1;
    }

    if parts.is_empty() {
        Vec::new()
    } else if parts.len() == 1 {
        vec![PathBuf::from(&parts[0])]
    } else {
        let dir = PathBuf::from(&parts[0]);
        parts[1..].iter().map(|name| dir.join(name)).collect()
    }
}

unsafe fn pick_folder_dialog(hwnd: HWND, title: &str) -> Option<PathBuf> {
    let wtitle = to_w(title);
    let mut bi: BROWSEINFOW = std::mem::zeroed();
    bi.hwndOwner = hwnd;
    bi.lpszTitle = wtitle.as_ptr();
    bi.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;
    let pidl = SHBrowseForFolderW(&mut bi);
    if pidl.is_null() {
        return None;
    }
    let mut buf = vec![0u16; 1024];
    let ok = SHGetPathFromIDListW(pidl, buf.as_mut_ptr());
    windows_sys::Win32::System::Com::CoTaskMemFree(pidl as _);
    if ok == 0 {
        return None;
    }
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    Some(PathBuf::from(String::from_utf16_lossy(&buf[..end])))
}

fn to_w(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = KB * 1024.0;
    const GB: f64 = MB * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.2} MB", b / MB)
    } else if b >= KB {
        format!("{:.1} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

fn trigger_snip_from_ui(hwnd: HWND, hide_main: bool) {
    let ctx = {
        let Some(cell) = GUI_STATE.get() else { return };
        let guard = cell.lock().unwrap();
        guard.as_ref().map(|st| {
            // 每次截图前刷新最新物理虚拟桌面边界，杜绝高分屏分辨率错配发虚
            st.coord.display.refresh();
            (
                st.coord.display.virtual_bounds(),
                st.coord.make_snip_callbacks(),
            )
        })
    };
    let Some((bounds, cbs)) = ctx else { return };

    unsafe {
        let was_visible = hide_main && IsWindowVisible(hwnd) != 0;
        if was_visible {
            let _ = ShowWindow(hwnd, SW_HIDE);
            let _ = UpdateWindow(hwnd);
        }
        snipaste::start_snip_overlay(bounds, cbs);
        if was_visible {
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        }
    }
}

fn show_error_box(msg: &str) {
    let title = to_w("MagicKVM");
    let text = to_w(msg);
    unsafe {
        windows_sys::Win32::UI::WindowsAndMessaging::MessageBoxW(
            std::ptr::null_mut(),
            text.as_ptr(),
            title.as_ptr(),
            0x10,
        );
    }
}
