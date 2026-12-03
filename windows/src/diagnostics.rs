use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

pub const DEFAULT_MAX_FILE_BYTES: u64 = 5 * 1024 * 1024;
pub const DEFAULT_MAX_SEGMENTS_PER_DAY: usize = 3;
pub const DEFAULT_RETENTION_SECS: u64 = 24 * 3600;
const MAX_PENDING_QUEUE_DEPTH: usize = 2048;
const SLOW_INJECT_THRESHOLD_US: u64 = 20_000;
const SLOW_HOOK_THRESHOLD_US: u64 = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogLevel {
    Info,
    Warn,
    Error,
    Perf,
}

impl LogLevel {
    fn tag(self) -> &'static str {
        match self {
            LogLevel::Info => "INFO",
            LogLevel::Warn => "WARN",
            LogLevel::Error => "ERROR",
            LogLevel::Perf => "PERF",
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HidPerfSnapshot {
    pub mouse_move_sent: u64,
    pub mouse_move_coalesced_sent: u64,
    pub mouse_move_recv: u64,
    pub mouse_move_injected: u64,
    pub mouse_move_coalesced_recv: u64,
    pub mouse_button_recv: u64,
    pub key_recv: u64,
    pub scroll_recv: u64,
    pub inject_count: u64,
    pub sum_inject_us: u64,
    pub max_inject_us: u64,
    pub slow_inject_count: u64,
    pub hook_slow_calls: u64,
    pub max_frame_batch: u64,
    pub clipboard_sync_count: u64,
    pub clipboard_max_bytes: u64,
    pub dropped_lines: u64,
}

impl HidPerfSnapshot {
    pub fn avg_inject_us(&self) -> u64 {
        if self.inject_count > 0 {
            self.sum_inject_us / self.inject_count
        } else {
            0
        }
    }

    pub fn formatted_summary(&self) -> String {
        format!(
            "txMove={}(coal={}) rxMove={}(coal={},inj={}) btn={} key={} scr={} injUs(avg={},max={},slow>20ms={}) hookSlow>10ms={} maxBatch={} clip={}(maxB={}) dropLog={}",
            self.mouse_move_sent,
            self.mouse_move_coalesced_sent,
            self.mouse_move_recv,
            self.mouse_move_coalesced_recv,
            self.mouse_move_injected,
            self.mouse_button_recv,
            self.key_recv,
            self.scroll_recv,
            self.avg_inject_us(),
            self.max_inject_us,
            self.slow_inject_count,
            self.hook_slow_calls,
            self.max_frame_batch,
            self.clipboard_sync_count,
            self.clipboard_max_bytes,
            self.dropped_lines,
        )
    }
}

struct AtomicPerfMetrics {
    mouse_move_sent: AtomicU64,
    mouse_move_coalesced_sent: AtomicU64,
    mouse_move_recv: AtomicU64,
    mouse_move_injected: AtomicU64,
    mouse_move_coalesced_recv: AtomicU64,
    mouse_button_recv: AtomicU64,
    key_recv: AtomicU64,
    scroll_recv: AtomicU64,
    inject_count: AtomicU64,
    sum_inject_us: AtomicU64,
    max_inject_us: AtomicU64,
    slow_inject_count: AtomicU64,
    hook_slow_calls: AtomicU64,
    max_frame_batch: AtomicU64,
    clipboard_sync_count: AtomicU64,
    clipboard_max_bytes: AtomicU64,
    dropped_lines: AtomicU64,
    last_slow_inject_warn_ms: AtomicU64,
    last_slow_hook_warn_ms: AtomicU64,
}

impl AtomicPerfMetrics {
    fn new() -> Self {
        Self {
            mouse_move_sent: AtomicU64::new(0),
            mouse_move_coalesced_sent: AtomicU64::new(0),
            mouse_move_recv: AtomicU64::new(0),
            mouse_move_injected: AtomicU64::new(0),
            mouse_move_coalesced_recv: AtomicU64::new(0),
            mouse_button_recv: AtomicU64::new(0),
            key_recv: AtomicU64::new(0),
            scroll_recv: AtomicU64::new(0),
            inject_count: AtomicU64::new(0),
            sum_inject_us: AtomicU64::new(0),
            max_inject_us: AtomicU64::new(0),
            slow_inject_count: AtomicU64::new(0),
            hook_slow_calls: AtomicU64::new(0),
            max_frame_batch: AtomicU64::new(0),
            clipboard_sync_count: AtomicU64::new(0),
            clipboard_max_bytes: AtomicU64::new(0),
            dropped_lines: AtomicU64::new(0),
            last_slow_inject_warn_ms: AtomicU64::new(0),
            last_slow_hook_warn_ms: AtomicU64::new(0),
        }
    }

    fn take_snapshot(&self, reset: bool) -> HidPerfSnapshot {
        if reset {
            HidPerfSnapshot {
                mouse_move_sent: self.mouse_move_sent.swap(0, Ordering::Relaxed),
                mouse_move_coalesced_sent: self.mouse_move_coalesced_sent.swap(0, Ordering::Relaxed),
                mouse_move_recv: self.mouse_move_recv.swap(0, Ordering::Relaxed),
                mouse_move_injected: self.mouse_move_injected.swap(0, Ordering::Relaxed),
                mouse_move_coalesced_recv: self.mouse_move_coalesced_recv.swap(0, Ordering::Relaxed),
                mouse_button_recv: self.mouse_button_recv.swap(0, Ordering::Relaxed),
                key_recv: self.key_recv.swap(0, Ordering::Relaxed),
                scroll_recv: self.scroll_recv.swap(0, Ordering::Relaxed),
                inject_count: self.inject_count.swap(0, Ordering::Relaxed),
                sum_inject_us: self.sum_inject_us.swap(0, Ordering::Relaxed),
                max_inject_us: self.max_inject_us.swap(0, Ordering::Relaxed),
                slow_inject_count: self.slow_inject_count.swap(0, Ordering::Relaxed),
                hook_slow_calls: self.hook_slow_calls.swap(0, Ordering::Relaxed),
                max_frame_batch: self.max_frame_batch.swap(0, Ordering::Relaxed),
                clipboard_sync_count: self.clipboard_sync_count.swap(0, Ordering::Relaxed),
                clipboard_max_bytes: self.clipboard_max_bytes.swap(0, Ordering::Relaxed),
                dropped_lines: self.dropped_lines.swap(0, Ordering::Relaxed),
            }
        } else {
            HidPerfSnapshot {
                mouse_move_sent: self.mouse_move_sent.load(Ordering::Relaxed),
                mouse_move_coalesced_sent: self.mouse_move_coalesced_sent.load(Ordering::Relaxed),
                mouse_move_recv: self.mouse_move_recv.load(Ordering::Relaxed),
                mouse_move_injected: self.mouse_move_injected.load(Ordering::Relaxed),
                mouse_move_coalesced_recv: self.mouse_move_coalesced_recv.load(Ordering::Relaxed),
                mouse_button_recv: self.mouse_button_recv.load(Ordering::Relaxed),
                key_recv: self.key_recv.load(Ordering::Relaxed),
                scroll_recv: self.scroll_recv.load(Ordering::Relaxed),
                inject_count: self.inject_count.load(Ordering::Relaxed),
                sum_inject_us: self.sum_inject_us.load(Ordering::Relaxed),
                max_inject_us: self.max_inject_us.load(Ordering::Relaxed),
                slow_inject_count: self.slow_inject_count.load(Ordering::Relaxed),
                hook_slow_calls: self.hook_slow_calls.load(Ordering::Relaxed),
                max_frame_batch: self.max_frame_batch.load(Ordering::Relaxed),
                clipboard_sync_count: self.clipboard_sync_count.load(Ordering::Relaxed),
                clipboard_max_bytes: self.clipboard_max_bytes.load(Ordering::Relaxed),
                dropped_lines: self.dropped_lines.load(Ordering::Relaxed),
            }
        }
    }
}

fn update_max_atomic(target: &AtomicU64, val: u64) {
    let mut cur = target.load(Ordering::Relaxed);
    while val > cur {
        match target.compare_exchange_weak(cur, val, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => break,
            Err(actual) => cur = actual,
        }
    }
}

#[derive(Debug, Clone)]
pub struct ProcessResourceSnapshot {
    pub working_set_mb: f64,
    pub gdi_objects: u32,
    pub user_objects: u32,
    pub kernel_handles: u32,
    pub uptime_secs: u64,
}

impl ProcessResourceSnapshot {
    pub fn capture(start: Instant) -> Self {
        let uptime_secs = start.elapsed().as_secs();
        #[cfg(windows)]
        {
            return capture_windows_resources(uptime_secs);
        }
        #[cfg(not(windows))]
        {
            Self {
                working_set_mb: 0.0,
                gdi_objects: 0,
                user_objects: 0,
                kernel_handles: 0,
                uptime_secs,
            }
        }
    }
}

#[cfg(windows)]
fn capture_windows_resources(uptime_secs: u64) -> ProcessResourceSnapshot {
    use std::ffi::c_void;
    use windows_sys::Win32::Foundation::FreeLibrary;
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW};

    #[repr(C)]
    #[allow(non_snake_case)]
    struct ProcessMemoryCounters {
        cb: u32,
        PageFaultCount: u32,
        PeakWorkingSetSize: usize,
        WorkingSetSize: usize,
        QuotaPeakPagedPoolUsage: usize,
        QuotaPagedPoolUsage: usize,
        QuotaPeakNonPagedPoolUsage: usize,
        QuotaNonPagedPoolUsage: usize,
        PagefileUsage: usize,
        PeakPagefileUsage: usize,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcess() -> *mut c_void;
        fn GetProcessHandleCount(hProcess: *mut c_void, pdwHandleCount: *mut u32) -> i32;
    }
    #[link(name = "user32")]
    extern "system" {
        fn GetGuiResources(hProcess: *mut c_void, uiFlags: u32) -> u32;
    }

    type GetMemInfoFn = unsafe extern "system" fn(*mut c_void, *mut ProcessMemoryCounters, u32) -> i32;

    unsafe {
        let proc_handle = GetCurrentProcess();
        let gdi_objects = GetGuiResources(proc_handle, 0);
        let user_objects = GetGuiResources(proc_handle, 1);
        let mut kernel_handles: u32 = 0;
        let _ = GetProcessHandleCount(proc_handle, &mut kernel_handles);

        let mut working_set_bytes: usize = 0;
        let mut pmc: ProcessMemoryCounters = std::mem::zeroed();
        pmc.cb = std::mem::size_of::<ProcessMemoryCounters>() as u32;

        let k32_name: Vec<u16> = "kernel32.dll\0".encode_utf16().collect();
        let k32 = GetModuleHandleW(k32_name.as_ptr());
        let mut func_ptr = if !k32.is_null() {
            GetProcAddress(k32, b"K32GetProcessMemoryInfo\0".as_ptr())
        } else {
            None
        };
        let mut loaded_psapi = std::ptr::null_mut();
        if func_ptr.is_none() {
            let psapi_name: Vec<u16> = "psapi.dll\0".encode_utf16().collect();
            loaded_psapi = LoadLibraryW(psapi_name.as_ptr());
            if !loaded_psapi.is_null() {
                func_ptr = GetProcAddress(loaded_psapi, b"GetProcessMemoryInfo\0".as_ptr());
            }
        }
        if let Some(f) = func_ptr {
            let fn_mem: GetMemInfoFn = std::mem::transmute(f);
            if fn_mem(proc_handle, &mut pmc, pmc.cb) != 0 {
                working_set_bytes = pmc.WorkingSetSize;
            }
        }
        if !loaded_psapi.is_null() {
            let _ = FreeLibrary(loaded_psapi);
        }

        ProcessResourceSnapshot {
            working_set_mb: working_set_bytes as f64 / (1024.0 * 1024.0),
            gdi_objects,
            user_objects,
            kernel_handles,
            uptime_secs,
        }
    }
}

struct LogLine {
    date_str: String,
    formatted: String,
}

enum LoggerCmd {
    Line(LogLine),
    Flush(mpsc::Sender<()>),
    Cleanup(String),
}

struct SamplerHandle {
    stop_flag: Arc<(Mutex<bool>, Condvar)>,
    thread: Option<thread::JoinHandle<()>>,
}

pub struct DiagnosticLogger {
    log_dir: PathBuf,
    max_file_bytes: u64,
    max_segments_per_day: usize,
    retention_secs: u64,
    start_instant: Instant,
    enabled: AtomicBool,
    tx: mpsc::SyncSender<LoggerCmd>,
    metrics: Arc<AtomicPerfMetrics>,
    sampler: Mutex<Option<SamplerHandle>>,
}

impl DiagnosticLogger {
    pub fn new(log_dir: PathBuf, initially_enabled: bool) -> Arc<Self> {
        Self::with_config(
            log_dir,
            DEFAULT_MAX_FILE_BYTES,
            DEFAULT_MAX_SEGMENTS_PER_DAY,
            DEFAULT_RETENTION_SECS,
            initially_enabled,
        )
    }

    pub fn with_config(
        log_dir: PathBuf,
        max_file_bytes: u64,
        max_segments_per_day: usize,
        retention_secs: u64,
        initially_enabled: bool,
    ) -> Arc<Self> {
        let _ = fs::create_dir_all(&log_dir);
        let max_bytes = max_file_bytes.max(1024);
        let max_segs = max_segments_per_day.max(1);
        let retention = retention_secs.max(1);
        let (tx, rx) = mpsc::sync_channel::<LoggerCmd>(MAX_PENDING_QUEUE_DEPTH);
        let metrics = Arc::new(AtomicPerfMetrics::new());

        let writer_dir = log_dir.clone();
        let _ = thread::Builder::new()
            .name("magickvm-diag-logger".into())
            .spawn(move || {
                writer_thread_main(writer_dir, max_bytes, max_segs, retention, rx);
            });

        let logger = Arc::new(Self {
            log_dir,
            max_file_bytes: max_bytes,
            max_segments_per_day: max_segs,
            retention_secs: retention,
            start_instant: Instant::now(),
            enabled: AtomicBool::new(initially_enabled),
            tx,
            metrics,
            sampler: Mutex::new(None),
        });

        let today = current_local_date_str();
        let _ = logger.tx.try_send(LoggerCmd::Cleanup(today));
        logger
    }

    pub fn log_dir(&self) -> &Path {
        &self.log_dir
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    pub fn set_enabled(
        self: &Arc<Self>,
        enabled: bool,
        sampler_interval_secs: u64,
        context_provider: Option<Arc<dyn Fn() -> String + Send + Sync>>,
        state_note: Option<&str>,
    ) {
        let was_enabled = self.enabled.load(Ordering::Acquire);
        if enabled {
            if !was_enabled {
                let _ = self.metrics.take_snapshot(true);
                self.metrics.last_slow_inject_warn_ms.store(0, Ordering::Relaxed);
                self.metrics.last_slow_hook_warn_ms.store(0, Ordering::Relaxed);
            }
            self.enabled.store(true, Ordering::Release);
            let today = current_local_date_str();
            let _ = self.tx.try_send(LoggerCmd::Cleanup(today));
            if let Some(note) = state_note {
                self.write_internal(LogLevel::Info, "diag", note);
            } else if !was_enabled {
                self.write_internal(LogLevel::Info, "diag", "诊断日志已开启");
            }
            if let Some(ctx) = context_provider {
                self.start_sampler(sampler_interval_secs, ctx);
            }
        } else {
            self.stop_sampler();
            if was_enabled {
                let note = state_note.unwrap_or("诊断日志已关闭");
                self.write_internal(LogLevel::Info, "diag", note);
                self.flush_sync();
            }
            self.enabled.store(false, Ordering::Release);
        }
    }

    pub fn start_sampler(
        self: &Arc<Self>,
        interval_secs: u64,
        context_provider: Arc<dyn Fn() -> String + Send + Sync>,
    ) {
        if !self.is_enabled() {
            return;
        }
        self.stop_sampler();

        let interval = Duration::from_secs(interval_secs.max(1));
        let stop_pair = Arc::new((Mutex::new(false), Condvar::new()));
        let stop_clone = Arc::clone(&stop_pair);
        let logger = Arc::clone(self);

        let handle = thread::Builder::new()
            .name("magickvm-diag-sampler".into())
            .spawn(move || {
                let (lock, cv) = &*stop_clone;
                let mut stopped = lock.lock().unwrap();
                while !*stopped {
                    let (guard, res) = cv.wait_timeout(stopped, interval).unwrap();
                    stopped = guard;
                    if *stopped {
                        break;
                    }
                    if res.timed_out() && logger.is_enabled() {
                        drop(stopped);
                        let today = current_local_date_str();
                        let _ = logger.tx.try_send(LoggerCmd::Cleanup(today));
                        let proc_snap = ProcessResourceSnapshot::capture(logger.start_instant);
                        let hid = logger.metrics.take_snapshot(true);
                        let ctx = context_provider();
                        let msg = format!(
                            "rss={:.1}MB gdi={} user={} handles={} uptime={}s {} | {}",
                            proc_snap.working_set_mb,
                            proc_snap.gdi_objects,
                            proc_snap.user_objects,
                            proc_snap.kernel_handles,
                            proc_snap.uptime_secs,
                            ctx,
                            hid.formatted_summary()
                        );
                        logger.write_internal(LogLevel::Perf, "sampler", &msg);
                        stopped = lock.lock().unwrap();
                    }
                }
            })
            .ok();

        if let Some(th) = handle {
            *self.sampler.lock().unwrap() = Some(SamplerHandle {
                stop_flag: stop_pair,
                thread: Some(th),
            });
        }
    }

    pub fn stop_sampler(&self) {
        let existing = self.sampler.lock().unwrap().take();
        if let Some(mut handle) = existing {
            {
                let (lock, cv) = &*handle.stop_flag;
                *lock.lock().unwrap() = true;
                cv.notify_all();
            }
            if let Some(th) = handle.thread.take() {
                let _ = th.join();
            }
        }
    }

    pub fn log(&self, level: LogLevel, category: &str, msg: &str) {
        if !self.is_enabled() {
            return;
        }
        self.write_internal(level, category, msg);
    }

    fn write_internal(&self, level: LogLevel, category: &str, msg: &str) {
        let (date_str, ts_str) = current_local_date_and_timestamp();
        let clean_msg = msg.replace(['\r', '\n'], " ");
        let formatted = format!("{ts_str} [{}] [{category}] {clean_msg}\n", level.tag());
        if self.tx.try_send(LoggerCmd::Line(LogLine { date_str, formatted })).is_err() {
            self.metrics.dropped_lines.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn flush_sync(&self) {
        let (done_tx, done_rx) = mpsc::channel();
        if self.tx.send(LoggerCmd::Flush(done_tx)).is_ok() {
            let _ = done_rx.recv_timeout(Duration::from_secs(2));
        }
    }

    pub fn cleanup_expired_logs_sync(&self, today_override: Option<&str>) {
        let today = today_override.map(str::to_string).unwrap_or_else(current_local_date_str);
        let _ = self.tx.send(LoggerCmd::Cleanup(today));
        self.flush_sync();
    }

    pub fn record_mouse_move_sent(&self) {
        if self.is_enabled() {
            self.metrics.mouse_move_sent.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_mouse_move_coalesced_sent(&self) {
        if self.is_enabled() {
            self.metrics.mouse_move_coalesced_sent.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_mouse_move_recv(&self) {
        if self.is_enabled() {
            self.metrics.mouse_move_recv.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_mouse_move_coalesced_recv(&self) {
        if self.is_enabled() {
            self.metrics.mouse_move_coalesced_recv.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_mouse_button_recv(&self) {
        if self.is_enabled() {
            self.metrics.mouse_button_recv.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_key_recv(&self) {
        if self.is_enabled() {
            self.metrics.key_recv.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_scroll_recv(&self) {
        if self.is_enabled() {
            self.metrics.scroll_recv.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn record_frame_batch(&self, count: usize) {
        if self.is_enabled() && count > 0 {
            update_max_atomic(&self.metrics.max_frame_batch, count as u64);
        }
    }

    pub fn record_clipboard_sync(&self, bytes: usize) {
        if self.is_enabled() {
            self.metrics.clipboard_sync_count.fetch_add(1, Ordering::Relaxed);
            update_max_atomic(&self.metrics.clipboard_max_bytes, bytes as u64);
        }
    }

    pub fn record_hid_inject_us(&self, us: u64) {
        if !self.is_enabled() {
            return;
        }
        self.metrics.mouse_move_injected.fetch_add(1, Ordering::Relaxed);
        self.metrics.inject_count.fetch_add(1, Ordering::Relaxed);
        self.metrics.sum_inject_us.fetch_add(us, Ordering::Relaxed);
        update_max_atomic(&self.metrics.max_inject_us, us);

        if us > SLOW_INJECT_THRESHOLD_US {
            self.metrics.slow_inject_count.fetch_add(1, Ordering::Relaxed);
            let now_ms = self.start_instant.elapsed().as_millis() as u64;
            let prev = self.metrics.last_slow_inject_warn_ms.load(Ordering::Relaxed);
            if now_ms.saturating_sub(prev) >= 10_000
                && self
                    .metrics
                    .last_slow_inject_warn_ms
                    .compare_exchange(prev, now_ms, Ordering::Relaxed, Ordering::Relaxed)
                    .is_ok()
            {
                self.write_internal(
                    LogLevel::Warn,
                    "hid.inject",
                    &format!("从机鼠标注入单帧耗时过长: {us}us (>20ms)"),
                );
            }
        }
    }

    pub fn record_hook_duration_us(&self, us: u64) {
        if !self.is_enabled() || us <= SLOW_HOOK_THRESHOLD_US {
            return;
        }
        self.metrics.hook_slow_calls.fetch_add(1, Ordering::Relaxed);
        let now_ms = self.start_instant.elapsed().as_millis() as u64;
        let prev = self.metrics.last_slow_hook_warn_ms.load(Ordering::Relaxed);
        if now_ms.saturating_sub(prev) >= 10_000
            && self
                .metrics
                .last_slow_hook_warn_ms
                .compare_exchange(prev, now_ms, Ordering::Relaxed, Ordering::Relaxed)
                .is_ok()
        {
            self.write_internal(
                LogLevel::Warn,
                "hid.hook",
                &format!("低级鼠标钩子处理耗时过长: {us}us (>10ms)"),
            );
        }
    }

    pub fn snapshot_metrics(&self, reset: bool) -> HidPerfSnapshot {
        self.metrics.take_snapshot(reset)
    }

    pub fn list_log_files(&self) -> Vec<PathBuf> {
        let Ok(entries) = fs::read_dir(&self.log_dir) else {
            return Vec::new();
        };
        let mut files: Vec<PathBuf> = entries
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| is_magickvm_log_file(p))
            .collect();
        files.sort();
        files
    }

    pub fn export_diagnostic_zip(&self, output_dir: &Path, runtime_summary: &str) -> Result<PathBuf, String> {
        self.flush_sync();
        self.cleanup_expired_logs_sync(None);

        fs::create_dir_all(output_dir).map_err(|e| format!("创建导出目录失败: {e}"))?;
        let (date_str, ts_str) = current_local_date_and_timestamp();
        let stamp: String = ts_str
            .chars()
            .filter(|c| c.is_ascii_digit())
            .take(14)
            .collect();
        let zip_name = format!("MagicKVM-diag-Windows-{stamp}.zip");
        let zip_path = output_dir.join(&zip_name);

        let proc_snap = ProcessResourceSnapshot::capture(self.start_instant);
        let hid_snap = self.metrics.take_snapshot(false);
        let env_text = format!(
            "MagicKVM Windows Diagnostic Snapshot\r\n\
             ExportedAt: {ts_str}\r\n\
             LocalDate: {date_str}\r\n\
             LoggingEnabled: {}\r\n\
             AppVersion: {}\r\n\
             WorkingSetMB: {:.1}\r\n\
             GdiObjects: {}\r\n\
             UserObjects: {}\r\n\
             KernelHandles: {}\r\n\
             UptimeSecs: {}\r\n\
             LogDirectory: {}\r\n\
             PendingHIDSnapshot: {}\r\n\r\n\
             --- Runtime Summary ---\r\n\
             {runtime_summary}\r\n",
            self.is_enabled(),
            env!("CARGO_PKG_VERSION"),
            proc_snap.working_set_mb,
            proc_snap.gdi_objects,
            proc_snap.user_objects,
            proc_snap.kernel_handles,
            proc_snap.uptime_secs,
            self.log_dir.to_string_lossy(),
            hid_snap.formatted_summary()
        );

        let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
        entries.push(("environment_snapshot.txt".to_string(), env_text.into_bytes()));

        let log_files = self.list_log_files();
        for path in &log_files {
            if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                if let Ok(bytes) = fs::read(path) {
                    entries.push((name.to_string(), bytes));
                }
            }
        }

        let refs: Vec<(&str, &[u8])> = entries.iter().map(|(n, b)| (n.as_str(), b.as_slice())).collect();
        write_store_zip(&zip_path, &refs)?;

        if self.is_enabled() {
            self.write_internal(
                LogLevel::Info,
                "diag",
                &format!("已导出诊断日志包: {zip_name} (含 {} 个日志文件)", log_files.len()),
            );
        }
        let _ = (self.max_file_bytes, self.max_segments_per_day, self.retention_secs);
        Ok(zip_path)
    }
}

// MARK: - 全局单例便捷 API

static GLOBAL_LOGGER: OnceLock<Arc<DiagnosticLogger>> = OnceLock::new();

pub fn init_global(log_dir: PathBuf, initially_enabled: bool) -> Arc<DiagnosticLogger> {
    let logger = GLOBAL_LOGGER
        .get_or_init(|| DiagnosticLogger::new(log_dir, initially_enabled))
        .clone();
    logger
}

pub fn global() -> Option<&'static Arc<DiagnosticLogger>> {
    GLOBAL_LOGGER.get()
}

pub fn is_enabled() -> bool {
    GLOBAL_LOGGER.get().map(|l| l.is_enabled()).unwrap_or(false)
}

pub fn set_enabled(
    enabled: bool,
    sampler_interval_secs: u64,
    context_provider: Option<Arc<dyn Fn() -> String + Send + Sync>>,
    state_note: Option<&str>,
) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.set_enabled(enabled, sampler_interval_secs, context_provider, state_note);
    }
}

pub fn flush_sync() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.flush_sync();
    }
}

pub fn info(category: &str, msg: &str) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.log(LogLevel::Info, category, msg);
    }
}

pub fn warn(category: &str, msg: &str) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.log(LogLevel::Warn, category, msg);
    }
}

pub fn error(category: &str, msg: &str) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.log(LogLevel::Error, category, msg);
    }
}

pub fn record_mouse_move_sent() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_mouse_move_sent();
    }
}

pub fn record_mouse_move_coalesced_sent() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_mouse_move_coalesced_sent();
    }
}

pub fn record_mouse_move_recv() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_mouse_move_recv();
    }
}

pub fn record_mouse_move_coalesced_recv() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_mouse_move_coalesced_recv();
    }
}

pub fn record_mouse_button_recv() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_mouse_button_recv();
    }
}

pub fn record_key_recv() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_key_recv();
    }
}

pub fn record_scroll_recv() {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_scroll_recv();
    }
}

pub fn record_frame_batch(count: usize) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_frame_batch(count);
    }
}

pub fn record_clipboard_sync(bytes: usize) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_clipboard_sync(bytes);
    }
}

pub fn record_hid_inject_us(us: u64) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_hid_inject_us(us);
    }
}

pub fn record_hook_duration_us(us: u64) {
    if let Some(l) = GLOBAL_LOGGER.get() {
        l.record_hook_duration_us(us);
    }
}

// MARK: - 后台写盘、按天分片与每日过期清理

fn writer_thread_main(
    log_dir: PathBuf,
    max_file_bytes: u64,
    max_segments_per_day: usize,
    retention_secs: u64,
    rx: mpsc::Receiver<LoggerCmd>,
) {
    let mut current_date = current_local_date_str();
    cleanup_expired_logs(&log_dir, &current_date, retention_secs);

    while let Ok(cmd) = rx.recv() {
        match cmd {
            LoggerCmd::Line(line) => {
                if line.date_str != current_date {
                    current_date = line.date_str.clone();
                    cleanup_expired_logs(&log_dir, &current_date, retention_secs);
                }
                append_line_with_rotation(
                    &log_dir,
                    &line.date_str,
                    &line.formatted,
                    max_file_bytes,
                    max_segments_per_day,
                    retention_secs,
                );
            }
            LoggerCmd::Cleanup(today) => {
                current_date = today;
                cleanup_expired_logs(&log_dir, &current_date, retention_secs);
            }
            LoggerCmd::Flush(ack) => {
                let _ = ack.send(());
            }
        }
    }
}

fn is_magickvm_log_file(path: &Path) -> bool {
    path.file_name()
        .and_then(|n| n.to_str())
        .map(|s| s.starts_with("magickvm-") && s.ends_with(".log"))
        .unwrap_or(false)
}

fn append_line_with_rotation(
    log_dir: &Path,
    date_str: &str,
    text: &str,
    max_file_bytes: u64,
    max_segments_per_day: usize,
    retention_secs: u64,
) {
    let _ = fs::create_dir_all(log_dir);
    let base_path = log_dir.join(format!("magickvm-{date_str}.log"));
    let existed = base_path.exists();
    if let Ok(meta) = fs::metadata(&base_path) {
        if meta.len() >= max_file_bytes {
            rotate_segments(log_dir, date_str, max_segments_per_day);
        }
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&base_path) {
        let _ = file.write_all(text.as_bytes());
    }
    if !existed {
        cleanup_expired_logs(log_dir, date_str, retention_secs);
    }
}

fn rotate_segments(log_dir: &Path, date_str: &str, max_segments_per_day: usize) {
    let max_archive_idx = max_segments_per_day.saturating_sub(1);
    let base = log_dir.join(format!("magickvm-{date_str}.log"));
    if max_archive_idx == 0 {
        let _ = fs::remove_file(&base);
        return;
    }

    let oldest = log_dir.join(format!("magickvm-{date_str}.{max_archive_idx}.log"));
    let _ = fs::remove_file(oldest);

    if max_archive_idx >= 2 {
        for idx in (1..max_archive_idx).rev() {
            let src = log_dir.join(format!("magickvm-{date_str}.{idx}.log"));
            let dst = log_dir.join(format!("magickvm-{date_str}.{}.log", idx + 1));
            if src.exists() {
                let _ = fs::remove_file(&dst);
                let _ = fs::rename(&src, &dst);
            }
        }
    }

    let first_archive = log_dir.join(format!("magickvm-{date_str}.1.log"));
    if base.exists() {
        let _ = fs::remove_file(&first_archive);
        let _ = fs::rename(&base, &first_archive);
    }
}

pub fn cleanup_expired_logs(log_dir: &Path, today_date: &str, retention_secs: u64) {
    let Ok(entries) = fs::read_dir(log_dir) else {
        return;
    };
    let now = SystemTime::now();
    let retention = Duration::from_secs(retention_secs);
    let today_prefix = format!("magickvm-{today_date}");

    for entry in entries.filter_map(|e| e.ok()) {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !(name.starts_with("magickvm-") && name.ends_with(".log")) {
            continue;
        }
        if name.contains(&today_prefix) {
            continue;
        }
        if let Ok(meta) = entry.metadata() {
            if let Ok(mtime) = meta.modified() {
                if let Ok(age) = now.duration_since(mtime) {
                    if age >= retention {
                        let _ = fs::remove_file(&path);
                    }
                }
            }
        }
    }
}

// MARK: - 本地时间与日期格式化

#[cfg(windows)]
fn current_local_date_and_timestamp() -> (String, String) {
    #[repr(C)]
    #[allow(non_snake_case)]
    struct SystemTimeW {
        wYear: u16,
        wMonth: u16,
        wDayOfWeek: u16,
        wDay: u16,
        wHour: u16,
        wMinute: u16,
        wSecond: u16,
        wMilliseconds: u16,
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetLocalTime(lpSystemTime: *mut SystemTimeW);
    }
    let mut st = SystemTimeW {
        wYear: 0,
        wMonth: 0,
        wDayOfWeek: 0,
        wDay: 0,
        wHour: 0,
        wMinute: 0,
        wSecond: 0,
        wMilliseconds: 0,
    };
    unsafe {
        GetLocalTime(&mut st);
    }
    let date = format!("{:04}-{:02}-{:02}", st.wYear, st.wMonth, st.wDay);
    let ts = format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}.{:03}",
        st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, st.wMilliseconds
    );
    (date, ts)
}

#[cfg(not(windows))]
fn current_local_date_and_timestamp() -> (String, String) {
    let dur = SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    let secs = dur.as_secs() as i64;
    let millis = dur.subsec_millis();
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;
    let (year, month, day) = civil_from_days(days);
    let date = format!("{year:04}-{month:02}-{day:02}");
    let ts = format!("{year:04}-{month:02}-{day:02} {hour:02}:{minute:02}:{second:02}.{millis:03}");
    (date, ts)
}

#[cfg(not(windows))]
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    (year, m as u32, d as u32)
}

pub fn current_local_date_str() -> String {
    current_local_date_and_timestamp().0
}

// MARK: - 零依赖标准 ZIP Store + IEEE CRC-32 打包器

pub fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

pub fn write_store_zip(dest_zip: &Path, entries: &[(&str, &[u8])]) -> Result<(), String> {
    let mut out = File::create(dest_zip).map_err(|e| format!("创建 ZIP 文件失败: {e}"))?;
    let mut offset: u32 = 0;
    let mut central_records: Vec<Vec<u8>> = Vec::with_capacity(entries.len());

    // 固定 2026-01-01 00:00:00 DOS 时间戳（不依赖外部时区库）
    let dos_time: u16 = 0;
    let dos_date: u16 = ((2026 - 1980) << 9) | (1 << 5) | 1;

    for &(name, data) in entries {
        let name_bytes = name.as_bytes();
        let crc = crc32_ieee(data);
        let size_u32 = u32::try_from(data.len()).map_err(|_| format!("文件过大无法打包: {name}"))?;
        let name_len = u16::try_from(name_bytes.len()).map_err(|_| format!("文件名过长: {name}"))?;
        let local_offset = offset;

        let mut lfh = Vec::with_capacity(30 + name_bytes.len());
        lfh.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
        lfh.extend_from_slice(&20u16.to_le_bytes()); // version needed
        lfh.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 filename flag
        lfh.extend_from_slice(&0u16.to_le_bytes()); // method = Store
        lfh.extend_from_slice(&dos_time.to_le_bytes());
        lfh.extend_from_slice(&dos_date.to_le_bytes());
        lfh.extend_from_slice(&crc.to_le_bytes());
        lfh.extend_from_slice(&size_u32.to_le_bytes());
        lfh.extend_from_slice(&size_u32.to_le_bytes());
        lfh.extend_from_slice(&name_len.to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // extra len
        lfh.extend_from_slice(name_bytes);

        out.write_all(&lfh).map_err(|e| format!("写入 ZIP 头失败: {e}"))?;
        out.write_all(data).map_err(|e| format!("写入 ZIP 数据失败: {e}"))?;

        offset = offset
            .checked_add(lfh.len() as u32)
            .and_then(|v| v.checked_add(size_u32))
            .ok_or_else(|| "ZIP 归档大小超出 4GB 限制".to_string())?;

        let mut cdh = Vec::with_capacity(46 + name_bytes.len());
        cdh.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
        cdh.extend_from_slice(&20u16.to_le_bytes()); // version made by
        cdh.extend_from_slice(&20u16.to_le_bytes()); // version needed
        cdh.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
        cdh.extend_from_slice(&0u16.to_le_bytes()); // method = Store
        cdh.extend_from_slice(&dos_time.to_le_bytes());
        cdh.extend_from_slice(&dos_date.to_le_bytes());
        cdh.extend_from_slice(&crc.to_le_bytes());
        cdh.extend_from_slice(&size_u32.to_le_bytes());
        cdh.extend_from_slice(&size_u32.to_le_bytes());
        cdh.extend_from_slice(&name_len.to_le_bytes());
        cdh.extend_from_slice(&0u16.to_le_bytes()); // extra len
        cdh.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cdh.extend_from_slice(&0u16.to_le_bytes()); // disk number
        cdh.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        cdh.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        cdh.extend_from_slice(&local_offset.to_le_bytes());
        cdh.extend_from_slice(name_bytes);
        central_records.push(cdh);
    }

    let cd_offset = offset;
    let mut cd_size: u32 = 0;
    for rec in &central_records {
        out.write_all(rec).map_err(|e| format!("写入 ZIP 目录失败: {e}"))?;
        cd_size = cd_size
            .checked_add(rec.len() as u32)
            .ok_or_else(|| "ZIP 目录过大".to_string())?;
    }

    let count_u16 = u16::try_from(central_records.len()).map_err(|_| "ZIP 条目数过多".to_string())?;
    let mut eocd = Vec::with_capacity(22);
    eocd.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&count_u16.to_le_bytes());
    eocd.extend_from_slice(&count_u16.to_le_bytes());
    eocd.extend_from_slice(&cd_size.to_le_bytes());
    eocd.extend_from_slice(&cd_offset.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());

    out.write_all(&eocd).map_err(|e| format!("写入 ZIP 结束记录失败: {e}"))?;
    out.flush().map_err(|e| format!("刷新 ZIP 文件失败: {e}"))?;
    Ok(())
}
