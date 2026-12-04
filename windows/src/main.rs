#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    use std::path::PathBuf;

    let mut mode: Option<String> = None;
    let mut result_file: Option<PathBuf> = None;
    let mut args = std::env::args_os().skip(1);

    while let Some(arg) = args.next() {
        let s = arg.to_string_lossy();
        match s.as_ref() {
            "--service" | "--input-agent" | "--install-service" | "--uninstall-service" => {
                mode = Some(s.into_owned());
            }
            "--result-file" => {
                if let Some(p) = args.next() {
                    result_file = Some(PathBuf::from(p));
                }
            }
            _ => {}
        }
    }

    match mode.as_deref() {
        Some("--service") => {
            std::process::exit(magic_kvm_core::win32::service::run_service_main());
        }
        Some("--input-agent") => {
            std::process::exit(magic_kvm_core::win32::service::run_input_agent_main());
        }
        Some("--install-service") => {
            std::process::exit(magic_kvm_core::win32::service::run_install_service_cli(
                result_file.as_deref(),
            ));
        }
        Some("--uninstall-service") => {
            std::process::exit(magic_kvm_core::win32::service::run_uninstall_service_cli(
                result_file.as_deref(),
            ));
        }
        _ => {
            magic_kvm_core::win32::run_app();
        }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("MagicKVM Windows 客户端请交叉编译为 x86_64-pc-windows-gnu 运行。");
}
