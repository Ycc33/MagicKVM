use serde::{Deserialize, Serialize};
use std::fmt;

use crate::crypto::HandshakeHello;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameChannel {
    Handshake = 0x00,
    Control = 0x01,
    Bulk = 0x02,
}

impl FrameChannel {
    pub fn from_u8(val: u8) -> Result<Self, String> {
        match val {
            0x00 => Ok(Self::Handshake),
            0x01 => Ok(Self::Control),
            0x02 => Ok(Self::Bulk),
            other => Err(format!("非法帧通道号: {other}")),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenEdge {
    Left,
    Right,
    Top,
    Bottom,
}

impl ScreenEdge {
    pub fn opposite(self) -> Self {
        match self {
            Self::Left => Self::Right,
            Self::Right => Self::Left,
            Self::Top => Self::Bottom,
            Self::Bottom => Self::Top,
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::Left => "左侧",
            Self::Right => "右侧",
            Self::Top => "上方",
            Self::Bottom => "下方",
        }
    }

    pub fn bit_mask(self) -> u8 {
        match self {
            Self::Left => 1 << 0,
            Self::Right => 1 << 1,
            Self::Top => 1 << 2,
            Self::Bottom => 1 << 3,
        }
    }

    pub fn to_u8(self) -> u8 {
        match self {
            Self::Left => 0,
            Self::Right => 1,
            Self::Top => 2,
            Self::Bottom => 3,
        }
    }

    pub fn from_u8(code: u8) -> Option<Self> {
        match code {
            0 => Some(Self::Left),
            1 => Some(Self::Right),
            2 => Some(Self::Top),
            3 => Some(Self::Bottom),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScreenBounds {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl ScreenBounds {
    pub fn min_x(self) -> f64 {
        self.x
    }
    pub fn max_x(self) -> f64 {
        self.x + self.width
    }
    pub fn min_y(self) -> f64 {
        self.y
    }
    pub fn max_y(self) -> f64 {
        self.y + self.height
    }
    pub fn mid_x(self) -> f64 {
        self.x + self.width * 0.5
    }
    pub fn mid_y(self) -> f64 {
        self.y + self.height * 0.5
    }
}

pub fn check_edge_crossing(
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    bounds: ScreenBounds,
    active_edge: ScreenEdge,
    tolerance: f64,
) -> Option<f64> {
    if bounds.width <= 0.0 || bounds.height <= 0.0 {
        return None;
    }
    match active_edge {
        ScreenEdge::Left => {
            if dx < 0.0 && x <= bounds.min_x() + tolerance {
                Some(((y - bounds.min_y()) / bounds.height).clamp(0.0, 1.0))
            } else {
                None
            }
        }
        ScreenEdge::Right => {
            if dx > 0.0 && x >= bounds.max_x() - tolerance {
                Some(((y - bounds.min_y()) / bounds.height).clamp(0.0, 1.0))
            } else {
                None
            }
        }
        ScreenEdge::Top => {
            if dy < 0.0 && y <= bounds.min_y() + tolerance {
                Some(((x - bounds.min_x()) / bounds.width).clamp(0.0, 1.0))
            } else {
                None
            }
        }
        ScreenEdge::Bottom => {
            if dy > 0.0 && y >= bounds.max_y() - tolerance {
                Some(((x - bounds.min_x()) / bounds.width).clamp(0.0, 1.0))
            } else {
                None
            }
        }
    }
}

pub fn entry_point(
    edge: ScreenEdge,
    normalized_offset: f64,
    bounds: ScreenBounds,
    inset: f64,
) -> (f64, f64) {
    let clamped = normalized_offset.clamp(0.0, 1.0);
    let safe_inset_x = inset.min((bounds.width * 0.25).max(0.0));
    let safe_inset_y = inset.min((bounds.height * 0.25).max(0.0));

    match edge {
        ScreenEdge::Left => {
            let y = (bounds.min_y() + clamped * bounds.height)
                .clamp(bounds.min_y() + 1.0, bounds.max_y() - 1.0);
            (bounds.min_x() + safe_inset_x, y)
        }
        ScreenEdge::Right => {
            let y = (bounds.min_y() + clamped * bounds.height)
                .clamp(bounds.min_y() + 1.0, bounds.max_y() - 1.0);
            (bounds.max_x() - safe_inset_x, y)
        }
        ScreenEdge::Top => {
            let x = (bounds.min_x() + clamped * bounds.width)
                .clamp(bounds.min_x() + 1.0, bounds.max_x() - 1.0);
            (x, bounds.min_y() + safe_inset_y)
        }
        ScreenEdge::Bottom => {
            let x = (bounds.min_x() + clamped * bounds.width)
                .clamp(bounds.min_x() + 1.0, bounds.max_x() - 1.0);
            (x, bounds.max_y() - safe_inset_y)
        }
    }
}

pub fn is_near_edge(x: f64, y: f64, bounds: ScreenBounds, edge: ScreenEdge, threshold: f64) -> bool {
    if bounds.width <= 0.0 || bounds.height <= 0.0 {
        return false;
    }
    match edge {
        ScreenEdge::Left => {
            x <= bounds.min_x() + threshold
                && y >= bounds.min_y() - threshold
                && y <= bounds.max_y() + threshold
        }
        ScreenEdge::Right => {
            x >= bounds.max_x() - threshold
                && y >= bounds.min_y() - threshold
                && y <= bounds.max_y() + threshold
        }
        ScreenEdge::Top => {
            y <= bounds.min_y() + threshold
                && x >= bounds.min_x() - threshold
                && x <= bounds.max_x() + threshold
        }
        ScreenEdge::Bottom => {
            y >= bounds.max_y() - threshold
                && x >= bounds.min_x() - threshold
                && x <= bounds.max_x() + threshold
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TransferPurpose {
    DropZone,
    ClipboardSync,
    DragRelay,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferItemDescriptor {
    pub relative_path: String,
    pub is_directory: bool,
    pub byte_size: u64,
    pub posix_permissions: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferManifest {
    #[serde(rename = "batchID")]
    pub batch_id: String,
    pub purpose: TransferPurpose,
    pub top_level_names: Vec<String>,
    pub items: Vec<TransferItemDescriptor>,
    pub total_bytes: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub enum WireMessage {
    HandshakeHello(HandshakeHello),
    PairingDecision {
        accepted: bool,
    },
    PeerEdgeConfig {
        edge_towards_peer: ScreenEdge,
    },
    EnterRemote {
        return_edge: ScreenEdge,
        normalized_pos: f64,
    },
    LeaveRemote {
        normalized_pos: f64,
    },
    HidMouseMove {
        dx: f64,
        dy: f64,
        button_mask: u8,
    },
    HidMouseButton {
        button: u8,
        is_down: bool,
        click_count: i64,
        flags: u64,
    },
    HidScroll {
        dx: f64,
        dy: f64,
        is_continuous: bool,
        flags: u64,
    },
    HidKey {
        key_code: u16,
        is_down: bool,
        is_repeat: bool,
        flags: u64,
    },
    HidFlagsChanged {
        key_code: u16,
        flags: u64,
    },
    ClipboardText(String),
    ClipboardImagePNG(Vec<u8>),
    SharedScreenshot {
        png_data: Vec<u8>,
        auto_pin: bool,
    },
    EnterRemoteMulti {
        return_edge: ScreenEdge,
        exit_edges_mask: u8,
        normalized_pos: f64,
    },
    LeaveRemoteEdge {
        exit_edge: ScreenEdge,
        normalized_pos: f64,
    },
    TransferManifest(TransferManifest),
    TransferChunk {
        batch_id: String,
        item_index: usize,
        offset: u64,
        data: Vec<u8>,
    },
    TransferItemFinish {
        batch_id: String,
        item_index: usize,
        sha256_hex: String,
    },
    TransferBatchComplete {
        batch_id: String,
    },
    TransferError {
        batch_id: String,
        message: String,
    },
    DragRelayStart {
        batch_id: String,
        top_level_names: Vec<String>,
        total_bytes: u64,
    },
    DragRelayCancel {
        batch_id: String,
    },
}

impl WireMessage {
    pub fn channel(&self) -> FrameChannel {
        match self {
            Self::HandshakeHello(_) => FrameChannel::Handshake,
            Self::TransferChunk { .. } => FrameChannel::Bulk,
            _ => FrameChannel::Control,
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type")]
enum JsonEnvelope {
    #[serde(rename = "handshakeHello")]
    HandshakeHello { hello: HandshakeHello },
    #[serde(rename = "pairingDecision")]
    PairingDecision { accepted: bool },
    #[serde(rename = "peerEdgeConfig")]
    PeerEdgeConfig {
        #[serde(rename = "edgeTowardsPeer")]
        edge_towards_peer: ScreenEdge,
    },
    #[serde(rename = "enterRemote")]
    EnterRemote {
        #[serde(rename = "returnEdge")]
        return_edge: ScreenEdge,
        #[serde(rename = "normalizedPos")]
        normalized_pos: f64,
    },
    #[serde(rename = "leaveRemote")]
    LeaveRemote {
        #[serde(rename = "normalizedPos")]
        normalized_pos: f64,
    },
    #[serde(rename = "clipboardText")]
    ClipboardText { text: String },
    #[serde(rename = "transferManifest")]
    TransferManifest { manifest: TransferManifest },
    #[serde(rename = "transferItemFinish")]
    TransferItemFinish {
        #[serde(rename = "batchID")]
        batch_id: String,
        #[serde(rename = "itemIndex")]
        item_index: usize,
        #[serde(rename = "sha256Hex")]
        sha256_hex: String,
    },
    #[serde(rename = "transferBatchComplete")]
    TransferBatchComplete {
        #[serde(rename = "batchID")]
        batch_id: String,
    },
    #[serde(rename = "transferError")]
    TransferError {
        #[serde(rename = "batchID")]
        batch_id: String,
        message: String,
    },
    #[serde(rename = "dragRelayStart")]
    DragRelayStart {
        #[serde(rename = "batchID")]
        batch_id: String,
        #[serde(rename = "topLevelNames")]
        top_level_names: Vec<String>,
        #[serde(rename = "totalBytes")]
        total_bytes: u64,
    },
    #[serde(rename = "dragRelayCancel")]
    DragRelayCancel {
        #[serde(rename = "batchID")]
        batch_id: String,
    },
}

const TAG_JSON: u8 = 0x01;
const TAG_HID_MOUSE_MOVE: u8 = 0x10;
const TAG_HID_MOUSE_BUTTON: u8 = 0x11;
const TAG_HID_SCROLL: u8 = 0x12;
const TAG_HID_KEY: u8 = 0x13;
const TAG_HID_FLAGS_CHANGED: u8 = 0x14;
const TAG_TRANSFER_CHUNK: u8 = 0x20;
const TAG_CLIPBOARD_IMAGE_PNG: u8 = 0x30;
const TAG_SHARED_SCREENSHOT: u8 = 0x31;
const TAG_ENTER_REMOTE_MULTI: u8 = 0x32;
const TAG_LEAVE_REMOTE_EDGE: u8 = 0x33;

pub fn encode_wire_message(msg: &WireMessage) -> Result<Vec<u8>, String> {
    match msg {
        WireMessage::HidMouseMove { dx, dy, button_mask } => {
            let mut out = Vec::with_capacity(18);
            out.push(TAG_HID_MOUSE_MOVE);
            out.extend_from_slice(&dx.to_bits().to_be_bytes());
            out.extend_from_slice(&dy.to_bits().to_be_bytes());
            out.push(*button_mask);
            Ok(out)
        }
        WireMessage::HidMouseButton {
            button,
            is_down,
            click_count,
            flags,
        } => {
            let mut out = Vec::with_capacity(19);
            out.push(TAG_HID_MOUSE_BUTTON);
            out.push(*button);
            out.push(if *is_down { 1 } else { 0 });
            out.extend_from_slice(&click_count.to_be_bytes());
            out.extend_from_slice(&flags.to_be_bytes());
            Ok(out)
        }
        WireMessage::HidScroll {
            dx,
            dy,
            is_continuous,
            flags,
        } => {
            let mut out = Vec::with_capacity(26);
            out.push(TAG_HID_SCROLL);
            out.extend_from_slice(&dx.to_bits().to_be_bytes());
            out.extend_from_slice(&dy.to_bits().to_be_bytes());
            out.push(if *is_continuous { 1 } else { 0 });
            out.extend_from_slice(&flags.to_be_bytes());
            Ok(out)
        }
        WireMessage::HidKey {
            key_code,
            is_down,
            is_repeat,
            flags,
        } => {
            let mut out = Vec::with_capacity(13);
            out.push(TAG_HID_KEY);
            out.extend_from_slice(&key_code.to_be_bytes());
            out.push(if *is_down { 1 } else { 0 });
            out.push(if *is_repeat { 1 } else { 0 });
            out.extend_from_slice(&flags.to_be_bytes());
            Ok(out)
        }
        WireMessage::HidFlagsChanged { key_code, flags } => {
            let mut out = Vec::with_capacity(11);
            out.push(TAG_HID_FLAGS_CHANGED);
            out.extend_from_slice(&key_code.to_be_bytes());
            out.extend_from_slice(&flags.to_be_bytes());
            Ok(out)
        }
        WireMessage::TransferChunk {
            batch_id,
            item_index,
            offset,
            data,
        } => {
            let id_bytes = batch_id.as_bytes();
            if id_bytes.len() > u16::MAX as usize {
                return Err("batchID 过长".into());
            }
            let mut out = Vec::with_capacity(1 + 2 + id_bytes.len() + 4 + 8 + 4 + data.len());
            out.push(TAG_TRANSFER_CHUNK);
            out.extend_from_slice(&(id_bytes.len() as u16).to_be_bytes());
            out.extend_from_slice(id_bytes);
            out.extend_from_slice(&(*item_index as u32).to_be_bytes());
            out.extend_from_slice(&offset.to_be_bytes());
            out.extend_from_slice(&(data.len() as u32).to_be_bytes());
            out.extend_from_slice(data);
            Ok(out)
        }
        WireMessage::ClipboardImagePNG(png_data) => {
            let mut out = Vec::with_capacity(5 + png_data.len());
            out.push(TAG_CLIPBOARD_IMAGE_PNG);
            out.extend_from_slice(&(png_data.len() as u32).to_be_bytes());
            out.extend_from_slice(png_data);
            Ok(out)
        }
        WireMessage::SharedScreenshot { png_data, auto_pin } => {
            let mut out = Vec::with_capacity(6 + png_data.len());
            out.push(TAG_SHARED_SCREENSHOT);
            out.push(if *auto_pin { 1 } else { 0 });
            out.extend_from_slice(&(png_data.len() as u32).to_be_bytes());
            out.extend_from_slice(png_data);
            Ok(out)
        }
        WireMessage::EnterRemoteMulti {
            return_edge,
            exit_edges_mask,
            normalized_pos,
        } => {
            let mut out = Vec::with_capacity(11);
            out.push(TAG_ENTER_REMOTE_MULTI);
            out.push(return_edge.to_u8());
            out.push(*exit_edges_mask);
            out.extend_from_slice(&normalized_pos.to_be_bytes());
            Ok(out)
        }
        WireMessage::LeaveRemoteEdge {
            exit_edge,
            normalized_pos,
        } => {
            let mut out = Vec::with_capacity(10);
            out.push(TAG_LEAVE_REMOTE_EDGE);
            out.push(exit_edge.to_u8());
            out.extend_from_slice(&normalized_pos.to_be_bytes());
            Ok(out)
        }
        WireMessage::HandshakeHello(hello) => encode_json(&JsonEnvelope::HandshakeHello {
            hello: hello.clone(),
        }),
        WireMessage::PairingDecision { accepted } => {
            encode_json(&JsonEnvelope::PairingDecision { accepted: *accepted })
        }
        WireMessage::PeerEdgeConfig { edge_towards_peer } => {
            encode_json(&JsonEnvelope::PeerEdgeConfig {
                edge_towards_peer: *edge_towards_peer,
            })
        }
        WireMessage::EnterRemote {
            return_edge,
            normalized_pos,
        } => encode_json(&JsonEnvelope::EnterRemote {
            return_edge: *return_edge,
            normalized_pos: *normalized_pos,
        }),
        WireMessage::LeaveRemote { normalized_pos } => encode_json(&JsonEnvelope::LeaveRemote {
            normalized_pos: *normalized_pos,
        }),
        WireMessage::ClipboardText(text) => {
            encode_json(&JsonEnvelope::ClipboardText { text: text.clone() })
        }
        WireMessage::TransferManifest(manifest) => encode_json(&JsonEnvelope::TransferManifest {
            manifest: manifest.clone(),
        }),
        WireMessage::TransferItemFinish {
            batch_id,
            item_index,
            sha256_hex,
        } => encode_json(&JsonEnvelope::TransferItemFinish {
            batch_id: batch_id.clone(),
            item_index: *item_index,
            sha256_hex: sha256_hex.clone(),
        }),
        WireMessage::TransferBatchComplete { batch_id } => {
            encode_json(&JsonEnvelope::TransferBatchComplete {
                batch_id: batch_id.clone(),
            })
        }
        WireMessage::TransferError { batch_id, message } => {
            encode_json(&JsonEnvelope::TransferError {
                batch_id: batch_id.clone(),
                message: message.clone(),
            })
        }
        WireMessage::DragRelayStart {
            batch_id,
            top_level_names,
            total_bytes,
        } => encode_json(&JsonEnvelope::DragRelayStart {
            batch_id: batch_id.clone(),
            top_level_names: top_level_names.clone(),
            total_bytes: *total_bytes,
        }),
        WireMessage::DragRelayCancel { batch_id } => encode_json(&JsonEnvelope::DragRelayCancel {
            batch_id: batch_id.clone(),
        }),
    }
}

fn encode_json(env: &JsonEnvelope) -> Result<Vec<u8>, String> {
    let json = serde_json::to_vec(env).map_err(|e| format!("JSON 编码失败: {e}"))?;
    let mut out = Vec::with_capacity(1 + json.len());
    out.push(TAG_JSON);
    out.extend_from_slice(&json);
    Ok(out)
}

pub fn decode_wire_message(data: &[u8]) -> Result<WireMessage, String> {
    let mut r = Reader::new(data);
    let tag = r.read_u8()?;
    match tag {
        TAG_JSON => {
            let env: JsonEnvelope =
                serde_json::from_slice(r.rest()).map_err(|e| format!("JSON 解码失败: {e}"))?;
            Ok(match env {
                JsonEnvelope::HandshakeHello { hello } => WireMessage::HandshakeHello(hello),
                JsonEnvelope::PairingDecision { accepted } => {
                    WireMessage::PairingDecision { accepted }
                }
                JsonEnvelope::PeerEdgeConfig { edge_towards_peer } => {
                    WireMessage::PeerEdgeConfig { edge_towards_peer }
                }
                JsonEnvelope::EnterRemote {
                    return_edge,
                    normalized_pos,
                } => WireMessage::EnterRemote {
                    return_edge,
                    normalized_pos,
                },
                JsonEnvelope::LeaveRemote { normalized_pos } => {
                    WireMessage::LeaveRemote { normalized_pos }
                }
                JsonEnvelope::ClipboardText { text } => WireMessage::ClipboardText(text),
                JsonEnvelope::TransferManifest { manifest } => {
                    WireMessage::TransferManifest(manifest)
                }
                JsonEnvelope::TransferItemFinish {
                    batch_id,
                    item_index,
                    sha256_hex,
                } => WireMessage::TransferItemFinish {
                    batch_id,
                    item_index,
                    sha256_hex,
                },
                JsonEnvelope::TransferBatchComplete { batch_id } => {
                    WireMessage::TransferBatchComplete { batch_id }
                }
                JsonEnvelope::TransferError { batch_id, message } => {
                    WireMessage::TransferError { batch_id, message }
                }
                JsonEnvelope::DragRelayStart {
                    batch_id,
                    top_level_names,
                    total_bytes,
                } => WireMessage::DragRelayStart {
                    batch_id,
                    top_level_names,
                    total_bytes,
                },
                JsonEnvelope::DragRelayCancel { batch_id } => {
                    WireMessage::DragRelayCancel { batch_id }
                }
            })
        }
        TAG_HID_MOUSE_MOVE => {
            let dx = r.read_f64()?;
            let dy = r.read_f64()?;
            let button_mask = r.read_u8()?;
            Ok(WireMessage::HidMouseMove {
                dx,
                dy,
                button_mask,
            })
        }
        TAG_HID_MOUSE_BUTTON => {
            let button = r.read_u8()?;
            let is_down = r.read_u8()? != 0;
            let click_count = r.read_i64()?;
            let flags = r.read_u64()?;
            Ok(WireMessage::HidMouseButton {
                button,
                is_down,
                click_count,
                flags,
            })
        }
        TAG_HID_SCROLL => {
            let dx = r.read_f64()?;
            let dy = r.read_f64()?;
            let is_continuous = r.read_u8()? != 0;
            let flags = r.read_u64()?;
            Ok(WireMessage::HidScroll {
                dx,
                dy,
                is_continuous,
                flags,
            })
        }
        TAG_HID_KEY => {
            let key_code = r.read_u16()?;
            let is_down = r.read_u8()? != 0;
            let is_repeat = r.read_u8()? != 0;
            let flags = r.read_u64()?;
            Ok(WireMessage::HidKey {
                key_code,
                is_down,
                is_repeat,
                flags,
            })
        }
        TAG_HID_FLAGS_CHANGED => {
            let key_code = r.read_u16()?;
            let flags = r.read_u64()?;
            Ok(WireMessage::HidFlagsChanged { key_code, flags })
        }
        TAG_TRANSFER_CHUNK => {
            let id_len = r.read_u16()? as usize;
            let id_bytes = r.read_bytes(id_len)?;
            let batch_id = String::from_utf8(id_bytes.to_vec())
                .map_err(|_| "batchID UTF-8 无效".to_string())?;
            let item_index = r.read_u32()? as usize;
            let offset = r.read_u64()?;
            let chunk_len = r.read_u32()? as usize;
            let data = r.read_bytes(chunk_len)?.to_vec();
            Ok(WireMessage::TransferChunk {
                batch_id,
                item_index,
                offset,
                data,
            })
        }
        TAG_CLIPBOARD_IMAGE_PNG => {
            let len = r.read_u32()? as usize;
            let png = r.read_bytes(len)?.to_vec();
            Ok(WireMessage::ClipboardImagePNG(png))
        }
        TAG_SHARED_SCREENSHOT => {
            let auto_pin = r.read_u8()? != 0;
            let len = r.read_u32()? as usize;
            let png_data = r.read_bytes(len)?.to_vec();
            Ok(WireMessage::SharedScreenshot { png_data, auto_pin })
        }
        TAG_ENTER_REMOTE_MULTI => {
            let code = r.read_u8()?;
            let return_edge = ScreenEdge::from_u8(code).ok_or_else(|| "非法边缘码".to_string())?;
            let exit_edges_mask = r.read_u8()?;
            let normalized_pos = r.read_f64()?;
            Ok(WireMessage::EnterRemoteMulti {
                return_edge,
                exit_edges_mask,
                normalized_pos,
            })
        }
        TAG_LEAVE_REMOTE_EDGE => {
            let code = r.read_u8()?;
            let exit_edge = ScreenEdge::from_u8(code).ok_or_else(|| "非法边缘码".to_string())?;
            let normalized_pos = r.read_f64()?;
            Ok(WireMessage::LeaveRemoteEdge {
                exit_edge,
                normalized_pos,
            })
        }
        other => Err(format!("未知协议消息标识: {other}")),
    }
}

pub const MAX_BODY_LENGTH: usize = 32 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawFrame {
    pub channel: FrameChannel,
    pub payload: Vec<u8>,
}

pub struct FrameCodec {
    buf: Vec<u8>,
}

impl FrameCodec {
    pub fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub fn pack(channel: FrameChannel, payload: &[u8]) -> Result<Vec<u8>, String> {
        let body_len = 1usize + payload.len();
        if body_len > MAX_BODY_LENGTH {
            return Err(format!("帧大小超出限制: {body_len} > {MAX_BODY_LENGTH}"));
        }
        let mut out = Vec::with_capacity(4 + body_len);
        out.extend_from_slice(&(body_len as u32).to_be_bytes());
        out.push(channel as u8);
        out.extend_from_slice(payload);
        Ok(out)
    }

    pub fn append(&mut self, data: &[u8]) -> Result<Vec<RawFrame>, String> {
        if !data.is_empty() {
            self.buf.extend_from_slice(data);
        }
        let mut frames = Vec::new();
        let mut consumed = 0usize;

        while self.buf.len().saturating_sub(consumed) >= 4 {
            let len_bytes: [u8; 4] = self.buf[consumed..consumed + 4].try_into().unwrap();
            let body_len = u32::from_be_bytes(len_bytes) as usize;
            if body_len < 1 || body_len > MAX_BODY_LENGTH {
                self.buf.clear();
                return Err(format!("非法帧长度: {body_len}"));
            }
            let total_len = 4 + body_len;
            if self.buf.len() - consumed < total_len {
                break;
            }
            let ch = FrameChannel::from_u8(self.buf[consumed + 4])?;
            let payload = self.buf[consumed + 5..consumed + total_len].to_vec();
            frames.push(RawFrame {
                channel: ch,
                payload,
            });
            consumed += total_len;
        }

        if consumed > 0 {
            self.buf.drain(0..consumed);
        }
        Ok(frames)
    }
}

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }
    fn rest(&self) -> &'a [u8] {
        &self.data[self.pos..]
    }
    fn read_bytes(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.pos + n > self.data.len() {
            return Err("协议数据帧被截断".into());
        }
        let slice = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(slice)
    }
    fn read_u8(&mut self) -> Result<u8, String> {
        Ok(self.read_bytes(1)?[0])
    }
    fn read_u16(&mut self) -> Result<u16, String> {
        Ok(u16::from_be_bytes(self.read_bytes(2)?.try_into().unwrap()))
    }
    fn read_u32(&mut self) -> Result<u32, String> {
        Ok(u32::from_be_bytes(self.read_bytes(4)?.try_into().unwrap()))
    }
    fn read_u64(&mut self) -> Result<u64, String> {
        Ok(u64::from_be_bytes(self.read_bytes(8)?.try_into().unwrap()))
    }
    fn read_i64(&mut self) -> Result<i64, String> {
        Ok(i64::from_be_bytes(self.read_bytes(8)?.try_into().unwrap()))
    }
    fn read_f64(&mut self) -> Result<f64, String> {
        Ok(f64::from_bits(self.read_u64()?))
    }
}

impl fmt::Display for ScreenEdge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.display_name())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drag_relay_wire_roundtrip() {
        let start = WireMessage::DragRelayStart {
            batch_id: "RELAY-WIN-1".into(),
            top_level_names: vec!["a.txt".into(), "dir".into()],
            total_bytes: 12345,
        };
        assert_eq!(start.channel(), FrameChannel::Control);
        let enc = encode_wire_message(&start).unwrap();
        let dec = decode_wire_message(&enc).unwrap();
        assert_eq!(dec, start);

        let cancel = WireMessage::DragRelayCancel {
            batch_id: "RELAY-WIN-1".into(),
        };
        let enc_c = encode_wire_message(&cancel).unwrap();
        let dec_c = decode_wire_message(&enc_c).unwrap();
        assert_eq!(dec_c, cancel);
    }
}
