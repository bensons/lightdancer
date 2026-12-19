import AppKit
import CoreAudio

/// A failed Core Audio call, named, with its OSStatus.
struct TapError: Error, CustomStringConvertible {
    let description: String
}

private func check(_ status: OSStatus, _ call: String) throws {
    guard status == noErr else { throw TapError(description: "\(call) failed (OSStatus \(status))") }
}

private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

/// Reads a fixed-size property value.
private func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ initial: T, _ call: String) throws -> T {
    var addr = address(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    try check(withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
    }, call)
    return value
}

/// Reads a CFString property (returned +1 retained).
private func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ call: String) throws -> String {
    let ref: Unmanaged<CFString>? = try property(object, selector, nil, call)
    guard let ref else { throw TapError(description: "\(call) returned no string") }
    return ref.takeRetainedValue() as String
}

private func defaultOutputDevice() throws -> AudioObjectID {
    try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                 AudioObjectID(kAudioObjectUnknown),
                 "AudioObjectGetPropertyData(kAudioHardwarePropertyDefaultOutputDevice)")
}

/// Captures everything this Mac is playing, without muting it.
///
/// A private, unmuted, stereo global tap inside a private aggregate device that holds only the tap.
/// The IO block mixes whatever buffers arrive to mono and hands them to `onSamples`.
final class SystemAudioTap {
    private let onSamples: (UnsafeBufferPointer<Float>, Double) -> Void
    private let queue = DispatchQueue(label: "lightdancer.tap")   // guards everything below
    private var wanted = false
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var mono: UnsafeMutablePointer<Float>?
    private var outputDevice = AudioObjectID(kAudioObjectUnknown)
    private var listener: AudioObjectPropertyListenerBlock?
    private static let capacity = 4096

    /// Format of the running tap, for `--probe`.
    private(set) var sampleRate = 0.0
    private(set) var channels = 0

    /// `onSamples` receives mono samples and their sample rate, on the audio thread.
    init(onSamples: @escaping (UnsafeBufferPointer<Float>, Double) -> Void) {
        self.onSamples = onSamples
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: nil) { [weak self] _ in self?.stop() }
    }

    deinit { stop() }

    func start() throws {
        try queue.sync {
            guard !wanted else { return }
            try build()
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
            var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
            do {
                try check(AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block),
                          "AudioObjectAddPropertyListenerBlock(kAudioHardwarePropertyDefaultOutputDevice)")
            } catch {
                teardown()
                throw error
            }
            listener = block
            wanted = true
        }
    }

    func stop() {
        queue.sync {
            wanted = false
            if let block = listener {
                var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, block)
                listener = nil
            }
            teardown()
        }
    }

    /// Runs on `queue` (the listener's queue). Rebuilds only if still wanted and the device really changed.
    private func outputChanged() {
        guard wanted, let device = try? defaultOutputDevice(), device != outputDevice else { return }
        teardown()
        do { try build() } catch {
            fputs("lightdancer: could not follow the new output device: \(error)\n", stderr)
        }
    }

    /// Caller holds `queue`. On failure, tears down whatever was made.
    private func build() throws {
        do { try buildUnchecked() } catch {
            teardown()
            throw error
        }
    }

    private func buildUnchecked() throws {
        outputDevice = try defaultOutputDevice()

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Lightdancer"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        let tapUID = try stringProperty(tapID, kAudioTapPropertyUID, "AudioObjectGetPropertyData(kAudioTapPropertyUID)")
        let format = try property(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription(),
                                  "AudioObjectGetPropertyData(kAudioTapPropertyFormat)")
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else {
            throw TapError(description: "tap format is not float32 linear PCM (format \(format.mFormatID), " +
                           "flags \(format.mFormatFlags), \(format.mBitsPerChannel) bits)")
        }
        sampleRate = format.mSampleRate
        channels = Int(format.mChannelsPerFrame)

        var composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Lightdancer Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
        ]
        // Fallback layout (--tap-with-output), for systems where a tap-only device delivers no audio:
        // the output device joins as the clock and the tap is drift-compensated against it.
        // ponytail: if that device also has inputs (a headset), its microphone is mixed in; filter streams if needed.
        if CommandLine.arguments.contains("--tap-with-output") {
            let outputUID = try stringProperty(outputDevice, kAudioDevicePropertyDeviceUID,
                                               "AudioObjectGetPropertyData(kAudioDevicePropertyDeviceUID)")
            composition[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            composition[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
            composition[kAudioAggregateDeviceTapListKey] =
                [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1] as [String: Any]]
        }
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID),
                  "AudioHardwareCreateAggregateDevice")

        let capacity = Self.capacity
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        mono = buffer
        let rate = sampleRate
        let onSamples = self.onSamples

        // Real-time thread: no allocation, no locks, no logging.
        let io: AudioDeviceIOBlock = { _, input, _, output, _ in
            // We play nothing: silence any output buffers (present only with --tap-with-output).
            for b in UnsafeMutableAudioBufferListPointer(output) {
                if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
            }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            var frames = Int.max
            var totalChannels = 0
            for b in list where b.mData != nil && b.mNumberChannels > 0 {
                frames = min(frames, Int(b.mDataByteSize) / (4 * Int(b.mNumberChannels)))
                totalChannels += Int(b.mNumberChannels)
            }
            guard totalChannels > 0, frames > 0 else { return }
            let scale = 1 / Float(totalChannels)
            var start = 0
            while start < frames {
                let n = min(capacity, frames - start)
                buffer.update(repeating: 0, count: n)
                for b in list where b.mData != nil && b.mNumberChannels > 0 {
                    let ch = Int(b.mNumberChannels)   // interleaved when ch > 1; one buffer per channel otherwise
                    let src = b.mData!.assumingMemoryBound(to: Float.self) + start * ch
                    for f in 0..<n {
                        var sum: Float = 0
                        for c in 0..<ch { sum += src[f * ch + c] }
                        buffer[f] += sum
                    }
                }
                for f in 0..<n { buffer[f] *= scale }
                onSamples(UnsafeBufferPointer(start: buffer, count: n), rate)
                start += n
            }
        }
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, io), "AudioDeviceCreateIOProcIDWithBlock")
        try check(AudioDeviceStart(aggregateID, ioProcID), "AudioDeviceStart")
    }

    /// Caller holds `queue`. Reverse order of build; safe to call twice.
    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let proc = ioProcID {
                AudioDeviceStop(aggregateID, proc)
                AudioDeviceDestroyIOProcID(aggregateID, proc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        mono?.deallocate()
        mono = nil
    }
}

/// Captures for up to 15 s, reports format and level (or a permission hint), and exits.
func runProbe() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    // ponytail: plain values shared with the audio thread, read by a polling timer; benign races on aligned words.
    let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    let frames = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    peak.pointee = 0
    frames.pointee = 0
    let tap = SystemAudioTap { samples, _ in
        var p = peak.pointee
        for s in samples { p = max(p, abs(s)) }
        peak.pointee = p
        frames.pointee += samples.count
    }

    let permission = "Grant it in System Settings > Privacy & Security > Screen & System Audio Recording,\n" +
                     "then play some music and run the probe once more."

    func finish(_ heard: Bool, _ message: String) -> Never {
        tap.stop()
        print(message)
        app.activate()
        let alert = NSAlert()
        alert.messageText = heard ? "Lightdancer hears the music" : "Lightdancer hears nothing"
        alert.informativeText = message
        alert.alertStyle = heard ? .informational : .warning
        alert.runModal()
        exit(heard ? 0 : 1)
    }

    DispatchQueue.main.async {
        // Started after launch so the permission prompt belongs to a running app.
        do { try tap.start() } catch {
            finish(false, "probe: could not capture system audio: \(error)\n" +
                   "If permission is missing: " + permission)
        }
        let began = Date()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            let p = peak.pointee
            let format = String(format: "%.0f Hz, %d channels, %d frames", tap.sampleRate, tap.channels, frames.pointee)
            if p > 0 {
                finish(true, "probe: signal heard. \(format), peak " + String(format: "%.1f dBFS", 20 * log10(Double(p))))
            } else if Date().timeIntervalSince(began) >= 15 {
                let cause = frames.pointee == 0
                    ? "The capture device delivered no audio at all in 15 s (no callbacks).\n" +
                      "Try the other capture layout:\n  open build/Lightdancer.app --args --probe --tap-with-output\n"
                    : "All samples were zero for 15 s.\n"
                finish(false, "probe: \(format).\n" + cause +
                       "Nothing is playing, or permission is missing.\n" + permission)
            }
        }
    }
    app.run()
    exit(1)
}
