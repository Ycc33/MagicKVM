use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let target = env::var("TARGET").unwrap_or_default();
    if target.contains("windows-gnu") {
        println!("cargo:rerun-if-changed=resources/app.rc");
        println!("cargo:rerun-if-changed=resources/AppIcon.ico");
        println!("cargo:rerun-if-changed=resources/MagicKVM.manifest");

        let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
        let res_obj = out_dir.join("app_res.o");
        let status = Command::new("x86_64-w64-mingw32-windres")
            .args(["resources/app.rc", "-O", "coff", "-o"])
            .arg(&res_obj)
            .status();

        match status {
            Ok(st) if st.success() => {
                println!("cargo:rustc-link-arg={}", res_obj.display());
            }
            Ok(st) => {
                panic!("x86_64-w64-mingw32-windres 编译资源失败，退出码: {:?}", st.code());
            }
            Err(e) => {
                panic!("无法执行 x86_64-w64-mingw32-windres 编译资源: {e}");
            }
        }
        // 静态链接运行时，确保单文件免安装运行
        println!("cargo:rustc-link-arg=-static-libgcc");
    }
}
