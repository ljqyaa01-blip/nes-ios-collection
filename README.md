---
AIGC:
    Label: "1"
    ContentProducer: 001191440300708461136T1XGW3
    ProduceID: 6d41e7335c235020d89af46e161ec5b6_35740ae5f00111f1afe3525400ffa3eb
    ReservedCode1: 4ouGZq6kbvvFV2Z8+ql9u12CMCbmsuaH6LO3llNc42hRaEjOWODWNJskSqs5e5x9hGq1X3lB1cbWZ85qgO7iQKTsKo9jEJMTwOtJ3+ZgvJhLuja4lIQtVmuYuTynwJDg0n0lL/Y7cbiDANVGMEzfu/amfBYJSonH/mR+5Gd2ceb4qlDliJBGjJy4sbM=
    ContentPropagator: 001191440300708461136T1XGW3
    PropagateID: 6d41e7335c235020d89af46e161ec5b6_35740ae5f00111f1afe3525400ffa3eb
    ReservedCode2: 4ouGZq6kbvvFV2Z8+ql9u12CMCbmsuaH6LO3llNc42hRaEjOWODWNJskSqs5e5x9hGq1X3lB1cbWZ85qgO7iQKTsKo9jEJMTwOtJ3+ZgvJhLuja4lIQtVmuYuTynwJDg0n0lL/Y7cbiDANVGMEzfu/amfBYJSonH/mR+5Gd2ceb4qlDliJBGjJy4sbM=
---

# 红白机合集（iOS 自签版）

> 当前正式版本：**v1.6.5**（Build 81）｜[Release 页](https://github.com/ljqyaa01-blip/nes-ios-collection/releases/tag/v1.6.5)

应用主屏显示名为「红白机合集」。100 款 NES 经典游戏的 iOS 原生封装，基于 libretro-fceumm 核心，菜单式入口，横屏虚拟手柄，点击即玩。

## 特性

- 内置 100 款 NES 游戏，启动即进入游戏列表
- 网格菜单，显示游戏中文名与存档状态
- 顶栏品牌区为双手柄真 3D 盒子 + NES 艺术字：盒子绕 Y 轴持续翻转，正反面渐变交替，两侧艺术字按帧轮播
- 横屏虚拟手柄：方向键、A/B、开始/选择
- 每款游戏独立电池存档，退出或切后台自动保存
- 菜单内可切换画质（像素清晰 / 平滑缩放）、声音开关、重新开始、返回列表
- 四套按键皮肤（塑料 / 糖果 / 玻璃 / 金属手柄），十字键与摇杆两种操作布局可实时切换
- 设置页统一磨砂玻璃面板：按键皮肤、存档管理、版本信息、日志导出

## 仓库结构

为便于维护，源码与资源以压缩包形式存放，构建时由 `build.sh` 自动解压：

| 文件 | 说明 |
| --- | --- |
| `build.sh` | 构建脚本，自动解压并编译打包出 IPA |
| `core.zip` | libretro-fceumm 模拟器核心源码（解压为 `core/`） |
| `app.zip` | 应用层 Objective-C++ 源码与图标背景资源（解压为 `app/`） |
| `roms.zip` | 100 款游戏 ROM 与 `roms.json` 索引（解压为 `roms/`） |
| `.github/workflows/build-ios.yml` | GitHub Actions 工作流，macOS runner 云编译 |

## 云编译

推送代码到 `main` 分支，或在 Actions 页面手动触发 `构建 iOS IPA` 工作流。

构建完成后在 Actions 运行详情的 Artifacts 中下载 `NESBox-ipa`，得到未签名的 `Tunshi2.ipa`；正式资产按 `HongBai-v<版本号>.ipa` 命名（当前正式版为 `HongBai-v1.6.5.ipa`，包名 `com.txapp.nes`）。

## 安装

IPA 为未签名包，需要自行签名后安装（如 Sideloadly、AltStore、TrollStore 等）。签名时使用自己的 Apple ID。

## 说明

ROM 文件仅用于个人备份与研究用途，请勿用于商业传播。请支持正版游戏。

