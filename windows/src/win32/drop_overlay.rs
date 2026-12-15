use std::ffi::{c_void, OsString};
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

use windows_sys::core::{GUID, HRESULT};
use windows_sys::Win32::Foundation::{
    E_NOINTERFACE, E_POINTER, HGLOBAL, HWND, LPARAM, LRESULT, POINTL, RECT, S_OK, WPARAM,
};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, CreateFontW, CreatePen, CreateSolidBrush, DeleteObject, DrawTextW, EndPaint,
    FillRect, InvalidateRect, RoundRect, SelectObject, SetBkMode, SetTextColor,
    CLEARTYPE_QUALITY, DT_CENTER, DT_VCENTER, DT_WORDBREAK, PAINTSTRUCT, PS_DASH, TRANSPARENT,
};
use windows_sys::Win32::System::Com::{FORMATETC, STGMEDIUM, TYMED_HGLOBAL};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Ole::{
    RegisterDragDrop, ReleaseStgMedium, RevokeDragDrop, CF_HDROP, DROPEFFECT_COPY, DROPEFFECT_NONE,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;
use windows_sys::Win32::UI::Shell::{DragQueryFileW, HDROP};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, RegisterClassW, SetLayeredWindowAttributes, SetWindowPos,
    ShowWindow, HWND_TOPMOST, LWA_ALPHA, SWP_NOACTIVATE, SW_HIDE, SW_SHOWNOACTIVATE, WM_PAINT,
    WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use crate::protocol::ScreenEdge;
use crate::win32::display::DisplayGeometry;

const IID_IUNKNOWN: GUID = GUID {
    data1: 0x0000_0000,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

const IID_IDROPTARGET: GUID = GUID {
    data1: 0x0000_0122,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

#[repr(C)]
struct IDataObjectRaw {
    vtbl: *const IDataObjectVtbl,
}

#[repr(C)]
struct IDataObjectVtbl {
    query_interface: unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
    release: unsafe extern "system" fn(*mut c_void) -> u32,
    get_data: unsafe extern "system" fn(*mut c_void, *const FORMATETC, *mut STGMEDIUM) -> HRESULT,
}

#[repr(C)]
struct IDropTargetVtbl {
    query_interface: unsafe extern "system" fn(*mut DropTargetCom, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut DropTargetCom) -> u32,
    release: unsafe extern "system" fn(*mut DropTargetCom) -> u32,
    drag_enter: unsafe extern "system" fn(*mut DropTargetCom, *mut c_void, u32, POINTL, *mut u32) -> HRESULT,
    drag_over: unsafe extern "system" fn(*mut DropTargetCom, u32, POINTL, *mut u32) -> HRESULT,
    drag_leave: unsafe extern "system" fn(*mut DropTargetCom) -> HRESULT,
    drop: unsafe extern "system" fn(*mut DropTargetCom, *mut c_void, u32, POINTL, *mut u32) -> HRESULT,
}

#[repr(C)]
struct DropTargetCom {
    vtbl: *const IDropTargetVtbl,
    ref_count: AtomicU32,
    hwnd: HWND,
    state: Arc<Mutex<DropVisualState>>,
    on_drop: Arc<dyn Fn(Vec<PathBuf>) + Send + Sync>,
    on_relay_enter: Arc<dyn Fn(Vec<PathBuf>, ScreenEdge) + Send + Sync>,
}

struct DropVisualState {
    target_name: String,
    hovered: bool,
    pending_hide: bool,
    visible: bool,
    relay_sensor_mode: bool,
    edge: ScreenEdge,
    last_rect: RECT,
}

static DROP_TARGET_VTBL: IDropTargetVtbl = IDropTargetVtbl {
    query_interface: dt_query_interface,
    add_ref: dt_add_ref,
    release: dt_release,
    drag_enter: dt_drag_enter,
    drag_over: dt_drag_over,
    drag_leave: dt_drag_leave,
    drop: dt_drop,
};

unsafe extern "system" fn dt_query_interface(
    this: *mut DropTargetCom,
    riid: *const GUID,
    ppv: *mut *mut c_void,
) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    let guid = &*riid;
    if guid_eq(guid, &IID_IUNKNOWN) || guid_eq(guid, &IID_IDROPTARGET) {
        *ppv = this as *mut c_void;
        dt_add_ref(this);
        S_OK
    } else {
        *ppv = std::ptr::null_mut();
        E_NOINTERFACE
    }
}

unsafe extern "system" fn dt_add_ref(this: *mut DropTargetCom) -> u32 {
    (*this).ref_count.fetch_add(1, Ordering::Relaxed) + 1
}

unsafe extern "system" fn dt_release(this: *mut DropTargetCom) -> u32 {
    let prev = (*this).ref_count.fetch_sub(1, Ordering::Release);
    if prev == 1 {
        std::sync::atomic::fence(Ordering::Acquire);
        drop(Box::from_raw(this));
    }
    prev - 1
}

unsafe extern "system" fn dt_drag_enter(
    this: *mut DropTargetCom,
    data_obj: *mut c_void,
    _key_state: u32,
    _pt: POINTL,
    effect: *mut u32,
) -> HRESULT {
    let paths = extract_hdrop_paths(data_obj);
    let has_files = !paths.is_empty();
    let (is_sensor, edge) = {
        let mut st = (*this).state.lock().unwrap();
        if st.relay_sensor_mode && has_files {
            st.hovered = false;
            st.pending_hide = false;
            st.visible = false;
            st.relay_sensor_mode = false;
            (true, st.edge)
        } else {
            st.hovered = has_files;
            (false, st.edge)
        }
    };
    if is_sensor {
        if !effect.is_null() {
            *effect = DROPEFFECT_NONE;
        }
        let _ = ShowWindow((*this).hwnd, SW_HIDE);
        ((*this).on_relay_enter)(paths, edge);
        return S_OK;
    }
    if !effect.is_null() {
        *effect = if has_files { DROPEFFECT_COPY } else { DROPEFFECT_NONE };
    }
    let _ = InvalidateRect((*this).hwnd, std::ptr::null(), 1);
    S_OK
}

unsafe extern "system" fn dt_drag_over(
    this: *mut DropTargetCom,
    _key_state: u32,
    _pt: POINTL,
    effect: *mut u32,
) -> HRESULT {
    let hovered = (*this).state.lock().unwrap().hovered;
    if !effect.is_null() {
        *effect = if hovered { DROPEFFECT_COPY } else { DROPEFFECT_NONE };
    }
    S_OK
}

unsafe extern "system" fn dt_drag_leave(this: *mut DropTargetCom) -> HRESULT {
    let should_hide = {
        let mut st = (*this).state.lock().unwrap();
        st.hovered = false;
        let pending = st.pending_hide;
        st.pending_hide = false;
        if pending {
            st.visible = false;
        }
        pending
    };
    if should_hide {
        let _ = ShowWindow((*this).hwnd, SW_HIDE);
    } else {
        let _ = InvalidateRect((*this).hwnd, std::ptr::null(), 1);
    }
    S_OK
}

unsafe extern "system" fn dt_drop(
    this: *mut DropTargetCom,
    data_obj: *mut c_void,
    _key_state: u32,
    _pt: POINTL,
    effect: *mut u32,
) -> HRESULT {
    let paths = extract_hdrop_paths(data_obj);
    {
        let mut st = (*this).state.lock().unwrap();
        st.hovered = false;
        st.pending_hide = false;
        st.visible = false;
    }
    let _ = ShowWindow((*this).hwnd, SW_HIDE);

    if paths.is_empty() {
        if !effect.is_null() {
            *effect = DROPEFFECT_NONE;
        }
        return S_OK;
    }
    if !effect.is_null() {
        *effect = DROPEFFECT_COPY;
    }
    ((*this).on_drop)(paths);
    S_OK
}

unsafe fn extract_hdrop_paths(data_obj: *mut c_void) -> Vec<PathBuf> {
    if data_obj.is_null() {
        return Vec::new();
    }
    let raw = &*(data_obj as *const IDataObjectRaw);
    let fmt = FORMATETC {
        cfFormat: CF_HDROP,
        ptd: std::ptr::null_mut(),
        dwAspect: 1, // DVASPECT_CONTENT
        lindex: -1,
        tymed: TYMED_HGLOBAL as u32,
    };
    let mut medium: STGMEDIUM = std::mem::zeroed();
    let hr = ((*raw.vtbl).get_data)(data_obj, &fmt, &mut medium);
    if hr < 0 {
        return Vec::new();
    }

    let mut out = Vec::new();
    if medium.tymed == TYMED_HGLOBAL as u32 {
        let hglobal = medium.u.hGlobal as HGLOBAL;
        if !hglobal.is_null() {
            let hdrop = hglobal as HDROP;
            let count = DragQueryFileW(hdrop, u32::MAX, std::ptr::null_mut(), 0);
            for i in 0..count {
                let len = DragQueryFileW(hdrop, i, std::ptr::null_mut(), 0);
                if len > 0 {
                    let mut buf = vec![0u16; len as usize + 1];
                    let copied = DragQueryFileW(hdrop, i, buf.as_mut_ptr(), buf.len() as u32);
                    if copied > 0 {
                        out.push(PathBuf::from(OsString::from_wide(&buf[..copied as usize])));
                    }
                }
            }
        }
    }
    ReleaseStgMedium(&mut medium);
    out
}

fn guid_eq(a: &GUID, b: &GUID) -> bool {
    a.data1 == b.data1 && a.data2 == b.data2 && a.data3 == b.data3 && a.data4 == b.data4
}

pub struct EdgeDropOverlay {
    hwnd: HWND,
    state: Arc<Mutex<DropVisualState>>,
    drop_target_ptr: *mut DropTargetCom,
}

unsafe impl Send for EdgeDropOverlay {}
unsafe impl Sync for EdgeDropOverlay {}

impl EdgeDropOverlay {
    /// 必须在主 UI 线程（已调用 OleInitialize）中创建
    pub fn create(
        on_drop: Arc<dyn Fn(Vec<PathBuf>) + Send + Sync>,
        on_relay_enter: Arc<dyn Fn(Vec<PathBuf>, ScreenEdge) + Send + Sync>,
    ) -> Self {
        let state = Arc::new(Mutex::new(DropVisualState {
            target_name: "对端设备".into(),
            hovered: false,
            pending_hide: false,
            visible: false,
            relay_sensor_mode: false,
            edge: ScreenEdge::Right,
            last_rect: RECT {
                left: 0,
                top: 0,
                right: 0,
                bottom: 0,
            },
        }));

        unsafe {
            let hmod = GetModuleHandleW(std::ptr::null());
            let cls_name: Vec<u16> = "MagicKVMEdgeDropWnd\0".encode_utf16().collect();
            let state_ptr = Arc::into_raw(Arc::clone(&state)) as *mut c_void;

            unsafe extern "system" fn wnd_proc(
                hwnd: HWND,
                msg: u32,
                wparam: WPARAM,
                lparam: LPARAM,
            ) -> LRESULT {
                if msg == WM_PAINT {
                    let user_ptr =
                        windows_sys::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(hwnd, -21)
                            as *const Mutex<DropVisualState>;
                    let (target_name, hovered) = if !user_ptr.is_null() {
                        let st = (&*user_ptr).lock().unwrap();
                        (st.target_name.clone(), st.hovered)
                    } else {
                        ("对端设备".to_string(), false)
                    };

                    let mut ps: PAINTSTRUCT = std::mem::zeroed();
                    let hdc = BeginPaint(hwnd, &mut ps);
                    let mut rc: RECT = std::mem::zeroed();
                    let _ = windows_sys::Win32::UI::WindowsAndMessaging::GetClientRect(hwnd, &mut rc);

                    // 暗色 Studio 风格背景与悬停高亮蓝 (COLORREF 为 0x00BBGGRR)
                    let bg_color = if hovered { 0x008C_4E_1E } else { 0x002B_1F_1A };
                    let bg_brush = CreateSolidBrush(bg_color);
                    let _ = FillRect(hdc, &rc, bg_brush);
                    let _ = DeleteObject(bg_brush as _);

                    let border_color = if hovered { 0x00FF_B8_60 } else { 0x008E_80_74 };
                    let pen = CreatePen(PS_DASH as i32, 2, border_color);
                    let old_pen = SelectObject(hdc, pen as _);
                    let inner_brush = CreateSolidBrush(bg_color);
                    let old_brush = SelectObject(hdc, inner_brush as _);
                    let _ = RoundRect(hdc, 5, 5, rc.right - 5, rc.bottom - 5, 16, 16);
                    SelectObject(hdc, old_brush);
                    SelectObject(hdc, old_pen);
                    let _ = DeleteObject(pen as _);
                    let _ = DeleteObject(inner_brush as _);

                    let font_name: Vec<u16> = "Microsoft YaHei UI\0".encode_utf16().collect();
                    let font = CreateFontW(
                        -16,
                        0,
                        0,
                        0,
                        600,
                        0,
                        0,
                        0,
                        1,
                        0,
                        0,
                        CLEARTYPE_QUALITY as u32,
                        0,
                        font_name.as_ptr(),
                    );
                    let old_font = SelectObject(hdc, font as _);
                    SetBkMode(hdc, TRANSPARENT as i32);
                    SetTextColor(hdc, 0x00FF_FF_FF);

                    let label = if hovered {
                        format!("松开立即传至\n{target_name}")
                    } else {
                        "拖至此处\n极速发送".to_string()
                    };
                    let mut wlabel: Vec<u16> = label.encode_utf16().collect();
                    let mut text_rc = RECT {
                        left: 10,
                        top: (rc.bottom - rc.top) / 2 - 26,
                        right: rc.right - 10,
                        bottom: rc.bottom - 10,
                    };
                    DrawTextW(
                        hdc,
                        wlabel.as_mut_ptr(),
                        wlabel.len() as i32,
                        &mut text_rc,
                        DT_CENTER | DT_VCENTER | DT_WORDBREAK,
                    );
                    SelectObject(hdc, old_font);
                    let _ = DeleteObject(font as _);
                    EndPaint(hwnd, &ps);
                    return 0;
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
                110,
                360,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                hmod,
                std::ptr::null(),
            );

            let mut drop_ptr = std::ptr::null_mut();
            if !hwnd.is_null() {
                windows_sys::Win32::UI::WindowsAndMessaging::SetWindowLongPtrW(
                    hwnd,
                    -21,
                    state_ptr as isize,
                );
                let _ = SetLayeredWindowAttributes(hwnd, 0, 232, LWA_ALPHA);

                let com_obj = Box::new(DropTargetCom {
                    vtbl: &DROP_TARGET_VTBL,
                    ref_count: AtomicU32::new(1),
                    hwnd,
                    state: Arc::clone(&state),
                    on_drop,
                    on_relay_enter,
                });
                drop_ptr = Box::into_raw(com_obj);
                let _ = RegisterDragDrop(hwnd, drop_ptr as *mut _);
            } else {
                drop(Arc::from_raw(state_ptr as *const Mutex<DropVisualState>));
            }

            Self {
                hwnd,
                state,
                drop_target_ptr: drop_ptr,
            }
        }
    }

    pub fn show(
        &self,
        edge: ScreenEdge,
        cursor_pos: Option<(i32, i32)>,
        display: &DisplayGeometry,
        target_name: &str,
    ) {
        if self.hwnd.is_null() {
            return;
        }
        {
            let mut st = self.state.lock().unwrap();
            st.pending_hide = false;
            if st.visible && st.edge == edge {
                if let Some((cx, cy)) = cursor_pos {
                    let r = st.last_rect;
                    if cx >= r.left - 24 && cx <= r.right + 24 && cy >= r.top - 24 && cy <= r.bottom + 24 {
                        if st.target_name != target_name {
                            st.target_name = target_name.to_string();
                            drop(st);
                            unsafe {
                                let _ = InvalidateRect(self.hwnd, std::ptr::null(), 1);
                            }
                        }
                        return;
                    }
                } else {
                    return;
                }
            }
        }

        let b = display.virtual_bounds();
        let margin = 8i32;
        let (x, y, w, h) = match edge {
            ScreenEdge::Left => {
                let w = 112;
                let h = (b.height * 0.45).min(380.0).max(200.0) as i32;
                let anchor_y = cursor_pos.map(|p| p.1).unwrap_or_else(|| b.mid_y().round() as i32);
                let min_y = b.min_y() as i32 + margin;
                let max_y = (b.max_y() as i32 - h - margin).max(min_y);
                (b.min_x() as i32 + margin, (anchor_y - h / 2).clamp(min_y, max_y), w, h)
            }
            ScreenEdge::Right => {
                let w = 112;
                let h = (b.height * 0.45).min(380.0).max(200.0) as i32;
                let anchor_y = cursor_pos.map(|p| p.1).unwrap_or_else(|| b.mid_y().round() as i32);
                let min_y = b.min_y() as i32 + margin;
                let max_y = (b.max_y() as i32 - h - margin).max(min_y);
                (b.max_x() as i32 - w - margin, (anchor_y - h / 2).clamp(min_y, max_y), w, h)
            }
            ScreenEdge::Top => {
                let w = (b.width * 0.35).min(420.0).max(240.0) as i32;
                let h = 92;
                let anchor_x = cursor_pos.map(|p| p.0).unwrap_or_else(|| b.mid_x().round() as i32);
                let min_x = b.min_x() as i32 + margin;
                let max_x = (b.max_x() as i32 - w - margin).max(min_x);
                ((anchor_x - w / 2).clamp(min_x, max_x), b.min_y() as i32 + margin, w, h)
            }
            ScreenEdge::Bottom => {
                let w = (b.width * 0.35).min(420.0).max(240.0) as i32;
                let h = 92;
                let anchor_x = cursor_pos.map(|p| p.0).unwrap_or_else(|| b.mid_x().round() as i32);
                let min_x = b.min_x() as i32 + margin;
                let max_x = (b.max_x() as i32 - w - margin).max(min_x);
                ((anchor_x - w / 2).clamp(min_x, max_x), b.max_y() as i32 - h - margin, w, h)
            }
        };

        {
            let mut st = self.state.lock().unwrap();
            st.target_name = target_name.to_string();
            st.hovered = false;
            st.pending_hide = false;
            st.visible = true;
            st.relay_sensor_mode = false;
            st.edge = edge;
            st.last_rect = RECT {
                left: x,
                top: y,
                right: x + w,
                bottom: y + h,
            };
        }

        unsafe {
            let _ = SetLayeredWindowAttributes(self.hwnd, 0, 232, LWA_ALPHA);
            let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
            let _ = InvalidateRect(self.hwnd, std::ptr::null(), 1);
            let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            // 若用户左键仍在拖拽中，立即补发一帧当前位置 0 位移移动事件使 OLE DoDragDrop 触发 DragEnter
            if (GetAsyncKeyState(0x01) as u16 & 0x8000) != 0 {
                crate::win32::input_inject::nudge_cursor_for_ole_drag(display);
            }
        }
    }

    /// 无缝接力拖拽模式：在屏幕边缘放置极细（6px）全透明感应带，一旦 DragEnter 捕获到 CF_HDROP 文件列表即刻切屏接力
    pub fn show_relay_sensor(
        &self,
        edge: ScreenEdge,
        cursor_pos: Option<(i32, i32)>,
        display: &DisplayGeometry,
    ) {
        if self.hwnd.is_null() {
            return;
        }
        {
            let st = self.state.lock().unwrap();
            if st.visible && st.relay_sensor_mode && st.edge == edge {
                if let Some((cx, cy)) = cursor_pos {
                    let r = st.last_rect;
                    if cx >= r.left - 48 && cx <= r.right + 48 && cy >= r.top - 48 && cy <= r.bottom + 48 {
                        return;
                    }
                } else {
                    return;
                }
            }
        }
        let b = display.virtual_bounds();
        let thickness = 6i32;
        let span_v = (b.height * 0.55).min(520.0).max(240.0) as i32;
        let span_h = (b.width * 0.45).min(560.0).max(260.0) as i32;
        let (x, y, w, h) = match edge {
            ScreenEdge::Left => {
                let anchor_y = cursor_pos.map(|p| p.1).unwrap_or_else(|| b.mid_y().round() as i32);
                let min_y = b.min_y() as i32;
                let max_y = (b.max_y() as i32 - span_v).max(min_y);
                (b.min_x() as i32, (anchor_y - span_v / 2).clamp(min_y, max_y), thickness, span_v)
            }
            ScreenEdge::Right => {
                let anchor_y = cursor_pos.map(|p| p.1).unwrap_or_else(|| b.mid_y().round() as i32);
                let min_y = b.min_y() as i32;
                let max_y = (b.max_y() as i32 - span_v).max(min_y);
                (b.max_x() as i32 - thickness, (anchor_y - span_v / 2).clamp(min_y, max_y), thickness, span_v)
            }
            ScreenEdge::Top => {
                let anchor_x = cursor_pos.map(|p| p.0).unwrap_or_else(|| b.mid_x().round() as i32);
                let min_x = b.min_x() as i32;
                let max_x = (b.max_x() as i32 - span_h).max(min_x);
                ((anchor_x - span_h / 2).clamp(min_x, max_x), b.min_y() as i32, span_h, thickness)
            }
            ScreenEdge::Bottom => {
                let anchor_x = cursor_pos.map(|p| p.0).unwrap_or_else(|| b.mid_x().round() as i32);
                let min_x = b.min_x() as i32;
                let max_x = (b.max_x() as i32 - span_h).max(min_x);
                ((anchor_x - span_h / 2).clamp(min_x, max_x), b.max_y() as i32 - thickness, span_h, thickness)
            }
        };

        {
            let mut st = self.state.lock().unwrap();
            st.hovered = false;
            st.pending_hide = false;
            st.visible = true;
            st.relay_sensor_mode = true;
            st.edge = edge;
            st.last_rect = RECT {
                left: x,
                top: y,
                right: x + w,
                bottom: y + h,
            };
        }

        unsafe {
            let _ = SetLayeredWindowAttributes(self.hwnd, 0, 1, LWA_ALPHA);
            let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
            let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            if (GetAsyncKeyState(0x01) as u16 & 0x8000) != 0 {
                crate::win32::input_inject::nudge_cursor_for_ole_drag(display);
            }
        }
    }

    /// 松手瞬间若光标正悬停在投送条内，等待系统 OLE DoDragDrop 完成 Drop 回调后再隐藏
    pub fn hide_if_not_hovered(&self) {
        if self.hwnd.is_null() {
            return;
        }
        let should_hide_now = {
            let mut st = self.state.lock().unwrap();
            if st.hovered {
                st.pending_hide = true;
                false
            } else {
                st.pending_hide = false;
                st.hovered = false;
                st.visible = false;
                true
            }
        };
        if should_hide_now {
            unsafe {
                let _ = ShowWindow(self.hwnd, SW_HIDE);
            }
        }
    }

    pub fn hide(&self) {
        if self.hwnd.is_null() {
            return;
        }
        {
            let mut st = self.state.lock().unwrap();
            st.hovered = false;
            st.pending_hide = false;
            st.visible = false;
        }
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
    }
}

impl Drop for EdgeDropOverlay {
    fn drop(&mut self) {
        if !self.hwnd.is_null() {
            unsafe {
                let _ = RevokeDragDrop(self.hwnd);
            }
        }
        if !self.drop_target_ptr.is_null() {
            unsafe {
                dt_release(self.drop_target_ptr);
            }
            self.drop_target_ptr = std::ptr::null_mut();
        }
    }
}
