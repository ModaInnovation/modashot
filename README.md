<div align="center">
  <img src="Resources/modaShot.png" width="84" alt="modaShot app icon" />
  <h1>modaShot</h1>
  <p>
    <strong>Free, open-source CleanShot X alternative for Apple silicon Macs</strong><br />
    Native macOS screenshots, 4-direction scrolling capture, inline annotation, screen recording, Code Mode OCR, and token-level secret redaction.
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License: Apache 2.0" /></a>
    <a href="#requirements--installation"><img src="https://img.shields.io/badge/macOS-15%2B_Apple_Silicon-black.svg" alt="macOS 15+ Apple Silicon" /></a>
    <a href="https://modainnovation.com/downloads/modashot"><img src="https://img.shields.io/badge/Download-macOS_App-2ea44f.svg" alt="Download modaShot for macOS" /></a>
  </p>
  <p>
    <a href="https://modainnovation.com/downloads/modashot"><strong>Download for Mac</strong></a> ·
    <a href="https://modainnovation.com/modashot">Product Page &amp; Demo</a> ·
    <a href="https://modainnovation.com/compare/cleanshot-alternative">CleanShot X Comparison</a> ·
    <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
  </p>
</div>

[![Frozen selection in modaShot with resize handles, an arrow annotation, and the inline toolbar](https://modainnovation.com/modashot/selection.webp)](https://modainnovation.com/modashot#film)

<p align="center">
  <a href="#why-modashot">Why modaShot</a> ·
  <a href="#key-features">Key Features</a> ·
  <a href="#comparison">Comparison</a> ·
  <a href="#keyboard-shortcuts">Shortcuts</a> ·
  <a href="#requirements--installation">Installation</a> ·
  <a href="#build-from-source--privacy">Build &amp; Privacy</a> ·
  <a href="#part-of-the-moda-innovation-suite">Moda Suite</a>
</p>

---

**modaShot** is a native Swift, AppKit, and SwiftUI screen capture and recording utility built on ScreenCaptureKit, Vision, and AVFoundation. It gives developers, designers, and technical writers a fast, local-first screenshot and screen recording workflow—with no account, no subscription, and no telemetry.

## Why modaShot

Built-in macOS screenshot tools stop at basic capture, while full-featured commercial alternatives lock everyday capture behind paid licenses or cloud accounts. modaShot focuses on the friction points developers and designers hit every day:

- **Annotate before the moment passes**: Screens freeze immediately when you trigger capture (including open menus and hover states), so you can resize, mark up inline, run OCR, sample pixels, or pin a reference without leaving the overlay.
- **Built for developer and AI coding workflows**: Copy a capture's local file path (`⌥⌘C`) straight into Claude Code, Codex, Cursor, or a terminal prompt; switch OCR to **Code Mode** to preserve indentation and columns without autocorrect mangling identifiers; auto-redact API keys, Bearer tokens, private key blocks, and `/Users/…` paths before sharing.
- **Static capture + screen recording in one native app**: Capture areas, windows, scrolling pages, or multi-shot grids alongside GIF and MP4 recordings with system audio, microphone narration, pause/resume, trimming, and crash recovery.
- **100% local, free, and Apache 2.0**: No cloud lock-in, no account, and no analytics—all OCR, QR decoding, search indexing, and redaction run strictly on your Mac.

## Key Features

### Precision Capture, Multi-Shot & Scrolling Capture

- **Area, window, and fullscreen capture**: Freeze the screen on trigger, switch between area and window capture with `Space` or `Tab`, optionally hide desktop icons, toggle window shadows and transparent backgrounds, capture with or without the pointer, or use a countdown delay.
- **30-second reframe & restore**: Reframe a frozen area capture within 30 seconds, or restore a discarded capture that had annotations or stitched content within 30 seconds.
- **Multi-area batch capture (up to 6 regions)**: Take up to six shots from a single frozen screen (`B` while selecting, or **Capture Multiple Areas**). Annotate each region independently, reorder them, save separate files, or stitch them into a vertical column, horizontal row, or numbered grid.
- **4-direction scrolling capture**: Stitch vertically (down/up) or horizontally (right/left) across long chats, docs, or spreadsheets. Watch the live stitched preview grow beside your selection, get directional guidance if you scroll past the match point, undo steps (`⌘Z`), fine-tune seams by 1 px, or hover/click the speed-controlled **Auto-Scroll** zone (requires Accessibility permission).
- **Flexible delivery & floating preview**: Send captures to the floating preview (bottom-left or bottom-right, stackable, S/M/L/100% size), clipboard, editor, or folder. Export as **PNG**, **JPEG**, or **HEIC** with custom filename templates (`{type}`, `{date}`, `{time}`, `{ms}`), optional 1× export for Retina displays, and copy as image, file, or **file path**.
- **Actual-pixel viewing & zoom up to 800%**: Set **Settings → Output → Preview size** to 100% to open screenshots at actual pixel size in both the floating preview and the editor. Pinch or `⌘`-scroll to zoom around the pointer, and scroll to pan. Opening a zoomed preview in the editor keeps its zoom and position. Turn off **Smooth Interpolation** in the zoom menu to inspect individual pixels.
- **Drag and drop** the floating preview or drag the image-and-pointer icon in the selection bar or editor toolbar. A thumbnail follows the pointer. The file includes annotations, crops, and redactions. The editor uses its current format. The selection bar, floating preview, and batch window use the default image format (PNG, JPEG, or HEIC).
  - Dragging from the selection bar immediately copies the screenshot and ends capture. You can paste it with ⌘V even if you cancel the drag.
  - The editor hides during the drag, closes on a successful drop, and returns if you cancel or the destination rejects the drop. Click the icon to copy the file.

### Inline & Editor Annotation, Design Review & Comparison

- **Full annotation suite (inline and in Editor)**: Select (`V`), Arrow (`A` — simple, filled, curved, two-way), Rectangle (`R`), Oval (`O`), Text (`T` — System, Serif, Kai, Monospace), Pen (`P`), Highlighter (`H`), Line (`L`), Numbered Callouts (`N`), Redact (`M` — Pixelate, Gaussian Blur, Solid Fill), Crop (`C`), and **Cut Out a Section** to remove a middle band.
- **Backgrounds & saved presets**: Frame screenshots with 8 built-in gradient/solid themes, adjustable padding, corner radius, drop shadow, and saveable custom presets. Per-tool style memory remembers your colors, stroke widths, and fonts across sessions.
- **Pixel measurement & magnifier**: Measure distances or rectangles in source pixels (`U`, hold `⇧` to constrain horizontally/vertically) and magnify details at 2×, 3×, or 4× (`G`) while respecting redacted masks underneath.
- **Pixel loupe & color picker**: Toggle the magnified pixel loupe (`Z`) on a frozen selection to sample raw display pixels and copy sRGB **HEX** (`C`) or **RGB** (`⇧C`).
- **Dual-image comparison**: Open **Compare Images…** to compare two screenshots side-by-side with a draggable split divider or opacity overlay, swap images, and inspect pixel dimensions.

### On-Device OCR, QR Codes & Pinned Screenshots

- **On-device Vision OCR & Code Mode**: Extract text from any selection or hovered window (`⌃⇧O` or `O`) with spatial row/column layout preservation (tab-separating wide horizontal gaps). Text language is detected automatically, with recognition priorities adjusted for the Japanese and Hungarian interfaces. Enable **OCR Code Mode** to prioritize English recognition and disable language correction so code, logs, and paths stay intact.
- **QR code reader**: Decode QR payloads directly from a selection (`Q`).
- **Pin above windows**: Keep screenshots floating above other windows across Spaces and full-screen apps (`⌃⇧P` or `P`). Zoom with scroll wheel or `+`/`-`/`0`, double-click to reset to 100%, adjust opacity, copy image or file path, save, or reopen in the Editor.

### Developer, Privacy & Automation Workflows

- **Token-level Auto-Redact Secrets & Private Capture**: Detect API keys/tokens, `Authorization: Bearer` headers, `Cookie`/`api_key`/`password`/`token` key-value pairs, multi-line `-----BEGIN ... PRIVATE KEY-----` blocks, `/Users/<name>` paths, IPv4/IPv6 addresses, emails, phone numbers, and custom keywords. **Private Capture** keeps the original strictly in memory—skipping history, drafts, and automatic saves—and only outputs the flattened result after you review and confirm masks.
- **Copy File Path (`⌥⌘C`)**: Copy the rendered screenshot's local path from the editor, floating preview, pinned window, or directly as a post-capture preset (**Copy File Path Only** / **Copy Path and Preview**) to drop screenshots straight into AI coding agents and CLI tools.
- **Markdown issue reports**: Open **Help → Create Markdown Issue Report…** from the menu bar to draft reproduction steps, expected vs. actual behavior, and environment metadata—then copy redacted Markdown, open a GitHub issue, or export a `.zip` diagnostic bundle (with an opt-in toggle to attach the current annotated `screenshot.png` when an editor window is open).
- **Capture Plans, Apple Shortcuts & deep links**: Configure 3 customizable **Capture Plans** (shortcut, scope/scroll, destination, save folder, freeze/pointer/desktop-icon overrides), automate captures via Apple Shortcuts (**Start modaShot Capture** and **Capture Text with modaShot**), or trigger actions with `modashot://` URLs (`modashot://capture?mode=area|window|display|scroll|ocr` and `modashot://annotate?path=/path/to/image.png`).

### Screen Recording (GIF & MP4)

- **Record GIF or MP4**: Capture an area, window, or full screen as GIF (`⌃⇧G`, default 12 fps) or MP4 (`⌃⇧V`, default 30 fps) with pause/resume (`⌃⇧Space`), optional microphone and system audio recording (with live level meters), cursor visibility, and click highlights.
- **Trim, convert & recover**: Preview and trim clips in-app, drag exports straight into chat or issue trackers, convert existing GIFs and MP4s back and forth, and recover interrupted or unexported local clips from **Recent Captures**.

### Local Searchable History & Opt-In Drafts

- **Recent Captures**: Search screenshots locally by on-device OCR text, filename, source app, or date range (24 h, 7 d, 30 d, or All). By default, originals stay in memory/session history for the current run only; retention (1–90 days, up to 200 captures) is configurable in **Settings → Output**.
- **Editing Drafts (opt-in)**: Optionally retain originals and editable annotations (including reversible masks) locally for 1, 7, or 30 days with a 128–1024 MB cap. Private captures are always excluded, and turning drafts off clears saved drafts.

## Comparison

| Capability | modaShot | CleanShot X | Shottr |
| :--- | :--- | :--- | :--- |
| **Price & License** | Free & open source (Apache 2.0) | Paid ($35 one-time w/ 1 yr updates, $19/yr renewal; $10/user/mo Pro; or Setapp), closed source | Freemium (free for personal use w/ reminders; $12+ one-time for commercial use), closed source |
| **Capture & Scrolling** | Area, window, fullscreen, 4-direction scroll + Auto-Scroll, 6-area multi-shot & grid stitching | Area, window, fullscreen, scrolling capture, Quick Access overlay | Area, window, fullscreen, scrolling capture |
| **Annotation & Design Tools** | Inline + editor markup, backgrounds/presets, cut-out strip, pixel ruler, 2×–4× magnifier, color loupe, dual-image compare | Full annotation editor, backgrounds, step counters, pixelate/blur | Fast annotation editor, pixel ruler, color picker, overlay compare |
| **Screen Recording (MP4 / GIF)** | Built-in GIF & MP4 (system audio + mic, pause/resume, trim, GIF ↔ MP4 conversion, crash recovery) | Built-in video & GIF (system audio, mic, webcam overlay, click/keystroke highlights, video editor) | Not included (static screenshots only) |
| **OCR & AI Dev Workflows** | On-device OCR w/ Code Mode & layout preservation, QR, Copy File Path (`⌥⌘C`), token-level secret redaction, Markdown issue report, `modashot://` & Shortcuts | On-device OCR & QR, Quick Access drag/drop, URL scheme & Apple Shortcuts | On-device OCR & QR |
| **Privacy & Cloud** | 100% local, zero telemetry, in-memory Private Capture | Local saving or optional CleanShot Cloud link sharing | Local-first, no cloud account required |
| **Platform** | macOS 15+ (Apple Silicon), native Swift / AppKit / SwiftUI | macOS 13+ (Apple Silicon & Intel) | macOS (native) |

## Keyboard Shortcuts

Default global shortcuts use <kbd>⌃</kbd> + <kbd>⇧</kbd> so they work alongside macOS system shortcuts immediately (or you can choose to take over `⌘⇧3 / 4 / 5` during onboarding, and customize every binding in **Settings → Shortcuts**). Open the built-in **Shortcut Guide** anytime from the menu bar via **Help → Help**.

| Global Shortcut | Action |
| :--- | :--- |
| `⌃⇧A` | Capture area (`Space` or `Tab` toggles window capture) |
| `⌃⇧W` / `⌃⇧F` | Capture window / Capture full screen |
| `⌃⇧L` | Scrolling capture |
| `⌃⇧O` / `⌃⇧P` | Capture text (OCR) / Capture and pin |
| `⌃⇧G` / `⌃⇧V` | Record GIF / Record MP4 video |
| `⌃⇧Space` / `⌃⇧S` | Pause or resume recording / Stop recording |

| While Selecting an Area | Action |
| :--- | :--- |
| `E` | Toggle inline annotation toolbar (`V/A/R/O/T/P/H/L/N/M/U/G`) |
| `L` / `B` | Start scrolling capture / Add frozen region to multi-area batch |
| `O` / `Q` / `P` | Recognize text (OCR) / Decode QR code / Pin above windows |
| `D` / `Z` | Review privacy redactions / Toggle pixel loupe (`C` HEX, `⇧C` RGB) |
| `⌘C` / `⌘S` / `⌥⌘C` / `↩` | Copy image / Save / Copy file path / Confirm default action |
| `⌥ + Arrows` / `⇧⌥ + Arrows` | Expand or shrink selection edges |

| In the Floating Preview or Editor | Action |
| :--- | :--- |
| `⌘1` / `⌘0` | Zoom to 100% (actual pixels) / Fit to window |

## Requirements & Installation

- **System requirements**: **macOS 15 (Sequoia) or later** on **Apple Silicon** (M1 or newer).
- **Languages**: English, Simplified Chinese, Japanese, and Hungarian (`en`, `zh-Hans`, `ja`, `hu`). Follows the system language by default; change it in **Settings → General → Language**.

### Standalone Download

1. Download the latest release from the [modaShot Download Page](https://modainnovation.com/downloads/modashot) ([direct DMG](https://modainnovation.com/modashot/download)) or [GitHub Releases](https://github.com/ModaInnovation/modashot/releases/latest).
2. Open the `.dmg` and drag **modaShot** to **Applications**.
3. Launch **modaShot** from **Applications** and follow the onboarding prompts to grant **Screen & System Audio Recording** permission.

### Install via Moda Hub

Install and update modaShot alongside all other Moda Innovation utilities with [Moda Hub](https://modainnovation.com/downloads) ([direct DMG](https://modainnovation.com/modahub/download)).

**Updates**: modaShot checks for signed updates daily via Sparkle (with system profiling disabled). Check manually anytime via **Help → Check for Updates** in the menu bar or **Settings → Updates**.

## Build from Source & Privacy

### Build Locally

Requires an **Apple Silicon Mac** with Xcode / Swift 6.0 developer tools and the **macOS 26 SDK or later** (built binaries target macOS 15+).

```bash
git clone https://github.com/ModaInnovation/modashot.git
cd modashot

# Run the CI test suite (or `bash Tests/run.sh` in a graphical Mac session)
bash Tests/run.sh --ci

# Build the release binary
swift build -c release
```

### Permissions & Privacy

- **Local-first, zero telemetry**: modaShot requires no account, sends no analytics, and disables Sparkle system profiling (`SUEnableSystemProfiling` is `false`).
- **Permissions are scoped to what you use**:
  - **Screen & System Audio Recording**: Required for screenshots, scrolling capture, and screen/system-audio recording.
  - **Microphone (optional)**: Needed only when you enable microphone narration in MP4 recordings.
  - **Accessibility (optional)**: Needed only when you use the **Auto-Scroll** helper during scrolling capture.
- **In-memory Private Capture**: Originals captured in Private Capture never touch history, drafts, or auto-save folders; only the confirmed flattened image is exported.
- **Diagnostic exports**: Diagnostic bundles exclude screenshots and OCR text by default unless you explicitly opt in when exporting.

### Contributing & License

Issues, feature proposals, and pull requests are welcome on [GitHub](https://github.com/ModaInnovation/modashot). See [ROADMAP.md](ROADMAP.md) for upcoming work.

modaShot is licensed under the [Apache License 2.0](LICENSE).

## Part of the Moda Innovation Suite

**modaShot** is part of [Moda Innovation](https://modainnovation.com) — a free, open-source suite of native Apple Silicon macOS utilities, installable individually or together via [Moda Hub](https://modainnovation.com/downloads).

| App | What it does | Links |
| :--- | :--- | :--- |
| **modaShot** | Native screenshot, 4-direction scrolling capture, annotation, OCR, GIF, and screen recording | [Website](https://modainnovation.com/modashot) · [GitHub](https://github.com/ModaInnovation/modashot) |
| **modaClean** | Developer & AI coding disk cleaner, folder size map, and related-file app uninstaller | [Website](https://modainnovation.com/modaclean) · [GitHub](https://github.com/ModaInnovation/modaclean) |
| **modaBar** | Menu bar icon manager with search, notch support, and multi-display handling | [Website](https://modainnovation.com/modabar) · [GitHub](https://github.com/ModaInnovation/modabar) |
| **modaTile** | Window manager with drag snapping, keyboard shortcuts, custom layouts, and window groups | [Website](https://modainnovation.com/modatile) · [GitHub](https://github.com/ModaInnovation/modatile) |
| **modaPaste** | Local-first clipboard manager with searchable history, pinned items, and quick paste | [Website](https://modainnovation.com/modapaste) · [GitHub](https://github.com/ModaInnovation/modapaste) |
| **modaNitor** | Mac system monitor that explains why your Mac is slow, won't sleep, or lacks power | [Website](https://modainnovation.com/modanitor) · [GitHub](https://github.com/ModaInnovation/modanitor) |

---

<sub>Other product names are trademarks of their respective owners. Moda Innovation is not affiliated with them.</sub>
