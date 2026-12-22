import AppKit
import ScreenCaptureKit
import Testing
@testable import modaShot

// 实机性能基准，只在设置 MODASHOT_PERF 时运行。外部进程负责滚动页面，并用目录里的标记文件划分阶段。
@Suite("Scroll performance") struct ScrollPerfTests {
    // 每 20 毫秒采样一次内存占用，记录各阶段峰值。
    private final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var top = 0
        private var stopped = false
        init() {
            Thread.detachNewThread { [self] in
                while !lock.withLock({ stopped }) {
                    let now = ScrollPerfTests.usage().now
                    lock.withLock { top = max(top, now) }
                    usleep(20000)
                }
            }
        }
        func take() -> Int { lock.withLock { defer { top = 0 }; return top } }
        func stop() { lock.withLock { stopped = true } }
    }
    // CPU 时间受降频和核心类型影响，指令数和能耗更适合前后对比。
    private static func usage() -> (cpu: Double, now: Int, instructions: Double, energy: Double, written: Double, resident: Int) {
        var r = rusage_info_v6()
        _ = withUnsafeMutablePointer(to: &r) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
        }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return (Double(r.ri_user_time + r.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9, Int(r.ri_phys_footprint),
            Double(r.ri_instructions) / 1e6, Double(r.ri_energy_nj) / 1e6, Double(r.ri_diskio_byteswritten) / 1e6, Int(r.ri_resident_size))
    }

    // 测试页每行 20 点，左侧 14 个黑白格是行号的二进制。逐像素核对格子的上下边界和行号，漏行、重行或错缝都会让其后的行对不上。
    private static func brokenRow(_ image: CGImage, scale: Int) throws -> String? {
        let pixels = try #require(ScrollPixels(image))
        func tone(_ bit: Int, _ y: Int) -> UInt8 {
            pixels.base.load(fromByteOffset: y * pixels.rowBytes + (14 + bit * 10) * scale * 4 + 1, as: UInt8.self)
        }
        for y in 0..<pixels.height {
            let row = y / (20 * scale), line = y % (20 * scale)
            let inside = line >= 5 * scale && line < 15 * scale
            for bit in 0..<14 {
                let value = tone(bit, y)
                let matches = !inside ? value > 240 : (row >> bit) & 1 == 1 ? value < 40 : (150...230).contains(value)
                if !matches { return "第 \(y) 像素行（页面第 \(row) 行）第 \(bit) 位为 \(value)" }
            }
        }
        return nil
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MODASHOT_PERF"] != nil))
    @MainActor func live() async throws {
        let env = ProcessInfo.processInfo.environment
        let dir = URL(fileURLWithPath: env["MODASHOT_PERF"]!)
        let box = env["MODASHOT_PERF_REGION"]!.split(separator: ",").map { CGFloat(Double($0)!) }
        let region = CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let screen = NSScreen.screens[Int(env["MODASHOT_PERF_SCREEN"] ?? "") ?? 0]
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let source = CaptureSource(filter: SCContentFilter(display: display, excludingWindows: []), region: region)
        let session = ScrollCapture(.down)
        let sampler = Sampler()
        defer { sampler.stop() }
        let base = Self.usage()
        var lines = ["baseline \(base.now >> 20) MB"]
        // 先量测量工具自身的开销，各阶段结果都要减去它。
        let empty = ContinuousClock.now
        while empty.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(50))
            _ = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        }
        lines.append(String(format: "harness %.1f%%", (Self.usage().cpu - base.cpu) / (empty.duration(to: .now) / .seconds(1)) * 100))
        let run = Task { try await session.run(source: source, screen: screen) }
        for _ in 0..<200 where !session.ready { try await Task.sleep(for: .milliseconds(20)) }
        try #require(session.ready)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("ready").path, contents: nil)
        var seen = Set<String>()
        var last = (name: "start", use: Self.usage(), time: ContinuousClock.now)
        var lost = 0
        var wasLost = false
        func close(_ name: String) {
            let use = Self.usage()
            let time = last.time.duration(to: .now) / .seconds(1)
            lines.append(String(format: "%@ %.2fs cpu %.3fs = %.1f%% now %dMB peak %dMB len %@ instr %.0fM energy %.0fmJ disk %.0fMB rss %dMB", last.name, time, use.cpu - last.use.cpu,
                (use.cpu - last.use.cpu) / time * 100, use.now >> 20, sampler.take() >> 20, session.status,
                use.instructions - last.use.instructions, use.energy - last.use.energy, use.written - last.use.written, use.resident >> 20))
            last = (name, use, .now)
        }
        while true {
            try await Task.sleep(for: .milliseconds(50))
            if session.matchFailed && !wasLost { lost += 1 }
            wasLost = session.matchFailed
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            for name in names.sorted() where name.hasPrefix("mark-") && seen.insert(name).inserted { close(name) }
            if names.contains("stop") { break }
        }
        close("finish")
        session.done = true
        // 末尾接不上时会话会等用户再按一次完成。这里如实记为失败，不无限等待。
        let again = Task {
            try await Task.sleep(for: .seconds(3))
            Issue.record("完成时末尾没有接上")
            session.done = true
        }
        let image = try await run.value
        again.cancel()
        close("after")
        lines.append("size \(image.width)x\(image.height) lost \(lost)")
        try Artwork.write(image, to: dir.appendingPathComponent("out.png"))
        close("exported")
        try lines.joined(separator: "\n").write(to: dir.appendingPathComponent("metrics.txt"), atomically: true, encoding: .utf8)
        #expect(try Self.brokenRow(image, scale: Int(screen.backingScaleFactor)) == nil)
        #expect(lost == 0)
    }
}
