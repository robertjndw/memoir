import AVFoundation
import os

nonisolated enum MicrophoneError: Error {
    case noInputDevice
}

/// What the watchdog should do about a microphone that may have stopped delivering audio.
nonisolated enum MicrophoneStallAction: Equatable {
    case none
    /// Tear the engine down and rebuild it.
    case restart
    /// Still silent long after the first rebuild: tell the user, and keep rebuilding.
    case report
}

nonisolated enum MicrophoneStallPolicy {
    /// The tap delivers about every 100 ms, so this is dozens of missed buffers. It is also
    /// the grace a fresh engine gets, since a device can take a moment to deliver its first one.
    static let staleAfter: TimeInterval = 3
    /// Time since the stall was first noticed after which the user is told. Long enough for a
    /// device switch to settle, short enough that little of the meeting is lost unwarned.
    static let reportAfter: TimeInterval = 10
    static let checkInterval: TimeInterval = 1
    /// Rebuilding a voice processing engine briefly disturbs the call's own audio, so an input
    /// that stays dead is retried less and less often instead of every few seconds.
    static let longestWait: TimeInterval = 30

    /// How long a silence must last before the next rebuild, after `restarts` rebuilds that
    /// brought no audio back.
    static func staleAfter(restarts: Int) -> TimeInterval {
        min(staleAfter * Double(1 << min(max(restarts, 0), 4)), longestWait)
    }

    /// `stalledFor` is the time since the stall was first noticed (0 on the first check that
    /// finds it). While a restart is pending the backoff loop owns recovery, so the watchdog
    /// stays out of its way.
    static func decide(
        bufferAge: TimeInterval,
        stalledFor: TimeInterval,
        restartPending: Bool,
        staleAfter: TimeInterval = staleAfter,
        reportAfter: TimeInterval = reportAfter
    ) -> MicrophoneStallAction {
        guard !restartPending, bufferAge > staleAfter else { return .none }
        return stalledFor >= reportAfter ? .report : .restart
    }
}

/// Captures the default input device with Apple's voice processing (echo cancellation), so
/// the remote participants coming out of the speakers do not end up in the "You" stream.
///
/// Threading: engine setup, teardown and the pipeline all live on `queue`. The tap callback
/// runs on an AVAudioEngine internal (non realtime) thread; it copies the buffer and hops to
/// `queue`. A once-a-second watchdog timer also runs on `queue`; it only reads state that is
/// confined there.
nonisolated final class MicrophoneCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Memoir.Microphone", qos: .userInitiated)
    private let pipeline: SourcePipeline
    private let log = Logger(subsystem: "Memoir", category: "Audio")

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var generation = 0
    private var isStopped = false
    private var restartPending = false
    private var watchdog: DispatchSourceTimer?
    private var lastBufferHostTime = HostClock.now
    /// Host time the current silence was first noticed. Survives the rebuilds the watchdog
    /// triggers, and is cleared only by audio actually arriving.
    private var stalledSince: UInt64?
    /// Rebuilds since audio last arrived, which stretches the wait before the next one.
    private var stallRestarts = 0

    init(pipeline: SourcePipeline) {
        self.pipeline = pipeline
    }

    /// Asks for microphone access if it was never decided. False when denied or restricted.
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    try self.startEngine()
                    self.startWatchdog()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async -> [PartSegment] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.isStopped = true
                self.watchdog?.cancel()
                self.watchdog = nil
                self.tearDownEngine()
                // Tap callbacks that were already queued ran before this block.
                continuation.resume(returning: self.pipeline.finish())
            }
        }
    }

    /// Lives on the pipeline rather than the engine so it survives engine rebuilds.
    func setMuted(_ muted: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.pipeline.isMuted = muted
                continuation.resume()
            }
        }
    }

    // MARK: - Queue confined

    private func startEngine() throws {
        do {
            try startEngine(voiceProcessing: true)
        } catch {
            log.error("Voice processing input failed (\(error)), falling back to plain input")
            tearDownEngine()
            try startEngine(voiceProcessing: false)
        }
    }

    private func startEngine(voiceProcessing: Bool) throws {
        // A fresh engine per (re)start: voice processing state and the input format do not
        // reliably reset on an engine that went through a configuration change.
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            // Without this, voice processing turns other apps down, including the meeting.
            input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false,
                duckingLevel: .min
            )
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MicrophoneError.noInputDevice }

        generation += 1
        let generation = generation
        // With voice processing on, channel 0 is the processed voice and any further channels
        // are not meant for listening. Without it, fold all mic channels to mono.
        let mix: MonoMix = voiceProcessing ? .firstChannel : .average
        let bufferSize = AVAudioFrameCount(format.sampleRate / 10)
        try InputTap.install(on: input, bufferSize: bufferSize) { [weak self] list, format, frames, hostTime in
            guard let self, let copy = PCMCopy.mono(from: list, format: format, frames: frames, mix: mix) else { return }
            let host = hostTime ?? HostClock.now &- HostClock.ticks(forSeconds: Double(frames) / format.sampleRate)
            let handoff = BufferHandoff(buffer: copy)
            self.queue.async {
                guard generation == self.generation else { return }
                self.lastBufferHostTime = HostClock.now
                self.stalledSince = nil
                self.stallRestarts = 0
                self.pipeline.process(handoff.buffer, hostTime: host)
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        lastBufferHostTime = HostClock.now
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.configurationChanged(generation: generation) }
        }
    }

    private func tearDownEngine() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    /// Device switched, headphones plugged in, sample rate changed: the engine has stopped
    /// itself. Rebuild it and keep recording; the pipeline starts a new part if the format
    /// changed.
    private func configurationChanged(generation: Int) {
        guard !isStopped, generation == self.generation else { return }
        // Voice processing posts spurious changes while the engine keeps running.
        if let engine, engine.isRunning { return }
        log.info("Microphone configuration changed, restarting input")
        tearDownEngine()
        restart(attempt: 0)
    }

    /// The engine can report running while its tap delivers nothing (a device switch that did
    /// not raise a usable configuration change), and configuration changes during a running
    /// engine are ignored on purpose. Silence is the only reliable signal left.
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = MicrophoneStallPolicy.checkInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.checkForStall() }
        timer.resume()
        watchdog = timer
    }

    private func checkForStall() {
        guard !isStopped else { return }
        let now = HostClock.now
        let age = HostClock.seconds(from: lastBufferHostTime, to: now)
        if age > MicrophoneStallPolicy.staleAfter, stalledSince == nil { stalledSince = now }
        let stalledFor = stalledSince.map { HostClock.seconds(from: $0, to: now) } ?? 0
        // Checked on every tick, not only when a rebuild is due. Rebuilds come later each
        // time, and there are none while the backoff loop waits for an input device, so the
        // user would go on talking into a dead microphone without being told.
        if stalledSince != nil, stalledFor >= MicrophoneStallPolicy.reportAfter {
            pipeline.report(.microphoneStalled)
        }
        guard engine != nil else { return }
        let action = MicrophoneStallPolicy.decide(
            bufferAge: age, stalledFor: stalledFor, restartPending: restartPending,
            staleAfter: MicrophoneStallPolicy.staleAfter(restarts: stallRestarts)
        )
        guard action != .none else { return }
        log.error("No microphone audio for \(age)s, restarting input")
        stallRestarts += 1
        tearDownEngine()
        restart(attempt: 0)
    }

    private func restart(attempt: Int) {
        guard !isStopped else { return }
        do {
            try startEngine()
            restartPending = false
        } catch {
            tearDownEngine()
            restartPending = true
            // Usually the input device is mid-switch. Keep trying while recording.
            let delay = min(0.25 * Double(1 << min(attempt, 3)), 2)
            log.error("Microphone restart failed (\(error)), retrying in \(delay)s")
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.restart(attempt: attempt + 1) }
        }
    }
}

/// Carries a freshly copied buffer across the queue hop. Nothing else references it.
private nonisolated struct BufferHandoff: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

// MARK: - Tap wrapper

/// Hides the macOS 27 tap API change. Both variants hand out the raw buffer list, valid only
/// for the duration of the callback.
nonisolated enum InputTap {
    typealias Handler = @Sendable (
        _ list: UnsafePointer<AudioBufferList>,
        _ format: AVAudioFormat,
        _ frames: Int,
        _ hostTime: UInt64?
    ) -> Void

    static func install(on node: AVAudioNode, bufferSize: AVAudioFrameCount, handler: @escaping Handler) throws {
        if #available(macOS 27.0, *) {
            try node.installAudioTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, when in
                let hostTime = when.isHostTimeValid ? when.hostTime : nil
                buffer.withUnsafeAudioBufferList { list in
                    handler(list, buffer.format, buffer.frameLength, hostTime)
                }
            }
        } else {
            node.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, when in
                let hostTime = when.isHostTimeValid ? when.hostTime : nil
                handler(UnsafePointer(buffer.audioBufferList), buffer.format, Int(buffer.frameLength), hostTime)
            }
        }
    }
}

// MARK: - Mono copy

nonisolated enum MonoMix {
    case firstChannel
    case average
}

nonisolated enum PCMCopy {
    /// Copies Float32 audio (interleaved or not) into a new mono standard-format buffer.
    /// Returns nil for anything that is not Float32.
    static func mono(
        from list: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat,
        frames: Int,
        mix: MonoMix
    ) -> AVAudioPCMBuffer? {
        guard frames > 0, format.commonFormat == .pcmFormatFloat32,
              let monoFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let output = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frames)),
              let destination = output.floatChannelData?[0]
        else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let channels = Int(format.channelCount)
        let used = mix == .firstChannel ? 1 : channels
        destination.initialize(repeating: 0, count: frames)

        if format.isInterleaved {
            guard buffers.count > 0, let data = buffers[0].mData,
                  Int(buffers[0].mDataByteSize) >= frames * channels * MemoryLayout<Float>.size
            else { return nil }
            let source = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<used { sum += source[frame * channels + channel] }
                destination[frame] = sum
            }
        } else {
            guard buffers.count >= used else { return nil }
            for channel in 0..<used {
                guard let data = buffers[channel].mData,
                      Int(buffers[channel].mDataByteSize) >= frames * MemoryLayout<Float>.size
                else { return nil }
                let source = data.assumingMemoryBound(to: Float.self)
                for frame in 0..<frames { destination[frame] += source[frame] }
            }
        }
        if used > 1 {
            let scale = 1 / Float(used)
            for frame in 0..<frames { destination[frame] *= scale }
        }
        output.frameLength = AVAudioFrameCount(frames)
        return output
    }
}
