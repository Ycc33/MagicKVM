use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU8, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;

use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Threading::{
    GetCurrentThread, GetCurrentThreadId, SetThreadPriority, THREAD_PRIORITY_HIGHEST,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    GetDoubleClickTime, GetKeyState, VK_CONTROL, VK_ESCAPE, VK_LCONTROL, VK_LMENU, VK_LSHIFT,
    VK_LWIN, VK_MENU, VK_RCONTROL, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SHIFT,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, CreateWindowExW, DefWindowProcW, DispatchMessageW, GetMessageW,
    GetSystemMetrics, PostThreadMessageW, RegisterClassW, SetCursor, SetCursorPos,
    SetLayeredWindowAttributes, SetWindowsHookExW, ShowWindow, TranslateMessage,
    UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, LLKHF_EXTENDED, LLKHF_INJECTED, LLMHF_INJECTED,
    LWA_ALPHA, MSLLHOOKSTRUCT, MSG, SM_CXDOUBLECLK, SM_CYDOUBLECLK, SW_HIDE, SW_SHOWNOACTIVATE,
    WH_KEYBOARD_LL, WH_MOUSE_LL, WM_APP, WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MOUSEHWHEEL, WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_QUIT,
    WM_RBUTTONDOWN, WM_RBUTTONUP, WM_SETCURSOR, WM_SYSKEYDOWN, WM_SYSKEYUP, WNDCLASSW,
    WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use crate::keymap::{
    win_vk_to_mac_keycode, MAC_FLAG_ALPHA_SHIFT, MAC_FLAG_ALTERNATE, MAC_FLAG_COMMAND,
    MAC_FLAG_CONTROL, MAC_FLAG_SHIFT,
};
use crate::protocol::{check_edge_crossing, is_near_edge, ScreenEdge, WireMessage};
use crate::win32::display::DisplayGeometry;
use crate::win32::input_inject::INJECTED_EVENT_MAGIC;

const EDGE_SHOW_THRESHOLD: f64 = 96.0;
const EDGE_HIDE_THRESHOLD: f64 = 160.0;
const RELAY_SENSOR_SHOW_THRESHOLD: f64 = 48.0;
const RELAY_SENSOR_HIDE_THRESHOLD: f64 = 96.0;
const WM_APP_UPDATE_PARK: u32 = WM_APP + 51;

pub trait InputCaptureObserver: Send + Sync {
    fn on_cross_to_remote(&self, normalized_offset: f64);
    fn on_emergency_return(&self);
    fn on_remote_hid(&self, msg: WireMessage);
    fn on_edge_drag_hover(&self, edge: ScreenEdge, cursor_x: i32, cursor_y: i32, near_edge: bool);
    fn on_end_file_drag(&self);
    fn on_local_dest_drag_relay_move(&self, x: i32, y: i32);
    fn on_local_dest_drag_relay_release(&self);
    fn on_local_dest_drag_relay_cancel(&self);
}

struct ClickTracker {
    last_btn: u8,
    last_time_ms: u32,
    last_x: i32,
    last_y: i32,
    count: i64,
}

impl ClickTracker {
    fn new() -> Self {
        Self {
            last_btn: 255,
            last_time_ms: 0,
            last_x: 0,
            last_y: 0,
            count: 0,
        }
    }

    fn record_down(&mut self, btn: u8, time_ms: u32, x: i32, y: i32) -> i64 {
        let dbl_time = unsafe { GetDoubleClickTime() };
        let max_dx = unsafe { GetSystemMetrics(SM_CXDOUBLECLK) }.max(4);
        let max_dy = unsafe { GetSystemMetrics(SM_CYDOUBLECLK) }.max(4);

        let within_time = time_ms.wrapping_sub(self.last_time_ms) <= dbl_time;
        let within_dist = (x - self.last_x).abs() <= max_dx && (y - self.last_y).abs() <= max_dy;
        if btn == self.last_btn && within_time && within_dist {
            self.count = (self.count % 3) + 1;
        } else {
            self.count = 1;
        }
        self.last_btn = btn;
        self.last_time_ms = time_ms;
        self.last_x = x;
        self.last_y = y;
        self.count
    }
}

pub struct InputCapture {
    display: Arc<DisplayGeometry>,
    observer: Arc<dyn InputCaptureObserver>,
    is_connected: AtomicBool,
    is_controlling_remote: AtomicBool,
    is_edge_drop_enabled: AtomicBool,
    is_seamless_drag_relay_active: AtomicBool,
    dest_drag_relay_waiting: AtomicBool,
    edge_towards_peer: AtomicU8,
    park_x: AtomicI32,
    park_y: AtomicI32,
    slave_cursor_hidden: AtomicBool,
    last_local_x: AtomicI32,
    last_local_y: AtomicI32,
    has_last_local: AtomicBool,
    remote_button_mask: AtomicU8,
    left_dragging_local: AtomicBool,
    drag_start_x: AtomicI32,
    drag_start_y: AtomicI32,
    has_drag_start: AtomicBool,
    drop_panel_showing: AtomicBool,
    last_sensor_x: AtomicI32,
    last_sensor_y: AtomicI32,
    hook_thread_id: AtomicU32,
    click_tracker: Mutex<ClickTracker>,
}

static GLOBAL_CAPTURE: OnceLock<Arc<InputCapture>> = OnceLock::new();

impl InputCapture {
    pub fn start(
        display: Arc<DisplayGeometry>,
        observer: Arc<dyn InputCaptureObserver>,
    ) -> Arc<Self> {
        let cap = Arc::new(Self {
            display,
            observer,
            is_connected: AtomicBool::new(false),
            is_controlling_remote: AtomicBool::new(false),
            is_edge_drop_enabled: AtomicBool::new(true),
            is_seamless_drag_relay_active: AtomicBool::new(false),
            dest_drag_relay_waiting: AtomicBool::new(false),
            edge_towards_peer: AtomicU8::new(edge_to_u8(ScreenEdge::Right)),
            park_x: AtomicI32::new(0),
            park_y: AtomicI32::new(0),
            slave_cursor_hidden: AtomicBool::new(false),
            last_local_x: AtomicI32::new(0),
            last_local_y: AtomicI32::new(0),
            has_last_local: AtomicBool::new(false),
            remote_button_mask: AtomicU8::new(0),
            left_dragging_local: AtomicBool::new(false),
            drag_start_x: AtomicI32::new(0),
            drag_start_y: AtomicI32::new(0),
            has_drag_start: AtomicBool::new(false),
            drop_panel_showing: AtomicBool::new(false),
            last_sensor_x: AtomicI32::new(-10000),
            last_sensor_y: AtomicI32::new(-10000),
            hook_thread_id: AtomicU32::new(0),
            click_tracker: Mutex::new(ClickTracker::new()),
        });

        let _ = GLOBAL_CAPTURE.set(Arc::clone(&cap));
        let cap_thread = Arc::clone(&cap);
        let _ = thread::Builder::new()
            .name("magickvm-win32-hooks".into())
            .spawn(move || {
                cap_thread.hook_thread_main();
            });
        cap
    }

    pub fn set_connected(&self, connected: bool) {
        self.is_connected.store(connected, Ordering::SeqCst);
        if !connected {
            self.set_controlling_remote(false, None);
            self.reset_drag_state();
        }
    }

    pub fn set_edge_towards_peer(&self, edge: ScreenEdge) {
        self.edge_towards_peer.store(edge_to_u8(edge), Ordering::SeqCst);
    }

    pub fn set_edge_drop_enabled(&self, enabled: bool) {
        self.is_edge_drop_enabled.store(enabled, Ordering::SeqCst);
        if !enabled {
            self.reset_drag_state();
        }
    }

    pub fn set_seamless_drag_relay_active(&self, active: bool) {
        self.is_seamless_drag_relay_active.store(active, Ordering::SeqCst);
    }

    pub fn set_dest_drag_relay_waiting(&self, waiting: bool) {
        self.dest_drag_relay_waiting.store(waiting, Ordering::SeqCst);
    }

    pub fn enter_remote_holding_left_button(&self) {
        self.remote_button_mask.store(0x01, Ordering::SeqCst);
        self.has_last_local.store(false, Ordering::SeqCst);
        self.slave_cursor_hidden.store(false, Ordering::SeqCst);
        self.reset_drag_state();
        let primary = self.display.primary_bounds();
        let px = primary.mid_x().round() as i32;
        let py = primary.mid_y().round() as i32;
        self.park_x.store(px, Ordering::SeqCst);
        self.park_y.store(py, Ordering::SeqCst);
        unsafe {
            let _ = SetCursorPos(px, py);
        }
        self.is_controlling_remote.store(true, Ordering::SeqCst);
        let tid = self.hook_thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_UPDATE_PARK, 1, 0);
            }
        }
    }

    pub fn set_controlling_remote(&self, active: bool, return_point: Option<(f64, f64)>) {
        self.remote_button_mask.store(0, Ordering::SeqCst);
        self.has_last_local.store(false, Ordering::SeqCst);

        if active {
            self.slave_cursor_hidden.store(false, Ordering::SeqCst);
            self.reset_drag_state();
            let primary = self.display.primary_bounds();
            let px = primary.mid_x().round() as i32;
            let py = primary.mid_y().round() as i32;
            self.park_x.store(px, Ordering::SeqCst);
            self.park_y.store(py, Ordering::SeqCst);
            // 先完成 SetCursorPos 居中停靠，再开启 is_controlling_remote，避免本次定位事件被钩子吞掉
            unsafe {
                let _ = SetCursorPos(px, py);
            }
            self.is_controlling_remote.store(true, Ordering::SeqCst);
        } else {
            let prev = self.is_controlling_remote.swap(false, Ordering::SeqCst);
            if prev {
                if let Some((rx, ry)) = return_point {
                    let (cx, cy) = self.display.clamp_to_virtual(rx, ry);
                    unsafe {
                        let _ = SetCursorPos(cx.round() as i32, cy.round() as i32);
                    }
                }
            }
        }

        let tid = self.hook_thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            let show_park = active || self.slave_cursor_hidden.load(Ordering::SeqCst);
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_UPDATE_PARK, if show_park { 1 } else { 0 }, 0);
            }
        }
    }

    /// 从机退出控制时，用无焦点透明停靠窗遮蔽残留光标，直到本机物理鼠标准备就绪或手动拨动鼠标
    pub fn hide_slave_cursor_until_local_move(&self, px: i32, py: i32) {
        if self.is_controlling_remote.load(Ordering::SeqCst) {
            return;
        }
        self.park_x.store(px, Ordering::SeqCst);
        self.park_y.store(py, Ordering::SeqCst);
        self.slave_cursor_hidden.store(true, Ordering::SeqCst);
        let tid = self.hook_thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_UPDATE_PARK, 1, 0);
            }
        }
    }

    pub fn clear_slave_cursor_hide(&self) {
        if self.slave_cursor_hidden.swap(false, Ordering::SeqCst) {
            if !self.is_controlling_remote.load(Ordering::SeqCst) {
                let tid = self.hook_thread_id.load(Ordering::SeqCst);
                if tid != 0 {
                    unsafe {
                        let _ = PostThreadMessageW(tid, WM_APP_UPDATE_PARK, 0, 0);
                    }
                }
            }
        }
    }

    pub fn stop(&self) {
        self.set_controlling_remote(false, None);
        let tid = self.hook_thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, 0, 0);
            }
        }
    }

    fn reset_drag_state(&self) {
        self.left_dragging_local.store(false, Ordering::SeqCst);
        self.has_drag_start.store(false, Ordering::SeqCst);
        if self.drop_panel_showing.swap(false, Ordering::SeqCst) {
            let edge = u8_to_edge(self.edge_towards_peer.load(Ordering::SeqCst));
            self.observer.on_edge_drag_hover(edge, 0, 0, false);
        }
    }

    fn hook_thread_main(&self) {
        unsafe {
            let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST as i32);
            self.hook_thread_id.store(GetCurrentThreadId(), Ordering::SeqCst);

            let hmod = GetModuleHandleW(std::ptr::null());
            let park_hwnd = create_park_window(hmod);

            let mouse_hook: HHOOK = SetWindowsHookExW(WH_MOUSE_LL, Some(ll_mouse_proc), hmod, 0);
            let kbd_hook: HHOOK = SetWindowsHookExW(WH_KEYBOARD_LL, Some(ll_keyboard_proc), hmod, 0);

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                if msg.message == WM_APP_UPDATE_PARK && !park_hwnd.is_null() {
                    if msg.wParam != 0 {
                        let px = self.park_x.load(Ordering::SeqCst);
                        let py = self.park_y.load(Ordering::SeqCst);
                        let _ = windows_sys::Win32::UI::WindowsAndMessaging::SetWindowPos(
                            park_hwnd,
                            windows_sys::Win32::UI::WindowsAndMessaging::HWND_TOPMOST,
                            px - 8,
                            py - 8,
                            16,
                            16,
                            windows_sys::Win32::UI::WindowsAndMessaging::SWP_NOACTIVATE,
                        );
                        let _ = ShowWindow(park_hwnd, SW_SHOWNOACTIVATE);
                        // 显示透明停靠窗后重设光标位置，强制 Windows 派发 WM_SETCURSOR 隐藏硬件光标
                        let _ = SetCursorPos(px, py);
                    } else {
                        let _ = ShowWindow(park_hwnd, SW_HIDE);
                    }
                    continue;
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            if !mouse_hook.is_null() {
                let _ = UnhookWindowsHookEx(mouse_hook);
            }
            if !kbd_hook.is_null() {
                let _ = UnhookWindowsHookEx(kbd_hook);
            }
        }
    }

    fn handle_mouse_ll(&self, wparam: WPARAM, info: &MSLLHOOKSTRUCT) -> bool {
        if (info.flags & LLMHF_INJECTED) != 0 && info.dwExtraInfo == INJECTED_EVENT_MAGIC {
            return false;
        }
        let diag_t0 = if crate::diagnostics::is_enabled() {
            Some(std::time::Instant::now())
        } else {
            None
        };
        let blocked = self.handle_mouse_ll_inner(wparam, info);
        if let Some(start) = diag_t0 {
            crate::diagnostics::record_hook_duration_us(start.elapsed().as_micros() as u64);
        }
        blocked
    }

    fn handle_mouse_ll_inner(&self, wparam: WPARAM, info: &MSLLHOOKSTRUCT) -> bool {
        let msg_type = wparam as u32;

        if !self.is_controlling_remote.load(Ordering::SeqCst)
            && self.slave_cursor_hidden.load(Ordering::SeqCst)
            && (info.flags & LLMHF_INJECTED) == 0
        {
            let should_clear = if msg_type == WM_MOUSEMOVE {
                let sx = self.park_x.load(Ordering::SeqCst);
                let sy = self.park_y.load(Ordering::SeqCst);
                (info.pt.x - sx).abs() > 2 || (info.pt.y - sy).abs() > 2
            } else {
                true
            };
            if should_clear {
                self.clear_slave_cursor_hide();
            }
        }

        if self.is_controlling_remote.load(Ordering::SeqCst) {
            match msg_type {
                WM_MOUSEMOVE => {
                    let px = self.park_x.load(Ordering::SeqCst);
                    let py = self.park_y.load(Ordering::SeqCst);
                    if (info.flags & LLMHF_INJECTED) != 0 && info.pt.x == px && info.pt.y == py {
                        return false;
                    }
                    let dx = (info.pt.x - px) as f64;
                    let dy = (info.pt.y - py) as f64;
                    if dx != 0.0 || dy != 0.0 {
                        let mask = self.remote_button_mask.load(Ordering::SeqCst);
                        self.observer.on_remote_hid(WireMessage::HidMouseMove {
                            dx,
                            dy,
                            button_mask: mask,
                        });
                    }
                    return true;
                }
                WM_LBUTTONDOWN => {
                    self.remote_button_mask.fetch_or(0x01, Ordering::SeqCst);
                    self.send_mouse_btn(0, true, info);
                    return true;
                }
                WM_LBUTTONUP => {
                    self.remote_button_mask.fetch_and(!0x01, Ordering::SeqCst);
                    self.send_mouse_btn(0, false, info);
                    return true;
                }
                WM_RBUTTONDOWN => {
                    self.remote_button_mask.fetch_or(0x02, Ordering::SeqCst);
                    self.send_mouse_btn(1, true, info);
                    return true;
                }
                WM_RBUTTONUP => {
                    self.remote_button_mask.fetch_and(!0x02, Ordering::SeqCst);
                    self.send_mouse_btn(1, false, info);
                    return true;
                }
                WM_MBUTTONDOWN => {
                    self.remote_button_mask.fetch_or(0x04, Ordering::SeqCst);
                    self.send_mouse_btn(2, true, info);
                    return true;
                }
                WM_MBUTTONUP => {
                    self.remote_button_mask.fetch_and(!0x04, Ordering::SeqCst);
                    self.send_mouse_btn(2, false, info);
                    return true;
                }
                WM_MOUSEWHEEL => {
                    let raw = (info.mouseData >> 16) as i16;
                    let delta = (raw as f64) * 0.25;
                    if delta != 0.0 {
                        self.observer.on_remote_hid(WireMessage::HidScroll {
                            dx: 0.0,
                            dy: delta,
                            is_continuous: true,
                            flags: current_mac_flags(),
                        });
                    }
                    return true;
                }
                WM_MOUSEHWHEEL => {
                    let raw = (info.mouseData >> 16) as i16;
                    let delta = -(raw as f64) * 0.25;
                    if delta != 0.0 {
                        self.observer.on_remote_hid(WireMessage::HidScroll {
                            dx: delta,
                            dy: 0.0,
                            is_continuous: true,
                            flags: current_mac_flags(),
                        });
                    }
                    return true;
                }
                _ => return false,
            }
        }

        // 本地模式：未连接时不干预
        if !self.is_connected.load(Ordering::SeqCst) {
            return false;
        }

        match msg_type {
            WM_LBUTTONDOWN => {
                self.left_dragging_local.store(true, Ordering::SeqCst);
                self.drag_start_x.store(info.pt.x, Ordering::SeqCst);
                self.drag_start_y.store(info.pt.y, Ordering::SeqCst);
                self.has_drag_start.store(true, Ordering::SeqCst);
                false
            }
            WM_LBUTTONUP => {
                if self.dest_drag_relay_waiting.swap(false, Ordering::SeqCst) {
                    self.observer.on_local_dest_drag_relay_release();
                }
                self.has_last_local.store(false, Ordering::SeqCst);
                self.has_drag_start.store(false, Ordering::SeqCst);
                if self.left_dragging_local.swap(false, Ordering::SeqCst)
                    || self.drop_panel_showing.load(Ordering::SeqCst)
                {
                    self.drop_panel_showing.store(false, Ordering::SeqCst);
                    self.observer.on_end_file_drag();
                }
                false
            }
            WM_MOUSEMOVE => {
                if self.dest_drag_relay_waiting.load(Ordering::SeqCst) {
                    self.observer.on_local_dest_drag_relay_move(info.pt.x, info.pt.y);
                }
                if crate::win32::snipaste::is_snip_overlay_active() {
                    self.has_last_local.store(false, Ordering::SeqCst);
                    return false;
                }
                let x = info.pt.x;
                let y = info.pt.y;
                let prev_x = self.last_local_x.swap(x, Ordering::SeqCst);
                let prev_y = self.last_local_y.swap(y, Ordering::SeqCst);
                let had_prev = self.has_last_local.swap(true, Ordering::SeqCst);

                let active_edge = u8_to_edge(self.edge_towards_peer.load(Ordering::SeqCst));
                let bounds = self.display.virtual_bounds();

                let is_lbutton_down = unsafe { (GetKeyState(0x01) as u16 & 0x8000) != 0 };
                if is_lbutton_down {
                    // 拖动靠近跨屏边缘时唤出 EdgeDropWindow（或无缝接力隐形感应带）
                    if self.is_edge_drop_enabled.load(Ordering::SeqCst) {
                        let showing = self.drop_panel_showing.load(Ordering::SeqCst);
                        let moved_enough = if self.has_drag_start.load(Ordering::SeqCst) {
                            let sx = self.drag_start_x.load(Ordering::SeqCst) as f64;
                            let sy = self.drag_start_y.load(Ordering::SeqCst) as f64;
                            ((x as f64 - sx).hypot(y as f64 - sy)) >= 12.0
                        } else {
                            true
                        };
                        let seamless = self.is_seamless_drag_relay_active.load(Ordering::SeqCst);
                        let show_thresh = if seamless { RELAY_SENSOR_SHOW_THRESHOLD } else { EDGE_SHOW_THRESHOLD };
                        let hide_thresh = if seamless { RELAY_SENSOR_HIDE_THRESHOLD } else { EDGE_HIDE_THRESHOLD };
                        if !showing {
                            if moved_enough
                                && is_near_edge(x as f64, y as f64, bounds, active_edge, show_thresh)
                            {
                                self.drop_panel_showing.store(true, Ordering::SeqCst);
                                self.last_sensor_x.store(x, Ordering::SeqCst);
                                self.last_sensor_y.store(y, Ordering::SeqCst);
                                self.observer.on_edge_drag_hover(active_edge, x, y, true);
                            }
                        } else if !is_near_edge(x as f64, y as f64, bounds, active_edge, hide_thresh) {
                            self.drop_panel_showing.store(false, Ordering::SeqCst);
                            self.observer.on_edge_drag_hover(active_edge, x, y, false);
                        } else {
                            let sx = self.last_sensor_x.load(Ordering::SeqCst);
                            let sy = self.last_sensor_y.load(Ordering::SeqCst);
                            if !seamless || (x - sx).abs() >= 120 || (y - sy).abs() >= 120 {
                                self.last_sensor_x.store(x, Ordering::SeqCst);
                                self.last_sensor_y.store(y, Ordering::SeqCst);
                                self.observer.on_edge_drag_hover(active_edge, x, y, true);
                            }
                        }
                    }
                    return false;
                }

                if had_prev {
                    let dx = (x - prev_x) as f64;
                    let dy = (y - prev_y) as f64;
                    if let Some(norm) = check_edge_crossing(
                        x as f64,
                        y as f64,
                        dx,
                        dy,
                        bounds,
                        active_edge,
                        2.0,
                    ) {
                        self.observer.on_cross_to_remote(norm);
                        return true;
                    }
                }
                false
            }
            _ => false,
        }
    }

    fn send_mouse_btn(&self, button: u8, is_down: bool, info: &MSLLHOOKSTRUCT) {
        let click_count = if is_down {
            self.click_tracker
                .lock()
                .unwrap()
                .record_down(button, info.time, info.pt.x, info.pt.y)
        } else {
            1
        };
        self.observer.on_remote_hid(WireMessage::HidMouseButton {
            button,
            is_down,
            click_count,
            flags: current_mac_flags(),
        });
    }

    fn handle_keyboard_ll(&self, wparam: WPARAM, info: &KBDLLHOOKSTRUCT) -> bool {
        if (info.flags & LLKHF_INJECTED) != 0 && info.dwExtraInfo == INJECTED_EVENT_MAGIC {
            return false;
        }
        if !self.is_controlling_remote.load(Ordering::SeqCst) {
            if self.dest_drag_relay_waiting.load(Ordering::SeqCst) {
                let msg_type = wparam as u32;
                if (msg_type == WM_KEYDOWN || msg_type == WM_SYSKEYDOWN) && info.vkCode as u16 == VK_ESCAPE {
                    self.dest_drag_relay_waiting.store(false, Ordering::SeqCst);
                    self.observer.on_local_dest_drag_relay_cancel();
                    return true;
                }
            }
            return false;
        }

        let msg_type = wparam as u32;
        let is_down = msg_type == WM_KEYDOWN || msg_type == WM_SYSKEYDOWN;
        let is_up = msg_type == WM_KEYUP || msg_type == WM_SYSKEYUP;
        if !is_down && !is_up {
            return false;
        }

        let vk = info.vkCode as u16;
        let is_extended = (info.flags & LLKHF_EXTENDED) != 0;

        // 紧急切回快捷键：Ctrl + Alt + Esc
        if is_down && vk == VK_ESCAPE {
            let ctrl = is_vk_down(VK_CONTROL) || is_vk_down(VK_LCONTROL) || is_vk_down(VK_RCONTROL);
            let alt = is_vk_down(VK_MENU) || is_vk_down(VK_LMENU) || is_vk_down(VK_RMENU);
            if ctrl && alt {
                self.observer.on_emergency_return();
                return true;
            }
        }

        if let Some(mac_kc) = win_vk_to_mac_keycode(vk, is_extended) {
            let flags = compute_mac_flags_with_event(vk, is_down);
            if crate::keymap::is_modifier_mac_keycode(mac_kc) {
                self.observer.on_remote_hid(WireMessage::HidFlagsChanged {
                    key_code: mac_kc,
                    flags,
                });
            } else {
                self.observer.on_remote_hid(WireMessage::HidKey {
                    key_code: mac_kc,
                    is_down,
                    is_repeat: false,
                    flags,
                });
            }
        }
        true
    }
}

unsafe extern "system" fn ll_mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && lparam != 0 {
        if let Some(cap) = GLOBAL_CAPTURE.get() {
            let info = &*(lparam as *const MSLLHOOKSTRUCT);
            if cap.handle_mouse_ll(wparam, info) {
                return 1;
            }
        }
    }
    CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
}

unsafe extern "system" fn ll_keyboard_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && lparam != 0 {
        if let Some(cap) = GLOBAL_CAPTURE.get() {
            let info = &*(lparam as *const KBDLLHOOKSTRUCT);
            if cap.handle_keyboard_ll(wparam, info) {
                return 1;
            }
        }
    }
    CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
}

unsafe fn create_park_window(hmod: windows_sys::Win32::Foundation::HMODULE) -> HWND {
    let cls_name: Vec<u16> = "MagicKVMParkCursorWnd\0".encode_utf16().collect();
    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if msg == WM_SETCURSOR {
            SetCursor(std::ptr::null_mut());
            return 1;
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
    let wc = WNDCLASSW {
        style: 0,
        lpfnWndProc: Some(wnd_proc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: hmod,
        hIcon: std::ptr::null_mut(),
        hCursor: std::ptr::null_mut(),
        hbrBackground: std::ptr::null_mut(),
        lpszMenuName: std::ptr::null(),
        lpszClassName: cls_name.as_ptr(),
    };
    RegisterClassW(&wc);
    let hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
        cls_name.as_ptr(),
        cls_name.as_ptr(),
        WS_POPUP,
        0,
        0,
        4,
        4,
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        hmod,
        std::ptr::null(),
    );
    if !hwnd.is_null() {
        let _ = SetLayeredWindowAttributes(hwnd, 0, 1, LWA_ALPHA);
    }
    hwnd
}

fn is_vk_down(vk: u16) -> bool {
    unsafe { (GetKeyState(vk as i32) as u16 & 0x8000) != 0 }
}

fn current_mac_flags() -> u64 {
    let mut flags = 0u64;
    if is_vk_down(VK_SHIFT) || is_vk_down(VK_LSHIFT) || is_vk_down(VK_RSHIFT) {
        flags |= MAC_FLAG_SHIFT;
    }
    if is_vk_down(VK_CONTROL) || is_vk_down(VK_LCONTROL) || is_vk_down(VK_RCONTROL) {
        flags |= MAC_FLAG_CONTROL;
    }
    if is_vk_down(VK_MENU) || is_vk_down(VK_LMENU) || is_vk_down(VK_RMENU) {
        flags |= MAC_FLAG_ALTERNATE;
    }
    if is_vk_down(VK_LWIN) || is_vk_down(VK_RWIN) {
        flags |= MAC_FLAG_COMMAND;
    }
    unsafe {
        if (GetKeyState(0x14) & 1) != 0 {
            flags |= MAC_FLAG_ALPHA_SHIFT;
        }
    }
    flags
}

fn compute_mac_flags_with_event(vk: u16, is_down: bool) -> u64 {
    let mut flags = current_mac_flags();
    let bit = match vk {
        VK_SHIFT | VK_LSHIFT | VK_RSHIFT => Some(MAC_FLAG_SHIFT),
        VK_CONTROL | VK_LCONTROL | VK_RCONTROL => Some(MAC_FLAG_CONTROL),
        VK_MENU | VK_LMENU | VK_RMENU => Some(MAC_FLAG_ALTERNATE),
        VK_LWIN | VK_RWIN => Some(MAC_FLAG_COMMAND),
        _ => None,
    };
    if let Some(b) = bit {
        if is_down {
            flags |= b;
        } else {
            flags &= !b;
        }
    }
    flags
}

fn edge_to_u8(e: ScreenEdge) -> u8 {
    match e {
        ScreenEdge::Left => 0,
        ScreenEdge::Right => 1,
        ScreenEdge::Top => 2,
        ScreenEdge::Bottom => 3,
    }
}

fn u8_to_edge(v: u8) -> ScreenEdge {
    match v {
        0 => ScreenEdge::Left,
        1 => ScreenEdge::Right,
        2 => ScreenEdge::Top,
        _ => ScreenEdge::Bottom,
    }
}
