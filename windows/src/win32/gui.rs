use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    CreateFontW, DeleteObject, GetStockObject, UpdateWindow, HFONT, WHITE_BRUSH,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Ole::OleInitialize;
use windows_sys::Win32::UI::Controls::{
    InitCommonControlsEx, ICC_PROGRESS_CLASS, ICC_STANDARD_CLASSES, INITCOMMONCONTROLSEX,
    PBM_SETPOS, PBM_SETRANGE32, PROGRESS_CLASSW,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    EnableWindow, RegisterHotKey, UnregisterHotKey, MOD_ALT, MOD_CONTROL,
};
use windows_sys::Win32::UI::Shell::{
    DragAcceptFiles, DragFinish, DragQueryFileW, SHBrowseForFolderW, SHGetPathFromIDListW,
    ShellExecuteW, Shell_NotifyIconW, BIF_NEWDIALOGSTYLE, BIF_RETURNONLYFSDIRS, BROWSEINFOW,
    HDROP, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
    DispatchMessageW, GetCursorPos, GetMessageW, GetWindowTextLengthW,
    GetWindowTextW, LoadCursorW, LoadIconW, PostQuitMessage, RegisterClassW, SendMessageW,
    SetForegroundWindow, SetWindowTextW, ShowWindow, TrackPopupMenu, TranslateMessage, BM_GETCHECK,
    BM_SETCHECK, BS_AUTOCHECKBOX, BS_GROUPBOX, BS_PUSHBUTTON, CB_ADDSTRING, CB_GETCURSEL,
    CB_RESETCONTENT, CB_SETCURSEL, CBS_DROPDOWNLIST, ES_AUTOHSCROLL, IDC_ARROW, IDI_APPLICATION,
    LB_ADDSTRING, LB_GETCURSEL, LB_RESETCONTENT, LBS_NOTIFY, MF_SEPARATOR, MF_STRING, MSG,
    SW_HIDE, SW_RESTORE, SW_SHOW, TPM_BOTTOMALIGN, TPM_LEFTALIGN, WM_APP, WM_CLOSE, WM_COMMAND,
    WM_CREATE, WM_DESTROY, WM_DISPLAYCHANGE, WM_DROPFILES, WM_HOTKEY, WM_LBUTTONDBLCLK,
    WM_RBUTTONUP, WM_SETFONT, WNDCLASSW, WS_BORDER, WS_CAPTION, WS_CHILD, WS_CLIPCHILDREN,
    WS_MAXIMIZEBOX, WS_MINIMIZEBOX, WS_OVERLAPPED, WS_SYSMENU, WS_TABSTOP, WS_VISIBLE, WS_VSCROLL,
};

use crate::peer::NetworkSessionState;
use crate::protocol::ScreenEdge;
use crate::transfer::{TransferDirection, TransferStatus};
use crate::win32::drop_overlay::EdgeDropOverlay;
use crate::win32::{
    snipaste, KvmRole, UiSnapshot, WinCoordinator, WM_APP_EDGE_DROP_HIDE, WM_APP_EDGE_DROP_SHOW,
    WM_APP_SHOW_REMOTE_PIN, WM_APP_STATE_CHANGED, WM_APP_TRIGGER_SNIP,
};

const WM_TRAY_ICON: u32 = WM_APP + 200;
const TRAY_ICON_ID: u32 = 1001;
const ID_HK_SNIP_CAA: i32 = 1;
const ID_HK_SNIP_F1: i32 = 2;

// 控件 ID
const ID_BTN_REFRESH_NET: i32 = 101;
const ID_BTN_CONNECT_PEER: i32 = 102;
const ID_BTN_CONNECT_MANUAL: i32 = 103;
const ID_BTN_DISCONNECT: i32 = 104;
const ID_BTN_PAIR_ACCEPT: i32 = 105;
const ID_BTN_PAIR_REJECT: i32 = 106;
const ID_BTN_REMOVE_TRUST: i32 = 107;
const ID_BTN_EDGE_LEFT: i32 = 108;
const ID_BTN_EDGE_RIGHT: i32 = 109;
const ID_BTN_EDGE_TOP: i32 = 110;
const ID_BTN_EDGE_BOTTOM: i32 = 111;
const ID_CHK_EDGE_DROP: i32 = 112;
const ID_CHK_CLIPBOARD: i32 = 113;
const ID_CHK_SMART_KEYS: i32 = 114;
const ID_BTN_SYNC_CLIPBOARD: i32 = 115;
const ID_BTN_CHANGE_DIR: i32 = 116;
const ID_BTN_OPEN_DIR: i32 = 117;
const ID_BTN_SEND_FILE: i32 = 118;
const ID_BTN_SEND_FOLDER: i32 = 119;
const ID_BTN_CLEAR_TRANSFERS: i32 = 120;
const ID_BTN_RETURN_LOCAL: i32 = 121;
const ID_BTN_COPY_IP: i32 = 122;
const ID_BTN_SNIP: i32 = 123;
const ID_BTN_CLOSE_PINS: i32 = 124;
const ID_CHK_F1_SNIP: i32 = 125;
const ID_CHK_AUTO_PIN_REMOTE: i32 = 126;
const ID_LIST_DISCOVERED: i32 = 201;
const ID_EDIT_IP: i32 = 202;
const ID_EDIT_PORT: i32 = 203;
const ID_COMBO_TRUSTED: i32 = 204;
const ID_LIST_TRANSFERS: i32 = 205;
const ID_TRAY_SHOW: i32 = 901;
const ID_TRAY_SNIP: i32 = 902;
const ID_TRAY_CLOSE_PINS: i32 = 903;
const ID_TRAY_RETURN: i32 = 904;
const ID_TRAY_EXIT: i32 = 905;

struct GuiState {
    coord: Arc<WinCoordinator>,
    overlay: EdgeDropOverlay,
    font: HFONT,
    font_bold: HFONT,
    lbl_status: HWND,
    btn_return_local: HWND,
    btn_disconnect: HWND,
    lbl_local_info: HWND,
    btn_copy_ip: HWND,
    list_discovered: HWND,
    btn_connect_peer: HWND,
    edit_ip: HWND,
    edit_port: HWND,
    lbl_pairing: HWND,
    btn_pair_accept: HWND,
    btn_pair_reject: HWND,
    combo_trusted: HWND,
    btn_remove_trust: HWND,
    btn_edge_left: HWND,
    btn_edge_right: HWND,
    btn_edge_top: HWND,
    btn_edge_bottom: HWND,
    chk_edge_drop: HWND,
    chk_clipboard: HWND,
    chk_smart_keys: HWND,
    chk_f1_snip: HWND,
    chk_auto_pin_remote: HWND,
    btn_close_pins: HWND,
    lbl_drop_dir: HWND,
    lbl_notice: HWND,
    progress_bar: HWND,
    list_transfers: HWND,
    last_snapshot_trusted_ids: Vec<String>,
    last_first_ip: Option<String>,
    f1_hotkey_registered: bool,
}

unsafe impl Send for GuiState {}
unsafe impl Sync for GuiState {}

static GUI_STATE: OnceLock<std::sync::Mutex<Option<GuiState>>> = OnceLock::new();

pub fn run_gui() {
    unsafe {
        let _ = OleInitialize(std::ptr::null());
        let icc = INITCOMMONCONTROLSEX {
            dwSize: std::mem::size_of::<INITCOMMONCONTROLSEX>() as u32,
            dwICC: ICC_STANDARD_CLASSES | ICC_PROGRESS_CLASS,
        };
        InitCommonControlsEx(&icc);
    }

    let coord = match WinCoordinator::create() {
        Ok(c) => c,
        Err(e) => {
            show_error_box(&format!("MagicKVM 启动失败：{e}"));
            return;
        }
    };

    let coord_drop = Arc::clone(&coord);
    let overlay = EdgeDropOverlay::create(Arc::new(move |paths| {
        coord_drop.send_files(paths);
    }));

    let hmod = unsafe { GetModuleHandleW(std::ptr::null()) };
    let cls_name = to_w("MagicKVMMainConsoleClass");
    let win_title = to_w("MagicKVM — 局域网键鼠共享 & 文件直传 (Mac / Windows)");

    unsafe {
        let wc = WNDCLASSW {
            style: 0,
            lpfnWndProc: Some(main_wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hmod,
            hIcon: load_app_icon(hmod),
            hCursor: LoadCursorW(std::ptr::null_mut(), IDC_ARROW),
            hbrBackground: GetStockObject(WHITE_BRUSH as i32),
            lpszMenuName: std::ptr::null(),
            lpszClassName: cls_name.as_ptr(),
        };
        RegisterClassW(&wc);

        let style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_CLIPCHILDREN;
        let hwnd = CreateWindowExW(
            0,
            cls_name.as_ptr(),
            win_title.as_ptr(),
            style,
            120,
            60,
            960,
            740,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            hmod,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            coord.shutdown();
            return;
        }

        DragAcceptFiles(hwnd, 1);
        let _ = RegisterHotKey(hwnd, ID_HK_SNIP_CAA, MOD_CONTROL | MOD_ALT, 0x41);

        let font = create_ui_font(-14, 400);
        let font_bold = create_ui_font(-15, 700);
        let state = build_controls(hwnd, hmod, font, font_bold, Arc::clone(&coord), overlay);

        let cell = GUI_STATE.get_or_init(|| std::sync::Mutex::new(None));
        *cell.lock().unwrap() = Some(state);

        coord.set_ui_hwnd(hwnd);
        add_tray_icon(hwnd);
        refresh_ui();

        let _ = ShowWindow(hwnd, SW_SHOW);

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        let _ = UnregisterHotKey(hwnd, ID_HK_SNIP_CAA);
        let _ = UnregisterHotKey(hwnd, ID_HK_SNIP_F1);
        remove_tray_icon(hwnd);
        coord.shutdown();
        if let Some(st) = cell.lock().unwrap().take() {
            let _ = DeleteObject(st.font as _);
            let _ = DeleteObject(st.font_bold as _);
            st.overlay.hide();
        }
    }
}

unsafe fn build_controls(
    hwnd: HWND,
    hmod: windows_sys::Win32::Foundation::HMODULE,
    font: HFONT,
    font_bold: HFONT,
    coord: Arc<WinCoordinator>,
    overlay: EdgeDropOverlay,
) -> GuiState {
    // 顶部状态栏
    let lbl_status = create_ctrl(hwnd, hmod, "STATIC", "状态：等待连接", 20, 16, 620, 26, 0, 0, font_bold);
    let btn_return_local = create_ctrl(hwnd, hmod, "BUTTON", "切回本机控制 (Ctrl+Alt+Esc)", 650, 12, 190, 32, BS_PUSHBUTTON as u32, ID_BTN_RETURN_LOCAL, font);
    let btn_disconnect = create_ctrl(hwnd, hmod, "BUTTON", "断开连接", 850, 12, 85, 32, BS_PUSHBUTTON as u32, ID_BTN_DISCONNECT, font);

    // 左侧：本机信息与设备发现
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "本机网络与发现", 18, 54, 445, 320, BS_GROUPBOX as u32, 0, font_bold);
    let lbl_local_info = create_ctrl(hwnd, hmod, "STATIC", "本机 IP 加载中…", 32, 82, 330, 44, 0, 0, font);
    let btn_copy_ip = create_ctrl(hwnd, hmod, "BUTTON", "复制IP", 372, 82, 76, 28, BS_PUSHBUTTON as u32, ID_BTN_COPY_IP, font);

    let _ = create_ctrl(hwnd, hmod, "STATIC", "局域网自动发现的 Mac / Windows：", 32, 132, 290, 22, 0, 0, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "刷新发现", 372, 128, 76, 26, BS_PUSHBUTTON as u32, ID_BTN_REFRESH_NET, font);
    let list_discovered = create_ctrl(hwnd, hmod, "LISTBOX", "", 32, 158, 330, 108, (LBS_NOTIFY as u32) | WS_BORDER | WS_VSCROLL, ID_LIST_DISCOVERED, font);
    let btn_connect_peer = create_ctrl(hwnd, hmod, "BUTTON", "连接选中", 372, 158, 76, 32, BS_PUSHBUTTON as u32, ID_BTN_CONNECT_PEER, font);

    let _ = create_ctrl(hwnd, hmod, "STATIC", "手动 IP 直连：", 32, 278, 110, 24, 0, 0, font);
    let edit_ip = create_ctrl(hwnd, hmod, "EDIT", "", 32, 304, 245, 28, WS_BORDER | (ES_AUTOHSCROLL as u32) | WS_TABSTOP, ID_EDIT_IP, font);
    let edit_port = create_ctrl(hwnd, hmod, "EDIT", "52525", 285, 304, 77, 28, WS_BORDER | (ES_AUTOHSCROLL as u32) | WS_TABSTOP, ID_EDIT_PORT, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "直连", 372, 304, 76, 28, BS_PUSHBUTTON as u32, ID_BTN_CONNECT_MANUAL, font);

    // 左下：安全配对确认 & 已信任设备
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "安全配对与信任设备", 18, 384, 445, 232, BS_GROUPBOX as u32, 0, font_bold);
    let lbl_pairing = create_ctrl(hwnd, hmod, "STATIC", "当前无待确认的配对请求。", 32, 412, 416, 44, 0, 0, font_bold);
    let btn_pair_accept = create_ctrl(hwnd, hmod, "BUTTON", "确认配对码一致并记住设备", 32, 464, 240, 32, BS_PUSHBUTTON as u32, ID_BTN_PAIR_ACCEPT, font);
    let btn_pair_reject = create_ctrl(hwnd, hmod, "BUTTON", "拒绝配对", 282, 464, 166, 32, BS_PUSHBUTTON as u32, ID_BTN_PAIR_REJECT, font);

    let _ = create_ctrl(hwnd, hmod, "STATIC", "已信任设备：", 32, 514, 100, 24, 0, 0, font);
    let combo_trusted = create_ctrl(hwnd, hmod, "COMBOBOX", "", 32, 540, 310, 120, (CBS_DROPDOWNLIST as u32) | WS_VSCROLL, ID_COMBO_TRUSTED, font);
    let btn_remove_trust = create_ctrl(hwnd, hmod, "BUTTON", "移除信任", 352, 540, 96, 28, BS_PUSHBUTTON as u32, ID_BTN_REMOVE_TRUST, font);
    let lbl_notice = create_ctrl(hwnd, hmod, "STATIC", "提示：两台电脑核对一次 6 位配对码后即可自动信任重连。", 32, 580, 416, 24, 0, 0, font);

    // 右上：屏幕方位与协作设置
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "跨屏方位、截图标注与协作设置", 478, 54, 456, 336, BS_GROUPBOX as u32, 0, font_bold);
    let _ = create_ctrl(hwnd, hmod, "STATIC", "选择对端 Mac / PC 位于本机屏幕哪一侧（自动双向同步）：", 494, 80, 424, 22, 0, 0, font);
    let btn_edge_left = create_ctrl(hwnd, hmod, "BUTTON", "放左侧", 494, 108, 96, 30, BS_PUSHBUTTON as u32, ID_BTN_EDGE_LEFT, font);
    let btn_edge_right = create_ctrl(hwnd, hmod, "BUTTON", "放右侧", 600, 108, 96, 30, BS_PUSHBUTTON as u32, ID_BTN_EDGE_RIGHT, font);
    let btn_edge_top = create_ctrl(hwnd, hmod, "BUTTON", "放上方", 706, 108, 96, 30, BS_PUSHBUTTON as u32, ID_BTN_EDGE_TOP, font);
    let btn_edge_bottom = create_ctrl(hwnd, hmod, "BUTTON", "放下方", 812, 108, 96, 30, BS_PUSHBUTTON as u32, ID_BTN_EDGE_BOTTOM, font);

    let chk_edge_drop = create_ctrl(hwnd, hmod, "BUTTON", "拖着文件靠近屏幕边缘自动弹出投送条", 494, 148, 424, 24, BS_AUTOCHECKBOX as u32, ID_CHK_EDGE_DROP, font);
    let chk_clipboard = create_ctrl(hwnd, hmod, "BUTTON", "跨屏时自动同步剪贴板（文本 / 截图 / 文件）", 494, 174, 424, 24, BS_AUTOCHECKBOX as u32, ID_CHK_CLIPBOARD, font);
    let chk_smart_keys = create_ctrl(hwnd, hmod, "BUTTON", "跨系统智能快捷键（Mac ⌘ Command ↔ Win Ctrl）", 494, 200, 424, 24, BS_AUTOCHECKBOX as u32, ID_CHK_SMART_KEYS, font);
    let chk_f1_snip = create_ctrl(hwnd, hmod, "BUTTON", "启用 F1 快捷键截图（默认 Ctrl+Alt+A 始终可用）", 494, 226, 424, 24, BS_AUTOCHECKBOX as u32, ID_CHK_F1_SNIP, font);
    let chk_auto_pin_remote = create_ctrl(hwnd, hmod, "BUTTON", "收到对端共享截图时自动弹出置顶贴图窗", 494, 252, 424, 24, BS_AUTOCHECKBOX as u32, ID_CHK_AUTO_PIN_REMOTE, font);

    let _ = create_ctrl(hwnd, hmod, "BUTTON", "区域截图 (Ctrl+Alt+A)", 494, 286, 166, 28, BS_PUSHBUTTON as u32, ID_BTN_SNIP, font);
    let btn_close_pins = create_ctrl(hwnd, hmod, "BUTTON", "关闭贴图 (0)", 668, 286, 112, 28, BS_PUSHBUTTON as u32, ID_BTN_CLOSE_PINS, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "同步剪贴板", 788, 286, 120, 28, BS_PUSHBUTTON as u32, ID_BTN_SYNC_CLIPBOARD, font);
    let lbl_drop_dir = create_ctrl(hwnd, hmod, "STATIC", "接收目录：Downloads", 494, 344, 270, 26, 0, 0, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "打开", 772, 340, 64, 28, BS_PUSHBUTTON as u32, ID_BTN_OPEN_DIR, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "更改…", 844, 340, 64, 28, BS_PUSHBUTTON as u32, ID_BTN_CHANGE_DIR, font);

    // 右下：局域网文件传输（支持直接拖入窗口）
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "局域网文件直传（可直接把文件/文件夹拖入此窗口）", 478, 398, 456, 276, BS_GROUPBOX as u32, 0, font_bold);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "选择文件发送…", 494, 426, 140, 30, BS_PUSHBUTTON as u32, ID_BTN_SEND_FILE, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "选择文件夹发送…", 644, 426, 150, 30, BS_PUSHBUTTON as u32, ID_BTN_SEND_FOLDER, font);
    let _ = create_ctrl(hwnd, hmod, "BUTTON", "清除已完成", 814, 426, 102, 30, BS_PUSHBUTTON as u32, ID_BTN_CLEAR_TRANSFERS, font);

    let progress_bar = CreateWindowExW(
        0,
        PROGRESS_CLASSW,
        std::ptr::null(),
        WS_CHILD | WS_VISIBLE,
        494,
        466,
        422,
        18,
        hwnd,
        0 as _,
        hmod,
        std::ptr::null(),
    );
    SendMessageW(progress_bar, PBM_SETRANGE32, 0, 100);

    let list_transfers = create_ctrl(hwnd, hmod, "LISTBOX", "", 494, 492, 422, 168, WS_BORDER | WS_VSCROLL, ID_LIST_TRANSFERS, font);

    GuiState {
        coord,
        overlay,
        font,
        font_bold,
        lbl_status,
        btn_return_local,
        btn_disconnect,
        lbl_local_info,
        btn_copy_ip,
        list_discovered,
        btn_connect_peer,
        edit_ip,
        edit_port,
        lbl_pairing,
        btn_pair_accept,
        btn_pair_reject,
        combo_trusted,
        btn_remove_trust,
        btn_edge_left,
        btn_edge_right,
        btn_edge_top,
        btn_edge_bottom,
        chk_edge_drop,
        chk_clipboard,
        chk_smart_keys,
        chk_f1_snip,
        chk_auto_pin_remote,
        btn_close_pins,
        lbl_drop_dir,
        lbl_notice,
        progress_bar,
        list_transfers,
        last_snapshot_trusted_ids: Vec::new(),
        last_first_ip: None,
        f1_hotkey_registered: false,
    }
}

unsafe fn create_ctrl(
    parent: HWND,
    hmod: windows_sys::Win32::Foundation::HMODULE,
    class_name: &str,
    text: &str,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    extra_style: u32,
    id: i32,
    font: HFONT,
) -> HWND {
    let cls = to_w(class_name);
    let txt = to_w(text);
    let hwnd = CreateWindowExW(
        0,
        cls.as_ptr(),
        txt.as_ptr(),
        WS_CHILD | WS_VISIBLE | extra_style,
        x,
        y,
        w,
        h,
        parent,
        id as isize as _,
        hmod,
        std::ptr::null(),
    );
    if !hwnd.is_null() && !font.is_null() {
        SendMessageW(hwnd, WM_SETFONT, font as WPARAM, 1);
    }
    hwnd
}

unsafe fn create_ui_font(height: i32, weight: i32) -> HFONT {
    let name = to_w("Microsoft YaHei UI");
    CreateFontW(height, 0, 0, 0, weight, 0, 0, 0, 1, 0, 0, 0, 0, name.as_ptr())
}

fn refresh_ui() {
    let Some(cell) = GUI_STATE.get() else { return };
    let mut guard = cell.lock().unwrap();
    let Some(st) = guard.as_mut() else { return };
    let snap: UiSnapshot = st.coord.snapshot();

    let status_text = match &snap.kvm_role {
        KvmRole::ControllingPeer(name) => format!("状态：正在控制 {name}（按 Ctrl+Alt+Esc 强制切回本机）"),
        KvmRole::ControlledByPeer(name) => format!("状态：正被 {name} 控制"),
        KvmRole::Idle => match &snap.session_state {
            NetworkSessionState::Idle => "状态：等待连接".to_string(),
            NetworkSessionState::Connecting { target_name } => format!("状态：正在连接 {target_name}…"),
            NetworkSessionState::AwaitingPairing { remote_name, remote_platform, .. } => {
                format!("状态：等待配对 — {remote_name} ({})", remote_platform.display_name())
            }
            NetworkSessionState::Connected { remote_name, remote_platform, .. } => {
                format!(
                    "状态：已连接 {remote_name} ({}) · 鼠标移向{}切屏",
                    remote_platform.display_name(),
                    snap.edge_towards_peer.display_name()
                )
            }
            NetworkSessionState::Error(err) => format!("状态异常：{err}"),
        },
    };
    set_window_text(st.lbl_status, &status_text);

    let is_connected = matches!(snap.session_state, NetworkSessionState::Connected { .. });
    let is_busy = matches!(
        snap.session_state,
        NetworkSessionState::Connecting { .. }
            | NetworkSessionState::AwaitingPairing { .. }
            | NetworkSessionState::Connected { .. }
    );
    unsafe {
        EnableWindow(st.btn_return_local, if snap.kvm_role != KvmRole::Idle { 1 } else { 0 });
        EnableWindow(st.btn_disconnect, if is_busy { 1 } else { 0 });
        EnableWindow(st.btn_connect_peer, if !is_busy && !snap.discovered_peers.is_empty() { 1 } else { 0 });
    }

    let ips_str = if snap.local_ips.is_empty() {
        "未检测到局域网 IP".to_string()
    } else {
        snap.local_ips
            .iter()
            .map(|ip| ip.to_string())
            .collect::<Vec<_>>()
            .join(" / ")
    };
    st.last_first_ip = snap.local_ips.first().map(|ip| ip.to_string());
    let port_str = snap.listening_port.map(|p| p.to_string()).unwrap_or_else(|| "未就绪".into());
    set_window_text(
        st.lbl_local_info,
        &format!("设备：{} | 端口：{}\r\nIP：{}", snap.local_device_name, port_str, ips_str),
    );
    unsafe {
        EnableWindow(st.btn_copy_ip, if st.last_first_ip.is_some() { 1 } else { 0 });
    }

    // 刷新发现设备列表（尽量保持当前选中项）
    unsafe {
        let prev_sel = SendMessageW(st.list_discovered, LB_GETCURSEL, 0, 0);
        SendMessageW(st.list_discovered, LB_RESETCONTENT, 0, 0);
        for peer in &snap.discovered_peers {
            let line = format!(
                "{} [{}] ({})",
                peer.device_name,
                peer.platform.display_name(),
                peer.addr.ip()
            );
            let wline = to_w(&line);
            SendMessageW(st.list_discovered, LB_ADDSTRING, 0, wline.as_ptr() as LPARAM);
        }
        if !snap.discovered_peers.is_empty() {
            let target_sel = if prev_sel >= 0 && (prev_sel as usize) < snap.discovered_peers.len() {
                prev_sel
            } else {
                0
            };
            SendMessageW(
                st.list_discovered,
                windows_sys::Win32::UI::WindowsAndMessaging::LB_SETCURSEL,
                target_sel as WPARAM,
                0,
            );
        }
    }

    // 配对区
    match &snap.session_state {
        NetworkSessionState::AwaitingPairing {
            remote_name,
            remote_platform,
            pairing_code,
            local_accepted,
            remote_accepted,
            ..
        } => {
            let msg = if *local_accepted && !*remote_accepted {
                format!(
                    "配对码：{pairing_code} — 已同意 [{remote_name} ({})]，等待对方确认…",
                    remote_platform.display_name()
                )
            } else {
                format!(
                    "安全配对码：{pairing_code}\r\n请核对 [{remote_name} ({})] 屏幕上的 6 位数字是否一致：",
                    remote_platform.display_name()
                )
            };
            set_window_text(st.lbl_pairing, &msg);
            unsafe {
                EnableWindow(st.btn_pair_accept, if !*local_accepted { 1 } else { 0 });
                EnableWindow(st.btn_pair_reject, 1);
            }
        }
        _ => {
            set_window_text(st.lbl_pairing, "当前无待确认的配对请求。");
            unsafe {
                EnableWindow(st.btn_pair_accept, 0);
                EnableWindow(st.btn_pair_reject, 0);
            }
        }
    }

    // 已信任设备下拉
    let trusted_ids: Vec<String> = snap.trusted_peers.iter().map(|p| p.device_id.clone()).collect();
    if trusted_ids != st.last_snapshot_trusted_ids {
        st.last_snapshot_trusted_ids = trusted_ids;
        unsafe {
            SendMessageW(st.combo_trusted, CB_RESETCONTENT, 0, 0);
            for p in &snap.trusted_peers {
                let txt = to_w(&format!("{} ({}…)", p.device_name, &p.device_id[..p.device_id.len().min(8)]));
                SendMessageW(st.combo_trusted, CB_ADDSTRING, 0, txt.as_ptr() as LPARAM);
            }
            if !snap.trusted_peers.is_empty() {
                SendMessageW(st.combo_trusted, CB_SETCURSEL, 0, 0);
            }
        }
    }
    unsafe {
        EnableWindow(st.btn_remove_trust, if snap.trusted_peers.is_empty() { 0 } else { 1 });
    }

    // 边缘按钮文字高亮
    set_window_text(st.btn_edge_left, if snap.edge_towards_peer == ScreenEdge::Left { "● 放左侧" } else { "放左侧" });
    set_window_text(st.btn_edge_right, if snap.edge_towards_peer == ScreenEdge::Right { "● 放右侧" } else { "放右侧" });
    set_window_text(st.btn_edge_top, if snap.edge_towards_peer == ScreenEdge::Top { "● 放上方" } else { "放上方" });
    set_window_text(st.btn_edge_bottom, if snap.edge_towards_peer == ScreenEdge::Bottom { "● 放下方" } else { "放下方" });

    unsafe {
        SendMessageW(st.chk_edge_drop, BM_SETCHECK, if snap.edge_drop_enabled { 1 } else { 0 }, 0);
        SendMessageW(st.chk_clipboard, BM_SETCHECK, if snap.clipboard_sync_enabled { 1 } else { 0 }, 0);
        SendMessageW(st.chk_smart_keys, BM_SETCHECK, if snap.smart_modifier_mapping { 1 } else { 0 }, 0);
        SendMessageW(st.chk_f1_snip, BM_SETCHECK, if snap.f1_screenshot_enabled { 1 } else { 0 }, 0);
        SendMessageW(st.chk_auto_pin_remote, BM_SETCHECK, if snap.auto_pin_remote_screenshot { 1 } else { 0 }, 0);
        EnableWindow(st.btn_close_pins, if snap.pinned_count > 0 { 1 } else { 0 });

        let main_hwnd = windows_sys::Win32::UI::WindowsAndMessaging::GetParent(st.chk_f1_snip);
        if !main_hwnd.is_null() {
            if snap.f1_screenshot_enabled && !st.f1_hotkey_registered {
                st.f1_hotkey_registered = RegisterHotKey(main_hwnd, ID_HK_SNIP_F1, 0, 0x70) != 0;
            } else if !snap.f1_screenshot_enabled && st.f1_hotkey_registered {
                let _ = UnregisterHotKey(main_hwnd, ID_HK_SNIP_F1);
                st.f1_hotkey_registered = false;
            }
        }
    }
    set_window_text(st.btn_close_pins, &format!("关闭贴图 ({})", snap.pinned_count));

    set_window_text(st.lbl_drop_dir, &format!("接收目录：{}", snap.drop_dir.display()));
    if let Some(notice) = &snap.last_notice {
        set_window_text(st.lbl_notice, notice);
    } else if is_connected {
        set_window_text(st.lbl_notice, "提示：抓起文件拖向跨屏边缘松手即传；跨屏时自动互通剪贴板。");
    }

    // 进度条与传输列表
    let pct = snap
        .transfers
        .first()
        .map(|r| (r.fraction_completed() * 100.0).round() as usize)
        .unwrap_or(0);
    unsafe {
        SendMessageW(st.progress_bar, PBM_SETPOS, pct as WPARAM, 0);
        SendMessageW(st.list_transfers, LB_RESETCONTENT, 0, 0);
        for r in &snap.transfers {
            let dir_tag = if r.direction == TransferDirection::Sending { "发送" } else { "接收" };
            let st_tag = match &r.status {
                TransferStatus::InProgress => format!("{:.0}%", r.fraction_completed() * 100.0),
                TransferStatus::Completed => "校验完成".to_string(),
                TransferStatus::Failed(e) => format!("失败: {e}"),
            };
            let line = format!(
                "[{dir_tag}] {} — {} ({}/{})",
                r.title,
                st_tag,
                format_bytes(r.completed_bytes),
                format_bytes(r.total_bytes)
            );
            let wline = to_w(&line);
            SendMessageW(st.list_transfers, LB_ADDSTRING, 0, wline.as_ptr() as LPARAM);
        }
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
        WM_APP_STATE_CHANGED => {
            refresh_ui();
            0
        }
        WM_APP_EDGE_DROP_SHOW => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    let snap = st.coord.snapshot();
                    if let NetworkSessionState::Connected { remote_name, .. } = snap.session_state {
                        st.overlay.show(snap.edge_towards_peer, &st.coord.display, &remote_name);
                    }
                }
            }
            0
        }
        WM_APP_EDGE_DROP_HIDE => {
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
                            st.coord.take_pending_remote_pins(),
                            st.coord.display.primary_bounds(),
                            st.coord.make_snip_callbacks(),
                        )
                    })
                };
                if let Some((items, bounds, _)) = pending_ctx {
                    if let Some(guard_st) = cell.lock().unwrap().as_ref() {
                        for png in items {
                            snipaste::show_pinned_from_png(
                                &png,
                                None,
                                None,
                                bounds,
                                guard_st.coord.make_snip_callbacks(),
                            );
                        }
                    }
                }
            }
            0
        }
        WM_APP_TRIGGER_SNIP | WM_HOTKEY => {
            trigger_snip_from_ui(hwnd, false);
            0
        }
        WM_DISPLAYCHANGE => {
            if let Some(cell) = GUI_STATE.get() {
                if let Some(st) = cell.lock().unwrap().as_ref() {
                    st.coord.display.refresh();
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
                if let Some(cell) = GUI_STATE.get() {
                    if let Some(st) = cell.lock().unwrap().as_ref() {
                        st.coord.send_files(paths);
                    }
                }
            }
            0
        }
        WM_COMMAND => {
            let cmd_id = (wparam & 0xFFFF) as i32;
            handle_command(hwnd, cmd_id);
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
            // 关闭主窗口仅隐藏到系统托盘，保持后台键鼠共享运行
            let _ = ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe fn handle_command(hwnd: HWND, id: i32) {
    let Some(cell) = GUI_STATE.get() else { return };
    // 先提取需要的句柄与快照信息，避免在调用 coord 或系统对话框时长期持有 GUI_STATE 锁
        let (
        coord,
        list_disc,
        edit_ip,
        edit_port,
        combo_trusted,
        chk_edge,
        chk_clip,
        chk_smart,
        chk_f1,
        chk_auto_pin,
        first_ip,
        trusted_ids,
    ) = {
        let guard = cell.lock().unwrap();
        let Some(st) = guard.as_ref() else { return };
        (
            Arc::clone(&st.coord),
            st.list_discovered,
            st.edit_ip,
            st.edit_port,
            st.combo_trusted,
            st.chk_edge_drop,
            st.chk_clipboard,
            st.chk_smart_keys,
            st.chk_f1_snip,
            st.chk_auto_pin_remote,
            st.last_first_ip.clone(),
            st.last_snapshot_trusted_ids.clone(),
        )
    };

    match id {
        ID_BTN_REFRESH_NET => coord.refresh_network_discovery(),
        ID_BTN_COPY_IP => {
            if let Some(ip) = first_ip {
                crate::win32::clipboard::ClipboardBridge::new().apply_remote_text(&ip);
            }
        }
        ID_BTN_CONNECT_PEER => {
            let idx = SendMessageW(list_disc, LB_GETCURSEL, 0, 0);
            if idx >= 0 {
                coord.connect_discovered(idx as usize);
            }
        }
        ID_BTN_CONNECT_MANUAL => {
            let ip = get_window_text(edit_ip);
            let port = get_window_text(edit_port);
            coord.connect_manual(&ip, &port);
        }
        ID_BTN_DISCONNECT => coord.disconnect(),
        ID_BTN_RETURN_LOCAL => coord.force_return_local_control(None),
        ID_BTN_PAIR_ACCEPT => coord.respond_to_pairing(true),
        ID_BTN_PAIR_REJECT => coord.respond_to_pairing(false),
        ID_BTN_REMOVE_TRUST => {
            let sel = SendMessageW(combo_trusted, CB_GETCURSEL, 0, 0);
            if sel >= 0 {
                if let Some(dev_id) = trusted_ids.get(sel as usize) {
                    coord.remove_trusted_peer(dev_id);
                }
            }
        }
        ID_BTN_EDGE_LEFT => coord.set_edge_towards_peer(ScreenEdge::Left),
        ID_BTN_EDGE_RIGHT => coord.set_edge_towards_peer(ScreenEdge::Right),
        ID_BTN_EDGE_TOP => coord.set_edge_towards_peer(ScreenEdge::Top),
        ID_BTN_EDGE_BOTTOM => coord.set_edge_towards_peer(ScreenEdge::Bottom),
        ID_CHK_EDGE_DROP => {
            let checked = SendMessageW(chk_edge, BM_GETCHECK, 0, 0) != 0;
            coord.set_edge_drop_enabled(checked);
        }
        ID_CHK_CLIPBOARD => {
            let checked = SendMessageW(chk_clip, BM_GETCHECK, 0, 0) != 0;
            coord.set_clipboard_sync_enabled(checked);
        }
        ID_CHK_SMART_KEYS => {
            let checked = SendMessageW(chk_smart, BM_GETCHECK, 0, 0) != 0;
            coord.set_smart_modifier_mapping(checked);
        }
        ID_CHK_F1_SNIP => {
            let checked = SendMessageW(chk_f1, BM_GETCHECK, 0, 0) != 0;
            coord.set_f1_screenshot_enabled(checked);
        }
        ID_CHK_AUTO_PIN_REMOTE => {
            let checked = SendMessageW(chk_auto_pin, BM_GETCHECK, 0, 0) != 0;
            coord.set_auto_pin_remote_screenshot(checked);
        }
        ID_BTN_SNIP => trigger_snip_from_ui(hwnd, true),
        ID_BTN_CLOSE_PINS | ID_TRAY_CLOSE_PINS => snipaste::close_all_pinned_windows(),
        ID_TRAY_SNIP => trigger_snip_from_ui(hwnd, false),
        ID_BTN_SYNC_CLIPBOARD => coord.sync_clipboard_now(),
        ID_BTN_OPEN_DIR => {
            let dir = coord.snapshot().drop_dir;
            let op = to_w("open");
            let path_w = to_w(&dir.to_string_lossy());
            ShellExecuteW(hwnd, op.as_ptr(), path_w.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOW);
        }
        ID_BTN_CHANGE_DIR => {
            if let Some(folder) = pick_folder_dialog(hwnd, "选择接收文件保存目录") {
                coord.set_drop_directory(folder);
            }
        }
        ID_BTN_SEND_FILE => {
            let files = pick_files_dialog(hwnd);
            if !files.is_empty() {
                coord.send_files(files);
            }
        }
        ID_BTN_SEND_FOLDER => {
            if let Some(folder) = pick_folder_dialog(hwnd, "选择要发送的文件夹") {
                coord.send_files(vec![folder]);
            }
        }
        ID_BTN_CLEAR_TRANSFERS => coord.clear_completed_transfers(),
        ID_TRAY_SHOW => {
            let _ = ShowWindow(hwnd, SW_RESTORE);
            let _ = SetForegroundWindow(hwnd);
        }
        ID_TRAY_RETURN => coord.force_return_local_control(None),
        ID_TRAY_EXIT => {
            let _ = DestroyWindow(hwnd);
        }
        _ => {}
    }
}

unsafe fn show_tray_menu(hwnd: HWND) {
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return;
    }
    let s1 = to_w("打开 MagicKVM 主控制台");
    let s_snip = to_w("区域截图标注 (Ctrl+Alt+A)");
    let s_pins = to_w("关闭全部贴图");
    let s2 = to_w("切回本机控制 (Ctrl+Alt+Esc)");
    let s3 = to_w("退出 MagicKVM");
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_SHOW as usize, s1.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_SNIP as usize, s_snip.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_CLOSE_PINS as usize, s_pins.as_ptr());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_RETURN as usize, s2.as_ptr());
    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    let _ = AppendMenuW(menu, MF_STRING, ID_TRAY_EXIT as usize, s3.as_ptr());

    let mut pt = std::mem::zeroed();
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
    let tip = to_w("MagicKVM — 局域网键鼠共享 & 文件直传");
    let len = tip.len().min(nid.szTip.len());
    nid.szTip[..len].copy_from_slice(&tip[..len]);
    let _ = Shell_NotifyIconW(NIM_ADD, &nid);
}

unsafe fn load_app_icon(hmod: windows_sys::Win32::Foundation::HMODULE) -> windows_sys::Win32::UI::WindowsAndMessaging::HICON {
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

// MARK: - 系统文件/目录选择弹窗（手写 comdlg32 FFI 零多余依赖）

#[repr(C)]
struct OpenFileNameW {
    l_struct_size: u32,
    hwnd_owner: HWND,
    h_instance: *mut core::ffi::c_void,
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
    lpfn_hook: *const core::ffi::c_void,
    lp_template_name: *const u16,
    pv_reserved: *mut core::ffi::c_void,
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

unsafe fn get_window_text(hwnd: HWND) -> String {
    let len = GetWindowTextLengthW(hwnd);
    if len <= 0 {
        return String::new();
    }
    let mut buf = vec![0u16; len as usize + 1];
    let copied = GetWindowTextW(hwnd, buf.as_mut_ptr(), buf.len() as i32);
    String::from_utf16_lossy(&buf[..copied.max(0) as usize])
}

fn set_window_text(hwnd: HWND, text: &str) {
    let w = to_w(text);
    unsafe {
        let _ = SetWindowTextW(hwnd, w.as_ptr());
    }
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
            (
                st.coord.display.virtual_bounds(),
                st.coord.make_snip_callbacks(),
            )
        })
    };
    let Some((bounds, cbs)) = ctx else { return };

    unsafe {
        let was_visible = hide_main && windows_sys::Win32::UI::WindowsAndMessaging::IsWindowVisible(hwnd) != 0;
        if was_visible {
            let _ = ShowWindow(hwnd, SW_HIDE);
            let _ = UpdateWindow(hwnd);
        }
        snipaste::start_snip_overlay(bounds, cbs);
        if was_visible {
            let _ = ShowWindow(hwnd, windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNOACTIVATE);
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
