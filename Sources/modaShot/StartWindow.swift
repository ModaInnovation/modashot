import AppKit
import ModaDesign
import ModaUpdate
import SwiftUI

struct ProductLinks: View {
    static let website = URL(string: "https://modainnovation.com/modashot?utm_source=modashot&utm_medium=app")!
    static let repository = URL(string: "https://modainnovation.com/modashot/github")!
    static let releases = URL(string: "https://github.com/ModaInnovation/modashot/releases")!
    static let issues = URL(string: "https://github.com/ModaInnovation/modashot/issues/new")!

    var body: some View {
        HStack(spacing: 16) {
            Link(destination: Self.website) {
                Label(tr("官网"), systemImage: "globe")
            }.help(tr("访问 modaShot 官网"))
            Link(destination: Self.repository) {
                Label("GitHub", systemImage: "arrow.up.right")
            }.help(tr("查看 modaShot 开源仓库"))
        }.font(.callout).buttonStyle(.borderless).tint(Theme.accent)
    }
}

final class StartWindow: NSWindow {
    init(studio: Studio) {
        let host = NSHostingView(rootView: StartView(studio: studio, keys: studio.keys).appLocale())
        super.init(
            contentRect: CGRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "modaShot"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        backgroundColor = .white
        contentView = host
        center()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
            event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct StartView: View {
    let studio: Studio
    @ObservedObject var keys: GlobalKeys
    @ObservedObject var updates = UpdateCenter.shared

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    BrandName("Shot", size: 25)
                    ProductLinks()
                }
                Spacer()
                Button(action: studio.showSettings) {
                    Image(systemName: "gearshape").font(.title3).frame(width: 30, height: 30)
                }.buttonStyle(.plain).help(tr("设置")).keyboardShortcut(",")
            }
            VStack(spacing: 2) {
                action(.screenshot, "rectangle.dashed")
                action(.window, "macwindow")
                action(.display, "display")
                action(.scroll, ScrollAxis.down.symbol)
                action(.captureText, "text.viewfinder")
                action(.multiArea, "rectangle.stack.badge.plus")
                action(.privateShot, "lock.shield")
                Divider().padding(.vertical, 4)
                action(.gif, "livephoto")
                action(.movie, "video")
            }
            Divider()
            HStack {
                Button(tr("打开图片标注…"), systemImage: "folder", action: studio.openFile).keyboardShortcut("o")
                Spacer()
                if let version = updates.availableVersion {
                    Button(tr("更新至 %@", version), action: studio.showUpdates)
                } else {
                    Button(tr("快捷键"), systemImage: "keyboard", action: studio.showShortcuts)
                }
            }.buttonStyle(.borderless).padding(.horizontal, 6)
        }
        .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 22)
        .frame(width: 370).tint(Theme.accent).preferredColorScheme(.light)
    }

    private func action(_ shortcut: Shortcut, _ symbol: String) -> some View {
        Button {
            studio.handle(shortcut)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 17)).frame(width: 24).foregroundStyle(Theme.accent)
                Text(shortcut.title).font(.custom(ModaTheme.brandFontName, size: 15)).foregroundStyle(Theme.ink)
                Spacer()
                Text(keys.hint(shortcut)).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(height: 42).contentShape(Rectangle())
        }.buttonStyle(StartActionStyle())
    }
}

private struct StartActionStyle: ButtonStyle {
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Theme.accent.opacity(configuration.isPressed ? 0.16 : hovered ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovered = $0 }
    }
}
