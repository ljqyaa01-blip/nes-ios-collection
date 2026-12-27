# 按键皮肤素材

v1.6.16 起八套有字版：原厂红白 / 液态玻璃 / 霓虹街机 / 马卡龙陶瓷 / 碳纤维竞速 / 樱花和风 / 黑金奢华 / 星空银河。
字母已烘进按键图居中（text_burned），代码不重复画字。旧四套（plastic/cartoon/glass/metal）已删除。
素材以 base64 文本存于 `app_patch/assets_b64/skin_<key>_<part>.png.b64`，`build.sh` 构建时解码为 `app/skin_<key>_<part>.png` 入包。清单见 `skins_manifest.json`。
