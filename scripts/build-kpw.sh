#!/usr/bin/env bash
set -euo pipefail

TARGET="armv7-unknown-linux-musleabihf"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CORE_DIR="$ROOT_DIR/core"
PLUGIN_DIR="$ROOT_DIR/casebook.koplugin"
DIST_DIR="$ROOT_DIR/dist"
BIN_SRC="$CORE_DIR/target/$TARGET/release/casebook-core"
BIN_DST="$PLUGIN_DIR/bin/casebook-core"
ZIP_OUT="$DIST_DIR/casebook.koplugin-kpw12.zip"

print_install_help() {
    cat >&2 <<'EOF'
[ERROR] 未检测到可用的 ARMv7-HF musl 交叉编译工具链，已中止构建。

请任选以下一种方式一键安装后再重新运行本脚本：

方式 1（推荐：cargo-zigbuild + zig）：
  rustup target add armv7-unknown-linux-musleabihf
  cargo install cargo-zigbuild
  # 并安装 zig（例如 Linux/macOS 可通过包管理器或官方 tarball 安装 zig）

方式 2（使用 cross + Docker/Podman）：
  cargo install cross --git https://github.com/cross-rs/cross

方式 3（使用系统 arm-linux-musleabihf-gcc）：
  rustup target add armv7-unknown-linux-musleabihf
  # 安装 musl-cross / arm-linux-musleabihf-gcc 并确保其在 PATH 中
EOF
}

ensure_rust_target() {
    if command -v rustup >/dev/null 2>&1; then
        if ! rustup target list --installed | grep -qx "$TARGET"; then
            echo "[ERROR] 缺少 Rust 编译目标：$TARGET" >&2
            echo "请先运行：rustup target add $TARGET" >&2
            exit 1
        fi
    fi
}

if ! command -v cargo >/dev/null 2>&1; then
    echo "[ERROR] 未检测到 cargo，请先安装 Rust 工具链。" >&2
    exit 1
fi

BUILD_TOOL=""
if command -v cargo-zigbuild >/dev/null 2>&1 && command -v zig >/dev/null 2>&1; then
    BUILD_TOOL="zigbuild"
elif command -v cross >/dev/null 2>&1; then
    BUILD_TOOL="cross"
elif command -v arm-linux-musleabihf-gcc >/dev/null 2>&1; then
    BUILD_TOOL="musl-gcc"
else
    print_install_help
    exit 1
fi

echo "==> 使用交叉编译工具: $BUILD_TOOL (目标: $TARGET)"

case "$BUILD_TOOL" in
    zigbuild)
        ensure_rust_target
        cargo zigbuild --manifest-path "$CORE_DIR/Cargo.toml" --release --target "$TARGET"
        ;;
    cross)
        (
            cd "$CORE_DIR"
            cross build --release --target "$TARGET"
        )
        ;;
    musl-gcc)
        ensure_rust_target
        export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_LINKER="arm-linux-musleabihf-gcc"
        export CC_armv7_unknown_linux_musleabihf="arm-linux-musleabihf-gcc"
        if command -v arm-linux-musleabihf-ar >/dev/null 2>&1; then
            export AR_armv7_unknown_linux_musleabihf="arm-linux-musleabihf-ar"
        fi
        cargo build --manifest-path "$CORE_DIR/Cargo.toml" --release --target "$TARGET"
        ;;
esac

if [ ! -f "$BIN_SRC" ]; then
    echo "[ERROR] 编译产物不存在：$BIN_SRC" >&2
    exit 1
fi

if ! command -v file >/dev/null 2>&1; then
    echo "[ERROR] 缺少 file 命令，无法校验 ARM 静态二进制架构。" >&2
    exit 1
fi

FILE_INFO="$(file "$BIN_SRC")"
echo "==> 二进制校验信息: $FILE_INFO"

if ! echo "$FILE_INFO" | grep -q "ARM" \
    || ! echo "$FILE_INFO" | grep -q "EABI5" \
    || ! echo "$FILE_INFO" | grep -Eq "statically linked|static-pie linked"; then
    echo "[ERROR] 二进制架构或链接校验失败！必须为 ARM, EABI5, statically linked。" >&2
    exit 1
fi

mkdir -p "$PLUGIN_DIR/bin" "$DIST_DIR"
cp "$BIN_SRC" "$BIN_DST"
chmod 755 "$BIN_DST"

BIN_BYTES="$(wc -c < "$BIN_DST" | tr -d ' ')"
BIN_HUMAN="$(ls -lh "$BIN_DST" | awk '{print $5}')"
echo "==> 已拷贝至: $BIN_DST ($BIN_HUMAN / ${BIN_BYTES} bytes)"

if ! command -v zip >/dev/null 2>&1; then
    echo "[ERROR] 缺少 zip 命令，无法打包 $ZIP_OUT" >&2
    exit 1
fi

rm -f "$ZIP_OUT"
(
    cd "$ROOT_DIR"
    zip -r -q "$ZIP_OUT" casebook.koplugin -x "casebook.koplugin/tests/*" "casebook.koplugin/tests" "*.DS_Store"
)

ZIP_HUMAN="$(ls -lh "$ZIP_OUT" | awk '{print $5}')"
echo "==> 打包完成: $ZIP_OUT ($ZIP_HUMAN)"
