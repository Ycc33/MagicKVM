use std::ffi::c_void;
use std::io::Cursor;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, BitBlt, CreateCompatibleDC, CreateDIBSection, CreateFontW, CreatePen,
    CreateSolidBrush, DeleteDC, DeleteObject, Ellipse, EndPaint, FillRect, GdiFlush,
    GetDC, InvalidateRect, LineTo, MoveToEx, Polygon, Rectangle, ReleaseDC, RoundRect, SelectObject,
    SetBkMode, SetBrushOrgEx, SetStretchBltMode, SetTextColor, StretchDIBits, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, CLEARTYPE_QUALITY, DIB_RGB_COLORS, HALFTONE, HDC,
    HGDIOBJ, PAINTSTRUCT, PS_SOLID, SRCCOPY, TRANSPARENT,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
    EnumWindows, GetCursorPos, GetForegroundWindow, GetWindowRect, GetWindowTextLengthW,
    GetWindowTextW, IsIconic, IsWindowVisible, LoadCursorW, PostMessageW, RegisterClassW,
    SendMessageW, SetForegroundWindow, SetLayeredWindowAttributes, SetWindowLongPtrW,
    SetWindowPos, ShowWindow, TrackPopupMenu, GetWindowLongPtrW, HWND_TOPMOST, IDC_ARROW,
    IDC_CROSS, IDC_HAND, IDC_SIZEALL, LWA_ALPHA, MF_SEPARATOR, MF_STRING, SWP_NOACTIVATE,
    SWP_NOMOVE, SWP_NOZORDER, SW_SHOW, TPM_LEFTALIGN, TPM_TOPALIGN, WM_COMMAND, WM_DESTROY, WM_ERASEBKGND,
    WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDBLCLK, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE, WM_MOUSEWHEEL,
    WM_NCHITTEST, WM_PAINT, WM_RBUTTONUP, WM_SETCURSOR, WNDCLASSW, WS_BORDER, WS_CHILD,
    WS_EX_LAYERED, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP, WS_VISIBLE, HTCAPTION,
};
use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetKeyState, ReleaseCapture, SetCapture, SetFocus};

use crate::canvas_ui::{PixelCanvas, SnipIcon};
use crate::protocol::ScreenBounds;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WinTool {
    Select,
    Rect,
    Ellipse,
    Arrow,
    Pen,
    Highlighter,
    Mosaic,
    Text,
    Eraser,
}

const COLOR_PRESETS: [(u32, &str); 8] = [
    (0x003D_3DF5, "红"), // COLORREF = 0x00BBGGRR
    (0x0024_94FA, "橙"),
    (0x0029_D6FA, "黄"),
    (0x006B_D12E, "绿"),
    (0x00EB_C81C, "青"),
    (0x00F7_8020, "蓝"),
    (0x00F7_5693, "紫"),
    (0x00FA_FA_FA, "白"),
];

const WIDTH_PRESETS: [(i32, &str); 3] = [(2, "细"), (4, "中"), (8, "粗")];

#[derive(Clone)]
enum WinAnnotation {
    Rect { x1: i32, y1: i32, x2: i32, y2: i32, color: u32, width: i32 },
    Ellipse { x1: i32, y1: i32, x2: i32, y2: i32, color: u32, width: i32 },
    Arrow { x1: i32, y1: i32, x2: i32, y2: i32, color: u32, width: i32, has_arrowhead: bool },
    Pen { pts: Vec<(i32, i32)>, color: u32, width: i32 },
    Highlighter { pts: Vec<(i32, i32)>, color: u32, width: i32 },
    Mosaic { pts: Vec<(i32, i32)>, radius: i32 },
    Text { x: i32, y: i32, text: String, color: u32, font_px: i32 },
}

pub struct SnipCallbacks {
    pub on_copy_png: Arc<dyn Fn(Vec<u8>) + Send + Sync>,
    pub on_copy_color: Arc<dyn Fn(String) + Send + Sync>,
    pub on_share_png: Arc<dyn Fn(Vec<u8>) + Send + Sync>,
    pub on_save_png: Arc<dyn Fn(Vec<u8>) + Send + Sync>,
    pub on_pin_count_changed: Arc<dyn Fn(usize) + Send + Sync>,
    pub can_share: Arc<dyn Fn() -> bool + Send + Sync>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DragMode {
    None,
    Creating { ax: i32, ay: i32 },
    Moving { lx: i32, ly: i32 },
    Resizing { handle: usize },
    Drawing,
    Erasing,
}

#[derive(Clone)]
struct ToolbarButtonRect {
    rect: RECT,
    icon: Option<SnipIcon>,
    label: String,
    tip: &'static str,
    action: ToolbarAction,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ToolbarAction {
    Tool(WinTool),
    ArrowHead(bool),
    TextSizeBadge,
    Color(usize),
    Width(usize),
    Undo,
    Redo,
    Save,
    Pin,
    Share,
    Cancel,
    Copy,
}

struct SnipOverlayState {
    bounds: ScreenBounds,
    w: i32,
    h: i32,
    orig_bgra: Vec<u8>,
    dim_bgra: Vec<u8>,
    selection: Option<RECT>,
    detected_windows: Vec<RECT>,
    hovered_window: Option<RECT>,
    pending_window_candidate: Option<RECT>,
    drag_mode: DragMode,
    hover_x: i32,
    hover_y: i32,
    active_tool: WinTool,
    arrow_has_head: bool,
    color_idx: usize,
    width_idx: usize,
    text_font_px: i32,
    annotations: Vec<WinAnnotation>,
    undo_history: Vec<Vec<WinAnnotation>>,
    redo_history: Vec<Vec<WinAnnotation>>,
    erased_in_stroke: bool,
    draft: Option<WinAnnotation>,
    draft_x0: i32,
    draft_y0: i32,
    draft_pts: Vec<(i32, i32)>,
    toolbar_items: Vec<ToolbarButtonRect>,
    toolbar_separators: Vec<(i32, i32, i32)>,
    toolbar_rect: RECT,
    secondary_rect: Option<RECT>,
    dpi_scale: f32,
    text_edit_hwnd: HWND,
    text_edit_font: HGDIOBJ,
    text_anchor_x: i32,
    text_anchor_y: i32,
    callbacks: SnipCallbacks,
}

struct SendHwnd(HWND);
unsafe impl Send for SendHwnd {}
unsafe impl Sync for SendHwnd {}
unsafe impl Send for SnipOverlayState {}

static ACTIVE_SNIP: OnceLock<Mutex<Option<(SendHwnd, Box<SnipOverlayState>)>>> = OnceLock::new();
static SNIP_OVERLAY_ACTIVE: AtomicBool = AtomicBool::new(false);
static PREV_FOREGROUND: AtomicIsize = AtomicIsize::new(0);
static PINNED_MANAGER: OnceLock<Mutex<Vec<usize>>> = OnceLock::new();
static SNIP_CLASS_REG: OnceLock<()> = OnceLock::new();
static PIN_CLASS_REG: OnceLock<()> = OnceLock::new();

pub fn is_snip_overlay_active() -> bool {
    SNIP_OVERLAY_ACTIVE.load(Ordering::Relaxed)
}

pub fn start_snip_overlay(bounds: ScreenBounds, callbacks: SnipCallbacks) {
    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
    if cell.lock().unwrap().is_some() {
        return;
    }

    let w = (bounds.width as i32).max(1);
    let h = (bounds.height as i32).max(1);
    let vx = bounds.x as i32;
    let vy = bounds.y as i32;

    let Some(orig_bgra) = capture_virtual_screen_bgra(vx, vy, w, h) else {
        return;
    };
    let mut dim_bgra = orig_bgra.clone();
    for px in dim_bgra.chunks_exact_mut(4) {
        px[0] = (px[0] as u16 * 52 / 100) as u8;
        px[1] = (px[1] as u16 * 52 / 100) as u8;
        px[2] = (px[2] as u16 * 52 / 100) as u8;
    }

    let mut pt = POINT { x: 0, y: 0 };
    unsafe {
        let _ = GetCursorPos(&mut pt);
    }
    let init_hx = (pt.x - vx).clamp(0, w - 1);
    let init_hy = (pt.y - vy).clamp(0, h - 1);
    let detected_windows = unsafe { enumerate_visible_windows(vx, vy, w, h) };
    let hovered_window = hit_detected_window(&detected_windows, w, h, init_hx, init_hy);

    let dpi = unsafe { GetDpiForSystem() };
    let dpi_scale = ((dpi as f32) / 96.0).clamp(1.0, 2.5);

    let state = Box::new(SnipOverlayState {
        bounds,
        w,
        h,
        orig_bgra,
        dim_bgra,
        selection: None,
        detected_windows,
        hovered_window,
        pending_window_candidate: None,
        drag_mode: DragMode::None,
        hover_x: init_hx,
        hover_y: init_hy,
        active_tool: WinTool::Select,
        arrow_has_head: true,
        color_idx: 0,
        width_idx: 1,
        text_font_px: 20,
        annotations: Vec::new(),
        undo_history: Vec::new(),
        redo_history: Vec::new(),
        erased_in_stroke: false,
        draft: None,
        draft_x0: 0,
        draft_y0: 0,
        draft_pts: Vec::new(),
        toolbar_items: Vec::new(),
        toolbar_separators: Vec::new(),
        toolbar_rect: RECT { left: 0, top: 0, right: 0, bottom: 0 },
        secondary_rect: None,
        dpi_scale,
        text_edit_hwnd: std::ptr::null_mut(),
        text_edit_font: std::ptr::null_mut(),
        text_anchor_x: 0,
        text_anchor_y: 0,
        callbacks,
    });

    unsafe {
        let hmod = GetModuleHandleW(std::ptr::null());
        let cls_name = to_w("MagicKVMSnipOverlayWnd");
        SNIP_CLASS_REG.get_or_init(|| {
            let wc = WNDCLASSW {
                style: 0x0008, // CS_DBLCLKS
                lpfnWndProc: Some(snip_wnd_proc),
                cbClsExtra: 0,
                cbWndExtra: 0,
                hInstance: hmod,
                hIcon: std::ptr::null_mut(),
                hCursor: LoadCursorW(std::ptr::null_mut(), IDC_CROSS),
                hbrBackground: std::ptr::null_mut(),
                lpszMenuName: std::ptr::null(),
                lpszClassName: cls_name.as_ptr(),
            };
            RegisterClassW(&wc);
        });

        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            cls_name.as_ptr(),
            cls_name.as_ptr(),
            WS_POPUP,
            vx,
            vy,
            w,
            h,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            hmod,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            return;
        }
        let prev_fg = GetForegroundWindow();
        PREV_FOREGROUND.store(prev_fg as isize, Ordering::SeqCst);
        *cell.lock().unwrap() = Some((SendHwnd(hwnd), state));
        SNIP_OVERLAY_ACTIVE.store(true, Ordering::SeqCst);
        let _ = ShowWindow(hwnd, SW_SHOW);
        let _ = SetForegroundWindow(hwnd);
        let _ = SetFocus(hwnd);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
    }
}

pub fn show_pinned_from_png(
    png_data: &[u8],
    pos_x: Option<i32>,
    pos_y: Option<i32>,
    bounds: ScreenBounds,
    callbacks: SnipCallbacks,
) {
    let Some((w, h, bgra)) = decode_png_to_bgra(png_data) else {
        return;
    };
    let (init_x, init_y, init_w, init_h) = if let (Some(x), Some(y)) = (pos_x, pos_y) {
        (x, y, w as i32, h as i32)
    } else {
        // 远端发来的贴图默认靠主屏右上角显示，超宽超高按 75% 等比缩放
        let max_w = (bounds.width * 0.75).max(100.0);
        let max_h = (bounds.height * 0.75).max(100.0);
        let mut dw = w as f64;
        let mut dh = h as f64;
        if dw > max_w || dh > max_h {
            let ratio = (max_w / dw).min(max_h / dh);
            dw = (dw * ratio).round();
            dh = (dh * ratio).round();
        }
        let existing_cnt = pinned_count() as i32;
        let cascade = (existing_cnt % 5) * 26;
        let x = (bounds.max_x() as i32 - dw as i32 - 36 - cascade).max(bounds.min_x() as i32 + 24);
        let y = (bounds.min_y() as i32 + 36 + cascade).min(bounds.max_y() as i32 - dh as i32 - 24);
        (x, y, dw as i32, dh as i32)
    };

    create_pinned_window(
        w as i32,
        h as i32,
        bgra,
        png_data.to_vec(),
        init_x,
        init_y,
        init_w,
        init_h,
        callbacks,
    );
}

pub fn close_all_pinned_windows() {
    let list = PINNED_MANAGER.get_or_init(|| Mutex::new(Vec::new()));
    let hwnds: Vec<HWND> = list
        .lock()
        .unwrap()
        .drain(..)
        .map(|v| v as HWND)
        .collect();
    for hwnd in hwnds {
        unsafe {
            let _ = DestroyWindow(hwnd);
        }
    }
}

pub fn pinned_count() -> usize {
    PINNED_MANAGER
        .get_or_init(|| Mutex::new(Vec::new()))
        .lock()
        .unwrap()
        .len()
}

// MARK: - 抓屏与像素操作

fn capture_virtual_screen_bgra(vx: i32, vy: i32, w: i32, h: i32) -> Option<Vec<u8>> {
    unsafe {
        let screen_dc = GetDC(std::ptr::null_mut());
        if screen_dc.is_null() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.is_null() {
            ReleaseDC(std::ptr::null_mut(), screen_dc);
            return None;
        }

        let mut bmi: BITMAPINFO = std::mem::zeroed();
        bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
        bmi.bmiHeader.biWidth = w;
        bmi.bmiHeader.biHeight = -h; // top-down
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        let mut bits: *mut c_void = std::ptr::null_mut();
        let hbm = CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &mut bits, std::ptr::null_mut(), 0);
        if hbm.is_null() || bits.is_null() {
            DeleteDC(mem_dc);
            ReleaseDC(std::ptr::null_mut(), screen_dc);
            return None;
        }

        let old = SelectObject(mem_dc, hbm as HGDIOBJ);
        let ok = BitBlt(mem_dc, 0, 0, w, h, screen_dc, vx, vy, SRCCOPY | CAPTUREBLT);
        let _ = GdiFlush();
        let result = if ok != 0 {
            let byte_len = (w as usize) * (h as usize) * 4;
            let slice = std::slice::from_raw_parts(bits as *const u8, byte_len);
            Some(slice.to_vec())
        } else {
            None
        };

        SelectObject(mem_dc, old);
        let _ = DeleteObject(hbm as _);
        DeleteDC(mem_dc);
        ReleaseDC(std::ptr::null_mut(), screen_dc);
        result
    }
}

unsafe extern "system" fn snip_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_ERASEBKGND => 1,
        WM_SETCURSOR => {
            let cur = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let guard = cell.lock().unwrap();
                if let Some((_, st)) = guard.as_ref() {
                    if let Some(sel) = st.selection {
                        let in_sec = st.secondary_rect.map(|r| point_in_rect(&r, st.hover_x, st.hover_y)).unwrap_or(false);
                        if point_in_rect(&st.toolbar_rect, st.hover_x, st.hover_y)
                            || in_sec
                            || hit_test_handle(sel, st.hover_x, st.hover_y).is_some()
                        {
                            LoadCursorW(std::ptr::null_mut(), IDC_HAND)
                        } else if st.active_tool == WinTool::Select
                            && point_in_rect(&sel, st.hover_x, st.hover_y)
                        {
                            LoadCursorW(std::ptr::null_mut(), IDC_SIZEALL)
                        } else {
                            LoadCursorW(std::ptr::null_mut(), IDC_CROSS)
                        }
                    } else {
                        LoadCursorW(std::ptr::null_mut(), IDC_CROSS)
                    }
                } else {
                    LoadCursorW(std::ptr::null_mut(), IDC_ARROW)
                }
            };
            windows_sys::Win32::UI::WindowsAndMessaging::SetCursor(cur);
            1
        }
        WM_PAINT => {
            paint_snip_overlay(hwnd);
            0
        }
        WM_MOUSEMOVE => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let shift = (GetKeyState(0x10) as u16 & 0x8000) != 0;
            let need_repaint = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let mut guard = cell.lock().unwrap();
                if let Some((_, st)) = guard.as_mut() {
                    on_snip_mouse_move(st, x, y, shift);
                    true
                } else {
                    false
                }
            };
            if need_repaint {
                let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            }
            0
        }
        WM_LBUTTONDOWN => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let action = on_snip_lbutton_down(hwnd, x, y);
            handle_overlay_action(hwnd, action);
            0
        }
        WM_LBUTTONDBLCLK => {
            let x = (lparam & 0xFFFF) as i16 as i32;
            let y = ((lparam >> 16) & 0xFFFF) as i16 as i32;
            let should_copy = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let guard = cell.lock().unwrap();
                if let Some((_, st)) = guard.as_ref() {
                    st.active_tool == WinTool::Select
                        && st.selection.map(|r| point_in_rect(&r, x, y)).unwrap_or(false)
                        && !point_in_rect(&st.toolbar_rect, x, y)
                } else {
                    false
                }
            };
            if should_copy {
                handle_overlay_action(hwnd, Some(ToolbarAction::Copy));
            }
            0
        }
        WM_LBUTTONUP => {
            let need_repaint = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let mut guard = cell.lock().unwrap();
                if let Some((_, st)) = guard.as_mut() {
                    on_snip_lbutton_up(st);
                    true
                } else {
                    false
                }
            };
            let _ = ReleaseCapture();
            if need_repaint {
                let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            }
            0
        }
        WM_RBUTTONUP => {
            let switched_back = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let mut guard = cell.lock().unwrap();
                if let Some((_, st)) = guard.as_mut() {
                    if st.active_tool != WinTool::Select {
                        st.active_tool = WinTool::Select;
                        if let Some(sel) = st.selection {
                            rebuild_toolbar_layout(st, sel);
                        }
                        true
                    } else if st.selection.is_some() {
                        st.selection = None;
                        st.annotations.clear();
                        st.undo_history.clear();
                        st.redo_history.clear();
                        st.draft = None;
                        st.toolbar_items.clear();
                        st.toolbar_rect = RECT { left: 0, top: 0, right: 0, bottom: 0 };
                        st.secondary_rect = None;
                        st.pending_window_candidate = None;
                        st.hovered_window = hit_detected_window(&st.detected_windows, st.w, st.h, st.hover_x, st.hover_y);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                }
            };
            if switched_back {
                let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            } else {
                close_snip_overlay(hwnd);
            }
            0
        }
        WM_KEYDOWN => {
            let vk = wparam as u16;
            if vk == 0x10 {
                // VK_SHIFT 按下时实时重算正在绘制的直线/正方形约束
                let need_repaint = {
                    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                    let mut guard = cell.lock().unwrap();
                    if let Some((_, st)) = guard.as_mut() {
                        if matches!(st.drag_mode, DragMode::Drawing) {
                            update_draft_annotation(st, st.hover_x, st.hover_y, true);
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    }
                };
                if need_repaint {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
                return 0;
            }
            let ctrl = (GetKeyState(0x11) as u16 & 0x8000) != 0;
            let action = match vk {
                0x1B => Some(ToolbarAction::Cancel), // Esc
                0x0D => {
                    if ctrl {
                        Some(ToolbarAction::Share)
                    } else {
                        Some(ToolbarAction::Copy)
                    }
                }
                0x54 | 0x72 => Some(ToolbarAction::Pin), // T 或 F3
                0x5A if ctrl => Some(ToolbarAction::Undo), // Ctrl+Z
                0x59 if ctrl => Some(ToolbarAction::Redo), // Ctrl+Y
                0x53 if ctrl => Some(ToolbarAction::Save), // Ctrl+S
                0x43 if ctrl => Some(ToolbarAction::Copy), // Ctrl+C
                0x43 if !ctrl => {
                    // C 复制色值
                    let hex_cb = {
                        let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                        let guard = cell.lock().unwrap();
                        guard.as_ref().map(|(_, st)| {
                            let hex = sample_hex(&st.orig_bgra, st.w, st.h, st.hover_x, st.hover_y);
                            (hex, Arc::clone(&st.callbacks.on_copy_color))
                        })
                    };
                    if let Some((hex, cb)) = hex_cb {
                        close_snip_overlay(hwnd);
                        cb(hex);
                    }
                    None
                }
                _ => None,
            };
            handle_overlay_action(hwnd, action);
            0
        }
        WM_KEYUP => {
            let vk = wparam as u16;
            if vk == 0x10 {
                let need_repaint = {
                    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                    let mut guard = cell.lock().unwrap();
                    if let Some((_, st)) = guard.as_mut() {
                        if matches!(st.drag_mode, DragMode::Drawing) {
                            update_draft_annotation(st, st.hover_x, st.hover_y, false);
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    }
                };
                if need_repaint {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
            }
            0
        }
        WM_MOUSEWHEEL => {
            let delta = ((wparam >> 16) as u16 as i16) as i32;
            let step = if delta > 0 { 2 } else if delta < 0 { -2 } else { 0 };
            if step != 0 {
                let need_repaint = {
                    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                    let mut guard = cell.lock().unwrap();
                    if let Some((_, st)) = guard.as_mut() {
                        if st.active_tool == WinTool::Text || !st.text_edit_hwnd.is_null() {
                            st.text_font_px = (st.text_font_px + step).clamp(12, 96);
                            apply_text_edit_font_and_size(st);
                            if let Some(sel) = st.selection {
                                rebuild_toolbar_layout(st, sel);
                            }
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    }
                };
                if need_repaint {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
            }
            0
        }
        WM_DESTROY => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            let mut guard = cell.lock().unwrap();
            let is_current = guard.as_ref().map(|(SendHwnd(h), _)| *h == hwnd).unwrap_or(false);
            if is_current {
                if let Some((_, mut st)) = guard.take() {
                    if !st.text_edit_hwnd.is_null() {
                        let _ = DestroyWindow(st.text_edit_hwnd);
                        st.text_edit_hwnd = std::ptr::null_mut();
                    }
                    if !st.text_edit_font.is_null() {
                        let _ = DeleteObject(st.text_edit_font);
                        st.text_edit_font = std::ptr::null_mut();
                    }
                }
                SNIP_OVERLAY_ACTIVE.store(false, Ordering::SeqCst);
            }
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn on_snip_mouse_move(st: &mut SnipOverlayState, raw_x: i32, raw_y: i32, shift: bool) {
    let x = raw_x.clamp(0, st.w - 1);
    let y = raw_y.clamp(0, st.h - 1);
    st.hover_x = x;
    st.hover_y = y;

    match st.drag_mode {
        DragMode::None => {
            if st.selection.is_none() {
                st.hovered_window = hit_detected_window(&st.detected_windows, st.w, st.h, x, y);
            }
        }
        DragMode::Creating { ax, ay } => {
            if st.pending_window_candidate.is_some() {
                if (x - ax).abs().max((y - ay).abs()) < 4 {
                    return;
                }
                st.pending_window_candidate = None;
            }
            st.selection = Some(norm_rect(ax, ay, x, y));
        }
        DragMode::Moving { lx, ly } => {
            if let Some(mut sel) = st.selection {
                let sw = sel.right - sel.left;
                let sh = sel.bottom - sel.top;
                let nx = (sel.left + (x - lx)).clamp(0, st.w - sw);
                let ny = (sel.top + (y - ly)).clamp(0, st.h - sh);
                sel = RECT {
                    left: nx,
                    top: ny,
                    right: nx + sw,
                    bottom: ny + sh,
                };
                st.selection = Some(sel);
                st.drag_mode = DragMode::Moving { lx: x, ly: y };
            }
        }
        DragMode::Resizing { handle } => {
            if let Some(sel) = st.selection {
                st.selection = Some(resize_rect(sel, handle, x, y));
            }
        }
        DragMode::Drawing => {
            st.draft_pts.push((x, y));
            update_draft_annotation(st, x, y, shift);
        }
        DragMode::Erasing => {
            erase_annotation_at(st, x, y);
        }
    }
}

unsafe fn on_snip_lbutton_down(hwnd: HWND, x: i32, y: i32) -> Option<ToolbarAction> {
    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
    let mut guard = cell.lock().unwrap();
    let (_, st) = guard.as_mut()?;

    st.hover_x = x;
    st.hover_y = y;

    if !st.text_edit_hwnd.is_null() {
        commit_text_edit(st);
    }

    // 1. 先命中工具栏按钮
    for item in &st.toolbar_items {
        if point_in_rect(&item.rect, x, y) {
            return Some(item.action);
        }
    }

    // 2. 没有选区时先记录悬停捕获的窗口候选，拖动 >= 4px 后切为自由框选
    let Some(sel) = st.selection else {
        st.toolbar_items.clear();
        st.toolbar_rect = RECT { left: 0, top: 0, right: 0, bottom: 0 };
        st.pending_window_candidate = hit_detected_window(&st.detected_windows, st.w, st.h, x, y);
        st.drag_mode = DragMode::Creating { ax: x, ay: y };
        SetCapture(hwnd);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        return None;
    };

    // 3. 检查 8 手柄
    if let Some(h_idx) = hit_test_handle(sel, x, y) {
        st.toolbar_items.clear();
        st.pending_window_candidate = None;
        st.drag_mode = DragMode::Resizing { handle: h_idx };
        SetCapture(hwnd);
        return None;
    }

    // 4. 选区外重新探测窗口或自由框选
    if !point_in_rect(&sel, x, y) && st.annotations.is_empty() && st.active_tool == WinTool::Select {
        st.toolbar_items.clear();
        st.secondary_rect = None;
        st.selection = None;
        st.pending_window_candidate = hit_detected_window(&st.detected_windows, st.w, st.h, x, y);
        st.drag_mode = DragMode::Creating { ax: x, ay: y };
        SetCapture(hwnd);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        return None;
    }

    if !point_in_rect(&sel, x, y) {
        return None;
    }

    if st.active_tool == WinTool::Select {
        st.toolbar_items.clear();
        st.secondary_rect = None;
        st.drag_mode = DragMode::Moving { lx: x, ly: y };
        SetCapture(hwnd);
        return None;
    }

    if st.active_tool == WinTool::Eraser {
        st.drag_mode = DragMode::Erasing;
        st.erased_in_stroke = false;
        erase_annotation_at(st, x, y);
        SetCapture(hwnd);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        return None;
    }

    if st.active_tool == WinTool::Text {
        begin_text_edit(hwnd, st, x, y);
        return None;
    }

    st.drag_mode = DragMode::Drawing;
    st.draft_x0 = x;
    st.draft_y0 = y;
    st.draft_pts = vec![(x, y)];
    let shift = (GetKeyState(0x10) as u16 & 0x8000) != 0;
    update_draft_annotation(st, x, y, shift);
    SetCapture(hwnd);
    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
    None
}

fn on_snip_lbutton_up(st: &mut SnipOverlayState) {
    match st.drag_mode {
        DragMode::Creating { .. } => {
            if let Some(cand) = st.pending_window_candidate.take() {
                if cand.right - cand.left >= 6 && cand.bottom - cand.top >= 6 {
                    st.selection = Some(cand);
                    st.hovered_window = None;
                    rebuild_toolbar_layout(st, cand);
                }
            } else if let Some(sel) = st.selection {
                if sel.right - sel.left >= 6 && sel.bottom - sel.top >= 6 {
                    rebuild_toolbar_layout(st, sel);
                } else {
                    st.selection = None;
                    st.toolbar_items.clear();
                    st.secondary_rect = None;
                }
            }
        }
        DragMode::Moving { .. } | DragMode::Resizing { .. } => {
            if let Some(sel) = st.selection {
                if sel.right - sel.left >= 6 && sel.bottom - sel.top >= 6 {
                    rebuild_toolbar_layout(st, sel);
                } else {
                    st.selection = None;
                    st.toolbar_items.clear();
                    st.secondary_rect = None;
                }
            }
        }
        DragMode::Drawing => {
            if let Some(item) = st.draft.take() {
                st.undo_history.push(st.annotations.clone());
                st.redo_history.clear();
                st.annotations.push(item);
            }
        }
        DragMode::Erasing => {
            st.erased_in_stroke = false;
        }
        DragMode::None => {}
    }
    st.drag_mode = DragMode::None;
}

unsafe fn handle_overlay_action(hwnd: HWND, action: Option<ToolbarAction>) {
    let Some(act) = action else { return };
    match act {
        ToolbarAction::Tool(t) => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                st.active_tool = if st.active_tool == t { WinTool::Select } else { t };
                if let Some(sel) = st.selection {
                    rebuild_toolbar_layout(st, sel);
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::ArrowHead(has_head) => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                st.arrow_has_head = has_head;
                st.active_tool = WinTool::Arrow;
                if let Some(sel) = st.selection {
                    rebuild_toolbar_layout(st, sel);
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::Color(idx) => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                st.color_idx = idx;
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::Width(idx) => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                st.width_idx = idx;
                if st.active_tool == WinTool::Text || !st.text_edit_hwnd.is_null() {
                    const TEXT_PRESETS: [i32; 3] = [16, 22, 32];
                    st.text_font_px = TEXT_PRESETS[idx.min(2)];
                    apply_text_edit_font_and_size(st);
                    if let Some(sel) = st.selection {
                        rebuild_toolbar_layout(st, sel);
                    }
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::TextSizeBadge => {}
        ToolbarAction::Undo => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                if let Some(prev) = st.undo_history.pop() {
                    st.redo_history.push(st.annotations.clone());
                    st.annotations = prev;
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::Redo => {
            let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
            if let Some((_, st)) = cell.lock().unwrap().as_mut() {
                if let Some(next) = st.redo_history.pop() {
                    st.undo_history.push(st.annotations.clone());
                    st.annotations = next;
                }
            }
            let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
        }
        ToolbarAction::Cancel => {
            close_snip_overlay(hwnd);
        }
        ToolbarAction::Copy | ToolbarAction::Pin | ToolbarAction::Share | ToolbarAction::Save => {
            let rendered = {
                let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                let mut guard = cell.lock().unwrap();
                let Some((_, st)) = guard.as_mut() else { return };
                if !st.text_edit_hwnd.is_null() {
                    commit_text_edit(st);
                }
                let Some(sel) = st.selection else { return };
                let Some((cw, ch, bgra, png)) = render_selection_png(st, sel) else { return };
                let abs_x = st.bounds.x as i32 + sel.left;
                let abs_y = st.bounds.y as i32 + sel.top;
                let cbs = SnipCallbacks {
                    on_copy_png: Arc::clone(&st.callbacks.on_copy_png),
                    on_copy_color: Arc::clone(&st.callbacks.on_copy_color),
                    on_share_png: Arc::clone(&st.callbacks.on_share_png),
                    on_save_png: Arc::clone(&st.callbacks.on_save_png),
                    on_pin_count_changed: Arc::clone(&st.callbacks.on_pin_count_changed),
                    can_share: Arc::clone(&st.callbacks.can_share),
                };
                (cw, ch, bgra, png, abs_x, abs_y, cbs)
            };

            close_snip_overlay(hwnd);
            let (cw, ch, bgra, png, abs_x, abs_y, cbs) = rendered;
            match act {
                ToolbarAction::Copy => (cbs.on_copy_png)(png),
                ToolbarAction::Share => (cbs.on_share_png)(png),
                ToolbarAction::Pin => {
                    create_pinned_window(cw, ch, bgra, png, abs_x, abs_y, cw, ch, cbs);
                }
                ToolbarAction::Save => (cbs.on_save_png)(png),
                _ => {}
            }
        }
    }
}

unsafe fn close_snip_overlay(hwnd: HWND) {
    SNIP_OVERLAY_ACTIVE.store(false, Ordering::SeqCst);
    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
    let taken = cell.lock().unwrap().take();
    if let Some((SendHwnd(h), mut st)) = taken {
        if !st.text_edit_hwnd.is_null() {
            let _ = DestroyWindow(st.text_edit_hwnd);
            st.text_edit_hwnd = std::ptr::null_mut();
        }
        if !st.text_edit_font.is_null() {
            let _ = DeleteObject(st.text_edit_font);
            st.text_edit_font = std::ptr::null_mut();
        }
        let _ = DestroyWindow(h);
    } else {
        let _ = DestroyWindow(hwnd);
    }
    let prev = PREV_FOREGROUND.swap(0, Ordering::SeqCst);
    if prev != 0 {
        let _ = SetForegroundWindow(prev as HWND);
    }
}

// MARK: - 双缓冲绘屏与工具栏绘制

unsafe fn paint_snip_overlay(hwnd: HWND) {
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let hdc = BeginPaint(hwnd, &mut ps);

    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
    let mut guard = cell.lock().unwrap();
    let Some((_, st)) = guard.as_mut() else {
        EndPaint(hwnd, &ps);
        return;
    };

    let mem_dc = CreateCompatibleDC(hdc);
    let mut bmi: BITMAPINFO = std::mem::zeroed();
    bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    bmi.bmiHeader.biWidth = st.w;
    bmi.bmiHeader.biHeight = -st.h; // top-down，与 orig_bgra / dim_bgra 行序完全一致，实现 1:1 零拉伸直拷贝
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    let mut dib_bits: *mut c_void = std::ptr::null_mut();
    let mem_bm = CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut dib_bits, std::ptr::null_mut(), 0);
    if mem_bm.is_null() || dib_bits.is_null() {
        DeleteDC(mem_dc);
        EndPaint(hwnd, &ps);
        return;
    }
    let old_bm = SelectObject(mem_dc, mem_bm as HGDIOBJ);

    let total_bytes = (st.w as usize) * (st.h as usize) * 4;
    let dst_slice = std::slice::from_raw_parts_mut(dib_bits as *mut u8, total_bytes);
    // 1. 先 1:1 内存拷贝整屏暗色遮罩底图
    if st.dim_bgra.len() >= total_bytes {
        dst_slice.copy_from_slice(&st.dim_bgra[..total_bytes]);
    }

    if let Some(sel) = st.selection {
        let sw = (sel.right - sel.left).max(0);
        let sh = (sel.bottom - sel.top).max(0);
        if sw > 0 && sh > 0 {
            // 2. 1:1 内存行拷贝选区内原图清晰像素（完全消除 GDI StretchDIBits 重采样）
            let stride = (st.w as usize) * 4;
            let row_bytes = (sw as usize) * 4;
            for row in 0..(sh as usize) {
                let y = (sel.top as usize) + row;
                let off = y * stride + (sel.left as usize) * 4;
                if off + row_bytes <= total_bytes && off + row_bytes <= st.orig_bgra.len() {
                    dst_slice[off..off + row_bytes].copy_from_slice(&st.orig_bgra[off..off + row_bytes]);
                }
            }

            // 3. 绘制所有选区内标注（并裁在选区内）
            let clip_rgn = windows_sys::Win32::Graphics::Gdi::CreateRectRgn(
                sel.left, sel.top, sel.right, sel.bottom,
            );
            windows_sys::Win32::Graphics::Gdi::SelectClipRgn(mem_dc, clip_rgn);
            for ann in &st.annotations {
                draw_annotation_gdi(mem_dc, ann, &st.orig_bgra, st.w, st.h, 0, 0);
            }
            if let Some(draft) = &st.draft {
                draw_annotation_gdi(mem_dc, draft, &st.orig_bgra, st.w, st.h, 0, 0);
            }
            windows_sys::Win32::Graphics::Gdi::SelectClipRgn(mem_dc, std::ptr::null_mut());
            let _ = DeleteObject(clip_rgn as _);

            // 4. Snipaste 同款亮蓝选区边框 (#2080F7) 与 8 个蓝底白圈圆形手柄
            let pen = CreatePen(PS_SOLID as i32, 2, 0x00F7_8020);
            let old_pen = SelectObject(mem_dc, pen as _);
            let null_brush = windows_sys::Win32::Graphics::Gdi::GetStockObject(5); // NULL_BRUSH
            let old_brush = SelectObject(mem_dc, null_brush);
            Rectangle(mem_dc, sel.left, sel.top, sel.right, sel.bottom);
            SelectObject(mem_dc, old_brush);
            SelectObject(mem_dc, old_pen);
            let _ = DeleteObject(pen as _);

            let h_brush = CreateSolidBrush(0x00F7_8020);
            let h_pen = CreatePen(PS_SOLID as i32, 2, 0x00FF_FF_FF);
            let op = SelectObject(mem_dc, h_pen as _);
            let ob = SelectObject(mem_dc, h_brush as _);
            for hr in handle_rects(sel) {
                Ellipse(mem_dc, hr.left, hr.top, hr.right, hr.bottom);
            }
            SelectObject(mem_dc, ob);
            SelectObject(mem_dc, op);
            let _ = DeleteObject(h_brush as _);
            let _ = DeleteObject(h_pen as _);

            // 5. 尺寸角标
            draw_badge(mem_dc, sel, st.w, st.h);

            // 6. 工具条（未拖拽调整时展示；先 GdiFlush 确保 dst_slice 同步，再混合抗锯齿工具栏）
            if st.drag_mode == DragMode::None && !st.toolbar_items.is_empty() {
                let _ = GdiFlush();
                draw_toolbar(mem_dc, dst_slice, st);
            }
        }
    } else {
        if let Some(hw) = st.hovered_window {
            let hww = (hw.right - hw.left).max(0);
            let hwh = (hw.bottom - hw.top).max(0);
            if hww > 0 && hwh > 0 {
                let stride = (st.w as usize) * 4;
                let row_bytes = (hww as usize) * 4;
                for row in 0..(hwh as usize) {
                    let y = (hw.top as usize) + row;
                    let off = y * stride + (hw.left as usize) * 4;
                    if off + row_bytes <= total_bytes && off + row_bytes <= st.orig_bgra.len() {
                        dst_slice[off..off + row_bytes].copy_from_slice(&st.orig_bgra[off..off + row_bytes]);
                    }
                }
                let pen = CreatePen(PS_SOLID as i32, 2, 0x00F7_8020);
                let old_pen = SelectObject(mem_dc, pen as _);
                let null_brush = windows_sys::Win32::Graphics::Gdi::GetStockObject(5);
                let old_brush = SelectObject(mem_dc, null_brush);
                Rectangle(mem_dc, hw.left, hw.top, hw.right, hw.bottom);
                SelectObject(mem_dc, old_brush);
                SelectObject(mem_dc, old_pen);
                let _ = DeleteObject(pen as _);
                draw_badge(mem_dc, hw, st.w, st.h);
            }
        }
        draw_crosshair(mem_dc, st.hover_x, st.hover_y, st.w, st.h);
        draw_magnifier(mem_dc, st);
    }

    if matches!(st.drag_mode, DragMode::Creating { .. } | DragMode::Resizing { .. }) {
        draw_magnifier(mem_dc, st);
    }

    let _ = GdiFlush();
    // 一次性单次 BitBlt 上屏，彻底消除闪烁与模糊
    BitBlt(hdc, 0, 0, st.w, st.h, mem_dc, 0, 0, SRCCOPY);
    SelectObject(mem_dc, old_bm);
    let _ = DeleteObject(mem_bm as _);
    DeleteDC(mem_dc);

    EndPaint(hwnd, &ps);
}

unsafe fn draw_crosshair(hdc: HDC, hx: i32, hy: i32, w: i32, h: i32) {
    let pen = CreatePen(PS_SOLID as i32, 1, 0x00FA_DC_3E);
    let old = SelectObject(hdc, pen as _);
    MoveToEx(hdc, 0, hy, std::ptr::null_mut());
    LineTo(hdc, w, hy);
    MoveToEx(hdc, hx, 0, std::ptr::null_mut());
    LineTo(hdc, hx, h);
    SelectObject(hdc, old);
    let _ = DeleteObject(pen as _);
}

unsafe fn draw_magnifier(hdc: HDC, st: &SnipOverlayState) {
    let mag_size = 120;
    let info_h = 44;
    let offset = 20;
    let mut mx = st.hover_x + offset;
    let mut my = st.hover_y + offset;
    if mx + mag_size > st.w - 8 {
        mx = st.hover_x - offset - mag_size;
    }
    if my + mag_size + info_h > st.h - 8 {
        my = st.hover_y - offset - mag_size - info_h;
    }

    let bg = CreateSolidBrush(0x0024_1E_1A);
    let box_rc = RECT { left: mx, top: my, right: mx + mag_size, bottom: my + mag_size + info_h };
    FillRect(hdc, &box_rc, bg);
    let _ = DeleteObject(bg as _);

    let mut bmi: BITMAPINFO = std::mem::zeroed();
    bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    bmi.bmiHeader.biWidth = st.w;
    bmi.bmiHeader.biHeight = -st.h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    let patch_r = 7;
    let patch_w = patch_r * 2 + 1;
    let sx = (st.hover_x - patch_r).clamp(0, (st.w - patch_w).max(0));
    let sy = (st.hover_y - patch_r).clamp(0, (st.h - patch_w).max(0));
    let dib_y = st.h - (sy + patch_w);
    StretchDIBits(
        hdc,
        mx + 4,
        my + 4,
        mag_size - 8,
        mag_size - 8,
        sx,
        dib_y,
        patch_w,
        patch_w,
        st.orig_bgra.as_ptr() as *const _,
        &bmi,
        DIB_RGB_COLORS,
        SRCCOPY,
    );

    // 中心十字准星框
    let cell = (mag_size - 8) / patch_w;
    let cx = mx + 4 + patch_r * cell;
    let cy = my + 4 + patch_r * cell;
    let pen = CreatePen(PS_SOLID as i32, 2, 0x00FB_CE_38);
    let op = SelectObject(hdc, pen as _);
    let nb = windows_sys::Win32::Graphics::Gdi::GetStockObject(5);
    let ob = SelectObject(hdc, nb);
    Rectangle(hdc, cx, cy, cx + cell, cy + cell);
    SelectObject(hdc, ob);
    SelectObject(hdc, op);
    let _ = DeleteObject(pen as _);

    let hex = sample_hex(&st.orig_bgra, st.w, st.h, st.hover_x, st.hover_y);
    let text = format!("{},{} {hex}\n按 C 复制色值", st.hover_x, st.hover_y);
    draw_ui_text(
        hdc,
        &text,
        RECT {
            left: mx + 2,
            top: my + mag_size,
            right: mx + mag_size - 2,
            bottom: my + mag_size + info_h,
        },
        0x00FF_FF_FF,
        -12,
    );
}

unsafe fn draw_badge(hdc: HDC, sel: RECT, _w: i32, _h: i32) {
    let bw = 128;
    let bh = 24;
    let by = if sel.top - bh - 6 >= 4 { sel.top - bh - 6 } else { sel.top + 6 };
    let rc = RECT { left: sel.left, top: by, right: sel.left + bw, bottom: by + bh };
    let bg = CreateSolidBrush(0x0024_24_24);
    let pen = CreatePen(PS_SOLID as i32, 1, 0x0048_48_48);
    let ob = SelectObject(hdc, bg as _);
    let op = SelectObject(hdc, pen as _);
    RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, 6, 6);
    SelectObject(hdc, ob);
    SelectObject(hdc, op);
    let _ = DeleteObject(bg as _);
    let _ = DeleteObject(pen as _);
    let txt = format!("{} × {} pt", sel.right - sel.left, sel.bottom - sel.top);
    draw_ui_text(hdc, &txt, rc, 0x00FF_FF_FF, -12);
}

fn rebuild_toolbar_layout(st: &mut SnipOverlayState, sel: RECT) {
    st.toolbar_items.clear();
    st.toolbar_separators.clear();
    st.secondary_rect = None;

    let s = st.dpi_scale.clamp(1.0, 2.5);
    let btn_sz = (28.0 * s).round() as i32;
    let gap = (3.0 * s).round() as i32;
    let pad_x = (7.0 * s).round() as i32;
    let pad_y = (5.0 * s).round() as i32;
    let sep_slot = (11.0 * s).round() as i32;

    // 15 个主工具栏按钮 + 2 条分组分隔线（与 macOS SnipOverlayWindow 完全一致）
    let main_w = pad_x * 2 + 15 * btn_sz + 12 * gap + 2 * sep_slot;
    let main_h = pad_y * 2 + btn_sz;

    let tx = (sel.right - main_w).clamp(6, (st.w - main_w - 6).max(6));
    let mut ty = sel.bottom + (8.0 * s).round() as i32;
    let mut above = false;
    if ty + main_h > st.h - 6 {
        ty = sel.top - main_h - (8.0 * s).round() as i32;
        above = true;
    }
    if ty < 6 {
        ty = (sel.bottom - main_h - (8.0 * s).round() as i32).max(6);
        above = false;
    }
    st.toolbar_rect = RECT { left: tx, top: ty, right: tx + main_w, bottom: ty + main_h };

    let mut cur_x = tx + pad_x;
    let top = ty + pad_y;
    let bottom = top + btn_sz;
    let sep_pad = (5.0 * s).round() as i32;

    let (arrow_icon, arrow_tip) = if st.arrow_has_head {
        (SnipIcon::Arrow, "箭头 / 直线（按住 Shift 锁定方向）")
    } else {
        (SnipIcon::Line, "直线 / 箭头（按住 Shift 锁定方向）")
    };
    let tools = [
        (WinTool::Rect, SnipIcon::Rect, "矩形"),
        (WinTool::Ellipse, SnipIcon::Ellipse, "椭圆"),
        (WinTool::Arrow, arrow_icon, arrow_tip),
        (WinTool::Pen, SnipIcon::Pen, "画笔"),
        (WinTool::Highlighter, SnipIcon::Highlighter, "荧光笔"),
        (WinTool::Mosaic, SnipIcon::Mosaic, "马赛克"),
        (WinTool::Text, SnipIcon::Text, "文字"),
        (WinTool::Eraser, SnipIcon::Eraser, "橡皮擦"),
    ];
    for (idx, (tool, icon, tip)) in tools.iter().enumerate() {
        st.toolbar_items.push(ToolbarButtonRect {
            rect: RECT { left: cur_x, top, right: cur_x + btn_sz, bottom },
            icon: Some(*icon),
            label: String::new(),
            tip,
            action: ToolbarAction::Tool(*tool),
        });
        cur_x += btn_sz;
        if idx + 1 < tools.len() {
            cur_x += gap;
        }
    }

    // 分隔线 1
    st.toolbar_separators.push((cur_x + sep_slot / 2, top + sep_pad, bottom - sep_pad));
    cur_x += sep_slot;

    let history_btns = [
        (ToolbarAction::Undo, SnipIcon::Undo, "撤销 (Ctrl+Z)"),
        (ToolbarAction::Redo, SnipIcon::Redo, "重做 (Ctrl+Y)"),
    ];
    for (idx, (act, icon, tip)) in history_btns.iter().enumerate() {
        st.toolbar_items.push(ToolbarButtonRect {
            rect: RECT { left: cur_x, top, right: cur_x + btn_sz, bottom },
            icon: Some(*icon),
            label: String::new(),
            tip,
            action: *act,
        });
        cur_x += btn_sz;
        if idx + 1 < history_btns.len() {
            cur_x += gap;
        }
    }

    // 分隔线 2
    st.toolbar_separators.push((cur_x + sep_slot / 2, top + sep_pad, bottom - sep_pad));
    cur_x += sep_slot;

    let actions = [
        (ToolbarAction::Cancel, SnipIcon::Cancel, "取消截图 (Esc)"),
        (ToolbarAction::Pin, SnipIcon::Pin, "贴到桌面置顶 (T / F3)"),
        (ToolbarAction::Share, SnipIcon::Share, "发送到对端 (Ctrl+Enter)"),
        (ToolbarAction::Save, SnipIcon::Save, "保存为 PNG (Ctrl+S)"),
        (ToolbarAction::Copy, SnipIcon::Copy, "复制到剪贴板并完成 (Enter)"),
    ];
    for (idx, (act, icon, tip)) in actions.iter().enumerate() {
        st.toolbar_items.push(ToolbarButtonRect {
            rect: RECT { left: cur_x, top, right: cur_x + btn_sz, bottom },
            icon: Some(*icon),
            label: String::new(),
            tip,
            action: *act,
        });
        cur_x += btn_sz;
        if idx + 1 < actions.len() {
            cur_x += gap;
        }
    }

    // 二级属性悬浮条（选中标注工具时紧贴主栏展开）
    if !matches!(st.active_tool, WinTool::Select | WinTool::Eraser) {
        let is_arrow = st.active_tool == WinTool::Arrow;
        let is_text = st.active_tool == WinTool::Text;

        let sec_btn = (24.0 * s).round() as i32;
        let sec_h = pad_y * 2 + sec_btn;
        let swatch_sz = (18.0 * s).round() as i32;
        let swatch_gap = (5.0 * s).round() as i32;
        let badge_w = (46.0 * s).round() as i32;

        let prefix_w = if is_arrow {
            sec_btn * 2 + gap + sep_slot
        } else if is_text {
            badge_w + sep_slot
        } else {
            0
        };
        let widths_w = 3 * sec_btn + 2 * gap;
        let colors_w = COLOR_PRESETS.len() as i32 * swatch_sz + (COLOR_PRESETS.len() as i32 - 1) * swatch_gap;
        let sec_w = pad_x * 2 + prefix_w + widths_w + sep_slot + colors_w;

        let sx = tx.clamp(6, (st.w - sec_w - 6).max(6));
        let gap_y = (5.0 * s).round() as i32;
        let mut sy = if above { ty - sec_h - gap_y } else { ty + main_h + gap_y };
        if sy + sec_h > st.h - 6 {
            sy = ty - sec_h - gap_y;
        }
        if sy < 6 {
            sy = ty + main_h + gap_y;
        }
        st.secondary_rect = Some(RECT { left: sx, top: sy, right: sx + sec_w, bottom: sy + sec_h });

        let mut scx = sx + pad_x;
        let s_top = sy + pad_y;
        let s_bot = s_top + sec_btn;
        let s_sep_pad = (4.0 * s).round() as i32;

        if is_arrow {
            for (idx, (has_head, icon, tip)) in [
                (true, SnipIcon::Arrow, "箭头"),
                (false, SnipIcon::Line, "直线"),
            ]
            .iter()
            .enumerate()
            {
                st.toolbar_items.push(ToolbarButtonRect {
                    rect: RECT { left: scx, top: s_top, right: scx + sec_btn, bottom: s_bot },
                    icon: Some(*icon),
                    label: String::new(),
                    tip,
                    action: ToolbarAction::ArrowHead(*has_head),
                });
                scx += sec_btn;
                if idx == 0 {
                    scx += gap;
                }
            }
            st.toolbar_separators.push((scx + sep_slot / 2, s_top + s_sep_pad, s_bot - s_sep_pad));
            scx += sep_slot;
        } else if is_text {
            st.toolbar_items.push(ToolbarButtonRect {
                rect: RECT { left: scx, top: s_top, right: scx + badge_w, bottom: s_bot },
                icon: None,
                label: format!("{}px", st.text_font_px),
                tip: "滚轮调节文字大小",
                action: ToolbarAction::TextSizeBadge,
            });
            scx += badge_w;
            st.toolbar_separators.push((scx + sep_slot / 2, s_top + s_sep_pad, s_bot - s_sep_pad));
            scx += sep_slot;
        }

        let width_tips = ["细线宽", "中线宽", "粗线宽"];
        for idx in 0..WIDTH_PRESETS.len() {
            st.toolbar_items.push(ToolbarButtonRect {
                rect: RECT { left: scx, top: s_top, right: scx + sec_btn, bottom: s_bot },
                icon: None,
                label: String::new(),
                tip: width_tips.get(idx).copied().unwrap_or("线宽"),
                action: ToolbarAction::Width(idx),
            });
            scx += sec_btn;
            if idx + 1 < WIDTH_PRESETS.len() {
                scx += gap;
            }
        }

        st.toolbar_separators.push((scx + sep_slot / 2, s_top + s_sep_pad, s_bot - s_sep_pad));
        scx += sep_slot;

        let sw_top = sy + (sec_h - swatch_sz) / 2;
        let sw_bot = sw_top + swatch_sz;
        for idx in 0..COLOR_PRESETS.len() {
            st.toolbar_items.push(ToolbarButtonRect {
                rect: RECT { left: scx, top: sw_top, right: scx + swatch_sz, bottom: sw_bot },
                icon: None,
                label: String::new(),
                tip: "",
                action: ToolbarAction::Color(idx),
            });
            scx += swatch_sz + swatch_gap;
        }
    }
}

#[inline]
fn colorref_to_rgb(c: u32) -> u32 {
    ((c & 0xFF) << 16) | (c & 0xFF00) | ((c >> 16) & 0xFF)
}

unsafe fn draw_toolbar(hdc: HDC, dst_slice: &mut [u8], st: &SnipOverlayState) {
    let s = st.dpi_scale.clamp(1.0, 2.5);

    // 计算主栏 + 二级栏的联合外包框，一次性做背景混合与写出
    let mut box_r = st.toolbar_rect;
    if let Some(sr) = st.secondary_rect {
        box_r.left = box_r.left.min(sr.left);
        box_r.top = box_r.top.min(sr.top);
        box_r.right = box_r.right.max(sr.right);
        box_r.bottom = box_r.bottom.max(sr.bottom);
    }
    // 给外描边留 2px 余量
    let ox = (box_r.left - 2).max(0);
    let oy = (box_r.top - 2).max(0);
    let ow = ((box_r.right + 2).min(st.w) - ox).max(1);
    let oh = ((box_r.bottom + 2).min(st.h) - oy).max(1);

    let mut canvas = PixelCanvas::from_subrect_bgra(dst_slice, st.w, st.h, ox, oy, ow, oh);
    let draw_bar_bg = |c: &mut PixelCanvas, r: RECT| {
        let lx = (r.left - ox) as f32;
        let ly = (r.top - oy) as f32;
        let lw = (r.right - r.left) as f32;
        let lh = (r.bottom - r.top) as f32;
        c.fill_rrect(lx, ly, lw, lh, 8.0 * s, 0x26292F, 0.96);
        c.stroke_rrect(lx, ly, lw, lh, 8.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.24);
    };
    draw_bar_bg(&mut canvas, st.toolbar_rect);
    if let Some(sr) = st.secondary_rect {
        draw_bar_bg(&mut canvas, sr);
    }

    for &(sx, sy0, sy1) in &st.toolbar_separators {
        canvas.draw_line_aa(
            (sx - ox) as f32,
            (sy0 - oy) as f32,
            (sx - ox) as f32,
            (sy1 - oy) as f32,
            (1.0 * s).max(1.0),
            0xFFFFFF,
            0.22,
        );
    }

    let can_share = (st.callbacks.can_share)();
    let mut text_badges: Vec<(RECT, String)> = Vec::new();
    let mut hovered_tip: Option<(RECT, &'static str)> = None;

    for item in &st.toolbar_items {
        let is_hovered = point_in_rect(&item.rect, st.hover_x, st.hover_y);
        if is_hovered && !item.tip.is_empty() {
            hovered_tip = Some((item.rect, item.tip));
        }

        let lx = (item.rect.left - ox) as f32;
        let ly = (item.rect.top - oy) as f32;
        let bw = (item.rect.right - item.rect.left) as f32;
        let bh = (item.rect.bottom - item.rect.top) as f32;
        let cx = lx + bw * 0.5;
        let cy = ly + bh * 0.5;

        match item.action {
            ToolbarAction::Color(idx) => {
                let rgb = colorref_to_rgb(COLOR_PRESETS[idx].0);
                let radius = (bw.min(bh) * 0.5 - 1.5 * s).max(4.0);
                canvas.fill_circle(cx, cy, radius, rgb, 1.0);
                if idx == st.color_idx {
                    canvas.stroke_circle(cx, cy, radius, (1.8 * s).max(1.5), 0xFFFFFF, 0.98);
                } else {
                    canvas.stroke_circle(cx, cy, radius, (1.0 * s).max(1.0), 0xFFFFFF, 0.32);
                }
            }
            ToolbarAction::TextSizeBadge => {
                canvas.fill_rrect(lx, ly, bw, bh, 5.5 * s, 0xFFFFFF, 0.12);
                text_badges.push((item.rect, item.label.clone()));
            }
            ToolbarAction::Width(idx) => {
                let is_active = st.width_idx == idx;
                if is_active {
                    canvas.fill_rrect(lx, ly, bw, bh, 6.0 * s, 0x0F6BE0, 0.95);
                } else if is_hovered {
                    canvas.fill_rrect(lx, ly, bw, bh, 6.0 * s, 0xFFFFFF, 0.16);
                }
                let dot_r = match idx {
                    0 => 1.8 * s,
                    1 => 2.8 * s,
                    _ => 4.0 * s,
                };
                let dot_rgb = if is_active || is_hovered { 0xFFFFFF } else { 0xF5F7FC };
                canvas.fill_circle(cx, cy, dot_r, dot_rgb, 1.0);
            }
            _ => {
                let is_active = match item.action {
                    ToolbarAction::Tool(t) => st.active_tool == t,
                    ToolbarAction::ArrowHead(h) => st.arrow_has_head == h,
                    _ => false,
                };
                let is_disabled = (item.action == ToolbarAction::Share && !can_share)
                    || (item.action == ToolbarAction::Undo && st.undo_history.is_empty())
                    || (item.action == ToolbarAction::Redo && st.redo_history.is_empty());
                let is_primary = item.action == ToolbarAction::Copy;

                let (bg_opt, icon_rgb, icon_alpha) = if is_active {
                    (Some((0x0F6BE0_u32, 0.95_f32)), 0xFFFFFF_u32, 1.0_f32)
                } else if is_primary && !is_disabled {
                    let bg_a = if is_hovered { 0.38 } else { 0.24 };
                    (Some((0x2080F7, bg_a)), 0x5CBDFF, 1.0)
                } else if is_disabled {
                    (None, 0x9EA6B3, 0.45)
                } else if is_hovered {
                    (Some((0xFFFFFF, 0.16)), 0xFFFFFF, 1.0)
                } else {
                    (None, 0xF5F7FC, 1.0)
                };

                if let Some((bg_rgb, bg_a)) = bg_opt {
                    canvas.fill_rrect(lx, ly, bw, bh, 6.0 * s, bg_rgb, bg_a);
                }
                if let Some(icon) = item.icon {
                    let icon_sz = (bw.min(bh) * 0.59).max(12.0);
                    canvas.draw_snip_icon(icon, cx, cy, icon_sz, icon_rgb, icon_alpha);
                }
            }
        }
    }

    canvas.blit_to_bgra(dst_slice, st.w, st.h, ox, oy);

    for (rc, lbl) in text_badges {
        draw_ui_text(hdc, &lbl, rc, 0x00F2_F5FA, -(11.5 * s).round() as i32);
    }

    // 悬停提示胶囊（Tooltip）
    if let Some((btn_rc, tip)) = hovered_tip {
        let char_w = (10.5 * s).round() as i32;
        let tip_w = (tip.chars().count() as i32 * char_w + (18.0 * s).round() as i32)
            .clamp((54.0 * s).round() as i32, (280.0 * s).round() as i32);
        let tip_h = (24.0 * s).round() as i32;
        let tip_x = (((btn_rc.left + btn_rc.right) / 2) - tip_w / 2).clamp(6, (st.w - tip_w - 6).max(6));
        let mut tip_y = st.toolbar_rect.top - tip_h - (6.0 * s).round() as i32;
        if let Some(sr) = st.secondary_rect {
            if sr.top < st.toolbar_rect.top {
                tip_y = sr.top - tip_h - (6.0 * s).round() as i32;
            }
        }
        if tip_y < 6 {
            let bottom_anchor = st
                .secondary_rect
                .map(|sr| sr.bottom.max(st.toolbar_rect.bottom))
                .unwrap_or(st.toolbar_rect.bottom);
            tip_y = bottom_anchor + (6.0 * s).round() as i32;
        }
        let mut tip_canvas = PixelCanvas::from_subrect_bgra(dst_slice, st.w, st.h, tip_x, tip_y, tip_w, tip_h);
        tip_canvas.fill_rrect(0.0, 0.0, tip_w as f32, tip_h as f32, 6.0 * s, 0x16181D, 0.94);
        tip_canvas.stroke_rrect(0.0, 0.0, tip_w as f32, tip_h as f32, 6.0 * s, 1.0, 0xFFFFFF, 0.18);
        tip_canvas.blit_to_bgra(dst_slice, st.w, st.h, tip_x, tip_y);
        let tip_rc = RECT { left: tip_x, top: tip_y, right: tip_x + tip_w, bottom: tip_y + tip_h };
        draw_ui_text(hdc, tip, tip_rc, 0x00F2_F5FA, -(11.5 * s).round() as i32);
    }
}

unsafe fn apply_text_edit_font_and_size(st: &mut SnipOverlayState) {
    let edit = st.text_edit_hwnd;
    if edit.is_null() {
        return;
    }
    let font = create_font(-st.text_font_px, 600);
    SendMessageW(edit, 0x0030 /* WM_SETFONT */, font as WPARAM, 1);
    if !st.text_edit_font.is_null() {
        let _ = DeleteObject(st.text_edit_font);
    }
    st.text_edit_font = font as HGDIOBJ;

    let box_h = (st.text_font_px + 14).max(28);
    let box_w = (st.text_font_px * 10).clamp(200, (st.w - st.text_anchor_x - 8).max(160));
    let _ = SetWindowPos(
        edit,
        0 as _,
        0,
        0,
        box_w,
        box_h,
        SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE,
    );
}

unsafe fn begin_text_edit(parent: HWND, st: &mut SnipOverlayState, x: i32, y: i32) {
    let hmod = GetModuleHandleW(std::ptr::null());
    let cls = to_w("EDIT");
    let box_h = (st.text_font_px + 14).max(28);
    let box_w = (st.text_font_px * 10).clamp(200, (st.w - x - 8).max(160));
    let edit = CreateWindowExW(
        0,
        cls.as_ptr(),
        std::ptr::null(),
        WS_CHILD | WS_VISIBLE | WS_BORDER,
        x,
        y - box_h / 2,
        box_w,
        box_h,
        parent,
        0 as _,
        hmod,
        std::ptr::null(),
    );
    if !edit.is_null() {
        st.text_edit_hwnd = edit;
        st.text_anchor_x = x;
        st.text_anchor_y = y - box_h / 2;
        apply_text_edit_font_and_size(st);
        let _ = SetFocus(edit);
    }
}

unsafe fn commit_text_edit(st: &mut SnipOverlayState) {
    let edit = st.text_edit_hwnd;
    if edit.is_null() {
        return;
    }
    let len = GetWindowTextLengthW(edit);
    if len > 0 {
        let mut buf = vec![0u16; len as usize + 1];
        let copied = GetWindowTextW(edit, buf.as_mut_ptr(), buf.len() as i32);
        let txt = String::from_utf16_lossy(&buf[..copied.max(0) as usize]).trim().to_string();
        if !txt.is_empty() {
            let color = COLOR_PRESETS[st.color_idx].0;
            let font_px = st.text_font_px;
            st.undo_history.push(st.annotations.clone());
            st.redo_history.clear();
            st.annotations.push(WinAnnotation::Text {
                x: st.text_anchor_x,
                y: st.text_anchor_y,
                text: txt,
                color,
                font_px,
            });
        }
    }
    let _ = DestroyWindow(edit);
    st.text_edit_hwnd = std::ptr::null_mut();
    if !st.text_edit_font.is_null() {
        let _ = DeleteObject(st.text_edit_font);
        st.text_edit_font = std::ptr::null_mut();
    }
}

// MARK: - GDI 矢量与马赛克绘制与导出 PNG

fn snap_line_end(x1: i32, y1: i32, x2: i32, y2: i32) -> (i32, i32) {
    let dx = (x2 - x1) as f64;
    let dy = (y2 - y1) as f64;
    let dist = dx.hypot(dy);
    if dist < 1.0 {
        return (x2, y2);
    }
    let sector = ((dy.atan2(dx) / std::f64::consts::FRAC_PI_4).round() as i32).rem_euclid(8);
    match sector {
        0 | 4 => (x2, y1),
        2 | 6 => (x1, y2),
        _ => {
            let sx = if sector == 1 || sector == 7 { 1.0 } else { -1.0 };
            let sy = if sector == 1 || sector == 3 { 1.0 } else { -1.0 };
            let proj = ((dx * sx + dy * sy) * 0.5).max(0.0).round() as i32;
            (x1 + (sx as i32) * proj, y1 + (sy as i32) * proj)
        }
    }
}

fn constrain_square_end(x1: i32, y1: i32, x2: i32, y2: i32) -> (i32, i32) {
    let dx = x2 - x1;
    let dy = y2 - y1;
    let side = dx.abs().max(dy.abs());
    let sx = if dx >= 0 { 1 } else { -1 };
    let sy = if dy >= 0 { 1 } else { -1 };
    (x1 + sx * side, y1 + sy * side)
}

fn update_draft_annotation(st: &mut SnipOverlayState, x: i32, y: i32, shift: bool) {
    let color = COLOR_PRESETS[st.color_idx].0;
    let width = WIDTH_PRESETS[st.width_idx].0;
    st.draft = match st.active_tool {
        WinTool::Rect => {
            let (ex, ey) = if shift { constrain_square_end(st.draft_x0, st.draft_y0, x, y) } else { (x, y) };
            Some(WinAnnotation::Rect {
                x1: st.draft_x0, y1: st.draft_y0, x2: ex, y2: ey, color, width,
            })
        }
        WinTool::Ellipse => {
            let (ex, ey) = if shift { constrain_square_end(st.draft_x0, st.draft_y0, x, y) } else { (x, y) };
            Some(WinAnnotation::Ellipse {
                x1: st.draft_x0, y1: st.draft_y0, x2: ex, y2: ey, color, width,
            })
        }
        WinTool::Arrow => {
            let (ex, ey) = if shift { snap_line_end(st.draft_x0, st.draft_y0, x, y) } else { (x, y) };
            Some(WinAnnotation::Arrow {
                x1: st.draft_x0,
                y1: st.draft_y0,
                x2: ex,
                y2: ey,
                color,
                width,
                has_arrowhead: st.arrow_has_head,
            })
        }
        WinTool::Pen => {
            let pts = if shift {
                vec![(st.draft_x0, st.draft_y0), snap_line_end(st.draft_x0, st.draft_y0, x, y)]
            } else {
                st.draft_pts.clone()
            };
            Some(WinAnnotation::Pen { pts, color, width })
        }
        WinTool::Highlighter => {
            let pts = if shift {
                vec![(st.draft_x0, st.draft_y0), snap_line_end(st.draft_x0, st.draft_y0, x, y)]
            } else {
                st.draft_pts.clone()
            };
            Some(WinAnnotation::Highlighter {
                pts,
                color,
                width: (width * 3).max(10),
            })
        }
        WinTool::Mosaic => Some(WinAnnotation::Mosaic {
            pts: st.draft_pts.clone(), radius: width * 4 + 4,
        }),
        WinTool::Select | WinTool::Text | WinTool::Eraser => None,
    };
}

fn erase_annotation_at(st: &mut SnipOverlayState, x: i32, y: i32) {
    let mut hit_idx = None;
    for (idx, ann) in st.annotations.iter().enumerate().rev() {
        let hit = match ann {
            WinAnnotation::Rect { x1, y1, x2, y2, width, .. }
            | WinAnnotation::Ellipse { x1, y1, x2, y2, width, .. } => {
                let r = norm_rect(*x1, *y1, *x2, *y2);
                let tol = width + 10;
                x >= r.left - tol && x <= r.right + tol && y >= r.top - tol && y <= r.bottom + tol
            }
            WinAnnotation::Arrow { x1, y1, x2, y2, width, .. } => {
                let r = norm_rect(*x1, *y1, *x2, *y2);
                let tol = width + 12;
                x >= r.left - tol && x <= r.right + tol && y >= r.top - tol && y <= r.bottom + tol
            }
            WinAnnotation::Pen { pts, width, .. }
            | WinAnnotation::Highlighter { pts, width, .. } => {
                let tol = (width + 12) as f64;
                pts.iter().any(|&(px, py)| ((px - x) as f64).hypot((py - y) as f64) <= tol)
            }
            WinAnnotation::Mosaic { pts, radius } => {
                let tol = (radius + 10) as f64;
                pts.iter().any(|&(px, py)| ((px - x) as f64).hypot((py - y) as f64) <= tol)
            }
            WinAnnotation::Text { x: tx, y: ty, text, font_px, .. } => {
                let approx_w = (text.chars().count() as i32 * font_px).max(32);
                x >= *tx - 8 && x <= *tx + approx_w + 8 && y >= *ty - 8 && y <= *ty + font_px + 12
            }
        };
        if hit {
            hit_idx = Some(idx);
            break;
        }
    }
    if let Some(idx) = hit_idx {
        if !st.erased_in_stroke {
            st.undo_history.push(st.annotations.clone());
            st.redo_history.clear();
            st.erased_in_stroke = true;
        }
        st.annotations.remove(idx);
    }
}

unsafe fn draw_annotation_gdi(
    hdc: HDC,
    ann: &WinAnnotation,
    orig_bgra: &[u8],
    img_w: i32,
    img_h: i32,
    ox: i32,
    oy: i32,
) {
    match ann {
        WinAnnotation::Rect { x1, y1, x2, y2, color, width } => {
            let r = norm_rect(x1 - ox, y1 - oy, x2 - ox, y2 - oy);
            let pen = CreatePen(PS_SOLID as i32, *width, *color);
            let op = SelectObject(hdc, pen as _);
            let nb = windows_sys::Win32::Graphics::Gdi::GetStockObject(5);
            let ob = SelectObject(hdc, nb);
            Rectangle(hdc, r.left, r.top, r.right, r.bottom);
            SelectObject(hdc, ob);
            SelectObject(hdc, op);
            let _ = DeleteObject(pen as _);
        }
        WinAnnotation::Ellipse { x1, y1, x2, y2, color, width } => {
            let r = norm_rect(x1 - ox, y1 - oy, x2 - ox, y2 - oy);
            let pen = CreatePen(PS_SOLID as i32, *width, *color);
            let op = SelectObject(hdc, pen as _);
            let nb = windows_sys::Win32::Graphics::Gdi::GetStockObject(5);
            let ob = SelectObject(hdc, nb);
            Ellipse(hdc, r.left, r.top, r.right, r.bottom);
            SelectObject(hdc, ob);
            SelectObject(hdc, op);
            let _ = DeleteObject(pen as _);
        }
        WinAnnotation::Arrow { x1, y1, x2, y2, color, width, has_arrowhead } => {
            let sx = (*x1 - ox) as f64;
            let sy = (*y1 - oy) as f64;
            let ex = (*x2 - ox) as f64;
            let ey = (*y2 - oy) as f64;
            let len = (ex - sx).hypot(ey - sy);
            if len < 2.0 {
                return;
            }
            let pen = CreatePen(PS_SOLID as i32, *width, *color);
            let op = SelectObject(hdc, pen as _);
            if !*has_arrowhead {
                MoveToEx(hdc, sx.round() as i32, sy.round() as i32, std::ptr::null_mut());
                LineTo(hdc, ex.round() as i32, ey.round() as i32);
                SelectObject(hdc, op);
                let _ = DeleteObject(pen as _);
                return;
            }
            let ang = (ey - sy).atan2(ex - sx);
            let head_len = (len * 0.45).min((*width as f64 * 4.5).max(14.0));
            let head_w = head_len * 0.72;
            let shaft_x = (ex - ang.cos() * head_len * 0.72).round() as i32;
            let shaft_y = (ey - ang.sin() * head_len * 0.72).round() as i32;

            MoveToEx(hdc, sx.round() as i32, sy.round() as i32, std::ptr::null_mut());
            LineTo(hdc, shaft_x, shaft_y);

            let lw_x = (ex - ang.cos() * head_len + ang.sin() * head_w * 0.5).round() as i32;
            let lw_y = (ey - ang.sin() * head_len - ang.cos() * head_w * 0.5).round() as i32;
            let rw_x = (ex - ang.cos() * head_len - ang.sin() * head_w * 0.5).round() as i32;
            let rw_y = (ey - ang.sin() * head_len + ang.cos() * head_w * 0.5).round() as i32;

            let br = CreateSolidBrush(*color);
            let ob = SelectObject(hdc, br as _);
            let tri = [
                POINT { x: ex.round() as i32, y: ey.round() as i32 },
                POINT { x: lw_x, y: lw_y },
                POINT { x: rw_x, y: rw_y },
            ];
            Polygon(hdc, tri.as_ptr(), 3);
            SelectObject(hdc, ob);
            SelectObject(hdc, op);
            let _ = DeleteObject(br as _);
            let _ = DeleteObject(pen as _);
        }
        WinAnnotation::Pen { pts, color, width }
        | WinAnnotation::Highlighter { pts, color, width } => {
            if pts.len() < 2 {
                return;
            }
            let pen = CreatePen(PS_SOLID as i32, *width, *color);
            let op = SelectObject(hdc, pen as _);
            MoveToEx(hdc, pts[0].0 - ox, pts[0].1 - oy, std::ptr::null_mut());
            for &(px, py) in &pts[1..] {
                LineTo(hdc, px - ox, py - oy);
            }
            SelectObject(hdc, op);
            let _ = DeleteObject(pen as _);
        }
        WinAnnotation::Mosaic { pts, radius } => {
            let block = 12;
            for &(px, py) in pts {
                let bx0 = ((px - radius) / block).max(0);
                let bx1 = ((px + radius) / block).min((img_w - 1) / block);
                let by0 = ((py - radius) / block).max(0);
                let by1 = ((py + radius) / block).min((img_h - 1) / block);
                for bx in bx0..=bx1 {
                    for by in by0..=by1 {
                        let cx = (bx * block + block / 2).clamp(0, img_w - 1);
                        let cy = (by * block + block / 2).clamp(0, img_h - 1);
                        let idx = (cy as usize * img_w as usize + cx as usize) * 4;
                        let col = (orig_bgra[idx] as u32) << 16
                            | (orig_bgra[idx + 1] as u32) << 8
                            | (orig_bgra[idx + 2] as u32);
                        let br = CreateSolidBrush(col);
                        let rc = RECT {
                            left: bx * block - ox,
                            top: by * block - oy,
                            right: (bx + 1) * block - ox,
                            bottom: (by + 1) * block - oy,
                        };
                        FillRect(hdc, &rc, br);
                        let _ = DeleteObject(br as _);
                    }
                }
            }
        }
        WinAnnotation::Text { x, y, text, color, font_px } => {
            if text.is_empty() {
                return;
            }
            let font = create_font(-*font_px, 600);
            let of = SelectObject(hdc, font as _);
            SetBkMode(hdc, TRANSPARENT as i32);
            let mut shadow_rc = RECT {
                left: x - ox + 1, top: y - oy + 1, right: x - ox + 1000, bottom: y - oy + 300,
            };
            SetTextColor(hdc, 0x0000_0000);
            crate::win32::draw_text_w_safe(hdc, text, &mut shadow_rc, 0);
            let mut rc = RECT {
                left: x - ox, top: y - oy, right: x - ox + 1000, bottom: y - oy + 300,
            };
            SetTextColor(hdc, *color);
            crate::win32::draw_text_w_safe(hdc, text, &mut rc, 0);
            SelectObject(hdc, of);
            let _ = DeleteObject(font as _);
        }
    }
}

unsafe fn render_selection_png(
    st: &SnipOverlayState,
    sel: RECT,
) -> Option<(i32, i32, Vec<u8>, Vec<u8>)> {
    let cw = (sel.right - sel.left).max(1);
    let ch = (sel.bottom - sel.top).max(1);

    let screen_dc = GetDC(std::ptr::null_mut());
    let mem_dc = CreateCompatibleDC(screen_dc);
    let mut bmi: BITMAPINFO = std::mem::zeroed();
    bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    bmi.bmiHeader.biWidth = cw;
    bmi.bmiHeader.biHeight = -ch;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    let mut bits: *mut c_void = std::ptr::null_mut();
    let hbm = CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &mut bits, std::ptr::null_mut(), 0);
    if hbm.is_null() || bits.is_null() {
        DeleteDC(mem_dc);
        ReleaseDC(std::ptr::null_mut(), screen_dc);
        return None;
    }

    let old_bm = SelectObject(mem_dc, hbm as HGDIOBJ);
    // 1:1 逐行内存拷贝选区原生像素，彻底避免重采样模糊
    let dst_slice = std::slice::from_raw_parts_mut(bits as *mut u8, (cw as usize) * (ch as usize) * 4);
    let src_stride = (st.w as usize) * 4;
    let dst_stride = (cw as usize) * 4;
    for row in 0..(ch as usize) {
        let src_y = (sel.top as usize) + row;
        let src_off = src_y * src_stride + (sel.left as usize) * 4;
        let dst_off = row * dst_stride;
        if src_off + dst_stride <= st.orig_bgra.len() && dst_off + dst_stride <= dst_slice.len() {
            dst_slice[dst_off..dst_off + dst_stride]
                .copy_from_slice(&st.orig_bgra[src_off..src_off + dst_stride]);
        }
    }

    for ann in &st.annotations {
        draw_annotation_gdi(mem_dc, ann, &st.orig_bgra, st.w, st.h, sel.left, sel.top);
    }
    let _ = GdiFlush();

    let byte_len = (cw as usize) * (ch as usize) * 4;
    let bgra = std::slice::from_raw_parts(bits as *const u8, byte_len).to_vec();

    SelectObject(mem_dc, old_bm);
    let _ = DeleteObject(hbm as _);
    DeleteDC(mem_dc);
    ReleaseDC(std::ptr::null_mut(), screen_dc);

    let png_data = encode_bgra_to_png(cw as u32, ch as u32, &bgra)?;
    Some((cw, ch, bgra, png_data))
}

// MARK: - 悬浮置顶贴图窗

struct PinWindowState {
    img_w: i32,
    img_h: i32,
    bgra: Vec<u8>,
    png_data: Vec<u8>,
    zoom: f64,
    alpha: u8,
    callbacks: SnipCallbacks,
}

const PIN_CMD_COPY: i32 = 1;
const PIN_CMD_SHARE: i32 = 2;
const PIN_CMD_SAVE: i32 = 3;
const PIN_CMD_RESET: i32 = 4;
const PIN_CMD_ALPHA_100: i32 = 5;
const PIN_CMD_ALPHA_80: i32 = 6;
const PIN_CMD_ALPHA_50: i32 = 7;
const PIN_CMD_CLOSE: i32 = 8;
const PIN_CMD_CLOSE_ALL: i32 = 9;

fn create_pinned_window(
    img_w: i32,
    img_h: i32,
    bgra: Vec<u8>,
    png_data: Vec<u8>,
    x: i32,
    y: i32,
    win_w: i32,
    win_h: i32,
    callbacks: SnipCallbacks,
) {
    unsafe {
        let hmod = GetModuleHandleW(std::ptr::null());
        let cls = to_w("MagicKVMPinnedShotWnd");
        PIN_CLASS_REG.get_or_init(|| {
            let wc = WNDCLASSW {
                style: 0x0008, // CS_DBLCLKS
                lpfnWndProc: Some(pin_wnd_proc),
                cbClsExtra: 0,
                cbWndExtra: 0,
                hInstance: hmod,
                hIcon: std::ptr::null_mut(),
                hCursor: LoadCursorW(std::ptr::null_mut(), IDC_SIZEALL),
                hbrBackground: std::ptr::null_mut(),
                lpszMenuName: std::ptr::null(),
                lpszClassName: cls.as_ptr(),
            };
            RegisterClassW(&wc);
        });

        let hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
            cls.as_ptr(),
            cls.as_ptr(),
            WS_POPUP,
            x,
            y,
            win_w.max(40),
            win_h.max(40),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            hmod,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            return;
        }

        let state = Box::new(PinWindowState {
            img_w,
            img_h,
            bgra,
            png_data,
            zoom: (win_w as f64 / img_w.max(1) as f64).clamp(0.25, 3.0),
            alpha: 255,
            callbacks,
        });
        let cb_pin = Arc::clone(&state.callbacks.on_pin_count_changed);
        SetWindowLongPtrW(hwnd, -21, Box::into_raw(state) as isize);
        let _ = SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);

        let list = PINNED_MANAGER.get_or_init(|| Mutex::new(Vec::new()));
        let cnt = {
            let mut g = list.lock().unwrap();
            g.push(hwnd as usize);
            g.len()
        };
        cb_pin(cnt);

        let _ = ShowWindow(hwnd, SW_SHOW);
        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
    }
}

unsafe extern "system" fn pin_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_ERASEBKGND => 1,
        WM_NCHITTEST => HTCAPTION as isize, // 直接允许左键按住任意位置拖动贴图窗
        0x00A3 /* WM_NCLBUTTONDBLCLK */ | WM_LBUTTONDBLCLK => {
            let _ = DestroyWindow(hwnd);
            0
        }
        0x00A5 /* WM_NCRBUTTONUP */ | WM_RBUTTONUP => {
            show_pin_menu(hwnd);
            0
        }
        WM_MOUSEWHEEL => {
            let delta = ((wparam >> 16) as i16) as f64;
            let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
            if !ptr.is_null() && delta != 0.0 {
                let st = &mut *ptr;
                let factor = if delta > 0.0 { 1.1 } else { 0.9 };
                st.zoom = (st.zoom * factor).clamp(0.25, 3.0);
                let mut rc: RECT = std::mem::zeroed();
                let _ = windows_sys::Win32::UI::WindowsAndMessaging::GetWindowRect(hwnd, &mut rc);
                let nw = ((st.img_w as f64) * st.zoom).round().max(40.0) as i32;
                let nh = ((st.img_h as f64) * st.zoom).round().max(40.0) as i32;
                let nx = (rc.left + rc.right - nw) / 2;
                let ny = (rc.top + rc.bottom - nh) / 2;
                let _ = SetWindowPos(hwnd, HWND_TOPMOST, nx, ny, nw, nh, SWP_NOACTIVATE);
                let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
            }
            0
        }
        WM_KEYDOWN => {
            let vk = wparam as u16;
            if vk == 0x10 {
                // VK_SHIFT 按下时实时重算正在绘制的直线/正方形约束
                let need_repaint = {
                    let cell = ACTIVE_SNIP.get_or_init(|| Mutex::new(None));
                    let mut guard = cell.lock().unwrap();
                    if let Some((_, st)) = guard.as_mut() {
                        if matches!(st.drag_mode, DragMode::Drawing) {
                            update_draft_annotation(st, st.hover_x, st.hover_y, true);
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    }
                };
                if need_repaint {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
                return 0;
            }
            let ctrl = (GetKeyState(0x11) as u16 & 0x8000) != 0;
            if vk == 0x1B {
                let _ = DestroyWindow(hwnd);
            } else if ctrl && vk == 0x43 {
                let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
                if !ptr.is_null() {
                    let st = &*ptr;
                    (st.callbacks.on_copy_png)(st.png_data.clone());
                }
            } else if ctrl && vk == 0x53 {
                let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
                if !ptr.is_null() {
                    let st = &*ptr;
                    (st.callbacks.on_save_png)(st.png_data.clone());
                }
            }
            0
        }
        WM_COMMAND => {
            let cmd = (wparam & 0xFFFF) as i32;
            let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
            if !ptr.is_null() {
                let st = &mut *ptr;
                match cmd {
                    PIN_CMD_COPY => (st.callbacks.on_copy_png)(st.png_data.clone()),
                    PIN_CMD_SHARE => (st.callbacks.on_share_png)(st.png_data.clone()),
                    PIN_CMD_SAVE => (st.callbacks.on_save_png)(st.png_data.clone()),
                    PIN_CMD_RESET => {
                        st.zoom = 1.0;
                        let _ = SetWindowPos(
                            hwnd, HWND_TOPMOST, 0, 0, st.img_w, st.img_h, SWP_NOMOVE | SWP_NOACTIVATE,
                        );
                        let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                    }
                    PIN_CMD_ALPHA_100 => {
                        st.alpha = 255;
                        let _ = SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
                    }
                    PIN_CMD_ALPHA_80 => {
                        st.alpha = 204;
                        let _ = SetLayeredWindowAttributes(hwnd, 0, 204, LWA_ALPHA);
                    }
                    PIN_CMD_ALPHA_50 => {
                        st.alpha = 128;
                        let _ = SetLayeredWindowAttributes(hwnd, 0, 128, LWA_ALPHA);
                    }
                    PIN_CMD_CLOSE => {
                        let _ = DestroyWindow(hwnd);
                    }
                    PIN_CMD_CLOSE_ALL => close_all_pinned_windows(),
                    _ => {}
                }
            }
            0
        }
        WM_PAINT => {
            let mut ps: PAINTSTRUCT = std::mem::zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
            if !ptr.is_null() {
                let st = &*ptr;
                let mut rc: RECT = std::mem::zeroed();
                let _ = windows_sys::Win32::UI::WindowsAndMessaging::GetClientRect(hwnd, &mut rc);
                let dst_w = (rc.right - rc.left).max(1);
                let dst_h = (rc.bottom - rc.top).max(1);

                let mut bmi: BITMAPINFO = std::mem::zeroed();
                bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
                bmi.bmiHeader.biWidth = st.img_w;
                bmi.bmiHeader.biHeight = -st.img_h;
                bmi.bmiHeader.biPlanes = 1;
                bmi.bmiHeader.biBitCount = 32;
                bmi.bmiHeader.biCompression = BI_RGB;

                let stretch_mode = if dst_w == st.img_w && dst_h == st.img_h {
                    3 // COLORONCOLOR
                } else {
                    HALFTONE as i32
                };
                SetStretchBltMode(hdc, stretch_mode);
                if stretch_mode == HALFTONE as i32 {
                    let _ = SetBrushOrgEx(hdc, 0, 0, std::ptr::null_mut());
                }
                StretchDIBits(
                    hdc,
                    0,
                    0,
                    dst_w,
                    dst_h,
                    0,
                    0,
                    st.img_w,
                    st.img_h,
                    st.bgra.as_ptr() as *const _,
                    &bmi,
                    DIB_RGB_COLORS,
                    SRCCOPY,
                );

                // Snipaste 风格亮蓝边框 (#2080F7)
                let pen = CreatePen(PS_SOLID as i32, 2, 0x00F7_8020);
                let op = SelectObject(hdc, pen as _);
                let nb = windows_sys::Win32::Graphics::Gdi::GetStockObject(5);
                let ob = SelectObject(hdc, nb);
                Rectangle(hdc, 0, 0, dst_w, dst_h);
                SelectObject(hdc, ob);
                SelectObject(hdc, op);
                let _ = DeleteObject(pen as _);
            }
            EndPaint(hwnd, &ps);
            0
        }
        WM_DESTROY => {
            let ptr = GetWindowLongPtrW(hwnd, -21) as *mut PinWindowState;
            SetWindowLongPtrW(hwnd, -21, 0);
            let list = PINNED_MANAGER.get_or_init(|| Mutex::new(Vec::new()));
            let cnt = {
                let mut g = list.lock().unwrap();
                g.retain(|&h| h != hwnd as usize);
                g.len()
            };
            if !ptr.is_null() {
                let st = Box::from_raw(ptr);
                (st.callbacks.on_pin_count_changed)(cnt);
            }
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe fn show_pin_menu(hwnd: HWND) {
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return;
    }
    let items = [
        (PIN_CMD_COPY, "复制图片 (Ctrl+C)"),
        (PIN_CMD_SHARE, "发送到对端设备贴图"),
        (PIN_CMD_SAVE, "另存为 PNG… (Ctrl+S)"),
        (0, ""),
        (PIN_CMD_RESET, "还原 100% 大小"),
        (PIN_CMD_ALPHA_100, "透明度 100%"),
        (PIN_CMD_ALPHA_80, "透明度 80%"),
        (PIN_CMD_ALPHA_50, "透明度 50%"),
        (0, ""),
        (PIN_CMD_CLOSE, "关闭此贴图 (Esc / 双击)"),
        (PIN_CMD_CLOSE_ALL, "关闭全部贴图"),
    ];
    for (id, label) in items {
        if id == 0 {
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
        } else {
            let w = to_w(label);
            let _ = AppendMenuW(menu, MF_STRING, id as usize, w.as_ptr());
        }
    }
    let mut pt = POINT { x: 0, y: 0 };
    let _ = GetCursorPos(&mut pt);
    let _ = SetForegroundWindow(hwnd);
    let cmd = TrackPopupMenu(
        menu,
        TPM_LEFTALIGN | TPM_TOPALIGN | 0x0100, // TPM_RETURNCMD
        pt.x,
        pt.y,
        0,
        hwnd,
        std::ptr::null(),
    );
    let _ = DestroyMenu(menu);
    if cmd > 0 {
        let _ = PostMessageW(hwnd, WM_COMMAND, cmd as WPARAM, 0);
    }
}

// MARK: - PNG 编解码与保存对话框

pub fn encode_bgra_to_png(w: u32, h: u32, bgra: &[u8]) -> Option<Vec<u8>> {
    encode_bgra_to_png_with_dpi(w, h, bgra, crate::win32::display::system_dpi())
}

pub fn encode_bgra_to_png_with_dpi(w: u32, h: u32, bgra: &[u8], dpi: u32) -> Option<Vec<u8>> {
    let mut rgba = Vec::with_capacity(bgra.len());
    for px in bgra.chunks_exact(4) {
        rgba.extend_from_slice(&[px[2], px[1], px[0], 255]);
    }
    let effective_dpi = dpi.max(72) as f64;
    let pppm = (effective_dpi * 39.37007874015748).round() as u32;
    let mut out = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut out, w, h);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_pixel_dims(Some(png::PixelDimensions {
            xppu: pppm,
            yppu: pppm,
            unit: png::Unit::Meter,
        }));
        let mut writer = enc.write_header().ok()?;
        writer.write_image_data(&rgba).ok()?;
    }
    Some(out)
}

pub fn decode_png_to_bgra(png_data: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    let decoder = png::Decoder::new(Cursor::new(png_data));
    let mut reader = decoder.read_info().ok()?;
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).ok()?;
    let raw = &buf[..info.buffer_size()];
    let mut bgra = Vec::with_capacity((info.width * info.height * 4) as usize);
    match info.color_type {
        png::ColorType::Rgba => {
            for px in raw.chunks_exact(4) {
                bgra.extend_from_slice(&[px[2], px[1], px[0], px[3]]);
            }
        }
        png::ColorType::Rgb => {
            for px in raw.chunks_exact(3) {
                bgra.extend_from_slice(&[px[2], px[1], px[0], 255]);
            }
        }
        png::ColorType::Grayscale => {
            for &g in raw {
                bgra.extend_from_slice(&[g, g, g, 255]);
            }
        }
        png::ColorType::GrayscaleAlpha => {
            for px in raw.chunks_exact(2) {
                bgra.extend_from_slice(&[px[0], px[0], px[0], px[1]]);
            }
        }
        _ => return None,
    }
    Some((info.width, info.height, bgra))
}

#[repr(C)]
struct SaveFileNameW {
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
    fn GetSaveFileNameW(sfn: *mut SaveFileNameW) -> BOOL;
}

pub unsafe fn save_png_dialog(
    hwnd: HWND,
    png_data: &[u8],
    initial_dir: Option<&PathBuf>,
) -> Option<PathBuf> {
    let mut buf = vec![0u16; 1024];
    let default_name: Vec<u16> = "MagicKVM-Screenshot.png".encode_utf16().collect();
    buf[..default_name.len()].copy_from_slice(&default_name);
    let filter = to_w("PNG 图片 (*.png)\0*.png\0");
    let def_ext = to_w("png");
    let title = to_w("保存截图为 PNG");
    let init_w = initial_dir.map(|p| to_w(&p.to_string_lossy()));
    let mut sfn: SaveFileNameW = std::mem::zeroed();
    sfn.l_struct_size = std::mem::size_of::<SaveFileNameW>() as u32;
    sfn.hwnd_owner = hwnd;
    sfn.lpstr_filter = filter.as_ptr();
    sfn.lpstr_file = buf.as_mut_ptr();
    sfn.n_max_file = buf.len() as u32;
    sfn.lpstr_initial_dir = init_w.as_ref().map(|v| v.as_ptr()).unwrap_or(std::ptr::null());
    sfn.lpstr_title = title.as_ptr();
    sfn.lpstr_def_ext = def_ext.as_ptr();
    sfn.flags = 0x0000_0002 | 0x0000_0008; // OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR

    if GetSaveFileNameW(&mut sfn) != 0 {
        let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        let path = PathBuf::from(String::from_utf16_lossy(&buf[..end]));
        if std::fs::write(&path, png_data).is_ok() {
            return Some(path);
        }
    }
    None
}

// MARK: - 小工具函数

fn norm_rect(x1: i32, y1: i32, x2: i32, y2: i32) -> RECT {
    RECT {
        left: x1.min(x2),
        top: y1.min(y2),
        right: x1.max(x2),
        bottom: y1.max(y2),
    }
}

fn point_in_rect(r: &RECT, x: i32, y: i32) -> bool {
    x >= r.left && x <= r.right && y >= r.top && y <= r.bottom
}

fn handle_rects(sel: RECT) -> [RECT; 8] {
    let mx = (sel.left + sel.right) / 2;
    let my = (sel.top + sel.bottom) / 2;
    let pts = [
        (sel.left, sel.top),
        (mx, sel.top),
        (sel.right, sel.top),
        (sel.right, my),
        (sel.right, sel.bottom),
        (mx, sel.bottom),
        (sel.left, sel.bottom),
        (sel.left, my),
    ];
    let mut out = [RECT { left: 0, top: 0, right: 0, bottom: 0 }; 8];
    for (i, (px, py)) in pts.into_iter().enumerate() {
        out[i] = RECT { left: px - 5, top: py - 5, right: px + 5, bottom: py + 5 };
    }
    out
}

fn hit_test_handle(sel: RECT, x: i32, y: i32) -> Option<usize> {
    for (idx, r) in handle_rects(sel).into_iter().enumerate() {
        let expanded = RECT {
            left: r.left - 4, top: r.top - 4, right: r.right + 4, bottom: r.bottom + 4,
        };
        if point_in_rect(&expanded, x, y) {
            return Some(idx);
        }
    }
    None
}

fn resize_rect(sel: RECT, handle: usize, x: i32, y: i32) -> RECT {
    let mut l = sel.left;
    let mut t = sel.top;
    let mut r = sel.right;
    let mut b = sel.bottom;
    match handle {
        0 => { l = x; t = y; }
        1 => { t = y; }
        2 => { r = x; t = y; }
        3 => { r = x; }
        4 => { r = x; b = y; }
        5 => { b = y; }
        6 => { l = x; b = y; }
        7 => { l = x; }
        _ => {}
    }
    let out = norm_rect(l, t, r, b);
    RECT {
        left: out.left,
        top: out.top,
        right: out.right.max(out.left + 8),
        bottom: out.bottom.max(out.top + 8),
    }
}

fn sample_hex(bgra: &[u8], w: i32, h: i32, x: i32, y: i32) -> String {
    let cx = x.clamp(0, w - 1) as usize;
    let cy = y.clamp(0, h - 1) as usize;
    let idx = (cy * w as usize + cx) * 4;
    if idx + 3 < bgra.len() {
        format!("#{:02X}{:02X}{:02X}", bgra[idx + 2], bgra[idx + 1], bgra[idx])
    } else {
        "#000000".into()
    }
}

unsafe fn create_font(height: i32, weight: i32) -> windows_sys::Win32::Graphics::Gdi::HFONT {
    let name = to_w("Microsoft YaHei UI");
    CreateFontW(
        height,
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
        name.as_ptr(),
    )
}

unsafe fn draw_ui_text(hdc: HDC, text: &str, mut rc: RECT, color: u32, height: i32) {
    if text.is_empty() {
        return;
    }
    let font = create_font(height, 600);
    let of = SelectObject(hdc, font as _);
    SetBkMode(hdc, TRANSPARENT as i32);
    SetTextColor(hdc, color);
    crate::win32::draw_text_w_safe(
        hdc,
        text,
        &mut rc,
        0x0001 | 0x0004 | 0x0020, /* DT_CENTER | DT_VCENTER | DT_SINGLELINE */
    );
    SelectObject(hdc, of);
    let _ = DeleteObject(font as _);
}

fn to_w(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

struct EnumWindowsCtx {
    vx: i32,
    vy: i32,
    vw: i32,
    vh: i32,
    rects: Vec<RECT>,
}

unsafe extern "system" fn enum_visible_win_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
    let ctx = &mut *(lparam as *mut EnumWindowsCtx);
    if IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0 {
        return 1;
    }
    let ex_style = GetWindowLongPtrW(hwnd, -20); // GWL_EXSTYLE
    if (ex_style & 0x0000_0020) != 0 || (ex_style & 0x0000_0080) != 0 {
        // 跳过 WS_EX_TRANSPARENT 穿透悬浮层与 WS_EX_TOOLWINDOW 辅助工具窗
        return 1;
    }
    let title_len = GetWindowTextLengthW(hwnd);
    if title_len <= 0 {
        return 1;
    }
    let mut title_buf = vec![0u16; (title_len as usize) + 1];
    let read_len = GetWindowTextW(hwnd, title_buf.as_mut_ptr(), title_buf.len() as i32);
    if read_len > 0 {
        let title = String::from_utf16_lossy(&title_buf[..read_len as usize]);
        if matches!(
            title.as_str(),
            "Program Manager" | "Windows Input Experience" | "Microsoft Text Input Application"
        ) {
            return 1;
        }
    }
    let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
    if GetWindowRect(hwnd, &mut r) == 0 {
        return 1;
    }
    let left = (r.left - ctx.vx).clamp(0, ctx.vw);
    let top = (r.top - ctx.vy).clamp(0, ctx.vh);
    let right = (r.right - ctx.vx).clamp(0, ctx.vw);
    let bottom = (r.bottom - ctx.vy).clamp(0, ctx.vh);
    if right - left >= 24 && bottom - top >= 24 {
        let local = RECT { left, top, right, bottom };
        let is_dup = ctx
            .rects
            .last()
            .map(|p| p.left == local.left && p.top == local.top && p.right == local.right && p.bottom == local.bottom)
            .unwrap_or(false);
        if !is_dup {
            ctx.rects.push(local);
        }
    }
    1
}

unsafe fn enumerate_visible_windows(vx: i32, vy: i32, vw: i32, vh: i32) -> Vec<RECT> {
    let mut ctx = EnumWindowsCtx {
        vx,
        vy,
        vw,
        vh,
        rects: Vec::new(),
    };
    let _ = EnumWindows(Some(enum_visible_win_proc), (&mut ctx as *mut EnumWindowsCtx) as LPARAM);
    ctx.rects
}

fn hit_detected_window(windows: &[RECT], w: i32, h: i32, x: i32, y: i32) -> Option<RECT> {
    if x < 0 || y < 0 || x >= w || y >= h {
        return None;
    }
    for r in windows {
        if point_in_rect(r, x, y) {
            return Some(*r);
        }
    }
    Some(RECT { left: 0, top: 0, right: w, bottom: h })
}
