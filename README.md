# modaShot

modaShot 是一款为 Apple 芯片 Mac 设计的原生菜单栏截图和录屏工具，使用 Swift、AppKit、SwiftUI、ScreenCaptureKit 和 Vision 构建。

## 功能

- 截取区域、窗口或全屏，重复上次选区，也可以隐藏桌面图标。
- 向右或向下滚动截图。框选内容后缓慢滚动，保留相邻画面的重叠区域，点「完成」生成长图。
- 使用画笔、箭头、文字、序号和马赛克标注，保存背景预设，或将图片置顶参考。
- 在本机识别中英文文字，并遮挡可能包含手机号、邮箱的文字行。分享前请核对识别结果。
- 录制 GIF 和 MP4，支持暂停、续录与裁剪。视频可选录制麦克风和系统声音。
- 自定义全局快捷键、截图后的操作、浮窗位置、输出倍率、文件名和原图保留时间。

## 本机构建

运行需要 Apple 芯片和 macOS 15 或更新版本。构建需要带 macOS 26 或更新 SDK 的 Xcode 或 Command Line Tools。项目使用系统框架。

```bash
git clone https://github.com/ModaInnovation/modashot.git
cd modashot
./setup-signing.sh
./build.sh
```

首次运行 `setup-signing.sh` 会创建本机专用的自签名证书和钥匙串。后续构建直接运行 `./build.sh` 即可。安装包和应用位于 `.build/release/`。打开 DMG，将 modaShot 拖入「应用程序」，启动后可从菜单栏进入设置。

签名目录默认为 `~/Library/Application Support/modaShot/Signing`，包含私钥所在的钥匙串及解锁材料，请仅保留在本机。也可以通过 `MODASHOT_SIGNING_DIR` 指定目录，两条脚本应使用同一路径。设置 `MODASHOT_SIGN_IDENTITY` 后，构建脚本会改用指定的签名身份并启用强化运行时和时间戳。

## 权限与数据

首次截图或录屏时，在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中启用 modaShot。录制旁白还需要麦克风权限。OCR 在本机运行。原图历史默认仅保留本次运行的内容，可在「设置 → 输出」中调整。

## 测试

在有图形桌面的 Mac 上运行 `./Tests/run.sh`。测试使用专用窗口验证截图、横向与纵向拼接、OCR、标注、快捷键、GIF 和视频导出。测试产物默认写入 `.build/tests/`。

## 许可证

[Apache License 2.0](LICENSE)
