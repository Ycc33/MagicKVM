pub const IPC_FRAME_SIZE: usize = 24;
pub const IPC_MAGIC: u32 = 0x4D4B_5649; // "MKVI"
pub const IPC_VERSION: u8 = 1;

pub const PONG_FLAG_SYSTEM: u32 = 1 << 0;
pub const PONG_FLAG_SECURE_DESKTOP: u32 = 1 << 1;
pub const PONG_FLAG_SUPPORTS_STATS: u32 = 1 << 2;

pub const STATS_FLAG_WINSTA0_OK: u32 = 1 << 0;
pub const STATS_FLAG_DESK_OPEN_OK: u32 = 1 << 1;
pub const STATS_FLAG_DESK_SET_OK: u32 = 1 << 2;
pub const STATS_FLAG_IS_WINLOGON: u32 = 1 << 3;
pub const STATS_FLAG_IS_DEFAULT: u32 = 1 << 4;
pub const STATS_FLAG_UIACCESS_OK: u32 = 1 << 5;

const OP_MOUSE_ABS: u8 = 1;
const OP_MOUSE_WHEEL: u8 = 2;
const OP_KEY: u8 = 3;
const OP_PING: u8 = 4;
const OP_PONG: u8 = 5;
const OP_QUERY_STATS: u8 = 6;
const OP_STATS: u8 = 7;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputIpcFrame {
    MouseAbs {
        ax: i32,
        ay: i32,
        action_flag: u32,
    },
    MouseWheel {
        wheel_flag: u32,
        amount: u32,
    },
    Key {
        vk: u16,
        extended: bool,
        is_down: bool,
    },
    Ping {
        seq: u32,
    },
    Pong {
        status_flags: u32,
        session_id: u32,
        seq: u32,
    },
    QueryStats {
        seq: u32,
    },
    Stats {
        send_ok: u32,
        send_fail: u32,
        last_err_pack: u32,
        flags_and_recv: u32,
    },
}

impl InputIpcFrame {
    pub fn encode(&self) -> [u8; IPC_FRAME_SIZE] {
        let mut out = [0u8; IPC_FRAME_SIZE];
        out[0..4].copy_from_slice(&IPC_MAGIC.to_le_bytes());
        out[4] = IPC_VERSION;
        match *self {
            InputIpcFrame::MouseAbs {
                ax,
                ay,
                action_flag,
            } => {
                out[5] = OP_MOUSE_ABS;
                out[8..12].copy_from_slice(&ax.to_le_bytes());
                out[12..16].copy_from_slice(&ay.to_le_bytes());
                out[16..20].copy_from_slice(&action_flag.to_le_bytes());
            }
            InputIpcFrame::MouseWheel { wheel_flag, amount } => {
                out[5] = OP_MOUSE_WHEEL;
                out[8..12].copy_from_slice(&wheel_flag.to_le_bytes());
                out[12..16].copy_from_slice(&amount.to_le_bytes());
            }
            InputIpcFrame::Key {
                vk,
                extended,
                is_down,
            } => {
                out[5] = OP_KEY;
                out[6..8].copy_from_slice(&vk.to_le_bytes());
                out[8] = u8::from(extended);
                out[9] = u8::from(is_down);
            }
            InputIpcFrame::Ping { seq } => {
                out[5] = OP_PING;
                out[8..12].copy_from_slice(&seq.to_le_bytes());
            }
            InputIpcFrame::Pong {
                status_flags,
                session_id,
                seq,
            } => {
                out[5] = OP_PONG;
                out[8..12].copy_from_slice(&status_flags.to_le_bytes());
                out[12..16].copy_from_slice(&session_id.to_le_bytes());
                out[16..20].copy_from_slice(&seq.to_le_bytes());
            }
            InputIpcFrame::QueryStats { seq } => {
                out[5] = OP_QUERY_STATS;
                out[8..12].copy_from_slice(&seq.to_le_bytes());
            }
            InputIpcFrame::Stats {
                send_ok,
                send_fail,
                last_err_pack,
                flags_and_recv,
            } => {
                out[5] = OP_STATS;
                out[8..12].copy_from_slice(&send_ok.to_le_bytes());
                out[12..16].copy_from_slice(&send_fail.to_le_bytes());
                out[16..20].copy_from_slice(&last_err_pack.to_le_bytes());
                out[20..24].copy_from_slice(&flags_and_recv.to_le_bytes());
            }
        }
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, &'static str> {
        if buf.len() != IPC_FRAME_SIZE {
            return Err("invalid IPC frame size");
        }
        let magic = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]);
        if magic != IPC_MAGIC {
            return Err("invalid IPC magic");
        }
        if buf[4] != IPC_VERSION {
            return Err("unsupported IPC version");
        }
        let op = buf[5];
        match op {
            OP_MOUSE_ABS => Ok(InputIpcFrame::MouseAbs {
                ax: i32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
                ay: i32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]),
                action_flag: u32::from_le_bytes([buf[16], buf[17], buf[18], buf[19]]),
            }),
            OP_MOUSE_WHEEL => Ok(InputIpcFrame::MouseWheel {
                wheel_flag: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
                amount: u32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]),
            }),
            OP_KEY => {
                let extended = match buf[8] {
                    0 => false,
                    1 => true,
                    _ => return Err("invalid extended flag"),
                };
                let is_down = match buf[9] {
                    0 => false,
                    1 => true,
                    _ => return Err("invalid is_down flag"),
                };
                Ok(InputIpcFrame::Key {
                    vk: u16::from_le_bytes([buf[6], buf[7]]),
                    extended,
                    is_down,
                })
            }
            OP_PING => Ok(InputIpcFrame::Ping {
                seq: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
            }),
            OP_PONG => Ok(InputIpcFrame::Pong {
                status_flags: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
                session_id: u32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]),
                seq: u32::from_le_bytes([buf[16], buf[17], buf[18], buf[19]]),
            }),
            OP_QUERY_STATS => Ok(InputIpcFrame::QueryStats {
                seq: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
            }),
            OP_STATS => Ok(InputIpcFrame::Stats {
                send_ok: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
                send_fail: u32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]),
                last_err_pack: u32::from_le_bytes([buf[16], buf[17], buf[18], buf[19]]),
                flags_and_recv: u32::from_le_bytes([buf[20], buf[21], buf[22], buf[23]]),
            }),
            _ => Err("unknown IPC opcode"),
        }
    }
}

pub fn pipe_name_for_session(session_id: u32) -> String {
    format!(r"\\.\pipe\MagicKVM_InputAgent_S{session_id}")
}

pub fn stop_event_name_for_session(session_id: u32) -> String {
    format!(r"Global\MagicKVM_InputAgent_Stop_S{session_id}")
}

pub fn ready_event_name_for_session(session_id: u32) -> String {
    format!(r"Global\MagicKVM_InputAgent_Ready_S{session_id}")
}
