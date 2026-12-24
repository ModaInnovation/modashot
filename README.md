<h1 align="center">
  <img src="https://modainnovation.com/modashot/icon.png" width="80" alt=""><br>
  modaShot
</h1>

<p align="center">
  <strong>Native screenshots and screen recording for Mac</strong><br>
  Apple silicon · macOS 15 or later · Free and open source
</p>

<p align="center">
  <a href="https://modainnovation.com/modashot/download"><strong>Download for Mac</strong></a> ·
  <a href="https://modainnovation.com/modashot">Try the interactive demo</a> ·
  <a href="https://modainnovation.com/modashot#film">Watch the film (48s)</a> ·
  <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

Looking for a free, open-source **CleanShot X alternative**? See [how modaShot compares with CleanShot X](https://modainnovation.com/compare/cleanshot-alternative). It’s part of Moda, a free and open-source [Setapp alternative](https://github.com/ModaInnovation).

[![A frozen selection in modaShot with resize handles, an arrow and the inline annotation toolbar. Watch Hold That.](https://modainnovation.com/modashot/selection.webp)](https://modainnovation.com/modashot#film)

To capture a menu that disappears when you click away, open it and press <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>A</kbd> to freeze the screen. Drag around the menu and hold <kbd>Shift</kbd> as you release the mouse. Resize the selection, draw an arrow and press <kbd>⌘</kbd> <kbd>C</kbd> to copy the annotated screenshot.

[Install](#installation) · [Keyboard shortcuts](#keyboard-shortcuts) · [Build from source](#build-from-source) · [Roadmap](ROADMAP.md)

## What you can do

- **Capture up to six areas.** Choose **Capture Multiple Areas** to take several shots of the same frozen screen. Annotate each one, rearrange them and save separate files or stitch them into a row, column or numbered grid.
- **Capture beyond the screen.** Scroll up or down through a conversation, or left or right across a spreadsheet. Click a window or drag an area and start scrolling. The direction is detected as you go, the stitched image grows beside the selection, and if you go too far, modaShot tells you which way to scroll back. Undo a step, adjust the alignment one pixel at a time, or rest the pointer on the Auto-Scroll button inside the selection, which needs Accessibility access the first time. Press Esc once to discard a capture. If it has annotations or stitched content, you can restore it within 30 seconds.
- **Review a design.** Measure gaps in source pixels, magnify a detail up to 4× or sample a color. Choose **Compare Images…** to drag a divider between two versions or overlay them and adjust the opacity.
- **Copy text or pin a reference.** Read text and QR codes on your Mac. Keep a screenshot above other windows while you work, then adjust its zoom or opacity.
- **Redact before sharing.** Private Capture suggests masks for email addresses, long numbers, IP addresses and your own keywords. Check the suggestions and drag to cover anything it missed before you copy or save.
- **Record a walkthrough.** Capture an area, a window or the full screen as a GIF or MP4. Include microphone and system audio in MP4, pause between steps, trim the result and drag the clip into a conversation. You can also convert existing GIFs and MP4s.
- **File a bug report.** In the editor, open the menu next to **Save** and choose **Create Markdown Issue Report…**. Add steps, expected behavior and the actual result. Copy the Markdown or export `report.md` alongside the annotated `screenshot.png`.

## Installation

1. [Download the latest DMG](https://modainnovation.com/modashot/download), open it and drag **modaShot** to **Applications**. You can also get the DMG from [GitHub Releases](https://github.com/ModaInnovation/modashot/releases/latest).
2. Open modaShot from **Applications**. If macOS blocks the first launch, open **System Settings → Privacy & Security** and choose **Open Anyway** for modaShot.
3. On first capture, enable **modaShot** under **System Settings → Privacy & Security → Screen & System Audio Recording**. Reopen the app when prompted. Allow **Microphone** to record narration.

modaShot runs in the menu bar. Choose **Open modaShot** to return to the quick actions window. All features are available without an account or subscription.

The app checks for updates daily by default. Choose **Check for Updates** in the menu bar or **Settings → General** at any time. Follow the download in **Software Update**, then choose **Install and Relaunch**. Sparkle verifies the update signature before installation.

## Keyboard shortcuts

The default global shortcuts use <kbd>Control</kbd> + <kbd>Option</kbd>. Change them or assign shortcuts for actions such as **Capture Text** and **Capture and Pin** in **Settings → Shortcuts**.

| Shortcut | Action |
| --- | --- |
| ⌃⌥A | Select an area. Press Space to switch to window capture. |
| ⌃⌥G | Record a GIF. |
| ⌃⌥V | Record an MP4 video. |
| ⌃⌥P | Pause or resume recording. |
| ⌃⌥S | Stop recording. |

### While selecting an area

Hold <kbd>Shift</kbd> as you release the mouse to keep the selection open, or make **Keep Selection** the default in **Settings → Screenshot**.

| Key | Action |
| --- | --- |
| ⌘C / ⌘S / Return | Copy the annotated image, save it or run your default action. |
| B | Add the current frozen selection to a batch and select another area. Return finishes the batch. |
| E / Q | Copy recognized text or the contents of a QR code. |
| I | Pin the image above other windows. |
| U | Measure a distance or rectangle. Hold Shift to constrain the line horizontally or vertically. |
| G | Magnify a region at 2×, 3× or 4×. |
| D | Review the annotated image for sensitive information. |
| Z | Toggle the pixel loupe on a frozen area capture. Use C to copy HEX or ⇧C to copy RGB. |
| Arrow keys | Move the selection or selected annotation. Hold Shift for larger steps. |
| ⌥ + arrow / ⇧⌥ + arrow | Expand or shrink the corresponding edge. |

## Set up your workflow

**Screenshot.** Send a capture to the clipboard, a folder, the editor or a floating preview. Choose the preview corner, enable **Hide desktop icons during capture**, include the pointer or import your own shutter sound. Screen freezing is on by default. You can reframe a frozen area for 30 seconds after capture.

**General.** Choose English, Simplified Chinese or the system language. Turn on **Remember styles for each tool** to keep colors, stroke widths and fonts. **Reset All Tool Styles…** restores the defaults for future annotations.

**Shortcuts → Capture Plans.** Give each of three plans a name, shortcut, capture mode and destination. A plan can override the default freeze, mouse release, pointer and desktop icon settings. In Apple Shortcuts, search for **Start modaShot Capture** to launch a capture mode or a plan.

## Privacy and storage

- **Private Capture** processes the original in memory and skips history, drafts and automatic saves. Only the result you confirm is copied or saved. Text recognition and QR decoding run on your Mac.
- **Recent Captures** lets you search screenshots by text, source app or date. By default, original screenshots stay in history for the current session. Change retention in **Settings → Output**.
- **Editing Drafts** is opt-in. Keep originals and editable annotations, including reversible masks, locally for 1, 7 or 30 days. Set a storage limit in **Settings → Output**. Turning drafts off clears saved drafts.
- **Recordings** are stored locally. After an interruption, check **Recent Captures** for recoverable clips. Manage exported recordings in **Settings → Recording**.

## Build from source

modaShot uses Swift, AppKit, SwiftUI, ScreenCaptureKit, Vision and AVFoundation. Install Xcode or Command Line Tools with the macOS 26 SDK or later. Registering the Apple Shortcuts action requires full Xcode.

```bash
git clone https://github.com/ModaInnovation/modashot.git
cd modashot
./setup-signing.sh
./build.sh
```

Run `./setup-signing.sh` once to create a local signing identity. Subsequent builds need only `./build.sh`. The app and DMG go to `.build/release/` by default. Build and test scripts download Sparkle 2.11.0 on first use and verify its SHA-256 checksum.

Run `./Tests/run.sh` in a graphical Mac session for the desktop tests, or `./Tests/run.sh --ci` for the CI suite. Test output defaults to `.build/tests/`.

<details>
<summary>Signing and release workflow for maintainers</summary>

Keep the signing keychain and its unlock material local. The default directory is `~/Library/Application Support/modaShot/Signing`. To change it, set `MODASHOT_SIGNING_DIR` for both scripts. Set `MODASHOT_SIGN_IDENTITY` to use an existing identity with the hardened runtime and timestamping.

The [macOS workflow](.github/workflows/macos.yml) tests and compiles in parallel on Apple silicon, then verifies packaging with a temporary certificate. Successful pushes to `main` retain the unsigned executable for seven days.

To publish from the upstream repository, push a new `vMAJOR.MINOR.PATCH` tag on a commit that has passed CI on `main`. The release job verifies the matching build artifact or reruns tests and compilation. It increments the build number from the latest appcast and verifies the DMG and `appcast.xml` checksums before publishing the draft release.

The `macos-release` environment is restricted to release tags. It uses `MODASHOT_KEYCHAIN_BASE64`, `MODASHOT_KEYCHAIN_PASSWORD` and `SPARKLE_PRIVATE_KEY`. Independent distributions need their own update feed (`SUFeedURL`) and public key (`SUPublicEDKey`) before the first build.

</details>

## License

[Apache License 2.0](LICENSE)

Other product names are trademarks of their owners. Moda Innovation isn’t affiliated with them.
