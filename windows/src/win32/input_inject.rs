use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
    KEYEVENTF_KEYUP, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE,
    MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL,
    MOUSEINPUT,
};

use crate::crypto::PeerPlatform;
use crate::keymap::mac_keycode_to_win_vk;
use crate::protocol::{check_edge_crossing, entry_point, ScreenEdge, WireMessage};
use crate::win32::display::DisplayGeometry;

pub const INJECTED_EVENT_MAGIC: usize = 0x4D4B564D;

pub trait InputInjectorObserver: Send + Sync {
    fn on_cross_return_edge(&self, normalized_offset: f64, parked: Option<(i32, i32)>);
    fn on_cross_exit_edge(&self, exit_edge: ScreenEdge, normalized_offset: f64, parked: Option<(i32, i32)>);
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
}

pub struct InputInjector {
    display: Arc<DisplayGeometry>,
    observer: Arc<dyn InputInjectorObserver>,
    state: Mutex<InjectorState>,
}

impl InputInjector {
    pub fn new(display: Arc<DisplayGeometry>, observer: Arc<dyn InputInjectorObserver>) -> Self {
        Self {
            display,
            observer,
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
            }),
        }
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
        }

        let (ax, ay) = self.display.to_virtual_desktop_abs(cx, cy);
        send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
    }

    pub fn end_remote_session(&self) -> Option<(i32, i32)> {
        let (was_receiving, cx, cy, btns, vks) = {
            let mut st = self.state.lock().unwrap();
            let was = st.is_receiving;
            st.is_receiving = false;
            let btns: Vec<u8> = st.pressed_buttons.drain().collect();
            let vks: Vec<(u16, bool)> = st.pressed_vks.drain().collect();
            (was, st.cursor_x, st.cursor_y, btns, vks)
        };
        release_inputs(&self.display, cx, cy, &btns, &vks);
        if !was_receiving {
            return None;
        }
        // 将从机光标安全收纳至虚拟桌面最右像素列且上下留 64px 边距，避免在屏幕上静止残留
        let bounds = self.display.virtual_bounds();
        let hide_x = (bounds.max_x() - 1.0).round() as i32;
        let hide_y = if bounds.height > 128.0 {
            cy.clamp(bounds.min_y() + 64.0, bounds.max_y() - 64.0).round() as i32
        } else {
            bounds.mid_y().round() as i32
        };
        let (ax, ay) = self.display.to_virtual_desktop_abs(hide_x as f64, hide_y as f64);
        send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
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
        let (next_x, next_y, crossed) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            let cand_x = st.cursor_x + dx;
            let cand_y = st.cursor_y + dy;
            let bounds = self.display.virtual_bounds();
            if st.pressed_buttons.is_empty() && !crate::win32::snipaste::is_snip_overlay_active() {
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
                    (cand_x, cand_y, Some(res))
                } else {
                    let (cx, cy) = self.display.clamp_to_virtual(cand_x, cand_y);
                    st.cursor_x = cx;
                    st.cursor_y = cy;
                    (cx, cy, None)
                }
            } else {
                let (cx, cy) = self.display.clamp_to_virtual(cand_x, cand_y);
                st.cursor_x = cx;
                st.cursor_y = cy;
                (cx, cy, None)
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

        let (ax, ay) = self.display.to_virtual_desktop_abs(next_x, next_y);
        send_mouse_abs(ax, ay, MOUSEEVENTF_MOVE);
    }

    fn handle_mouse_button(&self, button: u8, is_down: bool) {
        let (cx, cy) = {
            let mut st = self.state.lock().unwrap();
            if !st.is_receiving {
                return;
            }
            if is_down {
                st.pressed_buttons.insert(button);
            } else {
                st.pressed_buttons.remove(&button);
            }
            (st.cursor_x, st.cursor_y)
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
        send_mouse_abs(ax, ay, flag);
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
            send_mouse_wheel(MOUSEEVENTF_WHEEL, wheel_y as u32);
        }
        if wheel_x != 0 {
            send_mouse_wheel(MOUSEEVENTF_HWHEEL, wheel_x as u32);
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
        send_vk(mapped.0, mapped.1, is_down);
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
        send_vk(mapped_and_down.0, mapped_and_down.1, mapped_and_down.2);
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

fn release_inputs(
    display: &DisplayGeometry,
    cx: f64,
    cy: f64,
    btns: &[u8],
    vks: &[(u16, bool)],
) {
    let (ax, ay) = display.to_virtual_desktop_abs(cx, cy);
    for &b in btns {
        let flag = match b {
            0 => MOUSEEVENTF_LEFTUP,
            1 => MOUSEEVENTF_RIGHTUP,
            _ => MOUSEEVENTF_MIDDLEUP,
        };
        send_mouse_abs(ax, ay, flag);
    }
    for &(vk, ext) in vks {
        send_vk(vk, ext, false);
    }
}

fn send_mouse_abs(ax: i32, ay: i32, action_flag: u32) {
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
    unsafe {
        SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
    }
}

fn send_mouse_wheel(wheel_flag: u32, amount: u32) {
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
    unsafe {
        SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
    }
}

fn send_vk(vk: u16, extended: bool, is_down: bool) {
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
    unsafe {
        SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
    }
}
