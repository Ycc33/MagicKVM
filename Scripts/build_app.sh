#!/usr/bin/env bash
set -euo pipefail
export COPYFILE_DISABLE=1

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> 1. 构建 Universal Binary (arm64 + x86_64)..."
swift build -c release --arch arm64 --arch x86_64

BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/MagicKVM"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "错误：未找到构建产物 $BIN_PATH" >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/dist/MagicKVM.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

echo "==> 2. 组装 .app 包结构..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/MagicKVM"
chmod +x "$MACOS_DIR/MagicKVM"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

echo "==> 3. 装配高清应用图标 AppIcon.icns..."
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
elif [[ -f "$ROOT_DIR/Resources/AppIcon.png" ]]; then
    swift "$ROOT_DIR/Scripts/generate_icons.swift" "$ROOT_DIR/Resources/AppIcon.png"
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
else
    echo "错误：未找到 Resources/AppIcon.icns 或 Resources/AppIcon.png" >&2
    exit 1
fi

echo "==> 4. 清理 AppleDouble (._*) 并进行代码签名与校验..."
dot_clean -m "$APP_DIR" 2>/dev/null || true
xattr -cr "$APP_DIR" 2>/dev/null || true

DEFAULT_CERT_SHA1="BC8ED1A600916A454CD61156524D532627C4FA56"
VALID_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"

pick_identity() {
    local pattern="$1"
    local matches
    matches="$(printf '%s\n' "$VALID_IDENTITIES" | awk -v pat="$pattern" '$0 ~ pat && $2 ~ /^[0-9A-F]{40}$/ { print $2 }' | LC_ALL=C sort || true)"
    printf '%s\n' "$matches" | sed -n '1p'
}

SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]] && printf '%s\n' "$VALID_IDENTITIES" | grep -q "$DEFAULT_CERT_SHA1"; then
    SIGN_IDENTITY="$DEFAULT_CERT_SHA1"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    for cert_pattern in '"Developer ID Application:' '"Apple Development:' '"Mac Developer:' '"MagicKVM Local Signer"'; do
        SIGN_IDENTITY="$(pick_identity "$cert_pattern")"
        if [[ -n "$SIGN_IDENTITY" ]]; then
            break
        fi
    done
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "使用固定开发者证书签名: $SIGN_IDENTITY"
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
    echo "提示：未检测到有效代码签名证书，回退为 Ad-hoc 签名（每次重编译 cdhash 会变化，可能需重新授予辅助功能/屏幕录制权限）"
    codesign --force --deep --sign - "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
codesign -dr - "$APP_DIR" 2>&1 || true
plutil -lint "$CONTENTS_DIR/Info.plist"
lipo -archs "$MACOS_DIR/MagicKVM"

echo "✅ 打包完成：$APP_DIR"
