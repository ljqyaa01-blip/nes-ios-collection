#!/usr/bin/env bash
#
# 版本：v1.8 正式版 / Build 105
# 版本规则（主人定）：1.6.8 之后递推 以此类推；1.7/1.8 须主人发话才能用。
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
  log "应用源码补丁..."
  cp -R "$ROOT/app_patch/." "$APP_SRC/"
fi

# v1.6.16：新素材以 base64 文本入仓（app_patch/assets_b64/*.b64），构建时解码入 app/
# 覆盖旧卡带壳/logo/底图，新增八套皮肤；同时删除旧四套皮肤与旧 logo 背面/侧壁/帧图、旧底图 PNG
rm -f "$APP_SRC"/skin_plastic_*.png "$APP_SRC"/skin_cartoon_*.png \
      "$APP_SRC"/skin_glass_*.png "$APP_SRC"/skin_metal_*.png \
      "$APP_SRC"/logo_pad_red_back*.png "$APP_SRC"/logo_pad_blue_back*.png \
      "$APP_SRC"/logo_pad_red_side*.png "$APP_SRC"/logo_pad_blue_side*.png \
      "$APP_SRC"/logo_title_ne_0*.png \
      "$APP_SRC"/menu_bg_day.png "$APP_SRC"/menu_bg_night.png \
      "$APP_SRC"/menu_bg_pegboard.png "$APP_SRC"/menu_bg.png "$APP_SRC"/menu_bg_raw.png
if [ -d "$APP_SRC/assets_b64" ]; then
  log "解码素材（皮肤/卡带壳/logo/五套主题底图/独立高清灯层 lamp_*）..."
  python3 - "$APP_SRC" <<'PYEOF'
import base64, os, sys
app = sys.argv[1]
src = os.path.join(app, 'assets_b64')
count = 0
for name in sorted(os.listdir(src)):
    if not name.endswith('.b64'):
        continue
    data = base64.b64decode(open(os.path.join(src, name), 'rb').read())
    open(os.path.join(app, name[:-4]), 'wb').write(data)
    count += 1
print(f'[构建] 已解码素材 {count} 个')
PYEOF
  rm -rf "$APP_SRC/assets_b64"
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


# v1.7.1 Build102：主人新增19款（吞食天地2系列15+最终幻想1/2/3/7）排清单最前面，封面用保留封面
if [ -f "$ROOT/extra_games.zip.b64.part1" ] && [ -f "$ROOT/extra_games.json" ]; then
  python3 - "$ROOT" <<'PYEOF2'
import base64, json, os, re, sys, zipfile, io
root=sys.argv[1]
data=base64.b64decode(b''.join(open(os.path.join(root,f'extra_games.zip.b64.part{i}'),'rb').read() for i in (1,2,3)))
z=zipfile.ZipFile(io.BytesIO(data))
def remap(fn):
    m=re.match(r'g19(0[1-9]|1[0-9])\.(nes|png)$',fn)
    return f"g30{m.group(1)}.{m.group(2)}" if m else fn
for name in z.namelist():
    if name.startswith('roms/'):
        open(os.path.join(root,'roms',remap(os.path.basename(name))),'wb').write(z.read(name))
    elif name.startswith('frames/'):
        os.makedirs(os.path.join(root,'app','frames'),exist_ok=True)
        open(os.path.join(root,'app','frames',remap(os.path.basename(name))),'wb').write(z.read(name))
extra=json.load(open(os.path.join(root,'extra_games.json'),encoding='utf-8'))['games']
extra=[{'id':'G30'+g['id'][3:],'title':g['title'],'file':remap(g['file']),'type':g['type']} for g in extra]
mp=os.path.join(root,'roms','roms.json')
manifest=json.load(open(mp,encoding='utf-8'))
ids={g['id'] for g in extra}
manifest['games']=extra+[g for g in manifest['games'] if g['id'] not in ids]
json.dump(manifest,open(mp,'w',encoding='utf-8'),ensure_ascii=False,indent=2)
print(f"[构建] 新增游戏排最前面 {len(extra)} 款")
PYEOF2
fi


# v1.8 正式版：全量导入，前100按热门重排（主人点名+网上热门系列），19款新游戏保留在热门之后、其余随后
if [ -f "$ROOT/roms/roms.json" ]; then
  python3 - "$ROOT" <<'PYEOF3'
import json, os, sys
root=sys.argv[1]; mp=os.path.join(root,'roms','roms.json')
manifest=json.load(open(mp,encoding='utf-8')); games=manifest['games']
extra=[g for g in games if g['id'].startswith('G30')]
rest=[g for g in games if not g['id'].startswith('G30')]
# 热门关键词按热度排序；同系列多款依次入选，原版优先于无敌/改版
hot_kw=['超级玛丽','超级马力欧兄弟','超级马里奥','魂斗罗','冒险岛','忍者神龟','激龟忍者','松鼠大作战','上尉密令','赤色要塞','坦克大战','俄罗斯方块','吃豆','洛克人','热血','双截龙','恶魔城','塞尔达','沙罗曼蛇','宇宙巡航机','1942','1943','1944','影子传说','马戏团','小蜜蜂','打砖块','淘金者','雪人兄弟','雪人','敲冰块','冰块','气球','大金刚','唐老鸭','米老鼠','阿拉丁','狮子王','忍者龙剑传','忍龙','影之传说','源平','月风魔','魍魉','魔界村','幽灵','龙珠','七龙珠','高达','圣斗士','北斗','机动','变形金刚','蝙蝠侠','蜘蛛侠','超人','绿巨人','忍者猫','猫','狗','兔','青蛙','越野','摩托','赛车','F1','棒球','足球','篮球','网球','高尔夫','拳击','摔角','街霸','格斗','三国志','三国','西游','封神','水浒','楚汉','成吉思汗','大航海','信长','太阁','勇者斗恶龙','最终幻想','吞食天地','重装机兵','机甲','机器人','战机','雷电','打击者','194','沙漠','海战','潜艇','坦克','装甲','兵蜂','双子','南极','企鹅','熊猫','马里奥','马力欧','玛丽']
penalty=['无敌','改版','美版','日版','欧版','汉化','不完全','测试','演示','合集','+','VS','vs']
def score(g):
    t=g.get('title','')
    for i,kw in enumerate(hot_kw):
        if kw in t:
            s=(len(hot_kw)-i)*10
            s-=sum(3 for p in penalty if p in t)
            s-=min(len(t),30)*0.1
            return s
    return -1
ranked=sorted(rest,key=score,reverse=True)
hot=[g for g in ranked if score(g)>0][:100]
hot_ids={id(g) for g in hot}
others=[g for g in rest if id(g) not in hot_ids]
manifest['games']=hot+extra+others
json.dump(manifest,open(mp,'w',encoding='utf-8'),ensure_ascii=False,indent=2)
print(f"[构建] v1.8全量 {len(manifest['games'])} 款，前100热门首款 {hot[0]['title'] if hot else ''}，新游戏 {len(extra)} 款")
for i,g in enumerate(hot[:20],1): print(f"[热门{i}] {g['title']}")
PYEOF3
fi

# v1.6.16 精简构建：默认只保留游戏库前 100 款，减小测试包体积。
# 切回全量：GAME_LIMIT=0 ./build.sh（或把下面默认值改 0），仓库 ROM 分片与全量清单未动。
GAME_LIMIT="${GAME_LIMIT:-0}"
if [ "$GAME_LIMIT" -gt 0 ] && [ -f "$ROOT/roms/roms.json" ]; then
  log "精简构建：只保留前 $GAME_LIMIT 款游戏（GAME_LIMIT=0 切回全量）..."
  python3 - "$ROOT" "$GAME_LIMIT" <<'PYEOF'
import json, os, sys
root, limit = sys.argv[1], int(sys.argv[2])
path = os.path.join(root, 'roms', 'roms.json')
data = json.load(open(path, encoding='utf-8'))
games = data['games'][:limit]
data['games'] = games
json.dump(data, open(path, 'w', encoding='utf-8'), ensure_ascii=False, indent=2)
keep_rom = {g['file'] for g in games}
keep_frame = {g['id'].lower() + '.png' for g in games}
for name in os.listdir(os.path.join(root, 'roms')):
    if name.endswith('.nes') and name not in keep_rom:
        os.remove(os.path.join(root, 'roms', name))
frames = os.path.join(root, 'app', 'frames')
if os.path.isdir(frames):
    for name in os.listdir(frames):
        if name.endswith('.png') and name not in keep_frame:
            os.remove(os.path.join(frames, name))
print(f'[构建] 精简后游戏 {len(games)} 款')
PYEOF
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
cp "$APP_SRC/series.json" "$BUNDLE/" 2>/dev/null || true
for res in "$APP_SRC"/AppIcon*.png "$APP_SRC"/menu_bg*.png "$APP_SRC"/menu_bg*.jpg "$APP_SRC"/theme_*.jpg "$APP_SRC"/lamp_*.png "$APP_SRC"/menu_peg*.png "$APP_SRC"/card_shell*.png "$APP_SRC"/tab_*.png "$APP_SRC"/card_*.png "$APP_SRC"/settings_*.png "$APP_SRC"/pad_*.png "$APP_SRC"/logo_title_ne_*.png "$APP_SRC"/logo_pad_*.png "$APP_SRC"/panel_*.png "$APP_SRC"/panel2_*.png "$APP_SRC"/skin_*.png "$APP_SRC"/decor_*.png "$APP_SRC"/sfx_*.m4a; do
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
