use crate::crypto::PeerPlatform;

// macOS CGEventFlags bitmasks
pub const MAC_FLAG_ALPHA_SHIFT: u64 = 0x0001_0000;
pub const MAC_FLAG_SHIFT: u64 = 0x0002_0000;
pub const MAC_FLAG_CONTROL: u64 = 0x0004_0000;
pub const MAC_FLAG_ALTERNATE: u64 = 0x0008_0000;
pub const MAC_FLAG_COMMAND: u64 = 0x0010_0000;

// macOS Virtual KeyCodes for modifiers
pub const MAC_VK_RETURN: u16 = 36;
pub const MAC_VK_TAB: u16 = 48;
pub const MAC_VK_SPACE: u16 = 49;
pub const MAC_VK_DELETE: u16 = 51; // Backspace
pub const MAC_VK_ESCAPE: u16 = 53;
pub const MAC_VK_RIGHT_COMMAND: u16 = 54;
pub const MAC_VK_COMMAND: u16 = 55;
pub const MAC_VK_SHIFT: u16 = 56;
pub const MAC_VK_CAPS_LOCK: u16 = 57;
pub const MAC_VK_OPTION: u16 = 58;
pub const MAC_VK_CONTROL: u16 = 59;
pub const MAC_VK_RIGHT_SHIFT: u16 = 60;
pub const MAC_VK_RIGHT_OPTION: u16 = 61;
pub const MAC_VK_RIGHT_CONTROL: u16 = 62;
pub const MAC_VK_FORWARD_DELETE: u16 = 117;

// Windows Virtual Key codes (numeric constants so keymap compiles on macOS host tests too)
pub const VK_BACK: u16 = 0x08;
pub const VK_TAB: u16 = 0x09;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_SHIFT: u16 = 0x10;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_MENU: u16 = 0x12; // Alt
pub const VK_CAPITAL: u16 = 0x14;
pub const VK_ESCAPE: u16 = 0x1B;
pub const VK_SPACE: u16 = 0x20;
pub const VK_PRIOR: u16 = 0x21; // PageUp
pub const VK_NEXT: u16 = 0x22; // PageDown
pub const VK_END: u16 = 0x23;
pub const VK_HOME: u16 = 0x24;
pub const VK_LEFT: u16 = 0x25;
pub const VK_UP: u16 = 0x26;
pub const VK_RIGHT: u16 = 0x27;
pub const VK_DOWN: u16 = 0x28;
pub const VK_INSERT: u16 = 0x2D;
pub const VK_DELETE: u16 = 0x2E;
pub const VK_LWIN: u16 = 0x5B;
pub const VK_RWIN: u16 = 0x5C;
pub const VK_APPS: u16 = 0x5D;
pub const VK_NUMPAD0: u16 = 0x60;
pub const VK_NUMPAD1: u16 = 0x61;
pub const VK_NUMPAD2: u16 = 0x62;
pub const VK_NUMPAD3: u16 = 0x63;
pub const VK_NUMPAD4: u16 = 0x64;
pub const VK_NUMPAD5: u16 = 0x65;
pub const VK_NUMPAD6: u16 = 0x66;
pub const VK_NUMPAD7: u16 = 0x67;
pub const VK_NUMPAD8: u16 = 0x68;
pub const VK_NUMPAD9: u16 = 0x69;
pub const VK_MULTIPLY: u16 = 0x6A;
pub const VK_ADD: u16 = 0x6B;
pub const VK_SUBTRACT: u16 = 0x6D;
pub const VK_DECIMAL: u16 = 0x6E;
pub const VK_DIVIDE: u16 = 0x6F;
pub const VK_F1: u16 = 0x70;
pub const VK_F2: u16 = 0x71;
pub const VK_F3: u16 = 0x72;
pub const VK_F4: u16 = 0x73;
pub const VK_F5: u16 = 0x74;
pub const VK_F6: u16 = 0x75;
pub const VK_F7: u16 = 0x76;
pub const VK_F8: u16 = 0x77;
pub const VK_F9: u16 = 0x78;
pub const VK_F10: u16 = 0x79;
pub const VK_F11: u16 = 0x7A;
pub const VK_F12: u16 = 0x7B;
pub const VK_F13: u16 = 0x7C;
pub const VK_F14: u16 = 0x7D;
pub const VK_F15: u16 = 0x7E;
pub const VK_F16: u16 = 0x7F;
pub const VK_F17: u16 = 0x80;
pub const VK_F18: u16 = 0x81;
pub const VK_F19: u16 = 0x82;
pub const VK_F20: u16 = 0x83;
pub const VK_NUMLOCK: u16 = 0x90;
pub const VK_LSHIFT: u16 = 0xA0;
pub const VK_RSHIFT: u16 = 0xA1;
pub const VK_LCONTROL: u16 = 0xA2;
pub const VK_RCONTROL: u16 = 0xA3;
pub const VK_LMENU: u16 = 0xA4;
pub const VK_RMENU: u16 = 0xA5;
pub const VK_OEM_1: u16 = 0xBA; // ;:
pub const VK_OEM_PLUS: u16 = 0xBB; // =+
pub const VK_OEM_COMMA: u16 = 0xBC; // ,<
pub const VK_OEM_MINUS: u16 = 0xBD; // -_
pub const VK_OEM_PERIOD: u16 = 0xBE; // .>
pub const VK_OEM_2: u16 = 0xBF; // /?
pub const VK_OEM_3: u16 = 0xC0; // `~
pub const VK_OEM_4: u16 = 0xDB; // [{
pub const VK_OEM_5: u16 = 0xDC; // \|
pub const VK_OEM_6: u16 = 0xDD; // ]}
pub const VK_OEM_7: u16 = 0xDE; // '"

pub fn is_modifier_mac_keycode(kc: u16) -> bool {
    matches!(
        kc,
        MAC_VK_COMMAND
            | MAC_VK_RIGHT_COMMAND
            | MAC_VK_SHIFT
            | MAC_VK_RIGHT_SHIFT
            | MAC_VK_CAPS_LOCK
            | MAC_VK_OPTION
            | MAC_VK_RIGHT_OPTION
            | MAC_VK_CONTROL
            | MAC_VK_RIGHT_CONTROL
    )
}

/// 将 Windows VK 转为线协议规范码（macOS CGKeyCode）
pub fn win_vk_to_mac_keycode(vk: u16, is_extended: bool) -> Option<u16> {
    let kc = match vk {
        0x41 => 0,  // A
        0x53 => 1,  // S
        0x44 => 2,  // D
        0x46 => 3,  // F
        0x48 => 4,  // H
        0x47 => 5,  // G
        0x5A => 6,  // Z
        0x58 => 7,  // X
        0x43 => 8,  // C
        0x56 => 9,  // V
        0x42 => 11, // B
        0x51 => 12, // Q
        0x57 => 13, // W
        0x45 => 14, // E
        0x52 => 15, // R
        0x59 => 16, // Y
        0x54 => 17, // T
        0x31 => 18, // 1
        0x32 => 19, // 2
        0x33 => 20, // 3
        0x34 => 21, // 4
        0x36 => 22, // 6
        0x35 => 23, // 5
        VK_OEM_PLUS => 24,
        0x39 => 25, // 9
        0x37 => 26, // 7
        VK_OEM_MINUS => 27,
        0x38 => 28, // 8
        0x30 => 29, // 0
        VK_OEM_6 => 30,
        0x4F => 31, // O
        0x55 => 32, // U
        VK_OEM_4 => 33,
        0x49 => 34, // I
        0x50 => 35, // P
        VK_RETURN => {
            if is_extended {
                76
            } else {
                MAC_VK_RETURN
            }
        }
        0x4C => 37, // L
        0x4A => 38, // J
        VK_OEM_7 => 39,
        0x4B => 40, // K
        VK_OEM_1 => 41,
        VK_OEM_5 => 42,
        VK_OEM_COMMA => 43,
        VK_OEM_2 => 44,
        0x4E => 45, // N
        0x4D => 46, // M
        VK_OEM_PERIOD => 47,
        VK_TAB => MAC_VK_TAB,
        VK_SPACE => MAC_VK_SPACE,
        VK_OEM_3 => 50,
        VK_BACK => MAC_VK_DELETE,
        VK_ESCAPE => MAC_VK_ESCAPE,
        VK_RWIN => MAC_VK_RIGHT_COMMAND,
        VK_LWIN => MAC_VK_COMMAND,
        VK_SHIFT | VK_LSHIFT => MAC_VK_SHIFT,
        VK_CAPITAL => MAC_VK_CAPS_LOCK,
        VK_MENU | VK_LMENU => MAC_VK_OPTION,
        VK_CONTROL | VK_LCONTROL => MAC_VK_CONTROL,
        VK_RSHIFT => MAC_VK_RIGHT_SHIFT,
        VK_RMENU => MAC_VK_RIGHT_OPTION,
        VK_RCONTROL => MAC_VK_RIGHT_CONTROL,
        VK_DECIMAL => 65,
        VK_MULTIPLY => 67,
        VK_ADD => 69,
        VK_NUMLOCK => 71,
        VK_DIVIDE => 75,
        VK_SUBTRACT => 78,
        VK_NUMPAD0 => 82,
        VK_NUMPAD1 => 83,
        VK_NUMPAD2 => 84,
        VK_NUMPAD3 => 85,
        VK_NUMPAD4 => 86,
        VK_NUMPAD5 => 87,
        VK_NUMPAD6 => 88,
        VK_NUMPAD7 => 89,
        VK_NUMPAD8 => 91,
        VK_NUMPAD9 => 92,
        VK_F5 => 96,
        VK_F6 => 97,
        VK_F7 => 98,
        VK_F3 => 99,
        VK_F8 => 100,
        VK_F9 => 101,
        VK_F11 => 103,
        VK_F13 => 105,
        VK_F16 => 106,
        VK_F14 => 107,
        VK_F10 => 109,
        VK_APPS => 110,
        VK_F12 => 111,
        VK_F15 => 113,
        VK_INSERT => 114,
        VK_HOME => 115,
        VK_PRIOR => 116,
        VK_DELETE => MAC_VK_FORWARD_DELETE,
        VK_F4 => 118,
        VK_END => 119,
        VK_F2 => 120,
        VK_NEXT => 121,
        VK_F1 => 122,
        VK_LEFT => 123,
        VK_RIGHT => 124,
        VK_DOWN => 125,
        VK_UP => 126,
        VK_F17 => 64,
        VK_F18 => 79,
        VK_F19 => 80,
        VK_F20 => 90,
        _ => return None,
    };
    Some(kc)
}

/// 将线协议规范码（macOS CGKeyCode）转为 Windows (VK, is_extended)
/// 当对端是 macOS 且开启智能快捷键映射时：Mac Command <-> Win Ctrl，Mac Control <-> Win Key
pub fn mac_keycode_to_win_vk(
    mac_kc: u16,
    remote_platform: PeerPlatform,
    smart_mapping: bool,
) -> Option<(u16, bool)> {
    let effective_kc = if remote_platform == PeerPlatform::Macos && smart_mapping {
        match mac_kc {
            MAC_VK_COMMAND => MAC_VK_CONTROL,
            MAC_VK_RIGHT_COMMAND => MAC_VK_RIGHT_CONTROL,
            MAC_VK_CONTROL => MAC_VK_COMMAND,
            MAC_VK_RIGHT_CONTROL => MAC_VK_RIGHT_COMMAND,
            other => other,
        }
    } else {
        mac_kc
    };

    let pair = match effective_kc {
        0 => (0x41, false),
        1 => (0x53, false),
        2 => (0x44, false),
        3 => (0x46, false),
        4 => (0x48, false),
        5 => (0x47, false),
        6 => (0x5A, false),
        7 => (0x58, false),
        8 => (0x43, false),
        9 => (0x56, false),
        11 => (0x42, false),
        12 => (0x51, false),
        13 => (0x57, false),
        14 => (0x45, false),
        15 => (0x52, false),
        16 => (0x59, false),
        17 => (0x54, false),
        18 => (0x31, false),
        19 => (0x32, false),
        20 => (0x33, false),
        21 => (0x34, false),
        22 => (0x36, false),
        23 => (0x35, false),
        24 => (VK_OEM_PLUS, false),
        25 => (0x39, false),
        26 => (0x37, false),
        27 => (VK_OEM_MINUS, false),
        28 => (0x38, false),
        29 => (0x30, false),
        30 => (VK_OEM_6, false),
        31 => (0x4F, false),
        32 => (0x55, false),
        33 => (VK_OEM_4, false),
        34 => (0x49, false),
        35 => (0x50, false),
        MAC_VK_RETURN => (VK_RETURN, false),
        37 => (0x4C, false),
        38 => (0x4A, false),
        39 => (VK_OEM_7, false),
        40 => (0x4B, false),
        41 => (VK_OEM_1, false),
        42 => (VK_OEM_5, false),
        43 => (VK_OEM_COMMA, false),
        44 => (VK_OEM_2, false),
        45 => (0x4E, false),
        46 => (0x4D, false),
        47 => (VK_OEM_PERIOD, false),
        MAC_VK_TAB => (VK_TAB, false),
        MAC_VK_SPACE => (VK_SPACE, false),
        50 => (VK_OEM_3, false),
        MAC_VK_DELETE => (VK_BACK, false),
        MAC_VK_ESCAPE => (VK_ESCAPE, false),
        MAC_VK_RIGHT_COMMAND => (VK_RWIN, true),
        MAC_VK_COMMAND => (VK_LWIN, true),
        MAC_VK_SHIFT => (VK_LSHIFT, false),
        MAC_VK_CAPS_LOCK => (VK_CAPITAL, false),
        MAC_VK_OPTION => (VK_LMENU, false),
        MAC_VK_CONTROL => (VK_LCONTROL, false),
        MAC_VK_RIGHT_SHIFT => (VK_RSHIFT, true),
        MAC_VK_RIGHT_OPTION => (VK_RMENU, true),
        MAC_VK_RIGHT_CONTROL => (VK_RCONTROL, true),
        64 => (VK_F17, false),
        65 => (VK_DECIMAL, false),
        67 => (VK_MULTIPLY, false),
        69 => (VK_ADD, false),
        71 => (VK_NUMLOCK, true),
        75 => (VK_DIVIDE, true),
        76 => (VK_RETURN, true),
        78 => (VK_SUBTRACT, false),
        79 => (VK_F18, false),
        80 => (VK_F19, false),
        82 => (VK_NUMPAD0, false),
        83 => (VK_NUMPAD1, false),
        84 => (VK_NUMPAD2, false),
        85 => (VK_NUMPAD3, false),
        86 => (VK_NUMPAD4, false),
        87 => (VK_NUMPAD5, false),
        88 => (VK_NUMPAD6, false),
        89 => (VK_NUMPAD7, false),
        90 => (VK_F20, false),
        91 => (VK_NUMPAD8, false),
        92 => (VK_NUMPAD9, false),
        96 => (VK_F5, false),
        97 => (VK_F6, false),
        98 => (VK_F7, false),
        99 => (VK_F3, false),
        100 => (VK_F8, false),
        101 => (VK_F9, false),
        103 => (VK_F11, false),
        105 => (VK_F13, false),
        106 => (VK_F16, false),
        107 => (VK_F14, false),
        109 => (VK_F10, false),
        110 => (VK_APPS, true),
        111 => (VK_F12, false),
        113 => (VK_F15, false),
        114 => (VK_INSERT, true),
        115 => (VK_HOME, true),
        116 => (VK_PRIOR, true),
        MAC_VK_FORWARD_DELETE => (VK_DELETE, true),
        118 => (VK_F4, false),
        119 => (VK_END, true),
        120 => (VK_F2, false),
        121 => (VK_NEXT, true),
        122 => (VK_F1, false),
        123 => (VK_LEFT, true),
        124 => (VK_RIGHT, true),
        125 => (VK_DOWN, true),
        126 => (VK_UP, true),
        _ => return None,
    };
    Some(pair)
}
