use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use windows_sys::Win32::Foundation::{GetLastError, POINT};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
    KEYEVENTF_KEYUP, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE,
    MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL,
    MOUSEINPUT,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetCursorInfo, GetCursorPos, CURSORINFO, CURSOR_SHOWING,
};

use crate::crypto::PeerPlatform;
use crate::input_ipc::InputIpcFrame;
use crate::keymap::mac_keycode_to_win_vk;
use crate::protocol::{check_edge_crossing, entry_point, is_near_edge, ScreenEdge, WireMessage};
use crate::win32::display::DisplayGeometry;
use crate::win32::service::{self, InputAgentClient};

pub const INJECTED_EVENT_MAGIC: usize = 0x4D4B564D;
const EDGE_SHOW_THRESHOLD: f64 = 96.0;
const EDGE_HIDE_THRESHOLD: f64 = 160.0;

pub trait InputInjectorObserver: Send + Sync {
    fn on_cross_return_edge(&self, normalized_offset: f64, parked: Option<(i32, i32)>);
    fn on_cross_exit_edge(&self, exit_edge: ScreenEdge, normalized_offset: f64, parked: Option<(i32, i32)>);
    fn on_remote_edge_drag_hover(&self, edge: ScreenEdge, cursor_x: i32, cursor_y: i32, near_edge: bool);
    fn on_remote_end_file_drag(&self);
    fn on_remote_drag_relay_cursor_move(&self, x: i32, y: i32);
    fn on_remote_drag_relay_released(&self);
}

struct InjectorState {
    is_receiving: bool,
    remote_platform: PeerPlatform,
    smart_modifier_mapping: bool,
    return_edge: ScreenEdge,
    exit_edges_mask: u8,
    is_multi_protocol: bool,
    cursor_x: f64,
    cursor_y: f64,
    wheel_rem_x: f64,
    wheel_rem_y: f64,
    pressed_buttons: HashSet<u8>,
    pressed_vks: HashSet<(u16, bool)>,
    drag_origin: Option<(f64, f64)>,
    drop_panel_showing: bool,
    active_drop_edge: Option<ScreenEdge>,
    last_sensor_pos: (i32, i32),
}

pub struct InputInjector {
    display: Arc<DisplayGeometry>,
    observer: Arc<dyn InputInjectorObserver>,
    agent_client: Arc<InputAgentClient>,
    edge_drop_enabled: AtomicBool,
    seamless_drag_relay_active: AtomicBool,
    drag_relay_receiving: AtomicBool,
    drag_relay_native_active: AtomicBool,
    uipi_warn_logged: AtomicBool,
    state: Mutex<InjectorState>,
}

impl InputInjector {
    pub fn new(
        display: Arc<DisplayGeometry>,
        observer: Arc<dyn InputInjectorObserver>,
        agent_client: Arc<InputAgentClient>,
    ) -> Self {
        Self {
            display,
            observer,
            agent_client,
            edge_drop_enabled: AtomicBool::new(true),
            seamless_drag_relay_active: AtomicBool::new(false),
            drag_relay_receiving: AtomicBool::new(false),
            drag_relay_native_active: AtomicBool::new(false),
            uipi_warn_logged: AtomicBool::new(false),
            state: Mutex::new(InjectorState {
                is_receiving: false,
                remote_platform: PeerPlatform::Macos,
                smart_modifier_mapping: true,
                return_edge: ScreenEdge::Left,
                exit_edges_mask: ScreenEdge::Left.bit_mask(),
                is_multi_protocol: false,
                cursor_x: 0.0,
                cursor_y: 0.0,
                wheel_rem_x: 0.0,
                wheel_rem_y: 0.0,
                pressed_buttons: HashSet::new(),
                pressed_vks: HashSet::new(),
                drag_origin: None,
                drop_panel_showing: false,
                active_drop_edge: None,
                last_sensor_pos: (-10000, -10000),
            }),
        }
    }

    pub fn set_edge_drop_enabled(&self, enabled: bool) {
        self.edge_drop_enabled.store(enabled, Ordering::SeqCst);
        if !enabled {
            let was_showing = {
                let mut st = self.state.lock().unwrap();
                st.drag_origin = None;
                st.active_drop_edge = None;
                std::mem::replace(&mut st.drop_panel_showing, false)
            };
            if was_showing {
                self.observer.on_remote_end_file_drag();
            }
        }
    }

    pub fn set_seamless_drag_relay_active(&self, active: bool) {
        self.seamless_drag_relay_active.store(active, Ordering::SeqCst);
    }

    pub fn set_drag_relay_receiving(&self, receiving: bool) {
        self.drag_relay_receiving.store(receiving, Ordering::SeqCst);
    }

    pub fn current_cursor_pos(&self) -> (i32, i32) {
        let st = self.state.lock().unwrap();
        (st.cursor_x.round() as i32, st.cursor_y.round() as i32)
    }

    pub fn is_multi_protocol(&self) -> bool {
        self.state.lock().unwrap().is_multi_protocol
    }

    pub fn inject_drag_relay_left_down(&self) {
        self.drag_relay_receiving.store(false, Ordering::SeqCst);
        self.drag_relay_native_active.store(true, Ordering::SeqCst);
        let (cx, cy) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            st.pressed_buttons.insert(0);
            st.drag_origin = Some((st.cursor_x, st.cursor_y));
            (st.cursor_x, st.cursor_y)
        };
        let (ax, ay) = self.display.to_virtual_desktop_abs(cx, cy);
        self.send_mouse_abs(ax, ay, MOUSEEVENTF_LEFTDOWN);
    }

    pub fn inject_local_left_down(&self, x: i32, y: i32) {
        let (ax, ay) = self.display.to_virtual_desktop_abs(x as f64, y as f64);
        self.send_mouse_abs(ax, ay, MOUSEEVENTF_LEFTDOWN);
    }

    pub fn inject_escape(&self) {
        self.send_vk(0x1B, false, true);
        self.send_vk(0x1B, false, false);
    }

    pub fn set_remote_platform(&self, platform: PeerPlatform) {
        self.state.lock().unwrap().remote_platform = platform;
    }

    pub fn set_smart_modifier_mapping(&self, enabled: bool) {
        self.state.lock().unwrap().smart_modifier_mapping = enabled;
    }

    pub fn begin_remote_session(&self, return_edge: ScreenEdge, normalized_offset: f64) {
        self.begin_remote_session_ex(return_edge, return_edge.bit_mask(), false, normalized_offset);
    }

    pub fn begin_remote_session_multi(
        &self,
        return_edge: ScreenEdge,
        exit_edges_mask: u8,
        normalized_offset: f64,
    ) {
        self.begin_remote_session_ex(
            return_edge,
            exit_edges_mask | return_edge.bit_mask(),
            true,
            normalized_offset,
        );
    }

    fn begin_remote_session_ex(
        &self,
        return_edge: ScreenEdge,
        exit_edges_mask: u8,
        is_multi_protocol: bool,
        normalized_offset: f64,
    ) {
        let bounds = self.display.virtual_bounds();
        let (sx, sy) = entry_point(return_edge, normalized_offset, bounds, 6.0);
        let (cx, cy) = self.display.clamp_to_virtual(sx, sy);

        self.uipi_warn_logged.store(false, Ordering::Relaxed);
        if !self.agent_client.is_connected() && service::is_service_running() {
            let _ = self.agent_client.connect();
        }

        crate::diagnostics::info(
            "hid.inject",
            &format!(
                "进入从机受控会话: returnEdge={return_edge:?} mask={exit_edges_mask} multi={is_multi_protocol} sysService={}",
                self.agent_client.is_connected()
            ),
        );

        {
            let mut st = self.state.lock().unwrap();
            st.is_receiving = true;
            st.return_edge = return_edge;
            st.exit_edges_mask = exit_edges_mask;
            st.is_multi_protocol = is_multi_protocol;
            st.cursor_x = cx;
            st.cursor_y = cy;
            st.wheel_rem_x = 0.0;
            st.wheel_rem_y = 0.0;
            st.drag_origin = None;
            st.drop_panel_showing = false;
            st.active_drop_edge = None;
        }

        let (ax, ay) = self.display.to_virtual_desktop_abs(cx, cy);
        self.send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
        if crate::diagnostics::is_enabled() {
            // 先执行一次同步管道 round-trip，确保 SYSTEM 代理已完成前面的 SendInput 再采样光标位置
            let stats = self
                .agent_client
                .query_stats()
                .map(|s| s.format_summary())
                .unwrap_or_else(|| "none".into());
            let cur = query_cursor_debug_info();
            crate::diagnostics::info(
                "hid.inject",
                &format!("受控入口定位完成: cursor=({cur}) agentStats=({stats})"),
            );
        }
    }

    pub fn end_remote_session(&self) -> Option<(i32, i32)> {
        self.drag_relay_receiving.store(false, Ordering::SeqCst);
        self.drag_relay_native_active.store(false, Ordering::SeqCst);
        let (was_receiving, cx, cy, return_edge, exit_edges_mask, btns, vks, was_drop_showing) = {
            let mut st = self.state.lock().unwrap();
            let was = st.is_receiving;
            st.is_receiving = false;
            st.drag_origin = None;
            st.active_drop_edge = None;
            let drop_was = std::mem::replace(&mut st.drop_panel_showing, false);
            let btns: Vec<u8> = st.pressed_buttons.drain().collect();
            let vks: Vec<(u16, bool)> = st.pressed_vks.drain().collect();
            (
                was,
                st.cursor_x,
                st.cursor_y,
                st.return_edge,
                st.exit_edges_mask,
                btns,
                vks,
                drop_was,
            )
        };
        self.release_inputs(cx, cy, &btns, &vks);
        if was_drop_showing {
            self.observer.on_remote_end_file_drag();
        }
        if !was_receiving {
            return None;
        }
        // 根据真实显示器矩形并避开所有活跃对端边缘，选择安全的从机光标停靠点
        let (hide_x, hide_y) =
            self.display
                .safe_hide_cursor_point(cy, return_edge, exit_edges_mask);
        let (ax, ay) = self.display.to_virtual_desktop_abs(hide_x as f64, hide_y as f64);
        self.send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
        if crate::diagnostics::is_enabled() {
            // 先等待代理完成 SendInput 管道帧，再读取 GetCursorInfo
            let stats = self
                .agent_client
                .query_stats()
                .map(|s| s.format_summary())
                .unwrap_or_else(|| "none".into());
            let cur = query_cursor_debug_info();
            crate::diagnostics::info(
                "hid.inject",
                &format!("结束从机受控会话: cursor=({cur}) agentStats=({stats})"),
            );
        } else {
            crate::diagnostics::info("hid.inject", "结束从机受控会话");
        }
        Some((hide_x, hide_y))
    }

    pub fn handle(&self, msg: &WireMessage) {
        match msg {
            WireMessage::HidMouseMove { dx, dy, .. } => self.handle_mouse_move(*dx, *dy),
            WireMessage::HidMouseButton {
                button, is_down, ..
            } => self.handle_mouse_button(*button, *is_down),
            WireMessage::HidScroll {
                dx,
                dy,
                is_continuous,
                ..
            } => self.handle_scroll(*dx, *dy, *is_continuous),
            WireMessage::HidKey {
                key_code, is_down, ..
            } => self.handle_key(*key_code, *is_down),
            WireMessage::HidFlagsChanged { key_code, flags } => {
                self.handle_flags_changed(*key_code, *flags)
            }
            _ => {}
        }
    }

    fn handle_mouse_move(&self, dx: f64, dy: f64) {
        let edge_drop_on = self.edge_drop_enabled.load(Ordering::SeqCst);
        let relay_receiving = self.drag_relay_receiving.load(Ordering::SeqCst);
        let relay_native_active = self.drag_relay_native_active.load(Ordering::SeqCst);
        let seamless_on = self.seamless_drag_relay_active.load(Ordering::SeqCst);
        let snip_active = crate::win32::snipaste::is_snip_overlay_active();
        let (next_x, next_y, crossed, drag_evt) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            let cand_x = st.cursor_x + dx;
            let cand_y = st.cursor_y + dy;
            let bounds = self.display.virtual_bounds();
            if st.pressed_buttons.is_empty() && !snip_active && !relay_receiving {
                let mut crossed_res: Option<(ScreenEdge, bool, f64)> = None;
                for edge in [
                    ScreenEdge::Left,
                    ScreenEdge::Right,
                    ScreenEdge::Top,
                    ScreenEdge::Bottom,
                ] {
                    if (st.exit_edges_mask & edge.bit_mask()) != 0 {
                        if let Some(norm) =
                            check_edge_crossing(cand_x, cand_y, dx, dy, bounds, edge, 1.0)
                        {
                            crossed_res = Some((edge, st.is_multi_protocol, norm));
                            break;
                        }
                    }
                }
                if let Some(res) = crossed_res {
                    (cand_x, cand_y, Some(res), None)
                } else {
                    let (cx, cy) = self.display.clamp_to_virtual(cand_x, cand_y);
                    st.cursor_x = cx;
                    st.cursor_y = cy;
                    (cx, cy, None, None)
                }
            } else {
                let (cx, cy) = self.display.clamp_to_virtual(cand_x, cand_y);
                st.cursor_x = cx;
                st.cursor_y = cy;

                let mut evt: Option<(ScreenEdge, i32, i32, bool)> = None;
                if edge_drop_on && !snip_active && !relay_receiving && !relay_native_active && st.pressed_buttons.contains(&0) {
                    let moved_enough = st
                        .drag_origin
                        .map(|(ox, oy)| (cx - ox).hypot(cy - oy) >= 12.0)
                        .unwrap_or(true);
                    let show_thresh = if seamless_on { 48.0 } else { EDGE_SHOW_THRESHOLD };
                    let hide_thresh = if seamless_on { 96.0 } else { EDGE_HIDE_THRESHOLD };
                    let mask = st.exit_edges_mask | st.return_edge.bit_mask();
                    if st.drop_panel_showing {
                        if let Some(active) = st.active_drop_edge {
                            if (mask & active.bit_mask()) == 0
                                || !is_near_edge(cx, cy, bounds, active, hide_thresh)
                            {
                                st.drop_panel_showing = false;
                                st.active_drop_edge = None;
                                evt = Some((active, cx.round() as i32, cy.round() as i32, false));
                            } else {
                                let ix = cx.round() as i32;
                                let iy = cy.round() as i32;
                                if !seamless_on
                                    || (ix - st.last_sensor_pos.0).abs() >= 120
                                    || (iy - st.last_sensor_pos.1).abs() >= 120
                                {
                                    st.last_sensor_pos = (ix, iy);
                                    evt = Some((active, ix, iy, true));
                                }
                            }
                        }
                    } else if moved_enough {
                        let candidates = [st.return_edge, ScreenEdge::Left, ScreenEdge::Right, ScreenEdge::Top, ScreenEdge::Bottom];
                        let mut matched_edge: Option<ScreenEdge> = None;
                        for edge in candidates {
                            if (mask & edge.bit_mask()) != 0
                                && is_near_edge(cx, cy, bounds, edge, show_thresh)
                            {
                                matched_edge = Some(edge);
                                break;
                            }
                        }
                        if let Some(edge) = matched_edge {
                            let ix = cx.round() as i32;
                            let iy = cy.round() as i32;
                            st.drop_panel_showing = true;
                            st.active_drop_edge = Some(edge);
                            st.last_sensor_pos = (ix, iy);
                            evt = Some((edge, ix, iy, true));
                        }
                    }
                }
                (cx, cy, None, evt)
            }
        };

        if let Some((exit_edge, is_multi, norm)) = crossed {
            let parked = self.end_remote_session();
            if is_multi {
                self.observer.on_cross_exit_edge(exit_edge, norm, parked);
            } else {
                self.observer.on_cross_return_edge(norm, parked);
            }
            return;
        }

        let diag_on = crate::diagnostics::is_enabled();
        let t0 = if diag_on { Some(std::time::Instant::now()) } else { None };
        let (ax, ay) = self.display.to_virtual_desktop_abs(next_x, next_y);
        self.send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
        if let Some(start) = t0 {
            crate::diagnostics::record_hid_inject_us(start.elapsed().as_micros() as u64);
        }

        if relay_receiving {
            self.observer
                .on_remote_drag_relay_cursor_move(next_x.round() as i32, next_y.round() as i32);
        }
        if let Some((edge, ix, iy, near_edge)) = drag_evt {
            self.observer.on_remote_edge_drag_hover(edge, ix, iy, near_edge);
        }
    }

    fn handle_mouse_button(&self, button: u8, is_down: bool) {
        if button == 0 && !is_down {
            self.drag_relay_native_active.store(false, Ordering::SeqCst);
            if self.drag_relay_receiving.swap(false, Ordering::SeqCst) {
                let mut st = self.state.lock().unwrap();
                st.pressed_buttons.remove(&0);
                st.drag_origin = None;
                drop(st);
                self.observer.on_remote_drag_relay_released();
                return;
            }
        }
        let (cx, cy, notify_end_drag) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            let mut end_drag = false;
            if is_down {
                st.pressed_buttons.insert(button);
                if button == 0 {
                    st.drag_origin = Some((st.cursor_x, st.cursor_y));
                    st.drop_panel_showing = false;
                    st.active_drop_edge = None;
                }
            } else {
                st.pressed_buttons.remove(&button);
                if button == 0 {
                    st.drag_origin = None;
                    st.active_drop_edge = None;
                    end_drag = std::mem::replace(&mut st.drop_panel_showing, false);
                }
            }
            (st.cursor_x, st.cursor_y, end_drag)
        };

        let flag = match (button, is_down) {
            (0, true) => MOUSEEVENTF_LEFTDOWN,
            (0, false) => MOUSEEVENTF_LEFTUP,
            (1, true) => MOUSEEVENTF_RIGHTDOWN,
            (1, false) => MOUSEEVENTF_RIGHTUP,
            (_, true) => MOUSEEVENTF_MIDDLEDOWN,
            (_, false) => MOUSEEVENTF_MIDDLEUP,
        };
        let (ax, ay) = self.display.to_virtual_desktop_abs(cx, cy);
        // 务必先发送 MOUSEEVENTF_LEFTUP 让 OLE DoDragDrop 完成投递，再通知关闭投送浮窗
        self.send_mouse_abs(ax, ay, flag);
        crate::diagnostics::record_mouse_button_recv();
        if notify_end_drag {
            self.observer.on_remote_end_file_drag();
        }
    }

    fn handle_scroll(&self, dx: f64, dy: f64, is_continuous: bool) {
        let (wheel_y, wheel_x) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            // Mac 触控板像素滚动使用余数累加器实现亚像素丝滑滚动（30pt * 4 = 120 WHEEL_DELTA）
            let scale_y = if is_continuous { 4.0 } else { 120.0 };
            let scale_x = if is_continuous { -4.0 } else { -120.0 };
            st.wheel_rem_y += dy * scale_y;
            st.wheel_rem_x += dx * scale_x;

            let wy = st.wheel_rem_y.trunc() as i32;
            let wx = st.wheel_rem_x.trunc() as i32;
            st.wheel_rem_y -= wy as f64;
            st.wheel_rem_x -= wx as f64;
            (wy, wx)
        };

        if wheel_y != 0 {
            self.send_mouse_wheel(MOUSEEVENTF_WHEEL, wheel_y as u32);
            crate::diagnostics::record_scroll_recv();
        }
        if wheel_x != 0 {
            self.send_mouse_wheel(MOUSEEVENTF_HWHEEL, wheel_x as u32);
            crate::diagnostics::record_scroll_recv();
        }
    }

    fn handle_key(&self, mac_kc: u16, is_down: bool) {
        let mapped = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            let Some((vk, ext)) =
                mac_keycode_to_win_vk(mac_kc, st.remote_platform, st.smart_modifier_mapping)
            else {
                return;
            };
            if is_down {
                st.pressed_vks.insert((vk, ext));
            } else {
                st.pressed_vks.remove(&(vk, ext));
            }
            (vk, ext)
        };
        self.send_vk(mapped.0, mapped.1, is_down);
        crate::diagnostics::record_key_recv();
    }

    fn handle_flags_changed(&self, mac_kc: u16, mac_flags: u64) {
        let mapped_and_down = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            let Some((vk, ext)) =
                mac_keycode_to_win_vk(mac_kc, st.remote_platform, st.smart_modifier_mapping)
            else {
                return;
            };
            let is_down = is_mac_modifier_active(mac_kc, mac_flags);
            if is_down {
                st.pressed_vks.insert((vk, ext));
            } else {
                st.pressed_vks.remove(&(vk, ext));
            }
            (vk, ext, is_down)
        };
        self.send_vk(mapped_and_down.0, mapped_and_down.1, mapped_and_down.2);
    }

    fn release_inputs(&self, cx: f64, cy: f64, btns: &[u8], vks: &[(u16, bool)]) {
        let (ax, ay) = self.display.to_virtual_desktop_abs(cx, cy);
        for &b in btns {
            let flag = match b {
                0 => MOUSEEVENTF_LEFTUP,
                1 => MOUSEEVENTF_RIGHTUP,
                _ => MOUSEEVENTF_MIDDLEUP,
            };
            self.send_mouse_abs(ax, ay, flag);
        }
        for &(vk, ext) in vks {
            self.send_vk(vk, ext, false);
        }
    }

    fn send_mouse_abs(&self, ax: i32, ay: i32, action_flag: u32) {
        if self
            .agent_client
            .send_frame(InputIpcFrame::MouseAbs {
                ax,
                ay,
                action_flag,
            })
        {
            return;
        }
        let sent = send_mouse_abs_local(ax, ay, action_flag);
        self.record_uipi_if_blocked(sent);
    }

    fn send_mouse_wheel(&self, wheel_flag: u32, amount: u32) {
        if self
            .agent_client
            .send_frame(InputIpcFrame::MouseWheel { wheel_flag, amount })
        {
            return;
        }
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: 0,
                    dy: 0,
                    mouseData: amount,
                    dwFlags: wheel_flag,
                    time: 0,
                    dwExtraInfo: INJECTED_EVENT_MAGIC,
                },
            },
        };
        let sent = unsafe { SendInput(1, &input, std::mem::size_of::<INPUT>() as i32) };
        self.record_uipi_if_blocked(sent);
    }

    fn send_vk(&self, vk: u16, extended: bool, is_down: bool) {
        if self
            .agent_client
            .send_frame(InputIpcFrame::Key {
                vk,
                extended,
                is_down,
            })
        {
            return;
        }
        let mut flags = if is_down { 0 } else { KEYEVENTF_KEYUP };
        if extended {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        let input = INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: 0,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: INJECTED_EVENT_MAGIC,
                },
            },
        };
        let sent = unsafe { SendInput(1, &input, std::mem::size_of::<INPUT>() as i32) };
        self.record_uipi_if_blocked(sent);
    }

    fn record_uipi_if_blocked(&self, sent_count: u32) {
        if sent_count == 0 && !self.uipi_warn_logged.swap(true, Ordering::Relaxed) {
            let err = unsafe { GetLastError() };
            crate::diagnostics::warn(
                "hid.inject",
                &format!(
                    "SendInput 返回 0（可能被 Windows UIPI 或 UAC 安全桌面拦截，err={err}; 建议安装系统级输入服务）"
                ),
            );
        }
    }
}

fn is_mac_modifier_active(mac_kc: u16, mac_flags: u64) -> bool {
    use crate::keymap::*;
    match mac_kc {
        MAC_VK_COMMAND | MAC_VK_RIGHT_COMMAND => (mac_flags & MAC_FLAG_COMMAND) != 0,
        MAC_VK_SHIFT | MAC_VK_RIGHT_SHIFT => (mac_flags & MAC_FLAG_SHIFT) != 0,
        MAC_VK_OPTION | MAC_VK_RIGHT_OPTION => (mac_flags & MAC_FLAG_ALTERNATE) != 0,
        MAC_VK_CONTROL | MAC_VK_RIGHT_CONTROL => (mac_flags & MAC_FLAG_CONTROL) != 0,
        MAC_VK_CAPS_LOCK => (mac_flags & MAC_FLAG_ALPHA_SHIFT) != 0,
        _ => false,
    }
}

pub fn nudge_cursor_for_ole_drag(display: &DisplayGeometry) {
    let mut pt = POINT { x: 0, y: 0 };
    unsafe {
        if GetCursorPos(&mut pt) != 0 {
            let (ax, ay) = display.to_virtual_desktop_abs(pt.x as f64, pt.y as f64);
            let _ = send_mouse_abs_local(ax, ay, MOUSEEVENTF_MOVE);
        }
    }
}

fn query_cursor_debug_info() -> String {
    unsafe {
        let mut ci: CURSORINFO = std::mem::zeroed();
        ci.cbSize = std::mem::size_of::<CURSORINFO>() as u32;
        if GetCursorInfo(&mut ci) == 0 {
            return format!("GetCursorInfoFailed={}", GetLastError());
        }
        format!(
            "showing={} flags={} pos=({},{}) handle={}",
            (ci.flags & CURSOR_SHOWING) != 0,
            ci.flags,
            ci.ptScreenPos.x,
            ci.ptScreenPos.y,
            !ci.hCursor.is_null()
        )
    }
}

fn send_mouse_abs_local(ax: i32, ay: i32, action_flag: u32) -> u32 {
    let input = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx: ax,
                dy: ay,
                mouseData: 0,
                dwFlags: action_flag | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                time: 0,
                dwExtraInfo: INJECTED_EVENT_MAGIC,
            },
        },
    };
    unsafe { SendInput(1, &input, std::mem::size_of::<INPUT>() as i32) }
}
