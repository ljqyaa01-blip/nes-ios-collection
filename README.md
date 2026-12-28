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

> 当前开发版本：**v1.6.9**（Build 99），精简测试版（前 100 款）。正式版仍为 v1.6.5 / Build 81。
>
> 版本规则（主人定）：本次为 1.6.8，之后 1.6.9、1.6.10 以此类推；1.7 / 1.8 这种版号须主人发话才能用。

应用主屏显示名为「红白机合集」。100 款 NES 经典游戏的 iOS 原生封装，基于 libretro-fceumm 核心，菜单式入口，横屏虚拟手柄，点击即玩。

## 特性

- 源表共 1792 款 NES 游戏；永久排除 28 款后全量 1764 款。本版精简构建只保留前 100 款（`GAME_LIMIT=100` 默认），切回全量：`GAME_LIMIT=0 ./build.sh`
- 网格菜单，显示游戏中文名与存档状态
- 顶栏品牌区为红蓝双手柄浮动摇摆 + NES 艺术字 + 「共 N 款」动态胶囊（删除/恢复实时更新）
- 游戏库/收藏横长方形卡带一排 6 个一页两排，金属挂钩挂在洞洞板上轻微摇晃；洞洞板日间阳光斜洒灯灭、夜间灯亮扇形散光，点灯切换
- 横屏虚拟手柄：方向键、A/B、开始/选择
- 每款游戏独立电池存档，退出或切后台自动保存
- 菜单内可切换画质（像素清晰 / 平滑缩放）、声音开关、重新开始、返回列表
- 八套按键皮肤（原厂红白 / 液态玻璃 / 霓虹街机 / 马卡龙陶瓷 / 碳纤维竞速 / 樱花和风 / 黑金奢华 / 星空银河，字母烘进图），旧四套已删除
- 存档槽面板单双人自动/快速拆行显示（9 行），模式不匹配安全提示
- 设置页统一磨砂玻璃面板：主题与按键皮肤为横向滑动卡片栏（预览图+名称），设置页整体可滚动，全部选项可达可选
- 五套主题（洞洞板挂墙/木质柜子/玻璃展柜/街机游戏厅/太空舱）：灯为独立高清素材层完整露出顶部中央，logo 缩到左上角小块；去掉全屏灰罩，改各主题日夜局部光效+色彩分级，点灯约 1 秒交叉淡入切换
- 按键按下真实倾斜（v1.6.10 重做）：十字键整体 3D 倾斜约17°、摇杆杆头随手指倾斜偏移+压扁底座不动、A/B 下沉缩小；删除一切黑色遮罩/压暗/黑影罩与白罩描框，皮肤原色保留，投影为暖金光晕偏移（八套皮肤统一）
- 主题光效（v1.6.10）：木质灯与光扇同锚点同相位摆动且光源对准灯泡；街机粉蓝双光晕反相呼吸日夜加强；玻璃展柜夜间灯光加强；太空舱日间深黑+星光闪烁+地球边缘发亮、夜间星球暗淡舱内灯强光

## 仓库结构

为便于维护，源码与资源以压缩包形式存放，构建时由 `build.sh` 自动解压：

| 文件 | 说明 |
| --- | --- |
| `build.sh` | 构建脚本，自动解压并编译打包出 IPA |
| `core.zip` | libretro-fceumm 模拟器核心源码（解压为 `core/`） |
| `app.zip` | 应用层 Objective-C++ 源码与图标背景资源（解压为 `app/`） |
| `app_patch/` | 双人联机等最新源码补丁，构建时覆盖到 `app/` 之上，以此处为准 |
| `roms_part_*.zip` | 按工作簿清单映射的全库 ROM、`roms.json` 和帧图（解压为 `roms/` 与 `app/frames/`）；云编译从 Release 下载，不入仓库 |
| `roms.zip` | 本地构建兜底资源包；云编译不使用它 |
| `skins_master/` | 按键皮肤素材源文件与清单 |
| `excluded_games.txt` | 用户确认删除后永久排除的稳定游戏 ID，每行一个 ID |
| `scripts/import_full_catalog.ps1` | 从接手目录内的源表和素材库重建游戏库资源 |
| `scripts/filter_excluded_games.py` | 构建时同步剔除排除清单中的游戏、ROM 和图片 |
| `.github/workflows/build-ios.yml` | GitHub Actions 工作流，macOS runner 云编译 |

## 云编译

推送代码到 `main` 分支，或在 Actions 页面手动触发 `构建 iOS IPA` 工作流。

构建完成后在 Actions 运行详情的 Artifacts 中下载 `NESBox-v1.6.14-build90-ipa`，得到未签名的 `Tunshi2.ipa`（包名 `com.txapp.nes`）。

删除游戏时会在首次实际删除后启动两个月窗口。窗口到期后停止新增删除审计，既有记录不会清除；日志导出会包含完整删除记录。将实机日志中的稳定 ID 加入 `excluded_games.txt` 后，下一版构建会同时移除对应清单、ROM 和帧图。

## 安装

IPA 为未签名包，需要自行签名后安装（如 Sideloadly、AltStore、TrollStore 等）。签名时使用自己的 Apple ID。

## 说明

ROM 文件仅用于个人备份与研究用途，请勿用于商业传播。请支持正版游戏。

