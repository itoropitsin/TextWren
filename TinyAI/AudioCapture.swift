import AVFoundation
import CoreAudio
import Foundation
import os

/// Sample-format helpers shared by transcription, speech and the live session.
nonisolated enum AudioCoding {
    /// Little-endian signed 16-bit PCM from float samples in [-1, 1].
    static func pcm16Data(from samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            var value = Int16(clamped < 0 ? clamped * 32768 : clamped * 32767).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Float samples from little-endian signed 16-bit PCM.
    static func floatSamples(fromPCM16 data: Data) -> [Float] {
        let count = data.count / 2
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for index in 0..<count {
                let low = UInt16(raw[index * 2])
                let high = UInt16(raw[index * 2 + 1])
                let value = Int16(bitPattern: low | (high << 8))
                samples[index] = Float(value) / 32768
            }
        }
        return samples
    }

    /// A mono 16-bit PCM WAV file.
    static func wavData(samples: [Float], sampleRate: Int) -> Data {
        let pcm = pcm16Data(from: samples)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))            // PCM chunk size
        append(UInt16(1))             // PCM format
        append(UInt16(1))             // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)) // byte rate
        append(UInt16(2))             // block align
        append(UInt16(16))            // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    static func rmsLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }
}

enum AudioCaptureError: LocalizedError {
    case microphoneDenied
    case noInputDevice
    case converterUnavailable
    case inputChanged
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "TextWren has no access to the microphone. Allow it in System Settings → Privacy & Security → Microphone."
        case .noInputDevice:
            return "No microphone is available."
        case .converterUnavailable:
            return "The microphone format can't be converted for transcription."
        case .inputChanged:
            return "The microphone changed and could not be started. Press the shortcut again."
        case .engineFailed(let message):
            return "The microphone could not start: \(message)"
        }
    }
}

enum MicrophonePermission {
    /// Set once real (non-silent) audio arrives.  macOS feeds zeros to apps
    /// without access, so a signal proves the grant even when the reported
    /// authorization status is stale.
    nonisolated(unsafe) static var hasReceivedAudio = false

    static var isGranted: Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return hasReceivedAudio
    }

    static var isUndetermined: Bool {
        !isGranted && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }

    static func request(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }
}

/// The microphone an audio engine was prepared for.  An engine keeps the
/// formats it was set up with, so it can't be reused after this changes.
nonisolated struct InputDeviceSignature: Equatable, Sendable {
    var deviceID: AudioDeviceID
    var sampleRate: Double
    var channelCount: Int

    /// The default input device, or nil when there is none.
    static func current() -> InputDeviceSignature? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else { return nil }

        var sampleRate: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &sampleRate) == noErr else { return nil }

        address.mSelector = kAudioDevicePropertyStreamConfiguration
        address.mScope = kAudioObjectPropertyScopeInput
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, storage) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        let channels = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
        return InputDeviceSignature(deviceID: deviceID, sampleRate: sampleRate, channelCount: channels)
    }
}

nonisolated extension AVAudioNode {
    /// Install a tap on bus 0 and throw when the node refuses it.
    ///
    /// The older `installTap` raises an Objective-C exception instead, which
    /// Swift can't catch: the app quits. This happens when the node still has
    /// the format of a microphone that is no longer the current one.
    func installTapOrThrow(bufferSize: AVAudioFrameCount, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) throws {
        if #available(macOS 27.0, *) {
            try __installTap(onBus: 0, bufferSize: bufferSize, format: format, error: (), block: block)
        } else {
            if let input = self as? AVAudioInputNode {
                let hardware = input.inputFormat(forBus: 0)
                guard hardware.sampleRate == format.sampleRate, hardware.channelCount == format.channelCount else {
                    throw AudioCaptureError.inputChanged
                }
            }
            installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block)
        }
    }
}

/// Captures the default input device and delivers mono float samples at the
/// requested rate.  Every recorded sample is also kept so a file-based
/// transcriber can use the whole utterance when recording stops.
///
/// The engine is kept between recordings, for days or weeks, because a fresh
/// one takes close to a second to start.  It is replaced when the microphone
/// changes: headphones, a dock, a display, or sleep.
nonisolated final class AudioCapture: @unchecked Sendable {
    typealias SampleHandler = @Sendable ([Float]) -> Void

    /// Ten minutes is the longest single recording TinyAI keeps.
    static let maximumDuration: TimeInterval = 600
    /// How often one recording may move to a new engine before it ends.
    static let maximumRestarts = 5

    let sampleRate: Double
    /// Called on a background queue when a running recording lost its
    /// microphone and could not continue.  The samples so far are kept.
    var onInterruption: (@Sendable (Error) -> Void)? {
        get { lock.withLock { interruptionHandler } }
        set { lock.withLock { interruptionHandler = newValue } }
    }

    /// Guards the engine itself; taken before `lock`, never after it.
    private let control = NSRecursiveLock()
    private var engine = AVAudioEngine()
    private var preparedFor: InputDeviceSignature?
    private var needsFreshEngine = false
    private var configurationObserver: NSObjectProtocol?
    private var voiceProcessing = false
    private var sampleHandler: SampleHandler?
    private var restarts = 0
    /// AVFAudio forbids releasing an engine inside its own notification, so
    /// replacements and releases happen here.
    private let maintenance = DispatchQueue(label: "IT.TinyAI.AudioCapture", qos: .userInitiated)

    /// Guards the values the audio thread writes.
    private let lock = NSLock()
    private var recorded: [Float] = []
    private var running = false
    private var level: Float = 0
    private var interruptionHandler: (@Sendable (Error) -> Void)?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TinyAI", category: "Audio")

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        observeConfiguration()
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// The latest input level (RMS, 0…1).
    var currentLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return level
    }

    /// All samples captured since `start`.
    var recordedSamples: [Float] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var recordedDuration: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Double(recorded.count) / sampleRate
    }

    /// Set the engine up ahead of time so the first recording starts
    /// without the audio unit's cold-start delay.
    func prewarm() {
        control.lock(); defer { control.unlock() }
        guard !isRunning else { return }
        prepareEngine()
    }

    /// Start capture.  `voiceProcessing` enables Apple's echo cancellation,
    /// which keeps the live session from hearing its own voice.
    func start(voiceProcessing: Bool = false, onSamples: @escaping SampleHandler) throws {
        control.lock(); defer { control.unlock() }
        guard !isRunning else { return }
        self.voiceProcessing = voiceProcessing
        sampleHandler = onSamples
        restarts = 0

        lock.lock()
        recorded = []
        recorded.reserveCapacity(Int(sampleRate * 30))
        level = 0
        lock.unlock()

        if needsFreshEngine || Self.mustReplaceEngine(preparedFor: preparedFor, current: InputDeviceSignature.current()) {
            logger.notice("Microphone changed since the last recording; using a new audio engine")
            replaceEngine()
        }
        do {
            try beginCapture()
        } catch {
            // The engine can be out of date in ways the device check can't
            // see, for example after sleep.  A new one gets a second try.
            logger.error("Microphone start failed, retrying with a new audio engine: \(String(describing: error), privacy: .public)")
            replaceEngine()
            do {
                try beginCapture()
            } catch {
                sampleHandler = nil
                needsFreshEngine = true
                throw Self.userFacing(error)
            }
        }
    }

    /// Stop capture and return every recorded sample.
    @discardableResult
    func stop() -> [Float] {
        control.lock(); defer { control.unlock() }
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        sampleHandler = nil
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        return recordedSamples
    }

    static func mustReplaceEngine(preparedFor: InputDeviceSignature?, current: InputDeviceSignature?) -> Bool {
        guard let preparedFor else { return false } // never set up, so nothing is out of date
        return preparedFor != current
    }

    private static func userFacing(_ error: Error) -> Error {
        error is AudioCaptureError ? error : AudioCaptureError.inputChanged
    }

    // MARK: Engine (call with `control` held)

    private func prepareEngine() {
        preparedFor = InputDeviceSignature.current()
        _ = engine.inputNode.outputFormat(forBus: 0)
        engine.prepare()
    }

    private func replaceEngine() {
        let old = engine
        if old.isRunning { old.stop() }
        engine = AVAudioEngine()
        preparedFor = nil
        needsFreshEngine = false
        observeConfiguration()
        maintenance.async { withExtendedLifetime(old) {} }
    }

    private func beginCapture() throws {
        guard let onSamples = sampleHandler else { return }
        preparedFor = InputDeviceSignature.current()
        let input = engine.inputNode
        if voiceProcessing {
            try? input.setVoiceProcessingEnabled(true)
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.noInputDevice
        }
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw AudioCaptureError.converterUnavailable
        }
        converter.downmix = true

        let ratio = sampleRate / inputFormat.sampleRate
        let maximumSamples = Int(sampleRate * Self.maximumDuration)
        try input.installTapOrThrow(bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let channel = converted.floatChannelData?[0], converted.frameLength > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
            let rms = AudioCoding.rmsLevel(samples)
            if rms > 0, !MicrophonePermission.hasReceivedAudio {
                MicrophonePermission.hasReceivedAudio = true
            }

            self.lock.lock()
            let accepted = self.recorded.count < maximumSamples
            if accepted { self.recorded.append(contentsOf: samples) }
            self.level = rms
            self.lock.unlock()

            if accepted { onSamples(samples) }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw AudioCaptureError.engineFailed(error.localizedDescription)
        }
        lock.lock(); running = true; lock.unlock()
    }

    // MARK: Microphone changes

    private func observeConfiguration() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        let observed = ObjectIdentifier(engine)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.maintenance.async { self?.configurationChanged(engineID: observed) }
        }
    }

    private func configurationChanged(engineID: ObjectIdentifier) {
        control.lock(); defer { control.unlock() }
        guard ObjectIdentifier(engine) == engineID else { return }

        guard isRunning else {
            // Get ready for the new microphone now, so the next recording
            // doesn't wait for it.  Without a real change keep the engine:
            // rebuilding could trigger this notification again.
            if Self.mustReplaceEngine(preparedFor: preparedFor, current: InputDeviceSignature.current()) {
                logger.notice("Microphone changed; preparing a new audio engine")
                replaceEngine()
                prepareEngine()
            } else if #unavailable(macOS 27.0) {
                // Older systems can't report a refused tap, so play safe.
                needsFreshEngine = true
            }
            return
        }

        // The engine stops itself on a change; carry on with the microphone
        // that is current now and keep what was recorded.
        guard !engine.isRunning else { return }
        restarts += 1
        logger.notice("Microphone changed while recording; restart \(self.restarts)")
        replaceEngine()
        do {
            guard restarts <= Self.maximumRestarts else { throw AudioCaptureError.inputChanged }
            try beginCapture()
        } catch {
            logger.error("Recording lost the microphone: \(String(describing: error), privacy: .public)")
            lock.lock()
            running = false
            level = 0
            let handler = interruptionHandler
            lock.unlock()
            sampleHandler = nil
            handler?(Self.userFacing(error))
        }
    }
}
