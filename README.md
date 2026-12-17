# modaShot

modaShot 是一款为 Apple 芯片 Mac 设计的原生菜单栏截图和录屏工具，使用 Swift、AppKit、SwiftUI、ScreenCaptureKit 和 Vision 构建。

## 功能

- 截取区域、窗口或全屏，重复上次选区，也可以隐藏桌面图标。
- 向右或向下滚动截图。框选内容后缓慢滚动，保留相邻画面的重叠区域，点「完成」生成长图。
- 使用画笔、箭头、文字、序号和马赛克标注，保存背景预设，或将图片置顶参考。
- 在本机识别中英文文字，并遮挡可能包含手机号、邮箱的文字行。分享前请核对识别结果。
- 录制 GIF 和 MP4，支持暂停、续录与裁剪。视频可选录制麦克风和系统声音。
- 自定义全局快捷键、截图后的操作、浮窗位置、输出倍率、文件名和原图保留时间。

## 安装与更新

从 [GitHub Releases](https://github.com/ModaInnovation/modashot/releases/latest) 下载适用于 Apple 芯片的 DMG，将应用拖入「应用程序」后启动。当前提供本机自签名构建，尚未通过 Apple 公证。

手动启动会打开快速操作窗口，可直接截图、录制或打开图片标注。关闭窗口后，点菜单栏的「打开 modaShot」可再次打开。

应用默认每天检测一次新版本。菜单栏和「设置 → 通用」中的「检测更新」可随时手动触发。关闭自动检测后仍可手动检查。检测结果和下载进度显示在「通用 → 软件更新」。选择「安装并重启」后，Sparkle 会验证签名、安装并重新启动应用。

## 本机构建

运行需要 Apple 芯片和 macOS 15 或更新版本。构建需要带 macOS 26 或更新 SDK 的 Xcode 或 Command Line Tools。构建和测试脚本首次运行时会下载 Sparkle 2.11.0，并核对 SHA-256。

```bash
git clone https://github.com/ModaInnovation/modashot.git
cd modashot
./setup-signing.sh
./build.sh
```

首次运行 `setup-signing.sh` 会创建本机专用的自签名证书和钥匙串。后续构建直接运行 `./build.sh` 即可。安装包和应用位于 `.build/release/`。打开 DMG，将 modaShot 拖入「应用程序」，启动后可从菜单栏进入设置。

签名目录默认为 `~/Library/Application Support/modaShot/Signing`，包含私钥所在的钥匙串及解锁材料，请仅保留在本机。也可以通过 `MODASHOT_SIGNING_DIR` 指定目录，两条脚本应使用同一路径。设置 `MODASHOT_SIGN_IDENTITY` 后，构建脚本会改用指定的签名身份并启用强化运行时和时间戳。

## 发布更新

发布时递增 `CFBundleVersion` 和 `CFBundleShortVersionString`，构建后运行 `bash Scripts/appcast.sh`。脚本使用签名目录中的 `sparkle.ed25519`（Base64 编码的 32 字节 Ed25519 种子）对安装包和更新清单签名。将 DMG 和 `appcast.xml` 一同上传到对应的 `v版本号` GitHub 正式发布中。独立发行的分支需在首次构建前配置自己的 `SUFeedURL` 与 `SUPublicEDKey`。

## 权限与数据

首次截图或录屏时，在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中启用 modaShot。录制旁白还需要麦克风权限。OCR 在本机运行。原图历史默认仅保留本次运行的内容，可在「设置 → 输出」中调整。

## 测试

在有图形桌面的 Mac 上运行 `./Tests/run.sh`。测试使用专用窗口验证截图、横向与纵向拼接、OCR、标注、快捷键、GIF 和视频导出。测试产物默认写入 `.build/tests/`。

## 许可证

[Apache License 2.0](LICENSE)
