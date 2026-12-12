#!/usr/bin/env bash
#
# 鐗堟湰锛歷1.4.4 / Build 67锛堟壒娆′笁鍗佷節锛氱珫灞忔礊娲炴澘骞抽摵鐡︾墖 menu_peg_tile 绾冲叆璧勬簮鐧藉悕鍗曪級
# 鍚為澶╁湴2 - iOS 鐩寸紪鏋勫缓鑴氭湰
# 杩愯鐜锛歮acOS + Xcode Command Line Tools锛圙itHub Actions macos runner 浜﹀彲锛?
# 浜х墿锛歜uild/Tunshi2.ipa锛堟湭绛惧悕鎴?ad-hoc 绛惧悕锛岄渶鏈湴鑷鍚庡畨瑁咃級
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

log() { printf '\033[1;36m[鏋勫缓]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[澶辫触]\033[0m %s\n' "$*" >&2; exit 1; }

log "宸ョ▼鏍圭洰褰? $ROOT"

# ---------- 浠庡帇缂╁寘杩樺師宸ョ▼锛堜粨搴撶簿绠€妯″紡锛?----------
if [ -f "$ROOT/core.zip" ] && [ ! -d "$CORE_ROOT" ]; then
  log "瑙ｅ帇妯℃嫙鍣ㄦ牳蹇?core.zip..."
  unzip -q -o "$ROOT/core.zip" -d "$ROOT"
fi
if [ -f "$ROOT/app.zip" ] && [ ! -d "$APP_SRC" ]; then
  log "瑙ｅ帇搴旂敤灞?app.zip..."
  unzip -q -o "$ROOT/app.zip" -d "$ROOT"
fi
if [ -f "$ROOT/roms.zip" ] && [ ! -d "$ROOT/roms" ]; then
  log "瑙ｅ帇娓告垙 ROM 鍖?roms.zip..."
  unzip -q -o "$ROOT/roms.zip" -d "$ROOT"
fi

[ -d "$APP_SRC" ] || die "鎵句笉鍒板簲鐢ㄦ簮鐮佺洰褰? $APP_SRC"
[ -d "$CORE_DIR" ] || die "鎵句笉鍒版ā鎷熷櫒鏍稿績婧愮爜鐩綍: $CORE_DIR"

command -v xcrun >/dev/null 2>&1 || die "鏈壘鍒?xcrun锛岃鍦?macOS 涓斿凡瀹夎 Xcode Command Line Tools 鐨勭幆澧冭繍琛?

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos --find clang)"
CXX="$(xcrun --sdk iphoneos --find clang++)"
log "iOS SDK: $SDK"
log "鐩爣: $ARCH-apple-ios$MIN_IOS"

COMMON=(-target "$ARCH-apple-ios$MIN_IOS" -isysroot "$SDK" -O2 -w -fno-common -DNDEBUG)
COREDEFS=(-D__LIBRETRO__ -DPATH_MAX=1024 -DFCEU_VERSION_NUMERIC=9900 -DFRONTEND_SUPPORTS_RGB888)
CORE_INC=(
  -I"$CORE_DIR/drivers/libretro"
  -I"$COMM_DIR/include"
  -I"$CORE_DIR"
  -I"$CORE_DIR/input"
  -I"$CORE_DIR/boards"
)

# ---------- 鏀堕泦鏍稿績婧愭枃浠?----------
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

# mapper锛堟墿灞曟澘锛変笌杈撳叆璁惧
while IFS= read -r -d '' f; do CORE_SRCS+=("$f"); done < <(find "$CORE_DIR/boards" -maxdepth 1 -name '*.c' -print0 | sort -z)
while IFS= read -r -d '' f; do CORE_SRCS+=("$f"); done < <(find "$CORE_DIR/input" -maxdepth 1 -name '*.c' -print0 | sort -z)

# libretro-common 杩愯鏃舵敮鎾?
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

log "鏍稿績婧愭枃浠舵暟閲? ${#CORE_SRCS[@]}"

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
log "妯℃嫙鍣ㄦ牳蹇冪紪璇戝畬鎴? $idx 涓崟鍏?

# ---------- 缂栬瘧搴旂敤灞?----------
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
[ "$APP_IDX" -gt 0 ] || die "搴旂敤灞傛病鏈夋壘鍒颁换浣曟簮鏂囦欢"
log "搴旂敤灞傜紪璇戝畬鎴? $APP_IDX 涓崟鍏?

# ---------- 閾炬帴 ----------
log "閾炬帴鍙墽琛屾枃浠?.."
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

# ---------- 缁勮 App 鍖?----------
cp "$APP_SRC/Info.plist" "$BUNDLE/Info.plist"
printf 'APPL????' > "$BUNDLE/PkgInfo"

# ---------- 鍐呯疆 ROM 涓庣晫闈㈣祫婧?----------
ROMS_DIR="$ROOT/roms"
if [ -d "$ROMS_DIR" ]; then
  mkdir -p "$BUNDLE/roms"
  cp "$ROMS_DIR"/*.nes "$BUNDLE/roms"/
  if [ -f "$ROMS_DIR/roms.json" ]; then
    cp "$ROMS_DIR/roms.json" "$BUNDLE/roms/roms.json"
  fi
  ROM_COUNT=$(ls -1 "$BUNDLE/roms"/*.nes 2>/dev/null | wc -l | tr -d ' ')
  log "宸插唴缃?ROM: $ROM_COUNT 娆?
else
  log "璀﹀憡: 鏈壘鍒?roms 鐩綍锛孉pp 灏嗘棤娉曞姞杞芥父鎴?
fi

# 鍏煎鏃ц矾寰勶細鍗?ROM 妯″紡
if [ -f "$ROM_FILE" ]; then
  cp "$ROM_FILE" "$BUNDLE/game.nes"
  log "宸插唴缃崟 ROM: $ROM_FILE"
fi

# 搴旂敤鍥炬爣銆佽彍鍗曡儗鏅€佸崱甯︽鏋跺浘銆佹爣绛炬爮鍥炬爣涓庡崱闈㈠浘鏍囷紙鎵规B锛歵ab_*锛涙壒娆锛歝ard_* 涓夊€嶇巼鏃ュ涓ゅ蹇呴』杩?bundle锛屽惁鍒欏脊灞備笌鍕鹃€夐€€鍥炶嚜缁?绌虹櫧锛涙壒娆″崄鍏細pad_* 浜斿浘鏍囦笁鍊嶇巼鏃ュ涓ゅ杩?bundle锛涙壒娆?4锛歱anel_* / panel2_* 闈㈡澘鍥炬爣 9 缁勪笁鍊嶇巼鏃ュ涓ゅ杩?bundle锛涙壒娆′笁鍗佸叚锛歴ettings_* 璁剧疆椤靛浘鏍囪繘鍑烘棩蹇楀叆鍙ｏ紱鎵规涓夊崄涔濓細menu_peg* 绔栧睆娲炴礊鏉垮钩閾虹摝鐗囧繀椤昏繘 bundle锛屽惁鍒欑珫灞忛€€鍥炵函搴曡壊锛?
for res in "$APP_SRC"/AppIcon*.png "$APP_SRC"/menu_bg*.png "$APP_SRC"/menu_peg*.png "$APP_SRC"/card_shell*.png "$APP_SRC"/tab_*.png "$APP_SRC"/card_*.png "$APP_SRC"/settings_*.png "$APP_SRC"/pad_*.png "$APP_SRC"/panel_*.png "$APP_SRC"/panel2_*.png "$APP_SRC"/sfx_*.m4a; do
  if [ -f "$res" ]; then
    cp "$res" "$BUNDLE/"
  fi
done
log "宸插鍒跺浘鏍囥€佽儗鏅€佸崱甯︽鏋朵笌鑿滃崟闊虫晥璧勬簮"

# ---------- 鎵规涓冿細姣忔 ROM 涓€寮?96脳90 鐪熷抚鐢婚潰锛坒rames/gNNN.png锛?---------
if [ -d "$APP_SRC/frames" ]; then
  mkdir -p "$BUNDLE/frames"
  cp "$APP_SRC"/frames/*.png "$BUNDLE/frames"/ 2>/dev/null || true
  FRAME_COUNT=$(ls -1 "$BUNDLE/frames"/*.png 2>/dev/null | wc -l | tr -d ' ')
  log "宸插唴缃湡甯х敾闈? $FRAME_COUNT 寮?
else
  log "璀﹀憡: 鏈壘鍒?frames 鐩綍锛屾墍鏈夊崱鐗囧皢鍥為€€鍒板崰浣嶆牱寮?
fi

xattr -cr "$BUNDLE" 2>/dev/null || true
rm -rf "$BUNDLE/_CodeSignature"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --timestamp=none "$BUNDLE" >/dev/null 2>&1 \
    && log "宸插畬鎴?ad-hoc 绛惧悕" \
    || log "ad-hoc 绛惧悕澶辫触锛岃烦杩囷紙鑷宸ュ叿浼氶噸鏂扮鍚嶏級"
fi

# ---------- 鎵撳寘 IPA ----------
log "鎵撳寘 IPA..."
rm -f "$OUT_DIR/$APP_NAME.ipa"
( cd "$OUT_DIR" && zip -qr "$APP_NAME.ipa" Payload )

ls -lh "$OUT_DIR/$APP_NAME.ipa"
log "鏋勫缓鎴愬姛: $OUT_DIR/$APP_NAME.ipa"
