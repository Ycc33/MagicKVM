use std::ffi::OsStr;
use std::fs;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Mutex, OnceLock};

use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, LocalFree, ERROR_BROKEN_PIPE, ERROR_CANCELLED, ERROR_IO_PENDING,
    ERROR_MORE_DATA, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, ERROR_SERVICE_ALREADY_RUNNING,
    ERROR_SERVICE_DOES_NOT_EXIST, GENERIC_READ, GENERIC_WRITE, HANDLE, HWND,
    INVALID_HANDLE_VALUE, NO_ERROR, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows_sys::Win32::Security::{
    DuplicateTokenEx, GetTokenInformation, SecurityImpersonation, SetTokenInformation,
    TokenPrimary, TokenSessionId, TokenUIAccess, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, ReadFile, WriteFile, DELETE, FILE_ATTRIBUTE_NORMAL, FILE_FLAG_FIRST_PIPE_INSTANCE,
    FILE_FLAG_OVERLAPPED, OPEN_EXISTING, PIPE_ACCESS_DUPLEX, SECURITY_IDENTIFICATION,
    SECURITY_SQOS_PRESENT,
};
use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
use windows_sys::Win32::System::Pipes::{
    ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, GetNamedPipeClientProcessId,
    PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_WAIT,
};
use windows_sys::Win32::System::RemoteDesktop::{
    ProcessIdToSessionId, WTSGetActiveConsoleSessionId,
};
use windows_sys::Win32::System::Services::{
    ChangeServiceConfig2W, ChangeServiceConfigW, CloseServiceHandle, ControlService, CreateServiceW,
    DeleteService, NotifyServiceStatusChangeW, OpenSCManagerW, OpenServiceW, QueryServiceStatusEx,
    RegisterServiceCtrlHandlerExW, SetServiceStatus, StartServiceCtrlDispatcherW, StartServiceW,
    SC_HANDLE, SC_MANAGER_ALL_ACCESS, SC_MANAGER_CONNECT, SC_STATUS_PROCESS_INFO,
    SERVICE_ACCEPT_SESSIONCHANGE, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP,
    SERVICE_ALL_ACCESS, SERVICE_AUTO_START, SERVICE_CONFIG_DESCRIPTION,
    SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_SESSIONCHANGE, SERVICE_CONTROL_SHUTDOWN,
    SERVICE_CONTROL_STOP, SERVICE_DESCRIPTIONW, SERVICE_ERROR_NORMAL, SERVICE_NOTIFY_2W,
    SERVICE_NOTIFY_RUNNING, SERVICE_NOTIFY_STATUS_CHANGE, SERVICE_NOTIFY_STOPPED,
    SERVICE_QUERY_STATUS, SERVICE_RUNNING, SERVICE_START_PENDING, SERVICE_STATUS,
    SERVICE_STATUS_HANDLE, SERVICE_STATUS_PROCESS, SERVICE_STOP, SERVICE_STOPPED,
    SERVICE_STOP_PENDING, SERVICE_TABLE_ENTRYW, SERVICE_WIN32_OWN_PROCESS,
};
use windows_sys::Win32::System::StationsAndDesktops::{
    CloseDesktop, CloseWindowStation, GetProcessWindowStation, GetThreadDesktop,
    GetUserObjectInformationW, OpenInputDesktop, OpenWindowStationW, SetProcessWindowStation,
    SetThreadDesktop, DESKTOP_ACCESS_FLAGS, DESKTOP_READOBJECTS, DESKTOP_SWITCHDESKTOP,
    DESKTOP_WRITEOBJECTS, HDESK, HWINSTA, UOI_NAME,
};
use windows_sys::Win32::System::Threading::{
    CreateEventW, CreateProcessAsUserW, GetCurrentProcess, GetCurrentProcessId,
    GetCurrentThreadId, OpenProcessToken, ResetEvent, SetEvent, SleepEx, TerminateProcess,
    WaitForMultipleObjects, WaitForSingleObject, CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT,
    INFINITE, PROCESS_INFORMATION, STARTUPINFOW,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
    KEYEVENTF_KEYUP, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_VIRTUALDESK, MOUSEINPUT,
};
use windows_sys::Win32::UI::Shell::{
    ShellExecuteExW, SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

use crate::input_ipc::{
    pipe_name_for_session, ready_event_name_for_session, stop_event_name_for_session,
    InputIpcFrame, IPC_FRAME_SIZE, PONG_FLAG_SECURE_DESKTOP, PONG_FLAG_SUPPORTS_STATS,
    PONG_FLAG_SYSTEM, STATS_FLAG_DESK_OPEN_OK, STATS_FLAG_DESK_SET_OK, STATS_FLAG_IS_DEFAULT,
    STATS_FLAG_IS_WINLOGON, STATS_FLAG_UIACCESS_OK, STATS_FLAG_WINSTA0_OK,
};
use crate::win32::input_inject::INJECTED_EVENT_MAGIC;

const MAXIMUM_ALLOWED: u32 = 0x0200_0000;
const TOKEN_QUERY_ACCESS: u32 = 0x0008;

pub const SERVICE_NAME: &str = "MagicKVMService";
pub const SERVICE_DISPLAY_NAME: &str = "MagicKVM System Input Service";
const SERVICE_DESC_TEXT: &str =
    "为 MagicKVM 提供 SYSTEM 级跨桌面键鼠输入注入，以支持控制 UAC 提权弹窗、管理员窗口及锁屏界面。";

const PIPE_BUFFER_OUT: u32 = 4096;
const PIPE_BUFFER_IN: u32 = 65536;
const AGENT_STOP_TIMEOUT_MS: u32 = 4000;
const AGENT_READY_TIMEOUT_MS: u32 = 5000;
const SCM_TRANSITION_TIMEOUT_MS: u32 = 10000;
const ELEVATED_ACTION_TIMEOUT_MS: u32 = 25000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceInstallState {
    NotInstalled,
    InstalledStopped,
    RunningNotConnected,
    RunningAndConnected,
}

fn to_w(s: &str) -> Vec<u16> {
    OsStr::new(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

fn current_process_session_id() -> u32 {
    let mut sid = 0u32;
    unsafe {
        let _ = ProcessIdToSessionId(GetCurrentProcessId(), &mut sid);
    }
    sid
}

fn program_files_service_exe() -> PathBuf {
    let base = std::env::var_os("ProgramFiles")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\Program Files"));
    base.join("MagicKVM").join("MagicKVMService.exe")
}

// ============================================================================
// Tier 1: Session 0 Windows Service (--service)
// ============================================================================

struct ServiceRuntime {
    status_handle: SERVICE_STATUS_HANDLE,
    stop_event: HANDLE,
    session_change_event: HANDLE,
    checkpoint: AtomicU32,
}

unsafe impl Send for ServiceRuntime {}
unsafe impl Sync for ServiceRuntime {}

static SERVICE_RT: OnceLock<ServiceRuntime> = OnceLock::new();

struct ChildAgent {
    session_id: u32,
    process: HANDLE,
    stop_event: HANDLE,
    ready_event: HANDLE,
}

impl ChildAgent {
    unsafe fn stop_and_close(self) {
        if !self.stop_event.is_null() {
            let _ = SetEvent(self.stop_event);
        }
        if !self.process.is_null() {
            let wait = WaitForSingleObject(self.process, AGENT_STOP_TIMEOUT_MS);
            if wait != WAIT_OBJECT_0 {
                let _ = TerminateProcess(self.process, 1);
                let _ = WaitForSingleObject(self.process, 1000);
            }
            let _ = CloseHandle(self.process);
        }
        if !self.stop_event.is_null() {
            let _ = CloseHandle(self.stop_event);
        }
        if !self.ready_event.is_null() {
            let _ = CloseHandle(self.ready_event);
        }
    }

    unsafe fn close_handles_only(self) {
        if !self.process.is_null() {
            let _ = CloseHandle(self.process);
        }
        if !self.stop_event.is_null() {
            let _ = CloseHandle(self.stop_event);
        }
        if !self.ready_event.is_null() {
            let _ = CloseHandle(self.ready_event);
        }
    }
}

pub fn run_service_main() -> i32 {
    let name_w = to_w(SERVICE_NAME);
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: name_w.as_ptr() as *mut u16,
            lpServiceProc: Some(service_main_entry),
        },
        SERVICE_TABLE_ENTRYW {
            lpServiceName: std::ptr::null_mut(),
            lpServiceProc: None,
        },
    ];
    let ok = unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) };
    if ok == 0 {
        return 1;
    }
    0
}

unsafe extern "system" fn service_main_entry(
    _argc: u32,
    _argv: *mut windows_sys::core::PWSTR,
) {
    let name_w = to_w(SERVICE_NAME);
    let stop_event = CreateEventW(std::ptr::null(), 1, 0, std::ptr::null());
    let session_event = CreateEventW(std::ptr::null(), 0, 0, std::ptr::null());
    if stop_event.is_null() || session_event.is_null() {
        if !stop_event.is_null() {
            let _ = CloseHandle(stop_event);
        }
        if !session_event.is_null() {
            let _ = CloseHandle(session_event);
        }
        return;
    }

    let handle = RegisterServiceCtrlHandlerExW(
        name_w.as_ptr(),
        Some(service_ctrl_handler),
        std::ptr::null(),
    );
    if handle.is_null() {
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(session_event);
        return;
    }

    let _ = SERVICE_RT.set(ServiceRuntime {
        status_handle: handle,
        stop_event,
        session_change_event: session_event,
        checkpoint: AtomicU32::new(1),
    });

    report_service_status(SERVICE_START_PENDING, NO_ERROR, 5000);

    let mut active_agent: Option<ChildAgent> = None;
    let mut agent_started_at = std::time::Instant::now();
    let mut consecutive_restarts: u32 = 0;
    let initial_sid = WTSGetActiveConsoleSessionId();
    if is_valid_interactive_session(initial_sid) {
        active_agent = spawn_agent_and_wait_ready(initial_sid, stop_event);
        agent_started_at = std::time::Instant::now();
    }

    // 若启动等待期间已经收到停止请求，立刻退出
    if WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0 {
        if let Some(agent) = active_agent.take() {
            agent.stop_and_close();
        }
        report_service_status(SERVICE_STOPPED, NO_ERROR, 0);
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(session_event);
        return;
    }

    report_service_status(SERVICE_RUNNING, NO_ERROR, 0);

    loop {
        let mut wait_handles: [HANDLE; 3] = [stop_event, session_event, std::ptr::null_mut()];
        let count = if let Some(ref agent) = active_agent {
            wait_handles[2] = agent.process;
            3u32
        } else {
            2u32
        };

        let signaled = WaitForMultipleObjects(count, wait_handles.as_ptr(), 0, INFINITE);
        if signaled == WAIT_OBJECT_0 {
            // 收到停止/关机控制
            if let Some(agent) = active_agent.take() {
                agent.stop_and_close();
            }
            break;
        } else if signaled == WAIT_OBJECT_0 + 1 {
            // 收到 WTS 会话切换通知
            let next_sid = WTSGetActiveConsoleSessionId();
            let cur_sid = active_agent.as_ref().map(|a| a.session_id);
            if Some(next_sid) != cur_sid {
                if let Some(old) = active_agent.take() {
                    old.stop_and_close();
                }
                consecutive_restarts = 0;
                if is_valid_interactive_session(next_sid)
                    && WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0
                {
                    active_agent = spawn_agent_and_wait_ready(next_sid, stop_event);
                    agent_started_at = std::time::Instant::now();
                }
            }
        } else if count == 3 && signaled == WAIT_OBJECT_0 + 2 {
            // 子代理进程异常退出：在退避上限内做有限次数自恢复（30 秒以上稳定运行则重置计数）
            if let Some(dead) = active_agent.take() {
                dead.close_handles_only();
            }
            if agent_started_at.elapsed() >= std::time::Duration::from_secs(30) {
                consecutive_restarts = 0;
            }
            if consecutive_restarts < 5 {
                let delay_ms = 1000u32.saturating_mul(consecutive_restarts + 1);
                let backoff_handles = [stop_event, session_event];
                let backoff_wait = WaitForMultipleObjects(2, backoff_handles.as_ptr(), 0, delay_ms);
                if backoff_wait == WAIT_OBJECT_0 {
                    break;
                }
                if backoff_wait == WAIT_OBJECT_0 + 1 {
                    consecutive_restarts = 0;
                }
                let sid = WTSGetActiveConsoleSessionId();
                if is_valid_interactive_session(sid)
                    && WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0
                {
                    active_agent = spawn_agent_and_wait_ready(sid, stop_event);
                    agent_started_at = std::time::Instant::now();
                }
                consecutive_restarts += 1;
            }
        } else {
            // WAIT_FAILED 等异常情况，不再盲目阻塞或轮询，直接停止服务
            if let Some(agent) = active_agent.take() {
                agent.stop_and_close();
            }
            break;
        }
    }

    report_service_status(SERVICE_STOPPED, NO_ERROR, 0);
    let _ = CloseHandle(stop_event);
    let _ = CloseHandle(session_event);
}

unsafe extern "system" fn service_ctrl_handler(
    control: u32,
    _event_type: u32,
    _event_data: *mut std::ffi::c_void,
    _context: *mut std::ffi::c_void,
) -> u32 {
    let Some(rt) = SERVICE_RT.get() else {
        return NO_ERROR;
    };
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
            report_service_status(SERVICE_STOP_PENDING, NO_ERROR, AGENT_STOP_TIMEOUT_MS + 1000);
            let _ = SetEvent(rt.stop_event);
            NO_ERROR
        }
        SERVICE_CONTROL_SESSIONCHANGE => {
            let _ = SetEvent(rt.session_change_event);
            NO_ERROR
        }
        SERVICE_CONTROL_INTERROGATE => NO_ERROR,
        _ => NO_ERROR,
    }
}

unsafe fn report_service_status(current_state: u32, exit_code: u32, wait_hint: u32) {
    let Some(rt) = SERVICE_RT.get() else {
        return;
    };
    let controls_accepted = match current_state {
        SERVICE_START_PENDING | SERVICE_STOP_PENDING | SERVICE_STOPPED => 0,
        _ => SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN | SERVICE_ACCEPT_SESSIONCHANGE,
    };
    let check_point = if current_state == SERVICE_RUNNING || current_state == SERVICE_STOPPED {
        0
    } else {
        rt.checkpoint.fetch_add(1, Ordering::Relaxed)
    };
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: current_state,
        dwControlsAccepted: controls_accepted,
        dwWin32ExitCode: exit_code,
        dwServiceSpecificExitCode: 0,
        dwCheckPoint: check_point,
        dwWaitHint: wait_hint,
    };
    let _ = SetServiceStatus(rt.status_handle, &status);
}

fn is_valid_interactive_session(sid: u32) -> bool {
    sid != 0 && sid != 0xFFFF_FFFF
}

unsafe fn spawn_agent_and_wait_ready(session_id: u32, service_stop_event: HANDLE) -> Option<ChildAgent> {
    let Ok(exe_path) = std::env::current_exe() else {
        return None;
    };

    let stop_name_w = to_w(&stop_event_name_for_session(session_id));
    let ready_name_w = to_w(&ready_event_name_for_session(session_id));
    let stop_event = CreateEventW(std::ptr::null(), 1, 0, stop_name_w.as_ptr());
    let ready_event = CreateEventW(std::ptr::null(), 1, 0, ready_name_w.as_ptr());
    if stop_event.is_null() || ready_event.is_null() {
        if !stop_event.is_null() {
            let _ = CloseHandle(stop_event);
        }
        if !ready_event.is_null() {
            let _ = CloseHandle(ready_event);
        }
        return None;
    }
    let _ = ResetEvent(stop_event);
    let _ = ResetEvent(ready_event);

    let mut cur_token: HANDLE = std::ptr::null_mut();
    if OpenProcessToken(GetCurrentProcess(), MAXIMUM_ALLOWED, &mut cur_token) == 0 {
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(ready_event);
        return None;
    }

    let mut dup_token: HANDLE = std::ptr::null_mut();
    let dup_ok = DuplicateTokenEx(
        cur_token,
        MAXIMUM_ALLOWED,
        std::ptr::null(),
        SecurityImpersonation,
        TokenPrimary,
        &mut dup_token,
    );
    let _ = CloseHandle(cur_token);
    if dup_ok == 0 || dup_token.is_null() {
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(ready_event);
        return None;
    }

    let mut target_sid = session_id;
    let set_sid_ok = SetTokenInformation(
        dup_token,
        TokenSessionId,
        (&mut target_sid as *mut u32).cast(),
        std::mem::size_of::<u32>() as u32,
    );
    if set_sid_ok == 0 {
        let _ = CloseHandle(dup_token);
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(ready_event);
        return None;
    }

    // 开启 TokenUIAccess，确保代理进程可在所有桌面层/系统弹窗间注入输入
    let mut ui_access: u32 = 1;
    let _ = SetTokenInformation(
        dup_token,
        TokenUIAccess,
        (&mut ui_access as *mut u32).cast(),
        std::mem::size_of::<u32>() as u32,
    );

    let mut desktop_w = to_w(r"winsta0\default");
    let exe_w = to_w(&exe_path.to_string_lossy());
    let mut cmd_w = to_w(&format!("\"{}\" --input-agent", exe_path.to_string_lossy()));

    let mut si: STARTUPINFOW = std::mem::zeroed();
    si.cb = std::mem::size_of::<STARTUPINFOW>() as u32;
    si.lpDesktop = desktop_w.as_mut_ptr();
    let mut pi: PROCESS_INFORMATION = std::mem::zeroed();

    let created = CreateProcessAsUserW(
        dup_token,
        exe_w.as_ptr(),
        cmd_w.as_mut_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        0,
        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
        std::ptr::null(),
        std::ptr::null(),
        &si,
        &mut pi,
    );
    let _ = CloseHandle(dup_token);
    if created == 0 {
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(ready_event);
        return None;
    }
    if !pi.hThread.is_null() {
        let _ = CloseHandle(pi.hThread);
    }

    // 等待子进程创建管道就绪，或子进程提前退出/服务停止
    let handles = [ready_event, pi.hProcess, service_stop_event];
    let wait = WaitForMultipleObjects(3, handles.as_ptr(), 0, AGENT_READY_TIMEOUT_MS);
    if wait == WAIT_OBJECT_0 + 1 {
        // 代理启动后立即退出了
        let _ = CloseHandle(pi.hProcess);
        let _ = CloseHandle(stop_event);
        let _ = CloseHandle(ready_event);
        return None;
    } else if wait == WAIT_OBJECT_0 + 2 {
        let agent = ChildAgent {
            session_id,
            process: pi.hProcess,
            stop_event,
            ready_event,
        };
        agent.stop_and_close();
        return None;
    }

    Some(ChildAgent {
        session_id,
        process: pi.hProcess,
        stop_event,
        ready_event,
    })
}

// ============================================================================
// Tier 2: Active Console Session SYSTEM Input Agent (--input-agent)
// ============================================================================

struct OwnedWinSta(HWINSTA);

impl Drop for OwnedWinSta {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let _ = CloseWindowStation(self.0);
            }
            self.0 = std::ptr::null_mut();
        }
    }
}

struct AgentRuntimeStats {
    frames_recv: u32,
    send_ok: u32,
    send_fail: u32,
    last_send_err: u32,
    winsta0_ok: bool,
    uiaccess_ok: bool,
}

struct DesktopTracker {
    current_name: [u16; 64],
    current_len: usize,
    owned_hdesk: HDESK,
    desk_open_ok: bool,
    desk_set_ok: bool,
    last_desk_err: u32,
    is_default: bool,
    is_winlogon: bool,
}

impl DesktopTracker {
    unsafe fn new() -> Self {
        let mut current_name = [0u16; 64];
        let mut current_len = 0usize;
        let mut is_default = false;
        let mut is_winlogon = false;

        let init_desk = GetThreadDesktop(GetCurrentThreadId());
        if !init_desk.is_null() {
            if let Some(len) = read_object_name_wide(init_desk, &mut current_name) {
                current_len = len;
                is_default = eq_ascii_ignore_case(&current_name[..len], b"Default");
                is_winlogon = eq_ascii_ignore_case(&current_name[..len], b"Winlogon");
            }
        }

        Self {
            current_name,
            current_len,
            owned_hdesk: std::ptr::null_mut(),
            desk_open_ok: !init_desk.is_null(),
            desk_set_ok: is_default || is_winlogon,
            last_desk_err: 0,
            is_default,
            is_winlogon,
        }
    }

    /// 自动跟踪当前输入桌面（Default / Winlogon 等）。该线程绝不可创建窗口或钩子。
    unsafe fn ensure_active_input_desktop(&mut self) {
        let mut hdesk = OpenInputDesktop(0, 0, MAXIMUM_ALLOWED);
        if hdesk.is_null() {
            let fallback: DESKTOP_ACCESS_FLAGS =
                DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS | DESKTOP_SWITCHDESKTOP;
            hdesk = OpenInputDesktop(0, 0, fallback);
        }
        if hdesk.is_null() {
            self.desk_open_ok = false;
            self.last_desk_err = GetLastError();
            return;
        }
        self.desk_open_ok = true;

        let mut name_buf = [0u16; 64];
        let trimmed_len = read_object_name_wide(hdesk, &mut name_buf).unwrap_or(0);
        if trimmed_len > 0
            && self.current_len == trimmed_len
            && self.current_name[..trimmed_len] == name_buf[..trimmed_len]
        {
            self.desk_set_ok = true;
            let _ = CloseDesktop(hdesk);
            return;
        }

        if SetThreadDesktop(hdesk) != 0 {
            if !self.owned_hdesk.is_null() {
                let _ = CloseDesktop(self.owned_hdesk);
            }
            self.owned_hdesk = hdesk;
            self.desk_set_ok = true;
            self.last_desk_err = 0;
            if trimmed_len > 0 {
                self.current_name[..trimmed_len].copy_from_slice(&name_buf[..trimmed_len]);
                self.current_len = trimmed_len;
                self.is_default = eq_ascii_ignore_case(&name_buf[..trimmed_len], b"Default");
                self.is_winlogon = eq_ascii_ignore_case(&name_buf[..trimmed_len], b"Winlogon");
            }
        } else {
            self.desk_set_ok = false;
            self.last_desk_err = GetLastError();
            let _ = CloseDesktop(hdesk);
        }
    }
}

unsafe fn read_object_name_wide(handle: HANDLE, out: &mut [u16; 64]) -> Option<usize> {
    let mut bytes_needed = 0u32;
    let ok = GetUserObjectInformationW(
        handle,
        UOI_NAME,
        out.as_mut_ptr().cast(),
        (out.len() * 2) as u32,
        &mut bytes_needed,
    );
    if ok == 0 {
        return None;
    }
    let u16_len = ((bytes_needed as usize) / 2).min(out.len());
    let trimmed = out[..u16_len]
        .iter()
        .position(|&c| c == 0)
        .unwrap_or(u16_len);
    Some(trimmed)
}

unsafe fn query_process_uiaccess() -> bool {
    let mut tok: HANDLE = std::ptr::null_mut();
    if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY_ACCESS, &mut tok) == 0 {
        return false;
    }
    let _guard = OwnedHandle(tok);
    let mut ui_access: u32 = 0;
    let mut ret_len = 0u32;
    let ok = GetTokenInformation(
        tok,
        TokenUIAccess,
        (&mut ui_access as *mut u32).cast(),
        std::mem::size_of::<u32>() as u32,
        &mut ret_len,
    );
    ok != 0 && ui_access != 0
}

impl Drop for DesktopTracker {
    fn drop(&mut self) {
        if !self.owned_hdesk.is_null() {
            unsafe {
                let _ = CloseDesktop(self.owned_hdesk);
            }
            self.owned_hdesk = std::ptr::null_mut();
        }
    }
}

fn eq_ascii_ignore_case(wide: &[u16], ascii: &[u8]) -> bool {
    if wide.len() != ascii.len() {
        return false;
    }
    wide.iter().zip(ascii.iter()).all(|(&w, &a)| {
        u8::try_from(w)
            .map(|b| b.eq_ignore_ascii_case(&a))
            .unwrap_or(false)
    })
}

struct OwnedHandle(HANDLE);

unsafe impl Send for OwnedHandle {}

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

pub fn run_input_agent_main() -> i32 {
    // 注意：代理进程不创建任何窗口，禁止提前调用 SetProcessDpiAwarenessContext 以免污染线程导致 SetThreadDesktop 返回 ERROR_BUSY (170)
    let own_sid = current_process_session_id();
    if !is_valid_interactive_session(own_sid) {
        return 1;
    }

    unsafe {
        // 显式绑定并校验当前进程连接到交互式窗口站 WinSta0
        let winsta_w = to_w("WinSta0");
        let opened_winsta = OpenWindowStationW(winsta_w.as_ptr(), 0, MAXIMUM_ALLOWED);
        let mut _winsta_guard = OwnedWinSta(std::ptr::null_mut());
        if !opened_winsta.is_null() {
            if SetProcessWindowStation(opened_winsta) != 0 {
                _winsta_guard = OwnedWinSta(opened_winsta);
            } else {
                let _ = CloseWindowStation(opened_winsta);
            }
        }
        let mut winsta0_ok = false;
        let cur_winsta = GetProcessWindowStation();
        if !cur_winsta.is_null() {
            let mut ws_buf = [0u16; 64];
            if let Some(len) = read_object_name_wide(cur_winsta, &mut ws_buf) {
                winsta0_ok = eq_ascii_ignore_case(&ws_buf[..len], b"WinSta0");
            }
        }

        let stop_name_w = to_w(&stop_event_name_for_session(own_sid));
        let ready_name_w = to_w(&ready_event_name_for_session(own_sid));
        let pipe_name_w = to_w(&pipe_name_for_session(own_sid));

        let stop_event = OwnedHandle(CreateEventW(std::ptr::null(), 1, 0, stop_name_w.as_ptr()));
        let ready_event = OwnedHandle(CreateEventW(std::ptr::null(), 1, 0, ready_name_w.as_ptr()));
        let io_event = OwnedHandle(CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()));
        if stop_event.0.is_null() || ready_event.0.is_null() || io_event.0.is_null() {
            return 1;
        }

        // 仅允许 SYSTEM、内置管理员及当前本机交互登录用户访问管道
        let sddl_w = to_w("D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)");
        let mut sd: PSECURITY_DESCRIPTOR = std::ptr::null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl_w.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            std::ptr::null_mut(),
        ) == 0
        {
            return 1;
        }

        let sa = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd,
            bInheritHandle: 0,
        };

        let pipe = CreateNamedPipeW(
            pipe_name_w.as_ptr(),
            PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1,
            PIPE_BUFFER_OUT,
            PIPE_BUFFER_IN,
            0,
            &sa,
        );
        let _ = LocalFree(sd);
        if pipe == INVALID_HANDLE_VALUE || pipe.is_null() {
            return 1;
        }
        let pipe_guard = OwnedHandle(pipe);

        // 管道已创建，正式通知 Session 0 服务可上报 SERVICE_RUNNING
        let _ = SetEvent(ready_event.0);

        let mut desktop_tracker = DesktopTracker::new();
        desktop_tracker.ensure_active_input_desktop();
        let mut stats = AgentRuntimeStats {
            frames_recv: 0,
            send_ok: 0,
            send_fail: 0,
            last_send_err: 0,
            winsta0_ok,
            uiaccess_ok: query_process_uiaccess(),
        };
        let mut read_buf = [0u8; 4096];
        let mut pending: Vec<u8> = Vec::with_capacity(512);

        'accept_loop: loop {
            if WaitForSingleObject(stop_event.0, 0) == WAIT_OBJECT_0 {
                break;
            }

            if !wait_pipe_client(pipe_guard.0, stop_event.0, io_event.0) {
                break;
            }

            // 严格验证连入客户端必须属于同一本机控制台会话
            let mut client_pid = 0u32;
            let mut client_sid = 0u32;
            let valid_client = GetNamedPipeClientProcessId(pipe_guard.0, &mut client_pid) != 0
                && ProcessIdToSessionId(client_pid, &mut client_sid) != 0
                && client_sid == own_sid;
            if !valid_client {
                let _ = DisconnectNamedPipe(pipe_guard.0);
                continue;
            }

            pending.clear();
            loop {
                match read_pipe_overlapped(pipe_guard.0, &mut read_buf, stop_event.0, io_event.0) {
                    PipeReadOutcome::Data(n) => {
                        pending.extend_from_slice(&read_buf[..n]);
                        let mut offset = 0usize;
                        while pending.len() - offset >= IPC_FRAME_SIZE {
                            let frame_slice = &pending[offset..offset + IPC_FRAME_SIZE];
                            offset += IPC_FRAME_SIZE;
                            if let Ok(frame) = InputIpcFrame::decode(frame_slice) {
                                handle_agent_frame(
                                    frame,
                                    &mut desktop_tracker,
                                    &mut stats,
                                    pipe_guard.0,
                                    own_sid,
                                );
                            }
                        }
                        if offset > 0 {
                            pending.drain(..offset);
                        }
                    }
                    PipeReadOutcome::Disconnected => break,
                    PipeReadOutcome::Stopped => break 'accept_loop,
                }
            }
            let _ = DisconnectNamedPipe(pipe_guard.0);
        }
    }
    0
}

unsafe fn wait_pipe_client(pipe: HANDLE, stop_event: HANDLE, io_event: HANDLE) -> bool {
    let _ = ResetEvent(io_event);
    let mut ov: OVERLAPPED = std::mem::zeroed();
    ov.hEvent = io_event;

    if ConnectNamedPipe(pipe, &mut ov) != 0 {
        return true;
    }
    match GetLastError() {
        ERROR_PIPE_CONNECTED => true,
        ERROR_IO_PENDING => {
            let handles = [stop_event, io_event];
            let wait = WaitForMultipleObjects(2, handles.as_ptr(), 0, INFINITE);
            if wait == WAIT_OBJECT_0 + 1 {
                let mut dummy = 0u32;
                GetOverlappedResult(pipe, &ov, &mut dummy, 0) != 0
            } else {
                let _ = CancelIoEx(pipe, &ov);
                let mut dummy = 0u32;
                let _ = GetOverlappedResult(pipe, &ov, &mut dummy, 1);
                false
            }
        }
        _ => false,
    }
}

enum PipeReadOutcome {
    Data(usize),
    Disconnected,
    Stopped,
}

unsafe fn read_pipe_overlapped(
    pipe: HANDLE,
    buf: &mut [u8],
    stop_event: HANDLE,
    io_event: HANDLE,
) -> PipeReadOutcome {
    let _ = ResetEvent(io_event);
    let mut ov: OVERLAPPED = std::mem::zeroed();
    ov.hEvent = io_event;
    let mut read_bytes = 0u32;

    // 对 FILE_FLAG_OVERLAPPED 句柄，lpNumberOfBytesRead 必须传 NULL，统一由 GetOverlappedResult 读取真实传输字节数
    let ok = ReadFile(
        pipe,
        buf.as_mut_ptr(),
        buf.len() as u32,
        std::ptr::null_mut(),
        &mut ov,
    );
    if ok != 0 {
        if GetOverlappedResult(pipe, &ov, &mut read_bytes, 1) != 0 && read_bytes > 0 {
            return PipeReadOutcome::Data(read_bytes as usize);
        }
        return PipeReadOutcome::Disconnected;
    }

    match GetLastError() {
        ERROR_IO_PENDING => {
            let handles = [stop_event, io_event];
            let wait = WaitForMultipleObjects(2, handles.as_ptr(), 0, INFINITE);
            if wait == WAIT_OBJECT_0 + 1 {
                if GetOverlappedResult(pipe, &ov, &mut read_bytes, 1) != 0 && read_bytes > 0 {
                    PipeReadOutcome::Data(read_bytes as usize)
                } else {
                    PipeReadOutcome::Disconnected
                }
            } else {
                let _ = CancelIoEx(pipe, &ov);
                let mut dummy = 0u32;
                let _ = GetOverlappedResult(pipe, &ov, &mut dummy, 1);
                PipeReadOutcome::Stopped
            }
        }
        ERROR_MORE_DATA => {
            if GetOverlappedResult(pipe, &ov, &mut read_bytes, 1) != 0 && read_bytes > 0 {
                PipeReadOutcome::Data(read_bytes as usize)
            } else {
                PipeReadOutcome::Disconnected
            }
        }
        ERROR_BROKEN_PIPE | _ => PipeReadOutcome::Disconnected,
    }
}

unsafe fn handle_agent_frame(
    frame: InputIpcFrame,
    tracker: &mut DesktopTracker,
    stats: &mut AgentRuntimeStats,
    pipe: HANDLE,
    own_sid: u32,
) {
    stats.frames_recv = stats.frames_recv.wrapping_add(1);
    tracker.ensure_active_input_desktop();
    match frame {
        InputIpcFrame::MouseAbs {
            ax,
            ay,
            action_flag,
        } => {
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
            let sent = SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
            if sent > 0 {
                stats.send_ok = stats.send_ok.wrapping_add(1);
            } else {
                stats.send_fail = stats.send_fail.wrapping_add(1);
                stats.last_send_err = GetLastError();
            }
        }
        InputIpcFrame::MouseWheel { wheel_flag, amount } => {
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
            let sent = SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
            if sent > 0 {
                stats.send_ok = stats.send_ok.wrapping_add(1);
            } else {
                stats.send_fail = stats.send_fail.wrapping_add(1);
                stats.last_send_err = GetLastError();
            }
        }
        InputIpcFrame::Key {
            vk,
            extended,
            is_down,
        } => {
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
            let sent = SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
            if sent > 0 {
                stats.send_ok = stats.send_ok.wrapping_add(1);
            } else {
                stats.send_fail = stats.send_fail.wrapping_add(1);
                stats.last_send_err = GetLastError();
            }
        }
        InputIpcFrame::Ping { seq } => {
            let mut flags = PONG_FLAG_SYSTEM | PONG_FLAG_SUPPORTS_STATS;
            if tracker.is_winlogon {
                flags |= PONG_FLAG_SECURE_DESKTOP;
            }
            let pong = InputIpcFrame::Pong {
                status_flags: flags,
                session_id: own_sid,
                seq,
            }
            .encode();
            let _ = write_all_overlapped(pipe, &pong);
        }
        InputIpcFrame::QueryStats { .. } => {
            let mut sflags = 0u32;
            if stats.winsta0_ok {
                sflags |= STATS_FLAG_WINSTA0_OK;
            }
            if tracker.desk_open_ok {
                sflags |= STATS_FLAG_DESK_OPEN_OK;
            }
            if tracker.desk_set_ok {
                sflags |= STATS_FLAG_DESK_SET_OK;
            }
            if tracker.is_winlogon {
                sflags |= STATS_FLAG_IS_WINLOGON;
            }
            if tracker.is_default {
                sflags |= STATS_FLAG_IS_DEFAULT;
            }
            if stats.uiaccess_ok {
                sflags |= STATS_FLAG_UIACCESS_OK;
            }
            let last_err_pack =
                (stats.last_send_err & 0xFFFF) | ((tracker.last_desk_err & 0xFFFF) << 16);
            let flags_and_recv = (sflags & 0xFFFF) | ((stats.frames_recv & 0xFFFF) << 16);
            let resp = InputIpcFrame::Stats {
                send_ok: stats.send_ok,
                send_fail: stats.send_fail,
                last_err_pack,
                flags_and_recv,
            }
            .encode();
            let _ = write_all_overlapped(pipe, &resp);
        }
        InputIpcFrame::Pong { .. } | InputIpcFrame::Stats { .. } => {}
    }
}

unsafe fn write_all_overlapped(pipe: HANDLE, mut data: &[u8]) -> bool {
    let evt = CreateEventW(std::ptr::null(), 1, 0, std::ptr::null());
    if evt.is_null() {
        return false;
    }
    let _evt_guard = OwnedHandle(evt);

    while !data.is_empty() {
        let _ = ResetEvent(evt);
        let mut ov: OVERLAPPED = std::mem::zeroed();
        ov.hEvent = evt;
        let mut written = 0u32;
        let ok = WriteFile(
            pipe,
            data.as_ptr(),
            data.len() as u32,
            std::ptr::null_mut(),
            &mut ov,
        );
        if ok != 0 {
            if GetOverlappedResult(pipe, &ov, &mut written, 1) == 0 {
                return false;
            }
        } else {
            if GetLastError() != ERROR_IO_PENDING {
                return false;
            }
            if WaitForSingleObject(evt, 2000) != WAIT_OBJECT_0
                || GetOverlappedResult(pipe, &ov, &mut written, 1) == 0
            {
                let _ = CancelIoEx(pipe, &ov);
                let mut dummy = 0u32;
                let _ = GetOverlappedResult(pipe, &ov, &mut dummy, 1);
                return false;
            }
        }
        if written == 0 {
            return false;
        }
        data = &data[written as usize..];
    }
    true
}

// ============================================================================
// Tier 3 (Client): GUI Pipe Client + SCM Queries + Elevated Install/Uninstall
// ============================================================================

struct ClientPipeHandle(HANDLE);

unsafe impl Send for ClientPipeHandle {}

impl Drop for ClientPipeHandle {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct AgentStatsSnapshot {
    pub send_ok: u32,
    pub send_fail: u32,
    pub last_send_err: u32,
    pub last_desk_err: u32,
    pub winsta0_ok: bool,
    pub desk_open_ok: bool,
    pub desk_set_ok: bool,
    pub is_default: bool,
    pub is_winlogon: bool,
    pub uiaccess_ok: bool,
    pub frames_recv_low16: u16,
}

impl AgentStatsSnapshot {
    pub fn format_summary(&self) -> String {
        format!(
            "recv16={} ok={} fail={} sendErr={} deskErr={} winsta0={} deskOpen={} deskSet={} default={} winlogon={} uiaccess={}",
            self.frames_recv_low16,
            self.send_ok,
            self.send_fail,
            self.last_send_err,
            self.last_desk_err,
            self.winsta0_ok,
            self.desk_open_ok,
            self.desk_set_ok,
            self.is_default,
            self.is_winlogon,
            self.uiaccess_ok
        )
    }
}

pub struct InputAgentClient {
    connected: AtomicBool,
    supports_stats: AtomicBool,
    pipe: Mutex<Option<ClientPipeHandle>>,
    seq: AtomicU32,
}

impl InputAgentClient {
    pub fn new() -> Self {
        Self {
            connected: AtomicBool::new(false),
            supports_stats: AtomicBool::new(false),
            pipe: Mutex::new(None),
            seq: AtomicU32::new(1),
        }
    }

    pub fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Acquire)
    }

    pub fn is_outdated(&self) -> bool {
        self.connected.load(Ordering::Acquire) && !self.supports_stats.load(Ordering::Acquire)
    }

    pub fn disconnect(&self) {
        self.connected.store(false, Ordering::Release);
        self.supports_stats.store(false, Ordering::Release);
        *self.pipe.lock().unwrap() = None;
    }

    pub fn connect(&self) -> Result<(), String> {
        let sid = current_process_session_id();
        if !is_valid_interactive_session(sid) {
            return Err("当前会话不支持连接系统输入代理".into());
        }
        let pipe_name = pipe_name_for_session(sid);
        let pipe_w = to_w(&pipe_name);

        let handle = unsafe {
            CreateFileW(
                pipe_w.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE || handle.is_null() {
            let err = unsafe { GetLastError() };
            self.disconnect();
            let detail = match err {
                2 => "系统输入服务尚未启动或未完成安装",
                5 => "权限不足，无法连接系统输入代理",
                ERROR_PIPE_BUSY => "系统输入代理管道正忙（已有另一个 MagicKVM 实例连接）",
                _ => "连接系统输入代理管道失败",
            };
            return Err(format!("{detail}（错误码 {err}）"));
        }

        let seq = self.seq.fetch_add(1, Ordering::Relaxed);
        let ping = InputIpcFrame::Ping { seq }.encode();
        let write_ok = write_sync_all(handle, &ping);
        if !write_ok {
            unsafe {
                let _ = CloseHandle(handle);
            }
            self.disconnect();
            return Err("向系统输入代理发送握手包失败".into());
        }

        let mut pong_buf = [0u8; IPC_FRAME_SIZE];
        if !read_sync_exact(handle, &mut pong_buf) {
            unsafe {
                let _ = CloseHandle(handle);
            }
            self.disconnect();
            return Err("等待系统输入代理握手响应超时或失败".into());
        }

        match InputIpcFrame::decode(&pong_buf) {
            Ok(InputIpcFrame::Pong {
                status_flags,
                session_id,
                seq: rseq,
            }) if rseq == seq && session_id == sid && (status_flags & PONG_FLAG_SYSTEM) != 0 => {
                let has_stats = (status_flags & PONG_FLAG_SUPPORTS_STATS) != 0;
                let mut guard = self.pipe.lock().unwrap();
                *guard = Some(ClientPipeHandle(handle));
                self.supports_stats.store(has_stats, Ordering::Release);
                self.connected.store(true, Ordering::Release);
                crate::diagnostics::info(
                    "service",
                    &format!(
                        "已连接 SYSTEM 输入代理管道: session={sid} supportsStats={has_stats}"
                    ),
                );
                Ok(())
            }
            _ => {
                unsafe {
                    let _ = CloseHandle(handle);
                }
                self.disconnect();
                Err("系统输入代理握手校验未通过".into())
            }
        }
    }

    pub fn send_frame(&self, frame: InputIpcFrame) -> bool {
        if !self.is_connected() {
            return false;
        }
        let encoded = frame.encode();
        let mut guard = self.pipe.lock().unwrap();
        let Some(ref handle) = *guard else {
            self.connected.store(false, Ordering::Release);
            return false;
        };
        if write_sync_all(handle.0, &encoded) {
            true
        } else {
            let err = unsafe { GetLastError() };
            *guard = None;
            self.connected.store(false, Ordering::Release);
            self.supports_stats.store(false, Ordering::Release);
            crate::diagnostics::warn(
                "service",
                &format!("写入 SYSTEM 输入代理管道失败，已断开连接: err={err}"),
            );
            false
        }
    }

    pub fn query_stats(&self) -> Option<AgentStatsSnapshot> {
        if !self.is_connected() || !self.supports_stats.load(Ordering::Acquire) {
            return None;
        }
        let seq = self.seq.fetch_add(1, Ordering::Relaxed);
        let req = InputIpcFrame::QueryStats { seq }.encode();
        let mut guard = self.pipe.lock().unwrap();
        let handle = guard.as_ref()?.0;
        if !write_sync_all(handle, &req) {
            *guard = None;
            self.connected.store(false, Ordering::Release);
            self.supports_stats.store(false, Ordering::Release);
            return None;
        }
        let mut resp_buf = [0u8; IPC_FRAME_SIZE];
        if !read_sync_exact(handle, &mut resp_buf) {
            *guard = None;
            self.connected.store(false, Ordering::Release);
            self.supports_stats.store(false, Ordering::Release);
            return None;
        }
        match InputIpcFrame::decode(&resp_buf) {
            Ok(InputIpcFrame::Stats {
                send_ok,
                send_fail,
                last_err_pack,
                flags_and_recv,
            }) => Some(AgentStatsSnapshot {
                send_ok,
                send_fail,
                last_send_err: last_err_pack & 0xFFFF,
                last_desk_err: (last_err_pack >> 16) & 0xFFFF,
                winsta0_ok: (flags_and_recv & STATS_FLAG_WINSTA0_OK) != 0,
                desk_open_ok: (flags_and_recv & STATS_FLAG_DESK_OPEN_OK) != 0,
                desk_set_ok: (flags_and_recv & STATS_FLAG_DESK_SET_OK) != 0,
                is_winlogon: (flags_and_recv & STATS_FLAG_IS_WINLOGON) != 0,
                is_default: (flags_and_recv & STATS_FLAG_IS_DEFAULT) != 0,
                uiaccess_ok: (flags_and_recv & STATS_FLAG_UIACCESS_OK) != 0,
                frames_recv_low16: ((flags_and_recv >> 16) & 0xFFFF) as u16,
            }),
            _ => None,
        }
    }
}

fn write_sync_all(handle: HANDLE, mut data: &[u8]) -> bool {
    while !data.is_empty() {
        let mut written = 0u32;
        let ok = unsafe {
            WriteFile(
                handle,
                data.as_ptr(),
                data.len() as u32,
                &mut written,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 || written == 0 {
            return false;
        }
        data = &data[written as usize..];
    }
    true
}

fn read_sync_exact(handle: HANDLE, mut dst: &mut [u8]) -> bool {
    while !dst.is_empty() {
        let mut read_n = 0u32;
        let ok = unsafe {
            ReadFile(
                handle,
                dst.as_mut_ptr(),
                dst.len() as u32,
                &mut read_n,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 || read_n == 0 {
            return false;
        }
        dst = &mut dst[read_n as usize..];
    }
    true
}

struct ScHandleGuard(SC_HANDLE);

impl Drop for ScHandleGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let _ = CloseServiceHandle(self.0);
            }
        }
    }
}

unsafe fn query_raw_service_state(svc: SC_HANDLE) -> Option<u32> {
    let mut ssp: SERVICE_STATUS_PROCESS = std::mem::zeroed();
    let mut needed = 0u32;
    let ok = QueryServiceStatusEx(
        svc,
        SC_STATUS_PROCESS_INFO,
        (&mut ssp as *mut SERVICE_STATUS_PROCESS).cast(),
        std::mem::size_of::<SERVICE_STATUS_PROCESS>() as u32,
        &mut needed,
    );
    if ok != 0 {
        Some(ssp.dwCurrentState)
    } else {
        None
    }
}

pub fn is_service_running() -> bool {
    unsafe {
        let scm = OpenSCManagerW(std::ptr::null(), std::ptr::null(), SC_MANAGER_CONNECT);
        if scm.is_null() {
            return false;
        }
        let _scm_guard = ScHandleGuard(scm);
        let name_w = to_w(SERVICE_NAME);
        let svc = OpenServiceW(scm, name_w.as_ptr(), SERVICE_QUERY_STATUS);
        if svc.is_null() {
            return false;
        }
        let _svc_guard = ScHandleGuard(svc);
        query_raw_service_state(svc) == Some(SERVICE_RUNNING)
    }
}

pub fn query_service_state(client: &InputAgentClient) -> ServiceInstallState {
    unsafe {
        let scm = OpenSCManagerW(std::ptr::null(), std::ptr::null(), SC_MANAGER_CONNECT);
        if scm.is_null() {
            return ServiceInstallState::NotInstalled;
        }
        let _scm_guard = ScHandleGuard(scm);
        let name_w = to_w(SERVICE_NAME);
        let svc = OpenServiceW(scm, name_w.as_ptr(), SERVICE_QUERY_STATUS);
        if svc.is_null() {
            return ServiceInstallState::NotInstalled;
        }
        let _svc_guard = ScHandleGuard(svc);
        match query_raw_service_state(svc) {
            Some(SERVICE_RUNNING) => {
                if client.is_connected() {
                    ServiceInstallState::RunningAndConnected
                } else {
                    ServiceInstallState::RunningNotConnected
                }
            }
            Some(_) => ServiceInstallState::InstalledStopped,
            None => ServiceInstallState::InstalledStopped,
        }
    }
}

unsafe extern "system" fn scm_notify_callback(param: *const std::ffi::c_void) {
    if param.is_null() {
        return;
    }
    let notify = &*(param as *const SERVICE_NOTIFY_2W);
    if !notify.pContext.is_null() {
        let evt = notify.pContext as HANDLE;
        let _ = SetEvent(evt);
    }
}

/// 纯基于 SCM 异步通知回调等待目标状态（无定时器或轮询）
unsafe fn wait_service_target_state(svc: SC_HANDLE, want_running: bool) -> bool {
    let target_state = if want_running {
        SERVICE_RUNNING
    } else {
        SERVICE_STOPPED
    };
    if query_raw_service_state(svc) == Some(target_state) {
        return true;
    }

    let notify_mask = if want_running {
        SERVICE_NOTIFY_RUNNING | SERVICE_NOTIFY_STOPPED
    } else {
        SERVICE_NOTIFY_STOPPED
    };
    let done_evt = CreateEventW(std::ptr::null(), 1, 0, std::ptr::null());
    if done_evt.is_null() {
        return false;
    }
    let _evt_guard = OwnedHandle(done_evt);

    let mut notify: SERVICE_NOTIFY_2W = std::mem::zeroed();
    notify.dwVersion = SERVICE_NOTIFY_STATUS_CHANGE;
    notify.pfnNotifyCallback = Some(scm_notify_callback);
    notify.pContext = done_evt;

    let reg = NotifyServiceStatusChangeW(svc, notify_mask, &notify);
    if reg != NO_ERROR {
        return query_raw_service_state(svc) == Some(target_state);
    }

    let start = std::time::Instant::now();
    loop {
        if query_raw_service_state(svc) == Some(target_state) {
            return true;
        }
        let elapsed = start.elapsed().as_millis() as u32;
        if elapsed >= SCM_TRANSITION_TIMEOUT_MS {
            return query_raw_service_state(svc) == Some(target_state);
        }
        let remain = SCM_TRANSITION_TIMEOUT_MS - elapsed;
        let _ = SleepEx(remain, 1);
        if WaitForSingleObject(done_evt, 0) == WAIT_OBJECT_0 {
            return query_raw_service_state(svc) == Some(target_state);
        }
    }
}

pub fn run_install_service_cli(result_file: Option<&Path>) -> i32 {
    let res = install_or_update_service_impl();
    write_cli_result(result_file, &res);
    if res.is_ok() { 0 } else { 1 }
}

pub fn run_uninstall_service_cli(result_file: Option<&Path>) -> i32 {
    let res = uninstall_service_impl();
    write_cli_result(result_file, &res);
    if res.is_ok() { 0 } else { 1 }
}

fn write_cli_result(result_file: Option<&Path>, res: &Result<String, String>) {
    let Some(path) = result_file else {
        return;
    };
    let payload = match res {
        Ok(msg) => format!("OK\n{msg}"),
        Err(err) => format!("ERR\n{err}"),
    };
    let _ = fs::write(path, payload);
}

fn install_or_update_service_impl() -> Result<String, String> {
    let cur_exe = std::env::current_exe().map_err(|e| format!("无法获取当前程序路径：{e}"))?;
    let target_exe = program_files_service_exe();

    unsafe {
        let scm = OpenSCManagerW(std::ptr::null(), std::ptr::null(), SC_MANAGER_ALL_ACCESS);
        if scm.is_null() {
            let err = GetLastError();
            return Err(format!("打开服务管理器失败（请使用管理员权限执行，错误码 {err}）"));
        }
        let _scm_guard = ScHandleGuard(scm);

        let name_w = to_w(SERVICE_NAME);
        let existing = OpenServiceW(scm, name_w.as_ptr(), SERVICE_ALL_ACCESS);
        if !existing.is_null() {
            let mut ssp: SERVICE_STATUS = std::mem::zeroed();
            if query_raw_service_state(existing) != Some(SERVICE_STOPPED) {
                let _ = ControlService(existing, SERVICE_CONTROL_STOP, &mut ssp);
                if !wait_service_target_state(existing, false) {
                    let _ = CloseServiceHandle(existing);
                    return Err("停止旧版 MagicKVM 系统输入服务超时，请重试".into());
                }
            }
            let _ = CloseServiceHandle(existing);
        }

        if let Some(parent) = target_exe.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("创建系统服务目录失败（{}）：{e}", parent.display()))?;
        }
        if !paths_equal_ignore_case(&cur_exe, &target_exe) {
            copy_service_binary_with_retry(&cur_exe, &target_exe)
                .map_err(|e| format!("复制服务程序到 Program Files 失败：{e}"))?;
        }

        let bin_cmd = format!("\"{}\" --service", target_exe.to_string_lossy());
        let bin_w = to_w(&bin_cmd);
        let disp_w = to_w(SERVICE_DISPLAY_NAME);

        let svc = OpenServiceW(scm, name_w.as_ptr(), SERVICE_ALL_ACCESS);
        let svc_guard = if !svc.is_null() {
            let g = ScHandleGuard(svc);
            let ok = ChangeServiceConfigW(
                g.0,
                SERVICE_WIN32_OWN_PROCESS,
                SERVICE_AUTO_START,
                SERVICE_ERROR_NORMAL,
                bin_w.as_ptr(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                disp_w.as_ptr(),
            );
            if ok == 0 {
                let err = GetLastError();
                return Err(format!("更新系统服务配置失败（错误码 {err}）"));
            }
            g
        } else {
            let created = CreateServiceW(
                scm,
                name_w.as_ptr(),
                disp_w.as_ptr(),
                SERVICE_ALL_ACCESS,
                SERVICE_WIN32_OWN_PROCESS,
                SERVICE_AUTO_START,
                SERVICE_ERROR_NORMAL,
                bin_w.as_ptr(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
            );
            if created.is_null() {
                let err = GetLastError();
                return Err(format!("注册 MagicKVM 系统输入服务失败（错误码 {err}）"));
            }
            ScHandleGuard(created)
        };

        let mut desc_w = to_w(SERVICE_DESC_TEXT);
        let desc = SERVICE_DESCRIPTIONW {
            lpDescription: desc_w.as_mut_ptr(),
        };
        let _ = ChangeServiceConfig2W(
            svc_guard.0,
            SERVICE_CONFIG_DESCRIPTION,
            (&desc as *const SERVICE_DESCRIPTIONW).cast(),
        );

        let start_ok = StartServiceW(svc_guard.0, 0, std::ptr::null());
        if start_ok == 0 {
            let err = GetLastError();
            if err != ERROR_SERVICE_ALREADY_RUNNING {
                return Err(format!("启动 MagicKVM 系统输入服务失败（错误码 {err}）"));
            }
        }
        if !wait_service_target_state(svc_guard.0, true) {
            return Err("等待 MagicKVM 系统输入服务就绪超时".into());
        }
    }

    Ok(format!(
        "已安装并启动系统级输入服务（{}），现已支持 UAC 弹窗、管理员窗口及锁屏鼠标控制",
        target_exe.display()
    ))
}

fn uninstall_service_impl() -> Result<String, String> {
    let target_exe = program_files_service_exe();
    unsafe {
        let scm = OpenSCManagerW(std::ptr::null(), std::ptr::null(), SC_MANAGER_ALL_ACCESS);
        if scm.is_null() {
            let err = GetLastError();
            return Err(format!("打开服务管理器失败（请使用管理员权限执行，错误码 {err}）"));
        }
        let _scm_guard = ScHandleGuard(scm);

        let name_w = to_w(SERVICE_NAME);
        let access = SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE;
        let svc = OpenServiceW(scm, name_w.as_ptr(), access);
        if svc.is_null() {
            let err = GetLastError();
            if err == ERROR_SERVICE_DOES_NOT_EXIST {
                cleanup_service_binary(&target_exe);
                return Ok("系统级输入服务此前已卸载或未安装".into());
            }
            return Err(format!("打开系统输入服务失败（错误码 {err}）"));
        }
        let svc_guard = ScHandleGuard(svc);

        if query_raw_service_state(svc_guard.0) != Some(SERVICE_STOPPED) {
            let mut ssp: SERVICE_STATUS = std::mem::zeroed();
            let _ = ControlService(svc_guard.0, SERVICE_CONTROL_STOP, &mut ssp);
            if !wait_service_target_state(svc_guard.0, false) {
                return Err("停止 MagicKVM 系统输入服务超时，无法完成卸载".into());
            }
        }

        if DeleteService(svc_guard.0) == 0 {
            let err = GetLastError();
            return Err(format!("删除系统输入服务注册项失败（错误码 {err}）"));
        }
    }

    cleanup_service_binary(&target_exe);
    Ok("已停止并卸载 MagicKVM 系统级输入服务，已切换回普通权限输入模式".into())
}

fn is_file_lock_error(err: &std::io::Error) -> bool {
    err.kind() == std::io::ErrorKind::PermissionDenied
        || matches!(err.raw_os_error(), Some(32) | Some(5))
}

fn copy_service_binary_with_retry(src: &Path, dst: &Path) -> Result<(), String> {
    let old_path = dst.with_extension("exe.old");
    if old_path.exists() {
        let _ = fs::remove_file(&old_path);
    }

    let mut last_err: Option<std::io::Error> = None;
    for attempt in 0..20 {
        match fs::copy(src, dst) {
            Ok(_) => return Ok(()),
            Err(e) => {
                let retryable = is_file_lock_error(&e);
                last_err = Some(e);
                if retryable && attempt < 19 {
                    std::thread::sleep(std::time::Duration::from_millis(150));
                    continue;
                }
                break;
            }
        }
    }

    // 若旧服务进程尚未彻底释放映射，尝试原地重命名旧文件再写入新文件
    if dst.exists() && fs::rename(dst, &old_path).is_ok() {
        match fs::copy(src, dst) {
            Ok(_) => {
                let _ = fs::remove_file(&old_path);
                return Ok(());
            }
            Err(e) => {
                let _ = fs::rename(&old_path, dst);
                return Err(e.to_string());
            }
        }
    }

    Err(last_err
        .map(|e| e.to_string())
        .unwrap_or_else(|| "未知复制错误".into()))
}

fn cleanup_service_binary(target_exe: &Path) {
    let old_path = target_exe.with_extension("exe.old");
    if old_path.exists() {
        let _ = fs::remove_file(&old_path);
    }
    if target_exe.exists() {
        for attempt in 0..20 {
            match fs::remove_file(target_exe) {
                Ok(_) => break,
                Err(e) if is_file_lock_error(&e) && attempt < 19 => {
                    std::thread::sleep(std::time::Duration::from_millis(150));
                }
                Err(_) => break,
            }
        }
    }
    if let Some(dir) = target_exe.parent() {
        let _ = fs::remove_dir(dir);
    }
}

fn paths_equal_ignore_case(a: &Path, b: &Path) -> bool {
    a.to_string_lossy()
        .eq_ignore_ascii_case(&b.to_string_lossy())
}

fn clean_win32_path(p: PathBuf) -> PathBuf {
    let s = p.to_string_lossy();
    if let Some(stripped) = s.strip_prefix(r"\\?\") {
        PathBuf::from(stripped)
    } else {
        p
    }
}

pub struct ElevatedActionHandle {
    process: OwnedHandle,
    result_path: PathBuf,
}

unsafe impl Send for ElevatedActionHandle {}

/// 必须在已 OleInitialize 的 UI 线程调用，确保 ShellExecuteExW("runas") 正确弹出前台 UAC 对话框
pub fn start_elevated_service_action(
    owner_hwnd: HWND,
    install: bool,
) -> Result<ElevatedActionHandle, String> {
    let cur_exe = std::env::current_exe()
        .map(clean_win32_path)
        .map_err(|e| format!("无法获取当前程序路径：{e}"))?;
    let work_dir = cur_exe.parent().map(Path::to_path_buf);
    let result_path = std::env::temp_dir().join(format!(
        "magickvm-svc-{}.txt",
        uuid::Uuid::new_v4()
    ));
    let subcmd = if install {
        "--install-service"
    } else {
        "--uninstall-service"
    };
    let params = format!("{subcmd} --result-file \"{}\"", result_path.to_string_lossy());

    let verb_w = to_w("runas");
    let file_w = to_w(&cur_exe.to_string_lossy());
    let params_w = to_w(&params);
    let dir_w = work_dir.as_ref().map(|d| to_w(&d.to_string_lossy()));

    unsafe {
        let mut sei: SHELLEXECUTEINFOW = std::mem::zeroed();
        sei.cbSize = std::mem::size_of::<SHELLEXECUTEINFOW>() as u32;
        sei.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC;
        sei.hwnd = owner_hwnd;
        sei.lpVerb = verb_w.as_ptr();
        sei.lpFile = file_w.as_ptr();
        sei.lpParameters = params_w.as_ptr();
        sei.lpDirectory = dir_w
            .as_ref()
            .map_or(std::ptr::null(), |v| v.as_ptr());
        sei.nShow = SW_SHOWNORMAL as i32;

        if ShellExecuteExW(&mut sei) == 0 {
            let err = GetLastError();
            let _ = fs::remove_file(&result_path);
            if err == ERROR_CANCELLED {
                return Err("已取消管理员授权，系统输入服务操作未执行".into());
            }
            return Err(format!("请求管理员权限失败（错误码 {err}）"));
        }

        let proc_handle = OwnedHandle(sei.hProcess);
        if proc_handle.0.is_null() {
            let _ = fs::remove_file(&result_path);
            return Err("无法跟踪提权服务配置进程".into());
        }
        Ok(ElevatedActionHandle {
            process: proc_handle,
            result_path,
        })
    }
}

pub fn wait_elevated_service_action(handle: ElevatedActionHandle) -> Result<String, String> {
    let ElevatedActionHandle {
        process,
        result_path,
    } = handle;
    let wait_res = unsafe { WaitForSingleObject(process.0, ELEVATED_ACTION_TIMEOUT_MS) };

    let text = fs::read_to_string(&result_path).ok();
    let _ = fs::remove_file(&result_path);

    if wait_res == WAIT_TIMEOUT {
        return Err("等待管理员权限服务操作超时".into());
    }
    if wait_res != WAIT_OBJECT_0 {
        return Err("等待系统服务配置进程完成时失败".into());
    }

    match text {
        Some(raw) => {
            let mut lines = raw.lines();
            let status = lines.next().unwrap_or("");
            let msg = lines.collect::<Vec<_>>().join("\n");
            if status == "OK" {
                Ok(if msg.is_empty() {
                    "系统级输入服务操作已完成".into()
                } else {
                    msg
                })
            } else {
                Err(if msg.is_empty() {
                    "系统级输入服务操作失败".into()
                } else {
                    msg
                })
            }
        }
        None => Err("未收到提权服务配置进程的执行结果".into()),
    }
}
