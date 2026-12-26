import AppKit
import CoreVideo

// 滚动截图的像素缓冲，保留原图色域（默认 Display P3）、BGRA。长图画布严格映射到临时文件，避免回落为匿名内存。
final class ScrollPixels: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let width: Int
    let height: Int
    let rowBytes: Int
    let colorSpace: CGColorSpace
    let isFileBacked: Bool
    private let release: () -> Void
    static var defaultColorSpace: CGColorSpace { Artwork.defaultColorSpace }
    private static let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private init(
        _ base: UnsafeMutableRawPointer, _ width: Int, _ height: Int, _ rowBytes: Int,
        colorSpace: CGColorSpace, isFileBacked: Bool, release: @escaping () -> Void
    ) {
        self.base = base
        self.width = width
        self.height = height
        self.rowBytes = rowBytes
        self.colorSpace = colorSpace
        self.isFileBacked = isFileBacked
        self.release = release
    }
    deinit { release() }

    // 直接读取采集流的一帧，不复制。
    convenience init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
            CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            return nil
        }
        let bufferSpace = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue()
        self.init(
            base, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), CVPixelBufferGetBytesPerRow(buffer),
            colorSpace: Artwork.outputColorSpace(for: bufferSpace), isFileBacked: false
        ) {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
    }

    // onDisk 时必须映射到临时文件，失败时直接返回 nil，避免回落为大块匿名内存。
    convenience init?(
        width: Int, height: Int, onDisk: Bool,
        colorSpace: CGColorSpace = ScrollPixels.defaultColorSpace,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        guard width > 0, height > 0 else { return nil }
        let bytes = width.multipliedReportingOverflow(by: 4)
        guard !bytes.overflow else { return nil }
        let padded = bytes.partialValue.addingReportingOverflow(63)
        guard !padded.overflow else { return nil }
        let rowBytes = padded.partialValue / 64 * 64
        let total = rowBytes.multipliedReportingOverflow(by: height)
        guard !total.overflow, total.partialValue > 0 else { return nil }
        let count = total.partialValue
        let file: Int32?
        if onDisk {
            guard let created = Self.temporaryFile(count, in: temporaryDirectory) else { return nil }
            file = created
        } else {
            file = nil
        }
        let base = mmap(nil, count, PROT_READ | PROT_WRITE, file == nil ? MAP_ANON | MAP_PRIVATE : MAP_SHARED, file ?? -1, 0)
        if let file { close(file) }
        guard let base, base != MAP_FAILED else { return nil }
        self.init(
            base, width, height, rowBytes,
            colorSpace: Artwork.outputColorSpace(for: colorSpace), isFileBacked: onDisk
        ) { munmap(base, count) }
    }

    convenience init?(_ image: CGImage) {
        self.init(width: image.width, height: image.height, onDisk: false, colorSpace: Artwork.outputColorSpace(for: image))
        guard let g = context else { return nil }
        g.setBlendMode(.copy)
        g.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func temporaryFile(_ count: Int, in folder: URL) -> Int32? {
        var path = Array(folder.appendingPathComponent("modaShot-scroll-XXXXXX").path.utf8CString)
        let file = mkstemp(&path)
        guard file >= 0 else { return nil }
        // 立即删除目录项，任何方式退出后系统都会回收，不会留下截图内容。
        unlink(path)
        // 先占好全部空间。映射写入时才发现磁盘已满，进程会直接崩溃。
        var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
            fst_length: off_t(count), fst_bytesalloc: 0)
        guard fcntl(file, F_PREALLOCATE, &store) != -1, ftruncate(file, off_t(count)) == 0 else {
            close(file)
            return nil
        }
        return file
    }

    // 坐标原点在左上角，与像素行的次序一致。
    var context: CGContext? {
        CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
            space: colorSpace, bitmapInfo: Self.info)
            ?? CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                space: Self.defaultColorSpace, bitmapInfo: Self.info)
    }

    // 直接引用这块像素，不复制。
    func image(_ box: CGRect? = nil) -> CGImage? {
        let box = box ?? CGRect(x: 0, y: 0, width: width, height: height)
        let w = Int(box.width), h = Int(box.height)
        guard w > 0, h > 0, CGRect(x: 0, y: 0, width: width, height: height).contains(box) else { return nil }
        let start = base + Int(box.minY) * rowBytes + Int(box.minX) * 4
        let owner = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(
            dataInfo: owner.toOpaque(), data: start, size: (h - 1) * rowBytes + w * 4,
            releaseData: { info, _, _ in info.map { Unmanaged<ScrollPixels>.fromOpaque($0).release() } })
        else {
            owner.release()
            return nil
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: Self.info), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }

    func copy(_ box: CGRect, from source: ScrollPixels, at origin: CGPoint) {
        let count = Int(box.width) * 4
        for row in 0..<Int(box.height) {
            memcpy(base + (Int(origin.y) + row) * rowBytes + Int(origin.x) * 4,
                source.base + (Int(box.minY) + row) * source.rowBytes + Int(box.minX) * 4, count)
        }
    }

    // 尺寸一致时直接比像素，静止帧可以跳过亮度采样和位移搜索。
    func hasSamePixels(as other: ScrollPixels) -> Bool {
        guard width == other.width, height == other.height else { return false }
        if rowBytes == other.rowBytes {
            return memcmp(base, other.base, rowBytes * height) == 0
        }
        let count = width * 4
        for y in 0..<height {
            if memcmp(base + y * rowBytes, other.base + y * other.rowBytes, count) != 0 { return false }
        }
        return true
    }

    // 按 lines × lanes 求平均亮度，lines 为空时沿滚动方向保留逐像素精度，lanes 为空时垂直方向保留。结果每个滚动位置占一行。
    func brightness(horizontal: Bool, lines: Int?, lanes: Int?) -> [UInt8] {
        let columns = horizontal ? lines ?? width : lanes ?? width
        let rows = horizontal ? lanes ?? height : lines ?? height
        func part(_ index: Int, _ count: Int, _ size: Int) -> Range<Int> {
            let low = index * size / count
            return low..<max(low + 1, (index + 1) * size / count)
        }
        let width = width
        var result = [UInt8](repeating: 0, count: columns * rows)
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: width) { sums in
            result.withUnsafeMutableBufferPointer { result in
                let sums = sums.baseAddress!
                for row in 0..<rows {
                    let down = part(row, rows, height)
                    var first = true
                    for y in down {
                        accumulateLuma(row: y, into: sums, reset: first)
                        first = false
                    }
                    for column in 0..<columns {
                        let across = part(column, columns, width)
                        var total = 0
                        for x in across { total &+= Int(sums[x]) }
                        result[horizontal ? column &* rows &+ row : row &* columns &+ column] =
                            UInt8(total / (256 * across.count * down.count))
                    }
                }
            }
        }
        return result
    }

    // BGRA 亮度权重与旧实现保持一致，匹配结果才能逐字节不变。
    private func accumulateLuma(row y: Int, into sums: UnsafeMutablePointer<UInt32>, reset: Bool) {
        let line = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
        var x = 0
        while x + 4 <= width {
            let p = line + x * 4
            let l0 = UInt32(p[0]) &* 29 &+ UInt32(p[1]) &* 150 &+ UInt32(p[2]) &* 77
            let l1 = UInt32(p[4]) &* 29 &+ UInt32(p[5]) &* 150 &+ UInt32(p[6]) &* 77
            let l2 = UInt32(p[8]) &* 29 &+ UInt32(p[9]) &* 150 &+ UInt32(p[10]) &* 77
            let l3 = UInt32(p[12]) &* 29 &+ UInt32(p[13]) &* 150 &+ UInt32(p[14]) &* 77
            if reset {
                sums[x] = l0
                sums[x + 1] = l1
                sums[x + 2] = l2
                sums[x + 3] = l3
            } else {
                sums[x] &+= l0
                sums[x + 1] &+= l1
                sums[x + 2] &+= l2
                sums[x + 3] &+= l3
            }
            x += 4
        }
        while x < width {
            let luma = UInt32(line[x &* 4]) &* 29 &+ UInt32(line[x &* 4 &+ 1]) &* 150 &+ UInt32(line[x &* 4 &+ 2]) &* 77
            if reset { sums[x] = luma } else { sums[x] &+= luma }
            x += 1
        }
    }
}
