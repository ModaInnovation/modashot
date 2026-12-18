import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComparisonImage {
    let name: String
    let size: CGSize
    let pixels: CGImage

    static func load(_ url: URL) throws -> Self {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 3072,
            kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { throw ShotError(tr("无法读取对比图片。")) }
        let rotated = (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return Self(name: url.lastPathComponent, size: CGSize(width: rotated ? height : width,
            height: rotated ? width : height), pixels: pixels)
    }
}

struct ImageComparison: View {
    let first: ComparisonImage
    let second: ComparisonImage
    @ViewState private var swapped = false
    @ViewState private var overlay = false
    @ViewState private var fraction: CGFloat = 0.5

    var body: some View {
        let left = swapped ? second : first
        let right = swapped ? first : second
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                caption(left).frame(maxWidth: .infinity, alignment: .leading)
                ToolButton(symbol: "arrow.left.arrow.right", title: tr("交换图片")) { swapped.toggle() }
                caption(right).frame(maxWidth: .infinity, alignment: .trailing)
            }
            GeometryReader { proxy in
                let width = max(left.size.width, right.size.width)
                let height = max(left.size.height, right.size.height)
                let scale = min(proxy.size.width / width, proxy.size.height / height)
                let extent = CGSize(width: width * scale, height: height * scale)
                let split = extent.width * fraction
                ZStack(alignment: .topLeading) {
                    layer(right, scale: scale, extent: extent)
                    layer(left, scale: scale, extent: extent)
                        .opacity(overlay ? fraction : 1)
                        .mask(alignment: .leading) { Rectangle().frame(width: overlay ? extent.width : split) }
                    if !overlay {
                        Rectangle().fill(.white).frame(width: 2).shadow(radius: 1).offset(x: split - 1)
                        Image(systemName: "arrow.left.and.right").font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 32).background(.white, in: Circle()).shadow(radius: 2)
                            .position(x: split, y: extent.height / 2)
                    }
                }.frame(width: extent.width, height: extent.height).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                        fraction = min(1, max(0, event.location.x / max(1, extent.width)))
                    })
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
            HStack(spacing: 14) {
                Picker(tr("对比方式"), selection: $overlay) {
                    Text(tr("滑动对比")).tag(false)
                    Text(tr("叠加对比")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Slider(value: $fraction, in: 0...1).frame(maxWidth: 280)
                    .accessibilityLabel(overlay ? tr("不透明度") : tr("分界线"))
                Text("\(Int((fraction * 100).rounded()))%").monospacedDigit().frame(width: 44)
                ToolButton(symbol: "arrow.counterclockwise", title: tr("重置")) {
                    fraction = 0.5
                    swapped = false
                }
            }
        }.padding(20).frame(minWidth: 580, minHeight: 360).background(Color(nsColor: Theme.workspace))
            .tint(Theme.accent).preferredColorScheme(.light)
    }

    private func caption(_ image: ComparisonImage) -> some View {
        HStack(spacing: 8) {
            Text(image.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Text("\(Int(image.size.width)) × \(Int(image.size.height)) px").font(.caption).foregroundStyle(.secondary)
                .fixedSize()
        }
    }
    private func layer(_ image: ComparisonImage, scale: CGFloat, extent: CGSize) -> some View {
        Image(decorative: image.pixels, scale: 1).resizable()
            .frame(width: image.size.width * scale, height: image.size.height * scale)
            .frame(width: extent.width, height: extent.height, alignment: .topLeading).background(.white)
    }
}

extension Studio {
    func chooseComparison() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.title = tr("选取两张图片")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        guard panel.urls.count == 2 else {
            error(ShotError(tr("请选择两张图片进行对比。")))
            return
        }
        compare(panel.urls)
    }

    func compare(_ urls: [URL], retaining transfers: [BatchImage] = []) {
        guard urls.count == 2 else { return }
        comparisonLoad?.cancel()
        comparisonLoad = Task {
            defer { withExtendedLifetime(transfers) {} }
            do {
                let images = try await ComparisonImage.pair(urls)
                try Task.checkCancellation()
                let view = ImageComparison(first: images.0, second: images.1)
                let host = NSHostingController(rootView: view.appLocale())
                let window = comparisonWindow ?? NSWindow(contentViewController: host)
                if comparisonWindow != nil { window.contentViewController = host }
                window.title = tr("双图对比")
                window.appearance = NSAppearance(named: .aqua)
                window.isReleasedWhenClosed = false
                window.delegate = self
                if comparisonWindow == nil {
                    window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
                    window.setContentSize(CGSize(width: 940, height: 630))
                    window.center()
                    comparisonWindow = window
                }
                presentWindow(window)
            } catch { if !Task.isCancelled { self.error(error) } }
        }
    }
}

private extension ComparisonImage {
    static func pair(_ urls: [URL]) async throws -> (Self, Self) {
        try Task.checkCancellation()
        let first = try load(urls[0])
        try Task.checkCancellation()
        return (first, try load(urls[1]))
    }
}
