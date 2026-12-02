#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

cd "$ROOT_DIR"

echo "==> 1. 构建跨语言联调辅助程序并运行 Swift <-> Rust 联调测试..."
swift build --product MagicKVMInteropHelper
cargo test --manifest-path windows/Cargo.toml

echo "==> 2. 交叉编译 Windows 64位免安装单文件 MagicKVM-Windows-x64.exe..."
rustup target add x86_64-pc-windows-gnu >/dev/null
cargo build --manifest-path windows/Cargo.toml --release --target x86_64-pc-windows-gnu

EXE_SRC="$ROOT_DIR/windows/target/x86_64-pc-windows-gnu/release/MagicKVM.exe"
if [[ ! -f "$EXE_SRC" ]]; then
    echo "错误：未找到 Windows 构建产物 $EXE_SRC" >&2
    exit 1
fi

mkdir -p "$ROOT_DIR/dist"
EXE_DST="$ROOT_DIR/dist/MagicKVM-Windows-x64.exe"
cp "$EXE_SRC" "$EXE_DST"

echo "==> 3. 校验 PE 可执行文件与 DLL 导入表..."
file "$EXE_DST"
if command -v x86_64-w64-mingw32-objdump >/dev/null 2>&1; then
    echo "DLL Imports:"
    x86_64-w64-mingw32-objdump -p "$EXE_DST" | grep "DLL Name:"
fi
ls -lh "$EXE_DST"

echo "✅ 打包完成：$EXE_DST"
