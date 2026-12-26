import CoreGraphics
import Foundation

// 每次访问只检查一个弱键。查找时再次核对对象，防止已释放的 CGImage 地址被复用。
final class WeakImageCache<Value>: @unchecked Sendable {
    private final class Entry {
        weak var image: CGImage?
        let value: Value

        init(image: CGImage, value: Value) {
            self.image = image
            self.value = value
        }
    }

    private let lock = NSLock()
    private let capacity: Int
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var keys: [ObjectIdentifier] = []
    private var sweep = 0
    private var victim = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        entries.reserveCapacity(capacity)
        keys.reserveCapacity(capacity)
    }

    func value(for image: CGImage) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[ObjectIdentifier(image)], entry.image === image else {
            pruneOne()
            return nil
        }
        if keys.count > 1 { pruneOne() }
        return entry.value
    }

    func update(for image: CGImage, _ transform: (Value?) -> Value) {
        lock.lock()
        defer { lock.unlock() }
        pruneOne()
        let key = ObjectIdentifier(image)
        let previous = entries[key]
        if previous == nil {
            if keys.count == capacity {
                // 满额后轮换替换，命中和同图多种识别模式共享同一槽位。
                entries[keys[victim]] = nil
                keys[victim] = key
                victim = (victim + 1) % capacity
            } else {
                keys.append(key)
            }
        }
        let value = transform(previous?.image === image ? previous?.value : nil)
        entries[key] = Entry(image: image, value: value)
    }

    private func pruneOne() {
        guard !keys.isEmpty else { return }
        if sweep >= keys.count { sweep = 0 }
        let key = keys[sweep]
        if entries[key]?.image != nil {
            sweep += 1
            return
        }
        entries[key] = nil
        let last = keys.removeLast()
        if sweep < keys.count { keys[sweep] = last }
    }
}
