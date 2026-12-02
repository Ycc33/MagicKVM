#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    magic_kvm_core::win32::run_app();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("MagicKVM Windows 客户端请交叉编译为 x86_64-pc-windows-gnu 运行。");
}
