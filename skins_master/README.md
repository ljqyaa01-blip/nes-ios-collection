# 按键皮肤母版（无字版）

本目录是按键皮肤的**唯一母版源**，仓库内保留；App 包内的皮肤资源从本目录复制。

## 约定

- 本目录只放**无字版**原图。A+ / A / AB / B / B+ 五键的字符不在图里，由代码按 `skins_manifest.json` 的 `text_style` 绘制。
- 加皮肤 = 在此新建一套目录（12 张 PNG）+ 在 `skins_manifest.json` 增一条 + 同步复制到 `app/` 并加 `skin_<key>_` 前缀。
- 改皮肤 = 只改这里，再按 `skins_manifest.json` 重新导出进 `app/`。

## 部件命名（每套 12 张）

| 部件 | 画布 | 说明 |
| --- | --- | --- |
| dpad_up / dpad_left / dpad_down / dpad_right / dpad_center | 768x768 | 十字键四臂 + 中心，四张叠合对齐 |
| joy_base / joy_cap | 768x768 | 摇杆底盘与摇杆帽，同心 |
| btn_a_plus / btn_a / btn_ab / btn_b / btn_b_plus | 512x512 | 五个动作键 |

## 规格

- PNG-24 + Alpha（RGBA），单张 <=200KB，只出静止态（按下态由代码实现）
- 主体四周留 8%~12% 透明内边距
- 对齐坐标与字色表见 `skins_manifest.json`

## 入包命名

`app/skin_<key>_<part>.png`，key 取 `plastic` / `cartoon` / `glass` / `metal`。
build.sh 资源白名单按 `"$APP_SRC"/skin_*.png` 通配，新增套数无需再改白名单。

## 历史

- 2026-12-13 建立。四套（真实塑料风 / 卡通3D风 / 玻璃质感 / 金属质感）共 48 张，配 1.5.2 皮肤功能。
