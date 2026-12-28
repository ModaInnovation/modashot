# modaShot roadmap

[简体中文](ROADMAP.zh-CN.md)

The goal is fewer retakes, less switching between apps and no accidentally shared originals. We judge a feature by how many steps it takes to finish a task, whether a mistake can be undone, and what it costs in launch time and idle resources.

A checked item is implemented and has passed its checks. [GitHub Releases](https://github.com/ModaInnovation/modashot/releases) is the record of what has shipped. When picking up development, start with the unfinished items in the current milestone and update progress after reviewing the code, tests and release status.

## v0.9.0 · Everyday screenshots

Shipped in later versions. Batch dragging into real receiving apps and how clipboard managers handle files and paths still need to be verified.

- [x] Adjust the last selection. Resize it on the frozen frame and existing annotations follow the content. Only the latest frame is kept briefly in memory, and it’s released when it expires or memory runs low.
- [x] Keep editing the last screenshot with a shortcut, restoring annotations, crop and background from the current session.
- [x] Copy the latest edit of the last screenshot with a shortcut.
- [x] Copy and close. The window stays open if copying fails or a new edit is made.
- [x] Deliver a batch after several captures, with sorting, removal, batch copy and drag-out.
- [x] Copy as a file or copy the file path, for chat apps, Finder and Terminal. Each action writes to the clipboard once.
- [x] Stitch several images horizontally or vertically. Grids, automatic numbering and PDF may follow.
- [x] Remove rows or columns from the middle of a screenshot, leaving a clear omission mark.
- [x] Compress to a target file size, keeping text sharp first and checking the actual output size. Covers images, GIF and MP4.
- [x] Recognize text and read QR codes from the floating preview. Recognition runs on your Mac, and you decide whether to open a link.

### Use and acceptance

- After capturing an area of the frozen screen, choose the option to adjust the capture area from the floating preview’s More Actions menu or the editor’s recognition menu. It creates a copy from the original frame, and existing vector annotations follow the content. The frame is kept for 30 seconds by default, which you can turn off in the Screenshot settings. Repeating the last selection still captures the live screen again.
- Bind edit, copy and adjust separately for the last screenshot in the Shortcuts settings. All three are empty by default. In the editor, press ⇧⌘C to copy and close.
- Open batch processing from Recent Captures or the floating preview, then select and sort from the last 6 screenshots of the current session. Batch drag and file copy use the default image format. Copying a path uses PNG. Temporary files are kept until you quit. Original history from earlier sessions isn’t part of quick copy or batch processing.
- Removing a middle section in the editor merges the current image and its annotations into a new image, and the source stays editable. The floating preview can copy text and QR code content directly.
- When saving or exporting manually, choose a limit of 1, 2, 5, 10, 20, 50 or 100 MB. There’s no limit by default. If the file is still too large after retrying, you’re asked to raise the limit and the existing destination file is kept.

## v0.10.0 · Privacy and reliability

- [x] A separate Private Capture entry point. The original is processed only in memory and skips original history, automatic copy, automatic save and the selection cache. Nothing is output until you confirm.
- [x] Detect sensitive fields on your Mac, with custom rules, item-by-item review and opaque masks.
- [x] Local history with thumbnails, sources, dates and full-text search. The index is cleaned up with the originals.
- [x] Scrolling capture in all four directions, with live preview, undo, seam adjustment and resume. Covers chats, spreadsheets and fixed navigation bars.
- [x] Live levels for microphone and system audio, device switching and no-signal alerts.
- [x] Monitor disk space, recover usable segments after an interruption, check that exports play, and show temporary file usage with a way to clean it up.

### Use and acceptance

- Enter Private Capture from the launch window, the menu bar or a custom shortcut. Add keywords in the Screenshot settings, one per line. They’re matched literally and ignore case. Whole detected lines are masked by default. Click to toggle a mask or drag to add one. The flattened image is copied or saved only after you review it.
- Search screenshots from Recent Captures by text, file name, source app and date. OCR runs on your Mac when you enter a query, and the index is released when the window closes. Older history without source information can still be searched.
- Choose a scroll direction and keep scrolling that way, leaving some overlap between samples. Undo and pixel adjustment pause automatically. Return to an overlapping position and continue. You can resume within the current stitching session.
- The recording bar shows levels for active audio sources. Click the microphone to switch inputs. An alert appears after 8 seconds without a signal. You’re warned when less than 1 GB of disk space is left, and recording stops below 128 MB.
- After a restart, recoverable recordings are listed in Recent Captures. What can be recovered is whatever decodes from disk. An export replaces the destination file only after it passes its checks. Clean up exported and closed temporary segments from the recording cache in the Recording settings.

Shipped in later versions. Verified: pixel-accurate stitching in four directions, spreadsheet and text pages with fixed bars, private output, recovery and cleanup, and synthetic audio levels and silence alerts. Still to test: physical microphones, plugging and unplugging headphones, scrolling in third-party chat apps and long recordings.

## v0.10.1 · Performance

- [x] Reuse short-lived window information across consecutive captures and prepare the frozen frame and selection panel in parallel. Every capture takes a new frame.
- [x] Move history recovery, archiving and cleanup to the background. Saved previews count toward the storage limit and are cleaned up with the originals. Older history generates previews the first time you browse it.
- [x] Compose scrolling captures segment by segment after confirmation and release pixels along the way, keeping four-way preview, undo, seam adjustment and pixel accuracy.
- [x] Test selection dragging, arrows and pen strokes against an 8.33 ms budget on a 60 Hz display.
- [ ] Track down occasional capture launch spikes. Across 48 tests including first launch, the median was 85.7 ms and P95 was 134.2 ms. The target is under 100 ms.
- [ ] Verify actual presentation and multi-display interaction on a 120 Hz display.

## v0.10.2 · Annotate in place

- [x] Regular screenshots keep existing app windows and popovers, and the app menu appears when Settings is open.
- [x] Keep the selection open to annotate, change styles, undo, copy and save directly.

## v0.10.3 · Reliable selections

- [x] Switch between area, window, full screen, scrolling and recording and get the same area, annotations and undo history back.
- [x] Each display keeps its own draft. A misclick or cancelled drag returns to the previous selection. Esc first cancels what you’re drawing, then discards the capture. If there were annotations, you can restore it within 30 seconds.
- [x] Collapse annotation tools on narrow displays, and improve small selections and toolbar placement near screen edges.
- [x] Turn off the selection panel’s exit animation to avoid repeated window queries caused by leftover panels during consecutive captures. Cold launches and occasional long waits are still being tracked.

## v0.11.0 · Finish in the selection

- [x] Extract text, read QR codes, pin and review privacy masks in place. The floating preview can pin directly.
- [x] Magnifier, HEX and RGB color picker, and fine selection adjustment from the keyboard.
- [x] Separate shortcuts for extracting text and pinning.

See [Keyboard shortcuts](README.md#keyboard-shortcuts) for the selection’s keys. Recognition runs on your Mac when needed, and privacy review uses the current image with its annotations.

## v0.12.0 · Consecutive captures and delivery

- [x] Select several areas from one frozen screen, and adjust layout, spacing and numbering when delivering the batch.
- [x] Lightweight preview after recording, with copy, drag-out and conversion between GIF and MP4.
- [x] Optional edit drafts that persist between sessions, with limits on time and space. Private captures are kept separate.

See [What you can do](README.md#what-you-can-do). Covered: multiple selections from one frame, saving in order, stitched dimensions, draft recovery and cleanup, privacy isolation, recording preview, clipboard and file providers, trimming and converting existing files. Real multi-display setups and dragging into third-party apps still need to be verified.

## v0.13.0 · Professional tools

- [x] Measure gaps and dimensions, magnify a detail, and compare two images with a slider or overlay.
- [x] Custom capture presets, macOS Shortcuts and on-demand Markdown issue reports.

See [What you can do](README.md#what-you-can-do). Verified: pixel measurement, annotation undo, combined magnification and masking, loading and releasing two images, saved presets, Shortcuts action mapping and report attachments. Indexing and running system Shortcuts after a new install, and actual 120 Hz presentation, still need to be verified on real hardware.

## v1.0.0 · Recording and release quality

- [ ] Record measured baselines for idle CPU, memory, energy use, long recordings and recovery after interruptions.

## Under consideration

Based on user feedback, we’ll evaluate pixel differences, multi-image canvases, project files, updating images in documents, AI-assisted reports, automatic framing and brand presets. Recording improvements include automatic zoom, cursor smoothing, keystroke display and local captions. Retroactive capture needs its privacy, energy and memory costs verified first, and would be opt-in.

## Product constraints

Use Apple silicon and native macOS frameworks. English and Chinese follow the system and can be switched manually. Process locally by default and start expensive work only when needed. Keep system focus, show actions in context and limit permanent buttons. Hiding desktop icons is up to the user, and annotation styles can be remembered and reset. Stay compatible with existing settings and shortcuts.

To recheck, run `./Tests/run.sh --ci`, then `./Tests/run.sh` on a Mac with a graphical session. Cover English and Chinese, Retina, repeated actions, cancellation, retries after failure and privacy boundaries.
