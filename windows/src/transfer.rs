use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::protocol::{TransferItemDescriptor, TransferManifest, TransferPurpose, WireMessage};

pub const CHUNK_SIZE: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransferDirection {
    Sending,
    Receiving,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransferStatus {
    InProgress,
    Completed,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransferProgressRecord {
    pub id: String,
    pub direction: TransferDirection,
    pub purpose: TransferPurpose,
    pub title: String,
    pub total_bytes: u64,
    pub completed_bytes: u64,
    pub status: TransferStatus,
    pub saved_paths: Vec<PathBuf>,
}

impl TransferProgressRecord {
    pub fn fraction_completed(&self) -> f64 {
        if self.total_bytes == 0 {
            if self.status == TransferStatus::Completed {
                1.0
            } else {
                0.0
            }
        } else {
            (self.completed_bytes as f64 / self.total_bytes as f64).min(1.0)
        }
    }
}

pub trait TransferEventSink: Send + Sync {
    fn on_progress(&self, record: TransferProgressRecord);
    fn on_receive_completed(&self, purpose: TransferPurpose, saved_paths: Vec<PathBuf>);
    fn notify_bulk_ready(&self);
}

struct OutgoingJob {
    manifest: TransferManifest,
    top_level_paths: Vec<PathBuf>,
    source_files: HashMap<usize, PathBuf>,
    has_sent_manifest: bool,
    has_completed_batch: bool,
    current_item_index: usize,
    current_file: Option<File>,
    current_hasher: Option<Sha256>,
    current_offset: u64,
    sent_bytes: u64,
}

struct IncomingJob {
    manifest: TransferManifest,
    root_dest_dir: PathBuf,
    top_level_mapped: HashMap<String, String>,
    top_level_final_paths: Vec<PathBuf>,
    received_bytes: u64,
    current_item_index: Option<usize>,
    current_temp_path: Option<PathBuf>,
    current_final_path: Option<PathBuf>,
    current_file: Option<File>,
    current_hasher: Option<Sha256>,
    current_offset: u64,
}

struct EngineState {
    drop_dir: PathBuf,
    clipboard_cache_root: PathBuf,
    outgoing_queue: Vec<OutgoingJob>,
    incoming_jobs: HashMap<String, IncomingJob>,
}

pub struct FileTransferEngine {
    state: Mutex<EngineState>,
    sink: Arc<dyn TransferEventSink>,
}

impl FileTransferEngine {
    pub fn new(
        drop_dir: PathBuf,
        clipboard_cache_root: PathBuf,
        sink: Arc<dyn TransferEventSink>,
    ) -> Self {
        Self {
            state: Mutex::new(EngineState {
                drop_dir,
                clipboard_cache_root,
                outgoing_queue: Vec::new(),
                incoming_jobs: HashMap::new(),
            }),
            sink,
        }
    }

    pub fn update_drop_dir(&self, dir: PathBuf) {
        let mut st = self.state.lock().unwrap();
        st.drop_dir = dir;
    }

    pub fn cancel_all_active(&self, reason: &str) {
        let mut events = Vec::new();
        {
            let mut st = self.state.lock().unwrap();
            for mut job in st.outgoing_queue.drain(..) {
                job.current_file.take();
                events.push(TransferProgressRecord {
                    id: job.manifest.batch_id.clone(),
                    direction: TransferDirection::Sending,
                    purpose: job.manifest.purpose,
                    title: format_title(&job.manifest.top_level_names),
                    total_bytes: job.manifest.total_bytes,
                    completed_bytes: job.sent_bytes,
                    status: TransferStatus::Failed(reason.to_string()),
                    saved_paths: job.top_level_paths,
                });
            }
            for (_, mut job) in st.incoming_jobs.drain() {
                job.current_file.take();
                if let Some(temp) = job.current_temp_path.take() {
                    let _ = fs::remove_file(temp);
                }
                events.push(TransferProgressRecord {
                    id: job.manifest.batch_id.clone(),
                    direction: TransferDirection::Receiving,
                    purpose: job.manifest.purpose,
                    title: format_title(&job.manifest.top_level_names),
                    total_bytes: job.manifest.total_bytes,
                    completed_bytes: job.received_bytes,
                    status: TransferStatus::Failed(reason.to_string()),
                    saved_paths: Vec::new(),
                });
            }
        }
        for rec in events {
            self.sink.on_progress(rec);
        }
    }

    pub fn enqueue_send(&self, paths: &[PathBuf], purpose: TransferPurpose) -> Result<TransferProgressRecord, String> {
        self.enqueue_send_with_id(paths, purpose, None)
    }

    pub fn enqueue_send_with_id(
        &self,
        paths: &[PathBuf],
        purpose: TransferPurpose,
        custom_batch_id: Option<String>,
    ) -> Result<TransferProgressRecord, String> {
        if paths.is_empty() {
            return Err("未选择任何可传输的文件或文件夹".into());
        }
        let batch_id = custom_batch_id.unwrap_or_else(|| uuid::Uuid::new_v4().to_string().to_uppercase());
        let (manifest, source_files) = build_manifest(&batch_id, purpose, paths)?;
        let initial = TransferProgressRecord {
            id: batch_id,
            direction: TransferDirection::Sending,
            purpose,
            title: format_title(&manifest.top_level_names),
            total_bytes: manifest.total_bytes,
            completed_bytes: 0,
            status: TransferStatus::InProgress,
            saved_paths: paths.to_vec(),
        };

        let should_notify = {
            let mut st = self.state.lock().unwrap();
            let was_empty = st.outgoing_queue.is_empty();
            st.outgoing_queue.push(OutgoingJob {
                manifest,
                top_level_paths: paths.to_vec(),
                source_files,
                has_sent_manifest: false,
                has_completed_batch: false,
                current_item_index: 0,
                current_file: None,
                current_hasher: None,
                current_offset: 0,
                sent_bytes: 0,
            });
            was_empty
        };

        self.sink.on_progress(initial.clone());
        if should_notify {
            self.sink.notify_bulk_ready();
        }
        Ok(initial)
    }

    pub fn next_outgoing_message(&self) -> Option<WireMessage> {
        let mut progress_events = Vec::new();
        let out_msg = {
            let mut st = self.state.lock().unwrap();
            produce_next_outgoing_locked(&mut st, &mut progress_events)
        };
        for rec in progress_events {
            self.sink.on_progress(rec);
        }
        out_msg
    }

    pub fn handle_incoming_message(&self, msg: WireMessage) {
        match msg {
            WireMessage::TransferManifest(manifest) => self.handle_manifest(manifest),
            WireMessage::TransferChunk {
                batch_id,
                item_index,
                offset,
                data,
            } => self.handle_chunk(&batch_id, item_index, offset, &data),
            WireMessage::TransferItemFinish {
                batch_id,
                item_index,
                sha256_hex,
            } => self.handle_item_finish(&batch_id, item_index, &sha256_hex),
            WireMessage::TransferBatchComplete { batch_id } => self.handle_batch_complete(&batch_id),
            WireMessage::TransferError { batch_id, message } => self.fail_incoming(&batch_id, &message),
            _ => {}
        }
    }

    fn handle_manifest(&self, manifest: TransferManifest) {
        let mut st = self.state.lock().unwrap();
        let root_dir = match manifest.purpose {
            TransferPurpose::DropZone | TransferPurpose::DragRelay => st.drop_dir.clone(),
            TransferPurpose::ClipboardSync => st.clipboard_cache_root.join(&manifest.batch_id),
        };

        let init_res: Result<IncomingJob, String> = (|| {
            fs::create_dir_all(&root_dir).map_err(|e| format!("创建接收目录失败: {e}"))?;
            let mut mapped_names = HashMap::new();
            let mut final_paths = Vec::new();

            for name in &manifest.top_level_names {
                if !is_safe_single_component(name) {
                    return Err(format!("拒绝不安全的相对路径: {name}"));
                }
                let unique = if matches!(
                    manifest.purpose,
                    TransferPurpose::DropZone | TransferPurpose::DragRelay
                ) {
                    unique_destination_path(&root_dir, name)
                } else {
                    root_dir.join(name)
                };
                let mapped_top = unique
                    .file_name()
                    .and_then(|s| s.to_str())
                    .ok_or_else(|| "无效的目标文件名".to_string())?
                    .to_string();
                mapped_names.insert(name.clone(), mapped_top);
                final_paths.push(unique);
            }

            for item in &manifest.items {
                let target = resolve_target_path(&item.relative_path, &root_dir, &mapped_names)?;
                if item.is_directory {
                    fs::create_dir_all(&target).map_err(|e| format!("创建目录失败: {e}"))?;
                    apply_posix_permissions(&target, item.posix_permissions);
                } else if let Some(parent) = target.parent() {
                    fs::create_dir_all(parent).map_err(|e| format!("创建父目录失败: {e}"))?;
                }
            }

            Ok(IncomingJob {
                manifest: manifest.clone(),
                root_dest_dir: root_dir,
                top_level_mapped: mapped_names,
                top_level_final_paths: final_paths,
                received_bytes: 0,
                current_item_index: None,
                current_temp_path: None,
                current_final_path: None,
                current_file: None,
                current_hasher: None,
                current_offset: 0,
            })
        })();

        match init_res {
            Ok(job) => {
                let rec = TransferProgressRecord {
                    id: manifest.batch_id.clone(),
                    direction: TransferDirection::Receiving,
                    purpose: manifest.purpose,
                    title: format_title(&manifest.top_level_names),
                    total_bytes: manifest.total_bytes,
                    completed_bytes: 0,
                    status: TransferStatus::InProgress,
                    saved_paths: job.top_level_final_paths.clone(),
                };
                st.incoming_jobs.insert(manifest.batch_id, job);
                drop(st);
                self.sink.on_progress(rec);
            }
            Err(err) => {
                drop(st);
                self.sink.on_progress(TransferProgressRecord {
                    id: manifest.batch_id,
                    direction: TransferDirection::Receiving,
                    purpose: manifest.purpose,
                    title: format_title(&manifest.top_level_names),
                    total_bytes: manifest.total_bytes,
                    completed_bytes: 0,
                    status: TransferStatus::Failed(err),
                    saved_paths: Vec::new(),
                });
            }
        }
    }

    fn handle_chunk(&self, batch_id: &str, item_index: usize, offset: u64, data: &[u8]) {
        let res: Result<Option<TransferProgressRecord>, (String, TransferProgressRecord)> = {
            let mut st = self.state.lock().unwrap();
            let Some(mut job) = st.incoming_jobs.remove(batch_id) else {
                return;
            };

            let step: Result<(), String> = (|| {
                if item_index >= job.manifest.items.len() {
                    return Err(format!("文件条目索引越界: {item_index}"));
                }
                if job.current_item_index != Some(item_index) {
                    let item = &job.manifest.items[item_index];
                    let final_path =
                        resolve_target_path(&item.relative_path, &job.root_dest_dir, &job.top_level_mapped)?;
                    let parent = final_path
                        .parent()
                        .ok_or_else(|| "缺少父目录".to_string())?;
                    fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
                    let file_name = final_path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("file");
                    let temp_path = parent.join(format!(".{file_name}.{batch_id}.part"));
                    if temp_path.exists() {
                        let _ = fs::remove_file(&temp_path);
                    }
                    let file = File::create(&temp_path).map_err(|e| format!("创建临时文件失败: {e}"))?;
                    job.current_item_index = Some(item_index);
                    job.current_temp_path = Some(temp_path);
                    job.current_final_path = Some(final_path);
                    job.current_file = Some(file);
                    job.current_hasher = Some(Sha256::new());
                    job.current_offset = 0;
                }

                if offset != job.current_offset {
                    return Err(format!(
                        "文件偏移量不匹配（期望 {}, 收到 {}）",
                        job.current_offset, offset
                    ));
                }

                if let Some(file) = job.current_file.as_mut() {
                    file.write_all(data).map_err(|e| format!("写入文件失败: {e}"))?;
                }
                if let Some(hasher) = job.current_hasher.as_mut() {
                    hasher.update(data);
                }
                job.current_offset += data.len() as u64;
                job.received_bytes += data.len() as u64;
                Ok(())
            })();

            match step {
                Ok(()) => {
                    let rec = TransferProgressRecord {
                        id: job.manifest.batch_id.clone(),
                        direction: TransferDirection::Receiving,
                        purpose: job.manifest.purpose,
                        title: format_title(&job.manifest.top_level_names),
                        total_bytes: job.manifest.total_bytes,
                        completed_bytes: job.received_bytes,
                        status: TransferStatus::InProgress,
                        saved_paths: job.top_level_final_paths.clone(),
                    };
                    st.incoming_jobs.insert(batch_id.to_string(), job);
                    Ok(Some(rec))
                }
                Err(err) => {
                    job.current_file.take();
                    if let Some(temp) = job.current_temp_path.take() {
                        let _ = fs::remove_file(temp);
                    }
                    let rec = TransferProgressRecord {
                        id: job.manifest.batch_id.clone(),
                        direction: TransferDirection::Receiving,
                        purpose: job.manifest.purpose,
                        title: format_title(&job.manifest.top_level_names),
                        total_bytes: job.manifest.total_bytes,
                        completed_bytes: job.received_bytes,
                        status: TransferStatus::Failed(err.clone()),
                        saved_paths: Vec::new(),
                    };
                    Err((err, rec))
                }
            }
        };

        match res {
            Ok(Some(rec)) | Err((_, rec)) => self.sink.on_progress(rec),
            Ok(None) => {}
        }
    }

    fn handle_item_finish(&self, batch_id: &str, item_index: usize, sha256_hex: &str) {
        let failure_rec: Option<TransferProgressRecord> = {
            let mut st = self.state.lock().unwrap();
            let Some(mut job) = st.incoming_jobs.remove(batch_id) else {
                return;
            };

            let step: Result<(), String> = (|| {
                if item_index >= job.manifest.items.len() {
                    return Err(format!("文件条目索引越界: {item_index}"));
                }
                let item = &job.manifest.items[item_index];
                if job.current_item_index.is_none() && item.byte_size == 0 {
                    let empty_hex = hex_lower(&Sha256::digest(&[]));
                    if empty_hex != sha256_hex {
                        return Err(format!("文件 SHA-256 校验失败: {}", item.relative_path));
                    }
                    let final_path =
                        resolve_target_path(&item.relative_path, &job.root_dest_dir, &job.top_level_mapped)?;
                    if let Some(parent) = final_path.parent() {
                        fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
                    }
                    File::create(&final_path).map_err(|e| format!("创建空文件失败: {e}"))?;
                    apply_posix_permissions(&final_path, item.posix_permissions);
                    return Ok(());
                }

                if job.current_item_index != Some(item_index) {
                    return Err(format!("文件条目完成序号异常: {item_index}"));
                }
                let file = job
                    .current_file
                    .take()
                    .ok_or_else(|| "缺少写入文件句柄".to_string())?;
                file.sync_all().map_err(|e| format!("刷新磁盘失败: {e}"))?;
                drop(file);

                let temp_path = job
                    .current_temp_path
                    .take()
                    .ok_or_else(|| "缺少临时文件路径".to_string())?;
                let final_path = job
                    .current_final_path
                    .take()
                    .ok_or_else(|| "缺少目标文件路径".to_string())?;
                let hasher = job
                    .current_hasher
                    .take()
                    .ok_or_else(|| "缺少校验哈希器".to_string())?;

                let actual_hex = hex_lower(&hasher.finalize());
                if actual_hex != sha256_hex {
                    let _ = fs::remove_file(&temp_path);
                    return Err(format!("文件 SHA-256 校验失败: {}", item.relative_path));
                }

                if final_path.exists() {
                    let _ = fs::remove_file(&final_path);
                }
                fs::rename(&temp_path, &final_path).map_err(|e| format!("落盘重命名失败: {e}"))?;
                apply_posix_permissions(&final_path, item.posix_permissions);

                job.current_item_index = None;
                job.current_offset = 0;
                Ok(())
            })();

            match step {
                Ok(()) => {
                    st.incoming_jobs.insert(batch_id.to_string(), job);
                    None
                }
                Err(err) => {
                    job.current_file.take();
                    if let Some(temp) = job.current_temp_path.take() {
                        let _ = fs::remove_file(temp);
                    }
                    Some(TransferProgressRecord {
                        id: job.manifest.batch_id.clone(),
                        direction: TransferDirection::Receiving,
                        purpose: job.manifest.purpose,
                        title: format_title(&job.manifest.top_level_names),
                        total_bytes: job.manifest.total_bytes,
                        completed_bytes: job.received_bytes,
                        status: TransferStatus::Failed(err),
                        saved_paths: Vec::new(),
                    })
                }
            }
        };

        if let Some(rec) = failure_rec {
            self.sink.on_progress(rec);
        }
    }

    fn handle_batch_complete(&self, batch_id: &str) {
        let maybe_job = {
            let mut st = self.state.lock().unwrap();
            st.incoming_jobs.remove(batch_id)
        };
        if let Some(job) = maybe_job {
            let rec = TransferProgressRecord {
                id: job.manifest.batch_id.clone(),
                direction: TransferDirection::Receiving,
                purpose: job.manifest.purpose,
                title: format_title(&job.manifest.top_level_names),
                total_bytes: job.manifest.total_bytes,
                completed_bytes: job.received_bytes,
                status: TransferStatus::Completed,
                saved_paths: job.top_level_final_paths.clone(),
            };
            self.sink.on_progress(rec);
            self.sink
                .on_receive_completed(job.manifest.purpose, job.top_level_final_paths);
        }
    }

    fn fail_incoming(&self, batch_id: &str, reason: &str) {
        let maybe_job = {
            let mut st = self.state.lock().unwrap();
            st.incoming_jobs.remove(batch_id)
        };
        if let Some(mut job) = maybe_job {
            job.current_file.take();
            if let Some(temp) = job.current_temp_path.take() {
                let _ = fs::remove_file(temp);
            }
            self.sink.on_progress(TransferProgressRecord {
                id: job.manifest.batch_id,
                direction: TransferDirection::Receiving,
                purpose: job.manifest.purpose,
                title: format_title(&job.manifest.top_level_names),
                total_bytes: job.manifest.total_bytes,
                completed_bytes: job.received_bytes,
                status: TransferStatus::Failed(reason.to_string()),
                saved_paths: Vec::new(),
            });
        }
    }
}

fn produce_next_outgoing_locked(
    st: &mut EngineState,
    progress_events: &mut Vec<TransferProgressRecord>,
) -> Option<WireMessage> {
    while !st.outgoing_queue.is_empty() {
        let job = &mut st.outgoing_queue[0];

        if !job.has_sent_manifest {
            job.has_sent_manifest = true;
            return Some(WireMessage::TransferManifest(job.manifest.clone()));
        }

        while job.current_item_index < job.manifest.items.len()
            && job.manifest.items[job.current_item_index].is_directory
        {
            job.current_item_index += 1;
        }

        if job.current_item_index >= job.manifest.items.len() {
            if !job.has_completed_batch {
                job.has_completed_batch = true;
                progress_events.push(TransferProgressRecord {
                    id: job.manifest.batch_id.clone(),
                    direction: TransferDirection::Sending,
                    purpose: job.manifest.purpose,
                    title: format_title(&job.manifest.top_level_names),
                    total_bytes: job.manifest.total_bytes,
                    completed_bytes: job.sent_bytes,
                    status: TransferStatus::Completed,
                    saved_paths: job.top_level_paths.clone(),
                });
                return Some(WireMessage::TransferBatchComplete {
                    batch_id: job.manifest.batch_id.clone(),
                });
            }
            st.outgoing_queue.remove(0);
            continue;
        }

        let idx = job.current_item_index;
        let Some(file_path) = job.source_files.get(&idx).cloned() else {
            let err_job = st.outgoing_queue.remove(0);
            let reason = format!("找不到源文件索引 {idx}");
            progress_events.push(TransferProgressRecord {
                id: err_job.manifest.batch_id.clone(),
                direction: TransferDirection::Sending,
                purpose: err_job.manifest.purpose,
                title: format_title(&err_job.manifest.top_level_names),
                total_bytes: err_job.manifest.total_bytes,
                completed_bytes: err_job.sent_bytes,
                status: TransferStatus::Failed(reason.clone()),
                saved_paths: err_job.top_level_paths,
            });
            return Some(WireMessage::TransferError {
                batch_id: err_job.manifest.batch_id,
                message: reason,
            });
        };

        let read_step: Result<Option<WireMessage>, String> = (|| {
            if job.current_file.is_none() {
                job.current_file = Some(
                    File::open(&file_path).map_err(|e| format!("打开文件失败: {e}"))?,
                );
                job.current_hasher = Some(Sha256::new());
                job.current_offset = 0;
            }
            let mut buf = vec![0u8; CHUNK_SIZE];
            let n = job
                .current_file
                .as_mut()
                .unwrap()
                .read(&mut buf)
                .map_err(|e| format!("读取文件失败: {e}"))?;

            if n > 0 {
                buf.truncate(n);
                let offset = job.current_offset;
                job.current_hasher.as_mut().unwrap().update(&buf);
                job.current_offset += n as u64;
                job.sent_bytes += n as u64;
                progress_events.push(TransferProgressRecord {
                    id: job.manifest.batch_id.clone(),
                    direction: TransferDirection::Sending,
                    purpose: job.manifest.purpose,
                    title: format_title(&job.manifest.top_level_names),
                    total_bytes: job.manifest.total_bytes,
                    completed_bytes: job.sent_bytes,
                    status: TransferStatus::InProgress,
                    saved_paths: job.top_level_paths.clone(),
                });
                Ok(Some(WireMessage::TransferChunk {
                    batch_id: job.manifest.batch_id.clone(),
                    item_index: idx,
                    offset,
                    data: buf,
                }))
            } else {
                job.current_file.take();
                let hasher = job.current_hasher.take().unwrap_or_else(Sha256::new);
                let sha_hex = hex_lower(&hasher.finalize());
                job.current_offset = 0;
                job.current_item_index += 1;
                Ok(Some(WireMessage::TransferItemFinish {
                    batch_id: job.manifest.batch_id.clone(),
                    item_index: idx,
                    sha256_hex: sha_hex,
                }))
            }
        })();

        match read_step {
            Ok(Some(msg)) => return Some(msg),
            Ok(None) => continue,
            Err(reason) => {
                let mut err_job = st.outgoing_queue.remove(0);
                err_job.current_file.take();
                progress_events.push(TransferProgressRecord {
                    id: err_job.manifest.batch_id.clone(),
                    direction: TransferDirection::Sending,
                    purpose: err_job.manifest.purpose,
                    title: format_title(&err_job.manifest.top_level_names),
                    total_bytes: err_job.manifest.total_bytes,
                    completed_bytes: err_job.sent_bytes,
                    status: TransferStatus::Failed(reason.clone()),
                    saved_paths: err_job.top_level_paths,
                });
                return Some(WireMessage::TransferError {
                    batch_id: err_job.manifest.batch_id,
                    message: reason,
                });
            }
        }
    }
    None
}

fn build_manifest(
    batch_id: &str,
    purpose: TransferPurpose,
    paths: &[PathBuf],
) -> Result<(TransferManifest, HashMap<usize, PathBuf>), String> {
    let mut items = Vec::new();
    let mut source_files = HashMap::new();
    let mut top_level_names = Vec::new();
    let mut used_top = HashSet::new();
    let mut total_bytes = 0u64;

    for raw in paths {
        let meta = match fs::symlink_metadata(raw) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let orig_name = raw
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| "无效的文件名".to_string())?
            .to_string();
        let top_name = unique_in_set(&orig_name, &mut used_top);
        top_level_names.push(top_name.clone());

        let perms = read_posix_permissions(&meta);
        if meta.is_file() {
            let size = meta.len();
            let idx = items.len();
            items.push(TransferItemDescriptor {
                relative_path: top_name,
                is_directory: false,
                byte_size: size,
                posix_permissions: perms,
            });
            source_files.insert(idx, raw.clone());
            total_bytes += size;
        } else if meta.is_dir() {
            items.push(TransferItemDescriptor {
                relative_path: top_name.clone(),
                is_directory: true,
                byte_size: 0,
                posix_permissions: perms,
            });
            walk_dir_recursive(raw, &top_name, &mut items, &mut source_files, &mut total_bytes)?;
        }
    }

    if items.is_empty() {
        return Err("未选择任何可传输的文件或文件夹".into());
    }

    Ok((
        TransferManifest {
            batch_id: batch_id.to_string(),
            purpose,
            top_level_names,
            items,
            total_bytes,
        },
        source_files,
    ))
}

fn walk_dir_recursive(
    dir: &Path,
    rel_prefix: &str,
    items: &mut Vec<TransferItemDescriptor>,
    source_files: &mut HashMap<usize, PathBuf>,
    total_bytes: &mut u64,
) -> Result<(), String> {
    let mut entries: Vec<PathBuf> = fs::read_dir(dir)
        .map_err(|e| format!("读取目录失败: {e}"))?
        .filter_map(|res| res.ok().map(|e| e.path()))
        .collect();
    entries.sort();

    for entry in entries {
        let Ok(meta) = fs::symlink_metadata(&entry) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let Some(name) = entry.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        let rel = format!("{rel_prefix}/{name}");
        let perms = read_posix_permissions(&meta);
        if meta.is_dir() {
            items.push(TransferItemDescriptor {
                relative_path: rel.clone(),
                is_directory: true,
                byte_size: 0,
                posix_permissions: perms,
            });
            walk_dir_recursive(&entry, &rel, items, source_files, total_bytes)?;
        } else if meta.is_file() {
            let size = meta.len();
            let idx = items.len();
            items.push(TransferItemDescriptor {
                relative_path: rel,
                is_directory: false,
                byte_size: size,
                posix_permissions: perms,
            });
            source_files.insert(idx, entry);
            *total_bytes += size;
        }
    }
    Ok(())
}

fn resolve_target_path(
    relative_path: &str,
    root_dir: &Path,
    mapped_top_names: &HashMap<String, String>,
) -> Result<PathBuf, String> {
    if relative_path.starts_with('/') || relative_path.starts_with('\\') {
        return Err(format!("拒绝不安全的相对路径: {relative_path}"));
    }
    let parts: Vec<&str> = relative_path.split('/').collect();
    if parts.is_empty() {
        return Err(format!("拒绝不安全的相对路径: {relative_path}"));
    }
    for part in &parts {
        if !is_safe_single_component(part) {
            return Err(format!("拒绝不安全的相对路径: {relative_path}"));
        }
    }
    let mut out = root_dir.to_path_buf();
    for (idx, part) in parts.iter().enumerate() {
        if idx == 0 {
            if let Some(mapped) = mapped_top_names.get(*part) {
                out.push(mapped);
                continue;
            }
        }
        out.push(part);
    }
    Ok(out)
}

fn is_safe_single_component(comp: &str) -> bool {
    !comp.is_empty()
        && comp != "."
        && comp != ".."
        && !comp.contains('/')
        && !comp.contains('\\')
        && !comp.contains(':')
}

fn split_name_ext(name: &str) -> (&str, Option<&str>) {
    match name.rfind('.') {
        Some(dot) if dot > 0 => (&name[..dot], Some(&name[dot + 1..])),
        _ => (name, None),
    }
}

fn unique_in_set(preferred: &str, used: &mut HashSet<String>) -> String {
    if !used.contains(preferred) {
        used.insert(preferred.to_string());
        return preferred.to_string();
    }
    let (stem, ext) = split_name_ext(preferred);
    let mut counter = 2usize;
    loop {
        let candidate = match ext {
            Some(e) => format!("{stem} ({counter}).{e}"),
            None => format!("{stem} ({counter})"),
        };
        if !used.contains(&candidate) {
            used.insert(candidate.clone());
            return candidate;
        }
        counter += 1;
    }
}

pub fn unique_destination_path(dir: &Path, preferred_name: &str) -> PathBuf {
    let initial = dir.join(preferred_name);
    if !initial.exists() {
        return initial;
    }
    let (stem, ext) = split_name_ext(preferred_name);
    let mut counter = 2usize;
    loop {
        let candidate_name = match ext {
            Some(e) => format!("{stem} ({counter}).{e}"),
            None => format!("{stem} ({counter})"),
        };
        let candidate = dir.join(candidate_name);
        if !candidate.exists() {
            return candidate;
        }
        counter += 1;
    }
}

fn read_posix_permissions(meta: &fs::Metadata) -> u16 {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        return (meta.permissions().mode() & 0o777) as u16;
    }
    #[cfg(not(unix))]
    {
        if meta.is_dir() {
            0o755
        } else {
            0o644
        }
    }
}

fn apply_posix_permissions(path: &Path, perms: u16) {
    #[cfg(unix)]
    if perms != 0 {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(perms as u32));
    }
    #[cfg(not(unix))]
    {
        let _ = (path, perms);
    }
}

fn format_title(names: &[String]) -> String {
    if names.len() == 1 {
        names[0].clone()
    } else if let Some(first) = names.first() {
        format!("{first} 等 {} 项", names.len())
    } else {
        "文件传输".to_string()
    }
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0F) as usize] as char);
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TestSink {
        records: Mutex<Vec<TransferProgressRecord>>,
    }

    impl TransferEventSink for TestSink {
        fn on_progress(&self, record: TransferProgressRecord) {
            self.records.lock().unwrap().push(record);
        }

        fn on_receive_completed(&self, _purpose: TransferPurpose, _saved_paths: Vec<PathBuf>) {}

        fn notify_bulk_ready(&self) {}
    }

    #[test]
    fn outgoing_completed_record_preserves_saved_paths_count() {
        let dir = std::env::temp_dir().join(format!("magickvm-tx-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        let src = dir.join("sample.txt");
        fs::write(&src, b"hello magickvm").unwrap();

        let sink = Arc::new(TestSink {
            records: Mutex::new(Vec::new()),
        });
        let engine = FileTransferEngine::new(dir.clone(), dir.clone(), sink.clone());
        engine.enqueue_send(&[src.clone()], TransferPurpose::DropZone).unwrap();

        while engine.next_outgoing_message().is_some() {}

        let records = sink.records.lock().unwrap();
        let completed = records
            .iter()
            .find(|r| r.direction == TransferDirection::Sending && r.status == TransferStatus::Completed)
            .expect("expected completed outgoing progress record");
        assert_eq!(completed.saved_paths, vec![src]);
        assert_eq!(completed.saved_paths.len(), 1);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn drag_relay_retains_permanent_copy_with_dedup_name() {
        let dir = std::env::temp_dir().join(format!("magickvm-relay-test-{}", uuid::Uuid::new_v4()));
        let src_dir = dir.join("src");
        let drop_dir = dir.join("drop");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&drop_dir).unwrap();

        let src = src_dir.join("hello.txt");
        fs::write(&src, b"drag-relay-payload").unwrap();
        fs::write(drop_dir.join("hello.txt"), b"existing").unwrap();

        let sink_tx = Arc::new(TestSink {
            records: Mutex::new(Vec::new()),
        });
        let sink_rx = Arc::new(TestSink {
            records: Mutex::new(Vec::new()),
        });
        let sender = FileTransferEngine::new(src_dir.clone(), src_dir, sink_tx);
        let receiver = FileTransferEngine::new(drop_dir.clone(), drop_dir, sink_rx.clone());

        sender
            .enqueue_send_with_id(&[src], TransferPurpose::DragRelay, Some("BATCH-RELAY".into()))
            .unwrap();
        while let Some(msg) = sender.next_outgoing_message() {
            receiver.handle_incoming_message(msg);
        }

        let rx_records = sink_rx.records.lock().unwrap();
        let completed = rx_records
            .iter()
            .find(|r| r.direction == TransferDirection::Receiving && r.status == TransferStatus::Completed)
            .expect("expected completed DragRelay receive record");
        assert_eq!(completed.purpose, TransferPurpose::DragRelay);
        assert_eq!(completed.saved_paths.len(), 1);
        assert_ne!(
            completed.saved_paths[0].file_name().unwrap().to_string_lossy(),
            "hello.txt"
        );
        assert_eq!(fs::read(&completed.saved_paths[0]).unwrap(), b"drag-relay-payload");

        let _ = fs::remove_dir_all(&dir);
    }
}
