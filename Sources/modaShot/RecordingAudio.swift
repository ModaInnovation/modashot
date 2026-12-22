import Accelerate
import AVFoundation
import CoreAudio
import ScreenCaptureKit
import SwiftUI
import os

// 采集回调只累计峰值，不保留音频内容。录制栏定期读取并清零。
final class RecordingMeter: NSObject, SCStreamOutput {
    struct Levels {
        var microphone: Float = 0
        var system: Float = 0
    }
    private let peaks = OSAllocatedUnfairLock(initialState: Levels())
    private let queue = DispatchQueue(label: "modaShot.levels", qos: .utility)

    func attach(to stream: SCStream, options: RecordingOptions) throws {
        if options.mic { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        if options.systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let format = sample.formatDescription?.audioStreamBasicDescription,
            format.mFormatID == kAudioFormatLinearPCM else { return }
        let value = try? sample.withAudioBufferList { buffers, _ -> Float in
            buffers.reduce(Float(0)) { max($0, Self.peak($1, format: format)) }
        }
        guard let value else { return }
        add(value, microphone: type == .microphone)
    }
    static func peak(_ buffer: AudioBuffer, format: AudioStreamBasicDescription) -> Float {
        guard let pointer = buffer.mData, buffer.mDataByteSize > 0 else { return 0 }
        let bytes = Int(buffer.mDataByteSize)
        if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32, bytes >= 4 {
            var result: Float = 0
            vDSP_maxmgv(pointer.assumingMemoryBound(to: Float.self), 1, &result, vDSP_Length(bytes / 4))
            return result
        }
        if format.mBitsPerChannel == 16 {
            let values = UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: Int16.self), count: bytes / 2)
            return values.reduce(Float(0)) { max($0, abs(Float($1))) } / 32768
        }
        if format.mBitsPerChannel == 32 {
            let values = UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: Int32.self), count: bytes / 4)
            return values.reduce(Float(0)) { max($0, abs(Float($1))) } / 2147483648
        }
        return 0
    }
    func add(_ value: Float, microphone: Bool) {
        peaks.withLock { levels in
            if microphone { levels.microphone = max(levels.microphone, value) }
            else { levels.system = max(levels.system, value) }
        }
    }
    func drain() -> Levels {
        peaks.withLock { levels in
            defer { levels = Levels() }
            return levels
        }
    }
}

struct RecordingSignal {
    var level: CGFloat = 0
    var lastSound: TimeInterval = 0
    var silent = false
    mutating func update(_ peak: Float, elapsed: TimeInterval) {
        if peak > 0.001 { lastSound = elapsed }
        silent = elapsed - lastSound >= 8
        let normalized = max(0, min(1, 1 + log10(max(0.0001, Double(peak))) / 3))
        level = max(CGFloat(normalized), level * 0.5)
    }
}

enum AudioDevices {
    struct Snapshot {
        let inputs: [AVCaptureDevice]
        let defaultName: String?
        let outputName: String?
        let space: Int64?
    }
    static func snapshot(for options: RecordingOptions, directory: URL) async -> Snapshot {
        Snapshot(inputs: options.mic ? microphones : [],
            defaultName: options.mic ? AVCaptureDevice.default(for: .audio)?.localizedName : nil,
            outputName: options.systemAudio ? currentOutput() : nil, space: RecordingStore.available(directory))
    }

    static var microphones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
            position: .unspecified).devices
    }
    static func currentOutput() -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            &size, &device) == noErr else { return nil }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: name))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }
}

struct RecordingLevels: View {
    @ObservedObject var recorder: Recorder
    var body: some View {
        HStack(spacing: 12) {
            if recorder.options.mic {
                Menu {
                    Button(tr("系统默认麦克风")) { recorder.changeMicrophone(nil) }
                    ForEach(recorder.inputs, id: \.uniqueID) { device in
                        Button { recorder.changeMicrophone(device.uniqueID) } label: {
                            if recorder.options.microphoneID == device.uniqueID {
                                Label(device.localizedName, systemImage: "checkmark")
                            } else { Text(device.localizedName) }
                        }
                    }
                } label: {
                    // 无边框菜单样式只保留图标，电平条不会显示，因此用按钮样式并自绘箭头。
                    HStack(spacing: 4) {
                        meter(recorder.microphone, icon: "mic.fill", name: tr("麦克风"))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(recorder.microphoneName)
                    .disabled(recorder.changing || recorder.switching)
            } else { Image(systemName: "mic.slash").foregroundStyle(.secondary) }
            if recorder.options.systemAudio {
                meter(recorder.system, icon: "speaker.wave.2.fill", name: tr("系统声音")).help(recorder.outputName)
            } else { Image(systemName: "speaker.slash").foregroundStyle(.secondary) }
        }
    }
    private func meter(_ signal: RecordingSignal, icon: String, name: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<6, id: \.self) { index in
                    Capsule().fill(CGFloat(index) < signal.level * 6 ? Theme.accent : Color.secondary.opacity(0.22))
                        .frame(width: 3, height: CGFloat(5 + index * 2))
                }
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(name)
            .accessibilityValue("\(Int(signal.level * 100))%")
    }
}
