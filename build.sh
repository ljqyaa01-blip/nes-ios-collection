#!/usr/bin/env bash
#
# 版本：v1.6.12 / Build 88
# 吞食天地2 - iOS 直编构建脚本
# 运行环境：macOS + Xcode Command Line Tools（GitHub Actions macos runner 亦可）
# 产物：build/Tunshi2.ipa（未签名或 ad-hoc 签名，需本地自签后安装）
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_SRC="$ROOT/app"
CORE_ROOT="$ROOT/core"
CORE_DIR="$CORE_ROOT/src"
COMM_DIR="$CORE_DIR/drivers/libretro/libretro-common"
ROM_FILE="${ROM_FILE:-$ROOT/rom/game.nes}"

APP_NAME="${APP_NAME:-Tunshi2}"
OUT_DIR="${OUT_DIR:-$ROOT/build}"
OBJ_DIR="$OUT_DIR/obj"
PAYLOAD_DIR="$OUT_DIR/Payload"
BUNDLE="$PAYLOAD_DIR/$APP_NAME.app"
MIN_IOS="${MIN_IOS:-13.0}"
ARCH="${ARCH:-arm64}"

log() { printf '\033[1;36m[构建]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[失败]\033[0m %s\n' "$*" >&2; exit 1; }

log "工程根目录: $ROOT"

# ---------- 从压缩包还原工程（仓库精简模式） ----------
if [ -f "$ROOT/core.zip" ] && [ ! -d "$CORE_ROOT" ]; then
  log "解压模拟器核心 core.zip..."
  unzip -q -o "$ROOT/core.zip" -d "$ROOT"
fi
if [ -f "$ROOT/app.zip" ] && [ ! -d "$APP_SRC" ]; then
  log "解压应用层 app.zip..."
  unzip -q -o "$ROOT/app.zip" -d "$ROOT"
fi
if [ -f "$ROOT/roms.zip" ] && [ ! -d "$ROOT/roms" ]; then
  log "解压游戏 ROM 包 roms.zip..."
  unzip -q -o "$ROOT/roms.zip" -d "$ROOT"
fi
if [ -d "$ROOT/app_patch" ]; then
  log "应用双人游戏源码补丁..."
  cp -R "$ROOT/app_patch/." "$APP_SRC/"
fi

[ -d "$APP_SRC" ] || die "找不到应用源码目录: $APP_SRC"
[ -d "$CORE_DIR" ] || die "找不到模拟器核心源码目录: $CORE_DIR"

FULL_CATALOG_CLEARED=0
for archive in "$ROOT"/roms_part_*.zip; do
  [ -f "$archive" ] || continue
  if [ "$FULL_CATALOG_CLEARED" -eq 0 ]; then
    rm -f "$ROOT"/roms/*.nes "$APP_SRC"/frames/g*.png
    FULL_CATALOG_CLEARED=1
  fi
  log "解压全量游戏资源 $(basename "$archive")..."
  unzip -q -o "$archive" -d "$ROOT"
done

if [ -f "$ROOT/excluded_games.txt" ] && [ -d "$ROOT/roms" ]; then
  command -v python3 >/dev/null 2>&1 || die "过滤永久排除游戏需要 Python 3"
  python3 "$ROOT/scripts/filter_excluded_games.py"
fi

command -v xcrun >/dev/null 2>&1 || die "未找到 xcrun，请在 macOS 且已安装 Xcode Command Line Tools 的环境运行"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos --find clang)"
CXX="$(xcrun --sdk iphoneos --find clang++)"
log "iOS SDK: $SDK"
log "目标: $ARCH-apple-ios$MIN_IOS"

COMMON=(-target "$ARCH-apple-ios$MIN_IOS" -isysroot "$SDK" -O2 -w -fno-common -DNDEBUG)
COREDEFS=(-D__LIBRETRO__ -DPATH_MAX=1024 -DFCEU_VERSION_NUMERIC=9900 -DFRONTEND_SUPPORTS_RGB888)
CORE_INC=(
  -I"$CORE_DIR/drivers/libretro"
  -I"$COMM_DIR/include"
  -I"$CORE_DIR"
  -I"$CORE_DIR/input"
  -I"$CORE_DIR/boards"
)

# ---------- 收集核心源文件 ----------
CORE_SRCS=()

add_core() {
  if [ -f "$CORE_DIR/$1" ]; then
    CORE_SRCS+=("$CORE_DIR/$1")
  fi
}

for f in \
  drivers/libretro/libretro.c \
  drivers/libretro/libretro_dipswitch.c \
  cart.c cheat.c crc32.c fceu-endian.c fceu-memory.c fceu.c \
  fds.c fds_apu.c file.c filter.c general.c input.c md5.c \
  nsf.c palette.c ppu.c sound.c state.c video.c vsuni.c \
  ines.c unif.c x6502.c
do
  add_core "$f"
done

# mapper（扩展板）与输入设备
while IFS= read -r -d '' f; do CORE_SRCS+=("$f"); done < <(find "$CORE_DIR/boards" -maxdepth 1 -name '*.c' -print0 | sort -z)
while IFS= read -r -d '' f; do CORE_SRCS+=("$f"); done < <(find "$CORE_DIR/input" -maxdepth 1 -name '*.c' -print0 | sort -z)

# libretro-common 运行时支撑
for f in \
  compat/compat_posix_string.c \
  compat/compat_snprintf.c \
  compat/compat_strcasestr.c \
  compat/compat_strl.c \
  encodings/encoding_utf.c \
  file/file_path.c \
  file/file_path_io.c \
  streams/file_stream.c \
  lists/string_list.c \
  string/stdstring.c \
  time/rtime.c \
  vfs/vfs_implementation.c
do
  if [ -f "$COMM_DIR/$f" ]; then
    CORE_SRCS+=("$COMM_DIR/$f")
  fi
done

log "核心源文件数量: ${#CORE_SRCS[@]}"

rm -rf "$OBJ_DIR"
mkdir -p "$OBJ_DIR" "$PAYLOAD_DIR"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE"

OBJS=()

idx=0
for src in "${CORE_SRCS[@]}"; do
  idx=$((idx + 1))
  obj="$OBJ_DIR/core_$(printf '%04d' "$idx").o"
  "$CC" "${COMMON[@]}" "${COREDEFS[@]}" "${CORE_INC[@]}" -std=gnu99 -c "$src" -o "$obj"
  OBJS+=("$obj")
done
log "模拟器核心编译完成: $idx 个单元"

# ---------- 编译应用层 ----------
APP_IDX=0
shopt -s nullglob
for src in "$APP_SRC"/*.mm "$APP_SRC"/*.m "$APP_SRC"/*.c; do
  APP_IDX=$((APP_IDX + 1))
  obj="$OBJ_DIR/app_$(printf '%04d' "$APP_IDX").o"
  "$CC" "${COMMON[@]}" "${COREDEFS[@]}" "${CORE_INC[@]}" \
    -I"$APP_SRC" -std=gnu++17 -fobjc-arc -fblocks -c "$src" -o "$obj"
  OBJS+=("$obj")
done
shopt -u nullglob
[ "$APP_IDX" -gt 0 ] || die "应用层没有找到任何源文件"
log "应用层编译完成: $APP_IDX 个单元"

# ---------- 链接 ----------
log "链接可执行文件..."
"$CXX" -target "$ARCH-apple-ios$MIN_IOS" -isysroot "$SDK" \
  -fobjc-arc -fblocks \
  -o "$BUNDLE/$APP_NAME" "${OBJS[@]}" \
  -framework UIKit \
  -framework Foundation \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework CoreImage \
  -framework AudioToolbox \
  -framework AVFoundation \
  -framework CoreFoundation \
  -lc++ -lz

# ---------- 组装 App 包 ----------
cp "$APP_SRC/Info.plist" "$BUNDLE/Info.plist"
printf 'APPL????' > "$BUNDLE/PkgInfo"

# ---------- 内置 ROM 与界面资源 ----------
ROMS_DIR="$ROOT/roms"
if [ -d "$ROMS_DIR" ]; then
  mkdir -p "$BUNDLE/roms"
  cp "$ROMS_DIR"/*.nes "$BUNDLE/roms"/
  if [ -f "$ROMS_DIR/roms.json" ]; then
    cp "$ROMS_DIR/roms.json" "$BUNDLE/roms/roms.json"
  fi
  ROM_COUNT=$(ls -1 "$BUNDLE/roms"/*.nes 2>/dev/null | wc -l | tr -d ' ')
  FRAME_COUNT=$(ls -1 "$APP_SRC"/frames/g*.png 2>/dev/null | wc -l | tr -d ' ')
  MANIFEST_COUNT=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1], encoding="utf-8"))["games"]))' "$ROMS_DIR/roms.json")
  [ "$ROM_COUNT" -eq "$MANIFEST_COUNT" ] || die "ROM 数量 $ROM_COUNT 与清单 $MANIFEST_COUNT 不一致"
  [ "$FRAME_COUNT" -eq "$MANIFEST_COUNT" ] || die "帧图数量 $FRAME_COUNT 与清单 $MANIFEST_COUNT 不一致"
  log "已内置 ROM: $ROM_COUNT 款"
  log "已校验 ROM、清单与帧图数量一致"
else
  log "警告: 未找到 roms 目录，App 将无法加载游戏"
fi

# 兼容旧路径：单 ROM 模式
if [ -f "$ROM_FILE" ]; then
  cp "$ROM_FILE" "$BUNDLE/game.nes"
  log "已内置单 ROM: $ROM_FILE"
fi

# 应用图标、菜单背景、卡带框架图、标签栏图标与卡面图标（批次B：tab_*；批次C：card_* 三倍率日夜两套必须进 bundle，否则弹层与勾选退回自绘/空白；批次十八：pad_* 五图标三倍率日夜两套进 bundle；批次44：panel_* / panel2_* 面板图标 9 组三倍率日夜两套进 bundle；批次三十六：settings_* 设置页图标进出日志入口；批次三十九：menu_peg* 竖屏洞洞板平铺瓦片必须进 bundle，否则竖屏退回纯底色）
for res in "$APP_SRC"/AppIcon*.png "$APP_SRC"/menu_bg*.png "$APP_SRC"/menu_peg*.png "$APP_SRC"/card_shell*.png "$APP_SRC"/tab_*.png "$APP_SRC"/card_*.png "$APP_SRC"/settings_*.png "$APP_SRC"/pad_*.png "$APP_SRC"/logo_title_ne_*.png "$APP_SRC"/logo_pad_*.png "$APP_SRC"/panel_*.png "$APP_SRC"/panel2_*.png "$APP_SRC"/skin_*.png "$APP_SRC"/sfx_*.m4a; do
  if [ -f "$res" ]; then
    cp "$res" "$BUNDLE/"
  fi
done
log "已复制图标、背景、卡带框架与菜单音效资源"

# ---------- 批次七：每款 ROM 一张 96×90 真帧画面（frames/gNNN.png）----------
if [ -d "$APP_SRC/frames" ]; then
  mkdir -p "$BUNDLE/frames"
  cp "$APP_SRC"/frames/*.png "$BUNDLE/frames"/ 2>/dev/null || true
  FRAME_COUNT=$(ls -1 "$BUNDLE/frames"/*.png 2>/dev/null | wc -l | tr -d ' ')
  log "已内置真帧画面: $FRAME_COUNT 张"
else
  log "警告: 未找到 frames 目录，所有卡片将回退到占位样式"
fi

xattr -cr "$BUNDLE" 2>/dev/null || true
rm -rf "$BUNDLE/_CodeSignature"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --timestamp=none "$BUNDLE" >/dev/null 2>&1 \
    && log "已完成 ad-hoc 签名" \
    || log "ad-hoc 签名失败，跳过（自签工具会重新签名）"
fi

# ---------- 打包 IPA ----------
log "打包 IPA..."
rm -f "$OUT_DIR/$APP_NAME.ipa"
( cd "$OUT_DIR" && zip -qr "$APP_NAME.ipa" Payload )

ls -lh "$OUT_DIR/$APP_NAME.ipa"
log "构建成功: $OUT_DIR/$APP_NAME.ipa"
