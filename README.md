# modaShot

modaShot 是一款为 Apple 芯片 Mac 设计的原生菜单栏截图和录屏工具，使用 Swift、AppKit、SwiftUI、ScreenCaptureKit 和 Vision 构建。

[![观看 modaShot 宣传片《Hold That.》，36 秒，720p](https://modainnovation.com/modashot/poster.jpg)](https://modainnovation.com/modashot#film)

[产品路线图](ROADMAP.md) · [产品官网](https://modainnovation.com/modashot) · [播放宣传片（36 秒，720p）](https://modainnovation.com/modashot/hold-that.mp4) · [下载最新版](https://modainnovation.com/modashot/download)

## 功能

- 截取区域、窗口或全屏，重复上次选区，也可以隐藏桌面图标。
- 普通截图默认冻结画面，可保留临时弹窗。滚动截图、倒计时和录制使用实时画面。
- 在「设置 → 截图」中选择快门、轻触、双音或系统提示音，也可以导入本地音频、调节音量和试听。导入的副本保存在本机，移除音效只删除副本。
- 上、下、左、右四方向滚动截图，支持预览、暂停、撤销和微调接缝。框选后缓慢滚动，保留相邻画面的重叠区域。
- 使用画笔、箭头、文字、序号和马赛克标注，保存背景预设，或将图片置顶参考。
- 从浮窗复制文字、二维码内容或文件路径，批量处理最近截图。可在「最近捕捉」中搜索文字、来源应用和日期。
- 从「隐私截图」进入本地遮挡核对。支持邮箱、长数字、IP 地址、常见凭据格式和自定义关键词。分享前请核对并补充遮挡。
- 录制 GIF 和 MP4，支持暂停、续录与裁剪。视频支持麦克风与系统声音、电平指示和输入切换。异常退出后，可从「最近捕捉」找回有效片段。
- 自定义全局快捷键、截图后的操作、浮窗位置、输出倍率、文件名和原图保留时间。

## 安装与更新

从 [官网](https://modainnovation.com/modashot) 下载适用于 Apple 芯片的 DMG，将应用拖入「应用程序」后启动。当前提供本机自签名构建，尚未通过 Apple 公证。

手动启动会打开快速操作窗口，可直接截图、录制或打开图片标注。关闭窗口后，点菜单栏的「打开 modaShot」可再次打开。

应用默认每天检测一次新版本。菜单栏和「设置 → 通用」中的「检测更新」可随时手动触发。关闭自动检测后仍可手动检查。检测结果和下载进度显示在「通用 → 软件更新」。选择「安装并重启」后，Sparkle 会验证签名、安装并重新启动应用。

## 本机构建

运行需要 Apple 芯片和 macOS 15 或更新版本。构建需要带 macOS 26 或更新 SDK 的 Xcode 或 Command Line Tools。构建和测试脚本首次运行时会下载 Sparkle 2.11.0，并核对 SHA-256。

在[项目仓库](https://modainnovation.com/modashot/github)的「Code」菜单复制克隆地址。克隆完成后，在仓库根目录运行以下命令。

```bash
./setup-signing.sh
./build.sh
```

首次运行 `setup-signing.sh` 会创建本机专用的自签名证书和钥匙串。后续构建直接运行 `./build.sh` 即可。安装包和应用位于 `.build/release/`。打开 DMG，将 modaShot 拖入「应用程序」，启动后可从菜单栏进入设置。

签名目录默认为 `~/Library/Application Support/modaShot/Signing`，包含私钥所在的钥匙串及解锁材料，请仅保留在本机。也可以通过 `MODASHOT_SIGNING_DIR` 指定目录，两条脚本应使用同一路径。设置 `MODASHOT_SIGN_IDENTITY` 后，构建脚本会改用指定的签名身份并启用强化运行时和时间戳。

## 发布更新

每次推送分支或提交 PR 时，GitHub Actions 在 Apple 芯片 Mac 上并行运行 `Tests/run.sh --ci` 和编译应用，再用临时证书验证打包。主分支检查通过后，工作流保留签名前的可执行文件 7 天。从已推送到 `main` 的提交创建正式版本标签，例如：

```bash
git tag v0.8.2
git push origin v0.8.2
```

标签使用递增的 `v主版本.次版本.修订号`。发版时只复用同一仓库、同一提交已通过主分支检查的程序，并核对归档的 SHA-256。产物缺失、过期或校验失败时，在当前跑机重新测试和编译。在 Actions 的 macOS 工作流中手动选择主分支运行，可以用临时证书演练这个流程。

工作流在构建目录写入标签版本号，读取最新 Release 的 `appcast.xml` 并递增构建号。签名和校验通过后，工作流将 DMG 与更新清单上传到草稿，核对两个文件的 SHA-256 后发布为最新版。上传中断时可重新运行失败任务。

仓库的 `macos-release` 环境仅允许版本标签部署。需要配置三个环境密钥：

- `MODASHOT_KEYCHAIN_BASE64` 为专用签名钥匙串的 Base64 编码。
- `MODASHOT_KEYCHAIN_PASSWORD` 为该钥匙串的解锁密码。
- `SPARKLE_PRIVATE_KEY` 为与应用内置公钥配对的 Base64 编码 Ed25519 种子。

本地手动发版时递增两个版本字段，构建后运行 `bash Scripts/appcast.sh`。独立发行的分支需在首次构建前配置自己的 `SUFeedURL` 与 `SUPublicEDKey`。

## 权限与数据

首次截图或录屏时，在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中启用 modaShot。录制旁白还需要麦克风权限。OCR 在本机运行。普通截图的原图历史默认仅保留本次运行的内容，可在「设置 → 输出」中调整。冻结区域截图可在 30 秒内重新调整范围，此功能可在「设置 → 截图」关闭。隐私截图的原图仅在内存处理，确认后才输出。录制片段存放在本机应用支持目录，可在「设置 → 录制」查看和清理已导出片段。

## 测试

在有图形桌面的 Mac 上运行 `./Tests/run.sh`。测试使用专用窗口验证截图、四向拼接、隐私遮挡、OCR、标注、快捷键、片段恢复、GIF 和视频导出。测试产物默认写入 `.build/tests/`。

## 许可证

[Apache License 2.0](LICENSE)
