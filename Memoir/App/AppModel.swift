import AppKit
import Foundation
import Observation
import SwiftData
import Synchronization
import os

/// Root state of the app: owns the recording lifecycle and connects the engines to the store.
@Observable
final class AppModel {
    enum RecordingState: Equatable {
        case idle
        case starting
        case recording(UUID)
        /// Stopped, but the audio is still being mixed into the meeting's folder and late
        /// transcript lines are still arriving.
        case finishing(UUID)
    }

    /// How `finishRecording` left things, for callers that report back to the user.
    enum FinishOutcome: Equatable {
        case saved(UUID)
        /// Kept, but without an audio file. `errorMessage` says why if it was a failure.
        case savedWithoutAudio(UUID)
        /// The start failed, so there was nothing to save. `errorMessage` says why.
        case notStarted
        /// Still waiting for the start, typically on a permission prompt.
        case stillStarting
    }

    struct SummaryActivity: Equatable {
        var isRunning = true
        /// Set while a long transcript is condensed, before the summary itself streams.
        var condensing: Double?
        var draft: MeetingSummary?
        var error: String?
    }

    /// The optional models at work on a finished recording.
    struct EnhancementActivity: Equatable {
        enum Step: Equatable {
            case transcribing
            case identifyingSpeakers
        }

        var step: Step
        /// 0...1 within the step, nil before the first report.
        var progress: Double?
    }

    /// Which of the optional steps apply to a recording: switched on, model installed, and
    /// for transcription a language the model knows.
    struct EnhancementPlan: Equatable {
        var transcribe = false
        var identifySpeakers = false

        var isEmpty: Bool { !transcribe && !identifySpeakers }
    }

    /// Shown in the menu bar for a while after a recording stops.
    struct FinishedRecording: Equatable {
        let meetingID: UUID
        let date: Date
    }

    enum WindowID {
        static let library = "library"
        static let onboarding = "onboarding"
    }

    let settings: AppSettings
    let container: ModelContainer
    @ObservationIgnored let services: Services
    let mcpServer: MCPServer
    var context: ModelContext { container.mainContext }

    private(set) var recordingState: RecordingState = .idle
    private(set) var recordingStartDate: Date?
    private(set) var levels = AudioLevels()
    /// Fed for the whole recording, not just while a waveform is on screen, so one that
    /// appears mid-recording already shows the last few seconds.
    @ObservationIgnored let levelHistory = LevelHistory()
    /// Final lines of the recording in progress, in time order.
    private(set) var liveLines: [TranscriptLine] = []
    /// Text still being revised by the recognizer, per speaker.
    private(set) var volatileText: [Speaker: String] = [:]
    private(set) var unavailableSources: Set<AudioSource> = []
    /// The microphone is recorded as silence. System audio is unaffected.
    private(set) var isMicrophoneMuted = false
    var errorMessage: String?

    private(set) var upcomingMeeting: CalendarMeeting?
    private(set) var intelligenceAvailability: IntelligenceAvailability
    private(set) var summaryActivity: [UUID: SummaryActivity] = [:]
    private(set) var retranscribing: Set<UUID> = []
    /// Why the last attempt to transcribe a meeting from its file produced nothing.
    private(set) var transcriptionErrors: [UUID: String] = [:]
    /// Download state of the optional models. Owned here rather than by the Settings window,
    /// so a download that outlives the window still shows its progress when Settings reopens.
    let speakerModel = OptionalModelController(model: .speakerIdentification)
    let transcriptionModel = OptionalModelController(model: .enhancedTranscription)
    private(set) var enhancing: [UUID: EnhancementActivity] = [:]
    /// Why the optional models last failed on a meeting. Its transcript is left as it was.
    private(set) var enhancementErrors: [UUID: String] = [:]

    /// Meeting the Library should select when it opens or comes forward.
    var librarySelection: UUID?
    /// Set when a question was asked from the menu bar, so the Library opens on Ask Memoir.
    var libraryAskRequested = false
    private(set) var lastRecording: FinishedRecording?
    /// Installed by the menu bar label, the one view that is alive for the whole app lifetime.
    @ObservationIgnored var openWindow: ((String) -> Void)?

    @ObservationIgnored private var recorder: (any AudioRecording)?
    @ObservationIgnored private var transcriber: (any Transcribing)?
    @ObservationIgnored private var levelsTask: Task<Void, Never>?
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    /// Starting the transcriber and wiring its updates to the meeting. The stop waits for it,
    /// so a stop that lands while it is still running cannot finish ahead of the transcript.
    @ObservationIgnored private var transcriberStartTask: Task<Void, Never>?
    /// The stop in flight, so `finishRecording` can wait for it instead of polling.
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    /// The optional models the current recording was started for. Only used for the progress
    /// label until the plan is checked again after the stop.
    @ObservationIgnored private var recordingPlan = EnhancementPlan()
    /// Recording time the current mute began. Only closed ranges are stored on the meeting.
    @ObservationIgnored private var mutedSince: TimeInterval?
    @ObservationIgnored private var isChangingMute = false
    /// Word timings of the live lines by line id. Only kept in memory, for splitting lines
    /// between speakers right after the recording.
    @ObservationIgnored private var liveWords: [UUID: [TimedWord]] = [:]
    @ObservationIgnored private var backgroundTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var chats: [ChatScope: ChatController] = [:]
    /// Meetings a project suggestion is being worked out for. The hooks overlap (a summary
    /// finishing while the post-recording run is still waiting), and two runs must not race.
    @ObservationIgnored private var suggestingProjects: Set<UUID> = []
    /// Meetings whose post-recording work is running, straight after the stop or resumed.
    /// Keeps a resume away from a meeting the work is still in progress on.
    @ObservationIgnored private(set) var postProcessing: Set<UUID> = []
    /// Set by the first resume, which at launch waits for the audio recovery. From then on a
    /// language model that becomes available resumes the summaries still owed.
    @ObservationIgnored private var resumesOwedWork = false
    @ObservationIgnored private var isResumingPostProcessing = false
    @ObservationIgnored private var resumeRequested = false
    /// How long the stop waits for the last transcript lines. The transcriber may first wait
    /// for its speech model to download and then work through minutes of buffered audio, so
    /// this is generous; it only exists so a stalled recognizer cannot block the next
    /// recording and Quit forever.
    @ObservationIgnored var transcriptDrainLimit: Duration = .seconds(180)
    /// Where the launch cleanup sweeps, nil for the real recordings folder. Tests point it
    /// elsewhere: the sweep visits every meeting folder, including those of tests running
    /// alongside with a store of their own.
    @ObservationIgnored var cleanupDirectory: URL?
    @ObservationIgnored private var regularWindowCount = 0
    @ObservationIgnored private lazy var corpus = StoreCorpus(container: container)

    init(settings: AppSettings, container: ModelContainer, services: Services) {
        self.settings = settings
        self.container = container
        self.services = services
        mcpServer = MCPServer(library: StoreCorpus(container: container))
        services.intelligence.configure(settings.intelligenceConfiguration)
        intelligenceAvailability = services.intelligence.availability
        // Set here and not in `activate`, so previews and tests follow the setting too.
        settings.intelligenceChanged = { [weak self] in self?.updateIntelligence() }
    }

    var isRecording: Bool {
        if case .recording = recordingState { true } else { false }
    }

    /// The meeting being recorded live. Nil again as soon as it is stopped.
    var recordingMeetingID: UUID? {
        if case .recording(let id) = recordingState { id } else { nil }
    }

    /// The meeting being recorded or saved. Its folder and transcript are still being written,
    /// so it must not be deleted or retranscribed.
    var activeMeetingID: UUID? {
        switch recordingState {
        case .recording(let id), .finishing(let id): id
        case .idle, .starting: nil
        }
    }

    // MARK: - Lifecycle

    /// Called once at launch. Not part of init so previews and tests stay passive.
    func activate() {
        closeInterruptedRecordings()
        backgroundTasks.append(Task { [weak self] in
            await self?.recoverAudio()
            await self?.resumePostProcessing()
        })
        refresh()

        settings.detectionChanged = { [weak self] in
            guard let self else { return }
            services.detector.update(options: settings.detectionOptions)
        }
        services.detector.start(options: settings.detectionOptions)

        settings.mcpEnabledChanged = { [weak self] in self?.updateMCPServer() }
        updateMCPServer()

        let suggestions = services.detector.suggestions
        backgroundTasks.append(Task { [weak self] in
            for await suggestion in suggestions {
                self?.handle(suggestion)
            }
        })
        backgroundTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.refresh()
            }
        })
    }

    /// Cheap state that can go stale: next calendar meeting and model availability.
    func refresh() {
        let wasAvailable = intelligenceAvailability == .available
        intelligenceAvailability = services.intelligence.availability
        if !wasAvailable, intelligenceAvailability == .available, resumesOwedWork {
            Task { [weak self] in await self?.resumePostProcessing() }
        }
        upcomingMeeting = settings.detectCalendar && services.calendar.hasAccess
            ? services.calendar.next(within: 8 * 3600)
            : nil
    }

    /// The user picked another language model or changed its server.
    private func updateIntelligence() {
        services.intelligence.configure(settings.intelligenceConfiguration)
        refresh()
        // A session keeps the model it was made with, so every chat starts a new one.
        for chat in chats.values {
            chat.invalidateSession()
        }
    }

    private func updateMCPServer() {
        if settings.mcpEnabled {
            mcpServer.start()
        } else {
            mcpServer.stop()
        }
    }

    func closeInterruptedRecordings() {
        let recording = Meeting.Status.recording.rawValue
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.statusRaw == recording })
        for meeting in (try? context.fetch(descriptor)) ?? [] {
            meeting.status = .ready
            meeting.needsPostProcessing = true
            if let last = meeting.segments.map(\.end).max() {
                meeting.duration = max(meeting.duration, last)
            }
        }
        try? context.save()
    }

    /// Gives meetings whose recording never got its final file their audio back from the part
    /// files: ones interrupted by a crash or quit, and ones whose mixdown failed at stop.
    ///
    /// Safe to run again after an interruption: the mixdown only puts `audio.m4a` in place once
    /// it is complete, and the parts are removed only after that, so a later run either adopts
    /// the finished file or mixes the parts again.
    func recoverAudio() async {
        // A quit while the optional models were at work leaves their input behind. Meetings
        // whose work is still owed are skipped: the resume picks up their parts, and cleans up.
        let owed = ((try? context.fetch(Self.owedWork)) ?? []).map(\.id)
        RecordingRecovery.removeStaleTracks(
            skipping: Set(enhancing.keys).union(owed).union([activeMeetingID].compactMap { $0 }),
            recordings: cleanupDirectory)
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { !$0.hasAudio })
        let ids = ((try? context.fetch(descriptor)) ?? []).map(\.id)
        for id in ids where !Task.isCancelled {
            // A recording started meanwhile is writing parts into its folder right now.
            guard id != activeMeetingID else { continue }
            let duration: TimeInterval?
            do {
                duration = try await RecordingRecovery.recover(folder: RecordingFiles.folder(for: id))
            } catch {
                // The parts stay for the next launch. An alert at every launch about a file that
                // will not mix would not help the user.
                RecordingRecovery.log.error("Recovering \(id, privacy: .public) failed: \(error)")
                continue
            }
            // Checked again: the meeting may have been deleted or started recording meanwhile.
            guard let duration, id != activeMeetingID, let meeting = meeting(with: id) else { continue }
            meeting.hasAudio = true
            meeting.duration = duration
            try? context.save()
        }
    }

    private static var owedWork: FetchDescriptor<Meeting> {
        FetchDescriptor<Meeting>(
            predicate: #Predicate { $0.needsPostProcessing == true },
            sortBy: [SortDescriptor(\.startDate)]
        )
    }

    /// Picks up the work after a recording that a quit, relaunch or crash cut short, and
    /// summaries that waited for the language model. At launch this has to run after
    /// `recoverAudio`, which gives interrupted recordings their audio first.
    func resumePostProcessing() async {
        resumesOwedWork = true
        // One pass at a time, so a resume never runs the models for two meetings at once. A
        // request during a pass gets another pass, since a meeting it passed may be workable now.
        guard !isResumingPostProcessing else {
            resumeRequested = true
            return
        }
        isResumingPostProcessing = true
        defer { isResumingPostProcessing = false }
        repeat {
            resumeRequested = false
            let ids = ((try? context.fetch(Self.owedWork)) ?? []).map(\.id)
            for id in ids where !Task.isCancelled {
                // Looked up again: the meeting may have been deleted during the last one.
                guard let meeting = meeting(with: id), meeting.needsPostProcessing == true,
                      id != activeMeetingID, !postProcessing.contains(id), enhancing[id] == nil,
                      !retranscribing.contains(id), summaryActivity[id]?.isRunning != true
                else { continue }
                await resumePostProcessing(of: meeting)
            }
        } while resumeRequested && !Task.isCancelled
    }

    private func resumePostProcessing(of meeting: Meeting) async {
        let id = meeting.id
        postProcessing.insert(id)
        defer { postProcessing.remove(id) }
        let folder = RecordingFiles.folder(for: id)
        if meeting.hasAudio, RecordingRecovery.hasParts(in: folder) {
            // Claimed before anything is awaited, like after a stop.
            enhancing[id] = EnhancementActivity(step: settings.enhancedTranscription ? .transcribing : .identifyingSpeakers)
            let plan = await enhancementPlan(for: Locale(identifier: meeting.localeIdentifier))
            let tracks = await RecordingRecovery.takeLeftoverTracks(
                in: folder, render: !plan.isEmpty && isStored(meeting))
            // The word timings were only ever in memory, so the lines are split without them.
            await runEnhancement(
                on: meeting, audio: .tracks(tracks), plan: tracks.isEmpty ? EnhancementPlan() : plan, claimed: true)
            for url in tracks.values {
                try? FileManager.default.removeItem(at: url)
            }
        }
        await completePostProcessing(of: meeting)
    }

    /// The last steps after a recording, shared by the stop and the resume: the summary, then
    /// the project suggestion, then the meeting no longer owes any work. A summary that could
    /// not be written for want of a model keeps it owed, for when the model becomes available.
    private func completePostProcessing(of meeting: Meeting) async {
        var summaryOwed = false
        if isStored(meeting), settings.autoSummarize, !meeting.segments.isEmpty, meeting.summary == nil {
            await summarize(meeting)
            // `summarize` refreshed the availability. A model the user turned off, or one this
            // Mac can never run, is not waited for: the summary would otherwise turn up for
            // every old meeting at once the day a model is chosen.
            let waitable: [IntelligenceAvailability] = [.appleIntelligenceNotEnabled, .modelNotReady, .notConfigured]
            summaryOwed = isStored(meeting) && meeting.summary == nil && waitable.contains(intelligenceAvailability)
        }
        // A summary runs the suggestion itself. Without one, people and title still work,
        // which matters most where no language model is available.
        if isStored(meeting), meeting.summary == nil {
            await suggestProject(for: meeting)
        }
        guard isStored(meeting), !summaryOwed else { return }
        meeting.needsPostProcessing = nil
        try? context.save()
    }

    // MARK: - Recording

    func toggleRecording() async {
        switch recordingState {
        case .idle: await startRecording()
        case .recording: await stopRecording()
        case .starting, .finishing: break
        }
    }

    /// Every recording problem goes through here: `errorMessage` only shows in the menu bar
    /// popover, which is closed during a meeting.
    private func report(_ message: String) {
        errorMessage = message
        services.alerts.show(message)
    }

    func startRecording(from suggestion: MeetingSuggestion? = nil) async {
        guard recordingState == .idle else { return }
        recordingState = .starting
        errorMessage = nil
        lastRecording = nil
        services.hints.hide()

        let event = suggestion?.event ?? (services.calendar.hasAccess ? services.calendar.current() : nil)
        let now = Date.now
        let locale = settings.transcriptionLocale
        let meeting = Meeting(
            title: event?.title ?? Self.placeholderTitle(appName: suggestion?.appName, date: now),
            hasCustomTitle: event != nil,
            startDate: now,
            localeIdentifier: locale.identifier
        )
        meeting.sourceAppName = suggestion?.appName
        meeting.sourceAppBundleID = suggestion?.bundleID
        meeting.calendarEventID = event?.id
        meeting.attendees = event?.attendees ?? []

        let folder = RecordingFiles.folder(for: meeting.id)
        // Decided now because the recorder has to know at stop whether to keep each source
        // on its own. A model installed during the meeting applies from the next one.
        let plan = await enhancementPlan(for: locale)
        recordingPlan = plan
        let recorder = services.makeRecorder(folder, !plan.isEmpty)
        let streams: CaptureStreams
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            streams = try await recorder.start()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            // The start may have come from a notification button, with no popover to show it.
            report(error.localizedDescription)
            recordingState = .idle
            return
        }

        context.insert(meeting)
        // Autosave can be seconds away. A crash before it would leave the folder and its part
        // files with no meeting to recover them into.
        try? context.save()
        self.recorder = recorder
        unavailableSources = streams.unavailable
        // Never carried over: a mute left on from the last call would silently lose the
        // user's side of this one.
        isMicrophoneMuted = false
        mutedSince = nil
        liveLines = []
        liveWords = [:]
        volatileText = [:]
        levels = AudioLevels()
        levelHistory.reset()
        recordingStartDate = now
        recordingState = .recording(meeting.id)
        services.detector.setRecording(true)
        // Only the recurring event can be judged this early, and it is what lets the
        // suggestion be there while the meeting is still running.
        Task { [weak self] in await self?.suggestProject(for: meeting, seriesOnly: true) }

        levelsTask = Task { [weak self] in
            for await levels in streams.levels {
                guard let self else { return }
                self.levels = levels
                levelHistory.record(levels, at: .now, silencing: silencedSources)
            }
        }
        // Ends by itself: the recorder finishes the stream when it stops.
        Task { [weak self] in
            for await issue in streams.issues {
                self?.report(issue.message)
            }
        }

        // A recording without a transcript is still worth keeping (it can be transcribed from
        // the file later), so a transcription failure does not abort the recording.
        //
        // The wiring happens inside the task rather than after awaiting it here: a stop that
        // waits for the same task has to find the transcriber and its updates in place when it
        // resumes, and the order in which two waiters resume is not defined.
        let transcriber = services.makeTranscriber()
        let contextualStrings = meeting.attendees + (event.map { [$0.title] } ?? [])
        let startTask = Task { [weak self] in
            do {
                let updates = try await transcriber.start(
                    streams: streams,
                    locale: locale,
                    contextualStrings: contextualStrings
                )
                // A stop that gave up waiting for this start has already moved on, maybe to
                // the next recording, whose transcriber this would replace.
                guard let self, activeMeetingID == meeting.id else { return }
                self.transcriber = transcriber
                updatesTask = Task { [weak self] in
                    for await event in updates {
                        // Cancelled by a stop that gave up waiting. An event already buffered
                        // would otherwise still be delivered.
                        guard !Task.isCancelled else { return }
                        switch event {
                        case .update(let update): self?.apply(update, to: meeting)
                        case .issue(let issue): self?.report(issue.message)
                        }
                    }
                }
            } catch {
                guard let self, activeMeetingID == meeting.id else { return }
                report("Live transcription is unavailable: \(error.localizedDescription)")
            }
        }
        transcriberStartTask = startTask
        await startTask.value
    }

    func stopRecording() async {
        guard case .recording(let meetingID) = recordingState, let recorder else { return }
        recordingState = .finishing(meetingID)
        services.hints.hide()
        // A task of its own so `finishRecording` can wait for a stop that someone else began.
        let task = Task { await finish(meetingID, recorder: recorder) }
        stopTask = task
        await task.value
    }

    private func finish(_ meetingID: UUID, recorder: any AudioRecording) async {
        let output = await recorder.stop()
        let elapsed = recordingStartDate.map { Date.now.timeIntervalSince($0) } ?? 0
        // The recorder only leaves parts behind when the mixdown failed.
        let mixdownFailed = output.audioURL == nil
            && RecordingRecovery.hasParts(in: RecordingFiles.folder(for: meetingID))
        // Saved before waiting on the transcriber, which can take a while when the speech model
        // is still downloading. A quit or crash during that wait keeps the audio.
        if let meeting = meeting(with: meetingID) {
            // The mix can be shorter than the meeting (or missing); never report less than
            // the time that actually passed.
            meeting.duration = output.audioURL == nil ? max(output.duration, elapsed) : output.duration
            meeting.hasAudio = output.audioURL != nil
            try? context.save()
        }

        let startTask = transcriberStartTask
        let drain = Task { [weak self] in
            await startTask?.value
            // A start that only returns after the deadline finds the next recording in place,
            // whose transcriber this must not finish.
            guard let self, activeMeetingID == meetingID else { return }
            let transcriber = self.transcriber
            let updatesTask = self.updatesTask
            await transcriber?.finish()
            // The update stream ends after the last final result, so this drains everything.
            await updatesTask?.value
        }
        if await !Self.wait(for: drain, upTo: transcriptDrainLimit) {
            // Every line received so far is already on the meeting. Later ones would land on
            // it after the stop, and in the state of the next recording.
            updatesTask?.cancel()
            report(String(localized: "The live transcript of this recording may be incomplete. You can transcribe it again from the Library."))
        }
        levelsTask?.cancel()

        if let meeting = meeting(with: meetingID) {
            closeMutedRange(at: meeting.duration, in: meeting)
            meeting.status = .ready
            meeting.needsPostProcessing = true
            try? context.save()
            lastRecording = FinishedRecording(meetingID: meetingID, date: .now)
            contentChanged(in: meetingID)
            let words = liveWords
            let holdsTracks = output.holdsTracks
            if holdsTracks {
                // Claimed before anything is awaited, so Transcribe Again or Identify Speakers
                // can't start alongside this run, and the launch cleanup leaves its files alone.
                enhancing[meetingID] = EnhancementActivity(
                    step: recordingPlan.transcribe ? .transcribing : .identifyingSpeakers)
            }
            postProcessing.insert(meetingID)
            // Not awaited: the recorder is free for the next meeting while the models work.
            // The summary waits for them so it is written from the final transcript.
            Task {
                defer { postProcessing.remove(meetingID) }
                if holdsTracks {
                    let plan = await enhancementPlan(for: Locale(identifier: meeting.localeIdentifier))
                    let render = !plan.isEmpty && isStored(meeting)
                    let tracks = await recorder.takeTracks(render: render)
                    // Without any track there's nothing to work from, but the call still drops the claim.
                    await runEnhancement(
                        on: meeting, audio: .tracks(tracks), plan: tracks.isEmpty ? EnhancementPlan() : plan,
                        words: words, claimed: true)
                    for url in tracks.values {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
                await completePostProcessing(of: meeting)
            }
        } else if output.holdsTracks {
            Task { _ = await recorder.takeTracks(render: false) }
        }
        // Set last so it is not replaced by a transcription error reported during the drain.
        if mixdownFailed {
            report(String(localized: "Memoir could not save the audio of this recording. It will try again the next time it opens."))
        }

        self.recorder = nil
        transcriber = nil
        transcriberStartTask = nil
        stopTask = nil
        levelsTask = nil
        updatesTask = nil
        recordingStartDate = nil
        isMicrophoneMuted = false
        mutedSince = nil
        liveWords = [:]
        volatileText = [:]
        levels = AudioLevels()
        services.detector.setRecording(false)
        recordingState = .idle
    }

    /// Waits for `work` until `limit`, and returns whether it finished in time. Past the limit
    /// `work` carries on unobserved. Not a task group: that waits for all of its children on
    /// the way out, and the speech framework calls inside `work` do not respond to cancellation.
    private static func wait(for work: Task<Void, Never>, upTo limit: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let gate = FirstResult(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                gate.resume(false)
            }
            Task {
                await work.value
                gate.resume(true)
                timer.cancel()
            }
        }
    }

    /// Brings a recording that is starting, running or being saved to a finished file. Unlike
    /// `stopRecording` it also waits out the transitional states, which is what quitting and
    /// the Stop shortcut need.
    @discardableResult
    func finishRecording() async -> FinishOutcome {
        // A start can sit behind a permission prompt for as long as the user likes. Quitting
        // should not wait on that forever. A stop is different: it ends on its own, and giving
        // up on it would lose the audio mix and the transcript tail.
        let deadline = Date.now.addingTimeInterval(15)
        while recordingState == .starting, Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let meetingID = activeMeetingID
        switch recordingState {
        case .recording:
            await stopRecording()
        case .finishing:
            await stopTask?.value
        case .starting:
            return .stillStarting
        case .idle:
            break
        }
        try? context.save()
        guard let meetingID, let meeting = meeting(with: meetingID) else { return .notStarted }
        return meeting.hasAudio ? .saved(meetingID) : .savedWithoutAudio(meetingID)
    }

    /// Sources whose meter should read as silence. After a mute the microphone meter still
    /// takes its release time to fall, which would draw as speech that was never recorded.
    private var silencedSources: Set<AudioSource> {
        isMicrophoneMuted ? unavailableSources.union([.microphone]) : unavailableSources
    }

    func toggleMicrophoneMuted() async {
        await setMicrophoneMuted(!isMicrophoneMuted)
    }

    func setMicrophoneMuted(_ muted: Bool) async {
        guard case .recording(let meetingID) = recordingState, let recorder,
              !unavailableSources.contains(.microphone),
              muted != isMicrophoneMuted, !isChangingMute
        else { return }
        // Two changes in flight could reach the capture queue out of order and leave the audio
        // disagreeing with this state, so a request during a change is dropped.
        isChangingMute = true
        defer { isChangingMute = false }

        let time = await recorder.setMicrophoneMuted(muted)
        // Stopped meanwhile. `stopRecording` has already closed any open range and reset the state.
        guard recordingState == .recording(meetingID), let meeting = self.meeting(with: meetingID) else { return }
        if muted {
            guard let time else { return }
            mutedSince = time
            isMicrophoneMuted = true
            // Otherwise half-recognized speech stays on screen until the recognizer finalizes
            // on the silence.
            volatileText[.me] = nil
        } else {
            isMicrophoneMuted = false
            let elapsed = recordingStartDate.map { Date.now.timeIntervalSince($0) } ?? 0
            closeMutedRange(at: time ?? elapsed, in: meeting)
        }
    }

    /// Written to the meeting right away, so a crash later in the recording keeps the range.
    private func closeMutedRange(at end: TimeInterval, in meeting: Meeting) {
        guard let start = mutedSince else { return }
        mutedSince = nil
        meeting.mutedRanges.append(MutedRange(start: start, end: max(start, end)))
    }

    private func apply(_ update: TranscriptUpdate, to meeting: Meeting) {
        // Deleted while late lines were still arriving. Attaching a segment to it would trap.
        guard isStored(meeting) else { return }
        guard update.isFinal else {
            volatileText[update.speaker] = update.text
            return
        }
        volatileText[update.speaker] = nil
        let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let line = TranscriptLine(speaker: update.speaker, start: update.start, end: update.end, text: text)
        // The two speakers finalize independently, so a line can arrive slightly out of order.
        let index = liveLines.lastIndex { $0.start <= line.start }.map { $0 + 1 } ?? 0
        liveLines.insert(line, at: index)
        if let words = update.words { liveWords[line.id] = words }

        let segment = TranscriptSegment(line: line)
        context.insert(segment)
        segment.meeting = meeting
    }

    private static func placeholderTitle(appName: String?, date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return appName.map { "\($0) Meeting at \(time)" } ?? "Meeting at \(time)"
    }

    // MARK: - Suggestions

    private func handle(_ suggestion: MeetingSuggestion) {
        switch (suggestion.kind, recordingState) {
        case (.start, .idle):
            break
        case (.stop, .recording) where settings.suggestStopping:
            break
        default:
            return
        }

        let muteApp: (() -> Void)? = suggestion.bundleID.map { bundleID in
            { [weak self] in
                self?.settings.mutedBundleIDs.insert(bundleID)
                self?.services.hints.hide()
            }
        }
        services.hints.show(suggestion, style: settings.menuBarTips ? .menuBarTip : .notification, actions: MeetingHintActions(
            accept: { [weak self] in
                guard let self else { return }
                services.hints.hide()
                Task {
                    switch suggestion.kind {
                    case .start: await self.startRecording(from: suggestion)
                    case .stop: await self.stopRecording()
                    }
                }
            },
            dismiss: { [weak self] in
                self?.services.detector.dismissed(suggestion)
                self?.services.hints.hide()
            },
            muteApp: muteApp
        ))
    }

    #if DEBUG
    /// Shows a suggestion as if the detector had sent it, to check the hint without a call.
    func debugSuggest(_ suggestion: MeetingSuggestion) {
        handle(suggestion)
    }
    #endif

    // MARK: - Summary and transcript

    func summarize(_ meeting: Meeting) async {
        let id = meeting.id
        guard summaryActivity[id]?.isRunning != true else { return }
        let lines = meeting.sortedLines
        guard !lines.isEmpty else { return }

        refresh()
        guard intelligenceAvailability == .available else { return }

        summaryActivity[id] = SummaryActivity()
        let request = SummaryRequest(
            lines: lines,
            attendees: meeting.attendees,
            date: meeting.startDate,
            locale: Locale(identifier: meeting.localeIdentifier),
            instructions: summaryInstructions(for: meeting.project)
        )
        var finished = false
        do {
            for try await progress in services.intelligence.summarize(request) {
                // Deleted while the model was still writing. Touching the model now would trap.
                guard isStored(meeting) else { return }
                switch progress {
                case .condensing(let fraction):
                    summaryActivity[id]?.condensing = fraction
                case .partial(let draft):
                    summaryActivity[id]?.condensing = nil
                    summaryActivity[id]?.draft = draft
                case .finished(let summary):
                    meeting.summary = summary
                    let title = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !meeting.hasCustomTitle, !title.isEmpty {
                        meeting.title = title
                    }
                    try? context.save()
                    contentChanged(in: id)
                    finished = true
                }
            }
            summaryActivity[id] = nil
            // After the activity is cleared, so the summary does not look busy while the model
            // is asked about the project.
            if finished, isStored(meeting) {
                await suggestProject(for: meeting)
            }
        } catch {
            guard isStored(meeting) else { return }
            summaryActivity[id] = SummaryActivity(isRunning: false, error: error.localizedDescription)
        }
    }

    /// Replaces the transcript with one made from the saved audio file.
    func retranscribe(_ meeting: Meeting) async {
        let id = meeting.id
        guard let url = meeting.audioURL, !retranscribing.contains(id), enhancing[id] == nil,
              activeMeetingID != id
        else { return }
        // Marked before the plan is awaited, so a second click can't start another run.
        retranscribing.insert(id)
        defer { retranscribing.remove(id) }
        let plan = await enhancementPlan(for: Locale(identifier: meeting.localeIdentifier))
        transcriptionErrors[id] = nil
        if plan.transcribe {
            // The optional model does both steps in one go. There's no await between here and
            // runEnhancement claiming the meeting, so nothing can start in between.
            retranscribing.remove(id)
            await runEnhancement(on: meeting, audio: .mixed(url), plan: plan)
            // runEnhancement keeps the old transcript when the model heard nothing, which for a
            // meeting without one would otherwise leave the button doing nothing visible.
            if isStored(meeting), meeting.segments.isEmpty, enhancementErrors[id] == nil {
                transcriptionErrors[id] = String(localized: "No speech was found in this recording.")
            }
            return
        }

        var lines: [TranscriptLine] = []
        // Lets speaker identification split a line that spans two people.
        var words: [UUID: [TimedWord]] = [:]
        do {
            let locale = Locale(identifier: meeting.localeIdentifier)
            for try await update in services.makeTranscriber().transcribe(file: url, locale: locale)
            where update.isFinal {
                let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let line = TranscriptLine(speaker: update.speaker, start: update.start, end: update.end, text: text)
                lines.append(line)
                if let lineWords = update.words { words[line.id] = lineWords }
            }
        } catch {
            if isStored(meeting) { transcriptionErrors[id] = error.localizedDescription }
            return
        }
        guard isStored(meeting) else { return }
        // Only swap once the new transcript is complete, so a failure keeps the old one.
        guard !lines.isEmpty else {
            transcriptionErrors[id] = String(localized: "No speech was found in this recording.")
            return
        }
        replaceTranscript(of: meeting, with: lines)
        if plan.identifySpeakers {
            // Released by hand rather than by the defer above, which would only run after
            // the speakers were identified and keep the "transcribing" state up meanwhile.
            retranscribing.remove(id)
            await runEnhancement(on: meeting, audio: .mixed(url), plan: plan, words: words)
        }
    }

    private func replaceTranscript(of meeting: Meeting, with lines: [TranscriptLine]) {
        for segment in meeting.segments {
            context.delete(segment)
        }
        for line in lines {
            let segment = TranscriptSegment(line: line)
            context.insert(segment)
            segment.meeting = meeting
        }
        try? context.save()
        contentChanged(in: meeting.id)
    }

    // MARK: - Optional models

    func enhancementPlan(for locale: Locale) async -> EnhancementPlan {
        var plan = EnhancementPlan()
        if settings.identifySpeakers {
            plan.identifySpeakers = await services.optionalModels.isInstalled(.speakerIdentification)
        }
        if settings.enhancedTranscription, services.enhancer.supportsTranscription(in: locale) {
            plan.transcribe = await services.optionalModels.isInstalled(.enhancedTranscription)
        }
        return plan
    }

    /// Tells the speakers of an existing recording apart, keeping its text.
    func identifySpeakers(in meeting: Meeting) async {
        guard let url = meeting.audioURL, !retranscribing.contains(meeting.id), activeMeetingID != meeting.id,
              !meeting.segments.isEmpty
        else { return }
        var plan = await enhancementPlan(for: Locale(identifier: meeting.localeIdentifier))
        plan.transcribe = false
        await runEnhancement(on: meeting, audio: .mixed(url), plan: plan)
    }

    /// Swaps in the new transcript only once it is complete, so a failure keeps the old one.
    private func runEnhancement(
        on meeting: Meeting,
        audio: EnhancementRequest.Audio,
        plan: EnhancementPlan,
        words: [UUID: [TimedWord]] = [:],
        claimed: Bool = false
    ) async {
        let id = meeting.id
        guard claimed || (enhancing[id] == nil && !retranscribing.contains(id)) else { return }
        // Also on the early returns, so a claim made by the caller never sticks.
        defer { enhancing[id] = nil }
        guard !plan.isEmpty, isStored(meeting) else { return }
        enhancing[id] = EnhancementActivity(step: plan.transcribe ? .transcribing : .identifyingSpeakers)
        enhancementErrors[id] = nil

        let request = EnhancementRequest(
            audio: audio,
            locale: Locale(identifier: meeting.localeIdentifier),
            lines: meeting.sortedLines,
            words: words,
            transcribe: plan.transcribe,
            identifySpeakers: plan.identifySpeakers
        )
        var result: [TranscriptLine]?
        do {
            for try await progress in services.enhancer.enhance(request) {
                switch progress {
                case .transcribing(let fraction):
                    enhancing[id] = EnhancementActivity(step: .transcribing, progress: fraction)
                case .identifyingSpeakers(let fraction):
                    enhancing[id] = EnhancementActivity(step: .identifyingSpeakers, progress: fraction)
                case .finished(let lines):
                    result = lines
                }
            }
        } catch {
            if isStored(meeting) { enhancementErrors[id] = error.localizedDescription }
            return
        }
        // An empty result means the models heard nothing, which is no reason to throw away
        // what the live transcript has.
        guard isStored(meeting), let result, !result.isEmpty else { return }
        if plan.identifySpeakers {
            // The voices are numbered afresh, so the old names would land on other people.
            meeting.speakerNames = [:]
        }
        replaceTranscript(of: meeting, with: result)
    }

    /// An empty name goes back to "Speaker N".
    func renameSpeaker(_ voice: Int, to name: String, in meeting: Meeting) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var names = meeting.speakerNames
        guard names[voice] ?? "" != name else { return }
        names[voice] = name.isEmpty ? nil : name
        meeting.speakerNames = names
        try? context.save()
        contentChanged(in: meeting.id)
    }

    /// Names given to speakers in other meetings, most recent first. People who meet without a
    /// calendar invite, around one microphone, are usually the same few people every time.
    func recentSpeakerNames(excluding meeting: Meeting, limit: Int = 8) -> [String] {
        let id = meeting.id
        var descriptor = FetchDescriptor<Meeting>(
            predicate: #Predicate { $0.speakerNamesData != nil && $0.id != id },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        // Enough meetings to find the regulars without decoding the whole library.
        descriptor.fetchLimit = 40
        let meetings = (try? context.fetch(descriptor)) ?? []
        var seen = Set<String>()
        var names: [String] = []
        for other in meetings {
            for name in other.speakerNames.sorted(by: { $0.key < $1.key }).map(\.value) {
                let key = SpeakerNameSuggestions.normalized(name)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                names.append(name)
                if names.count == limit { return names }
            }
        }
        return names
    }

    /// The people who usually speak in the meeting's project, most frequent first, along with
    /// that project. Falls back to the suggested project, since in-person meetings usually get
    /// named before anyone files them, and a wrong guess only means a few unhelpful names.
    func speakerRegulars(for meeting: Meeting) -> (project: Project, regulars: [SpeakerRegular])? {
        guard let project = meeting.project ?? suggestedProject(for: meeting) else { return nil }
        let names = project.meetings
            .filter { $0.id != meeting.id && $0.speakerNamesData != nil }
            .sorted { $0.startDate > $1.startDate }
            .map { $0.speakerNames.sorted { $0.key < $1.key }.map(\.value) }
        let regulars = SpeakerRegulars.rank(names)
        return regulars.isEmpty ? nil : (project, regulars)
    }

    /// Whether a numbered voice can be picked as the user. Only when nobody is the user yet:
    /// the recording could not tell, as in a meeting around one microphone, or the user took
    /// back a wrong match with "This Isn't Me".
    func canPickUser(in meeting: Meeting) -> Bool {
        !meeting.segments.contains { $0.speaker == .me }
    }

    /// Makes a numbered voice the user, or gives it its number back. The lines keep their voice
    /// either way, which is what lets the choice be undone.
    func setUser(_ isUser: Bool, voice: Int, in meeting: Meeting) {
        // On a call the other voices are `.others`, and a voice that is not the user joins them.
        let others: Speaker = meeting.segments.contains { $0.speaker == .others } ? .others : .unknown
        let to: Speaker = isUser ? .me : others
        let segments = meeting.segments.filter { $0.voiceIndex == voice && ($0.speaker == .me) != isUser }
        guard !segments.isEmpty, !isUser || canPickUser(in: meeting) else { return }
        for segment in segments {
            segment.speakerRaw = to.rawValue
        }
        try? context.save()
        contentChanged(in: meeting.id)
    }

    func dismissEnhancementError(for meetingID: UUID) {
        enhancementErrors[meetingID] = nil
    }

    /// Chat sessions index the store when they are created and would keep answering from
    /// the old transcript or summary.
    private func contentChanged(in meetingID: UUID) {
        mcpServer.libraryChanged()
        chats[.library]?.invalidateSession()
        chats[.meeting(meetingID)]?.invalidateSession()
        if let projectID = meeting(with: meetingID)?.project?.id {
            chats[.project(projectID)]?.invalidateSession()
        }
    }

    // MARK: - Library

    /// False once the meeting was deleted. Long-running work holds on to the model object and
    /// has to check before writing to it.
    private func isStored(_ meeting: Meeting) -> Bool {
        !meeting.isDeleted && meeting.modelContext != nil
    }

    func meeting(with id: UUID) -> Meeting? {
        var descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    func rename(_ meeting: Meeting, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != meeting.title else { return }
        meeting.title = title
        meeting.hasCustomTitle = true
        contentChanged(in: meeting.id)
    }

    func toggleActionItem(_ task: String, in meeting: Meeting) {
        if let index = meeting.completedActionItems.firstIndex(of: task) {
            meeting.completedActionItems.remove(at: index)
        } else {
            meeting.completedActionItems.append(task)
        }
    }

    func delete(_ meeting: Meeting) {
        guard activeMeetingID != meeting.id else { return }
        let id = meeting.id
        chats[.meeting(id)]?.stop()
        chats[.meeting(id)] = nil
        chats[.library]?.invalidateSession()
        if let projectID = meeting.project?.id {
            chats[.project(projectID)]?.invalidateSession()
        }
        summaryActivity[id] = nil
        transcriptionErrors[id] = nil
        enhancementErrors[id] = nil
        if librarySelection == id { librarySelection = nil }
        if lastRecording?.meetingID == id { lastRecording = nil }
        context.delete(meeting)
        try? context.save()
        mcpServer.libraryChanged()
        try? FileManager.default.removeItem(at: RecordingFiles.folder(for: id))
    }

    // MARK: - Projects

    func project(with id: UUID) -> Project? {
        var descriptor = FetchDescriptor<Project>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// Without a colour, the project gets the next one no other project has.
    @discardableResult
    func createProject(name: String, color: ProjectColor? = nil, symbol: String = Project.defaultSymbol) -> Project {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = color ?? ProjectColor.next(avoiding: ((try? context.fetch(FetchDescriptor<Project>())) ?? []).map(\.color))
        let project = Project(
            name: trimmed.isEmpty ? String(localized: "New Project") : trimmed,
            color: color,
            symbol: symbol
        )
        context.insert(project)
        projectsChanged()
        return project
    }

    /// Nil leaves a value as it is, and so does a name that is empty once trimmed.
    func updateProject(_ project: Project, name: String? = nil, color: ProjectColor? = nil, symbol: String? = nil) {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            project.name = name
        }
        if let color { project.color = color }
        if let symbol { project.symbol = symbol }
        projectsChanged(meetingIDs: project.meetings.map(\.id))
    }

    /// The instructions summaries of a project's meetings are written with: the project's
    /// own when it has any, the general ones otherwise and for meetings in no project.
    func summaryInstructions(for project: Project?) -> SummaryInstructions {
        project?.summaryInstructions ?? settings.summaryInstructions
    }

    /// Nil makes the project follow the general instructions again. Existing summaries stay
    /// as they are until they are regenerated.
    func setSummaryInstructions(_ instructions: SummaryInstructions?, for project: Project) {
        guard project.summaryInstructions != instructions else { return }
        project.summaryInstructions = instructions
        try? context.save()
    }

    /// Keeps the meetings and deletes the project's own chat.
    func deleteProject(_ project: Project) {
        let id = project.id
        let members = project.meetings
        // The nullify rule should do this, but SwiftData has had bugs that left the link on
        // the other side of a parent delete in place.
        for meeting in members {
            meeting.project = nil
        }
        let suggested = FetchDescriptor<Meeting>(predicate: #Predicate { $0.suggestedProjectID == id })
        for meeting in (try? context.fetch(suggested)) ?? [] {
            meeting.suggestedProjectID = nil
            meeting.suggestionReasonRaw = nil
        }
        // A response still streaming would otherwise try to save into the deleted project.
        chats[.project(id)]?.stop()
        chats[.project(id)] = nil
        // Explicit for the same reason, and the cost of a miss is worse here: a message that
        // outlives its project shows up in the Ask Memoir conversation.
        for message in project.messages {
            context.delete(message)
        }
        context.delete(project)
        projectsChanged(meetingIDs: members.map(\.id))
    }

    /// Filing by hand. Also settles any pending suggestion, and taking a meeting out of a
    /// project counts as declining that project for it.
    func assign(_ meeting: Meeting, to project: Project?) {
        let old = meeting.project
        meeting.suggestedProjectID = nil
        meeting.suggestionReasonRaw = nil
        if old?.id != project?.id {
            var declined = meeting.declinedProjectIDs
            if let old, !declined.contains(old.id) {
                declined.append(old.id)
            }
            // Choosing a project by hand overrides an earlier decline of it.
            if let project {
                declined.removeAll { $0 == project.id }
            }
            meeting.declinedProjectIDs = declined
            meeting.project = project
            if let project { suggestSeries(of: meeting, into: project) }
        }
        projectsChanged(meetingIDs: [meeting.id])
    }

    /// Digests carry the project, so the indexes behind chat and MCP are stale after any of
    /// these changes, like after `contentChanged(in:)`.
    private func projectsChanged(meetingIDs: [UUID] = []) {
        try? context.save()
        mcpServer.libraryChanged()
        chats[.library]?.invalidateSession()
        for id in meetingIDs {
            chats[.meeting(id)]?.invalidateSession()
        }
        // Every project chat, not just the ones named: by now a moved meeting no longer says
        // which project it left, and a session is only rebuilt on the next question anyway.
        for (scope, chat) in chats {
            if case .project = scope { chat.invalidateSession() }
        }
    }

    func chat(for scope: ChatScope) -> ChatController {
        if let existing = chats[scope] { return existing }
        let controller = ChatController(scope: scope, model: self, corpus: corpus)
        chats[scope] = controller
        return controller
    }

    func dismissLastRecording() {
        lastRecording = nil
    }

    /// Takes the title and attendees from the event and passes the names to the transcriber.
    func startRecording(event: CalendarMeeting, appName: String?, bundleID: String?) async {
        await startRecording(from: MeetingSuggestion(kind: .start, appName: appName, bundleID: bundleID, event: event))
    }

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        chat(for: .library).send(question)
        libraryAskRequested = true
        openLibrary()
    }

    func openLibrary(selecting meetingID: UUID? = nil) {
        if let meetingID { librarySelection = meetingID }
        openWindow?(WindowID.library)
        NSApp.activate()
    }

    // MARK: - Project suggestions

    // Memoir only ever proposes a project; the user files. A wrong suggestion costs more trust
    // than a missing one, so every unclear, failed or unavailable case ends in no suggestion,
    // logged but never shown as an error.

    private static let suggestionLog = Logger(subsystem: "Memoir", category: "ProjectSuggestions")
    /// Filed meetings looked at, most recent first. Plenty for people and series signals
    /// without decoding the summaries of a whole library; topic compares fewer still.
    private static let suggestionHistory = 300
    /// Filing one occurrence of a recurring meeting proposes the project for at most this many
    /// others, most recent first.
    private static let seriesFollowUpLimit = 50

    /// Works out a project to propose for a meeting that is in none and stores it on the
    /// meeting (`suggestedProjectID`, `suggestionReason`). `seriesOnly` looks at the recurring
    /// event alone, without embeddings or the model, for a meeting that has just started.
    func suggestProject(for meeting: Meeting, seriesOnly: Bool = false) async {
        let id = meeting.id
        guard settings.suggestProjects, canSuggestProject(for: meeting), !suggestingProjects.contains(id) else { return }
        let projects = (try? context.fetch(FetchDescriptor<Project>())) ?? []
        guard !projects.isEmpty else { return }
        suggestingProjects.insert(id)
        defer { suggestingProjects.remove(id) }

        let profile = meeting.profile
        let candidates = projectCandidates(for: projects)
        let declined = meeting.declinedProjectIDs

        // The recurring event needs neither embeddings nor the model, so it goes first.
        if case .suggest(let projectID, .series) = ProjectScoring.decide(meeting: profile, candidates: candidates, declined: declined) {
            applySuggestion(projectID, reason: .series, to: meeting)
            return
        }
        guard !seriesOnly else { return }

        var similarities: [UUID: Double]?
        if let target = ProjectScoring.topicDigest(profile) {
            let filed = candidates.flatMap(\.meetings).compactMap(ProjectScoring.topicDigest)
            if !filed.isEmpty {
                similarities = await RetrievalIndex(corpus: corpus).similarities(of: target, to: filed)
                guard canSuggestProject(for: meeting) else { return }
            }
        }

        switch ProjectScoring.decide(meeting: profile, candidates: candidates, declined: declined, similarities: similarities) {
        case .none:
            Self.suggestionLog.debug("No project is plausible for \(id, privacy: .public)")
        case .suggest(let projectID, let reason):
            applySuggestion(projectID, reason: reason, to: meeting)
        case .askModel(let shortlist):
            await chooseProject(for: meeting, from: shortlist, candidates: candidates, similarities: similarities ?? [:])
        }
    }

    /// The ambiguous band: the model picks one of the shortlist or none.
    private func chooseProject(
        for meeting: Meeting,
        from shortlist: [ProjectScoring.Score],
        candidates: [ProjectCandidate],
        similarities: [UUID: Double]
    ) async {
        let id = meeting.id
        refresh()
        guard intelligenceAvailability == .available else {
            Self.suggestionLog.debug("Not suggesting a project for \(id, privacy: .public): the model is unavailable")
            return
        }
        let byID = Dictionary(candidates.map { ($0.project.id, $0) }, uniquingKeysWith: { first, _ in first })
        let request = ProjectChoiceRequest(
            meeting: meeting.digest,
            candidates: shortlist.compactMap { score in
                guard let candidate = byID[score.projectID] else { return nil }
                // Most similar first; the stable sort keeps the most recent first among equals.
                let examples = candidate.meetings
                    .enumerated()
                    .sorted { (similarities[$0.element.id] ?? 0, -$0.offset) > (similarities[$1.element.id] ?? 0, -$1.offset) }
                    .prefix(3)
                    .map(\.element.digest)
                return ProjectChoiceRequest.Candidate(project: candidate.project, examples: Array(examples))
            }
        )
        let chosen: UUID?
        do {
            chosen = try await services.intelligence.chooseProject(request)
        } catch {
            Self.suggestionLog.notice("Choosing a project for \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard canSuggestProject(for: meeting) else { return }
        // Checked again here rather than trusted: only the shortlist was offered.
        guard let chosen, let score = shortlist.first(where: { $0.projectID == chosen }) else {
            Self.suggestionLog.debug("The model chose no project for \(id, privacy: .public)")
            return
        }
        applySuggestion(chosen, reason: score.reason, to: meeting)
    }

    /// Files the meeting into its suggested project, as if the user had picked it there.
    /// Returns false when there was nothing to accept, for example because the project was
    /// deleted meanwhile; a suggestion like that is cleared.
    @discardableResult
    func acceptSuggestion(for meeting: Meeting) -> Bool {
        guard let project = suggestedProject(for: meeting) else {
            if meeting.suggestedProjectID != nil {
                meeting.suggestedProjectID = nil
                meeting.suggestionReasonRaw = nil
                try? context.save()
            }
            return false
        }
        assign(meeting, to: project)
        return true
    }

    /// Clears the suggestion and remembers the project as declined, so it is not proposed for
    /// this meeting again. After two declines Memoir stops suggesting for the meeting.
    func dismissSuggestion(for meeting: Meeting) {
        guard let projectID = meeting.suggestedProjectID else { return }
        var declined = meeting.declinedProjectIDs
        if !declined.contains(projectID) {
            declined.append(projectID)
        }
        meeting.declinedProjectIDs = declined
        meeting.suggestedProjectID = nil
        meeting.suggestionReasonRaw = nil
        try? context.save()
    }

    /// The project to offer in the suggestion chip, or nil when there is none to show: no
    /// suggestion, the meeting is already filed, or the project no longer exists.
    func suggestedProject(for meeting: Meeting) -> Project? {
        guard meeting.project == nil, let id = meeting.suggestedProjectID else { return nil }
        return project(with: id)
    }

    /// The tooltip for the suggestion chip, for example "Same recurring meeting as 4 others
    /// in Apollo". Nil whenever `suggestedProject(for:)` is.
    func suggestionExplanation(for meeting: Meeting) -> String? {
        guard let project = suggestedProject(for: meeting) else { return nil }
        let reason = meeting.suggestionReason ?? .topic
        var seriesCount: Int?
        if reason == .series {
            let title = ProjectScoring.normalized(meeting.title)
            seriesCount = project.meetings.filter { other in
                if let event = meeting.calendarEventID, other.calendarEventID == event { return true }
                return meeting.hasCustomTitle && other.hasCustomTitle && ProjectScoring.normalized(other.title) == title
            }.count
        }
        return reason.explanation(projectName: project.name, seriesCount: seriesCount)
    }

    private func canSuggestProject(for meeting: Meeting) -> Bool {
        isStored(meeting)
            && meeting.project == nil
            && meeting.suggestedProjectID == nil
            && meeting.declinedProjectIDs.count < ProjectScoring.maximumDeclines
    }

    private func applySuggestion(_ projectID: UUID, reason: ProjectSuggestionReason, to meeting: Meeting) {
        guard canSuggestProject(for: meeting), !meeting.declinedProjectIDs.contains(projectID),
              project(with: projectID) != nil
        else { return }
        meeting.suggestedProjectID = projectID
        meeting.suggestionReasonRaw = reason.rawValue
        try? context.save()
        Self.suggestionLog.debug("Suggested \(projectID, privacy: .public) for \(meeting.id, privacy: .public) by \(reason.rawValue, privacy: .public)")
    }

    private func projectCandidates(for projects: [Project]) -> [ProjectCandidate] {
        var descriptor = FetchDescriptor<Meeting>(
            predicate: #Predicate { $0.project != nil },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        descriptor.fetchLimit = Self.suggestionHistory
        let filed = (try? context.fetch(descriptor)) ?? []
        var byProject: [UUID: [MeetingProfile]] = [:]
        for meeting in filed {
            guard let projectID = meeting.project?.id else { continue }
            byProject[projectID, default: []].append(meeting.profile)
        }
        return projects
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { ProjectCandidate(project: $0.ref, meetings: byProject[$0.id] ?? []) }
    }

    /// Once one occurrence of a recurring meeting is filed, the other unfiled occurrences get
    /// the same project as a series suggestion. No model and no embeddings, so this is cheap
    /// enough to run on every filing. The caller saves.
    private func suggestSeries(of meeting: Meeting, into project: Project) {
        guard settings.suggestProjects, let event = meeting.calendarEventID, !event.isEmpty else { return }
        let eventID: String? = event
        let meetingID = meeting.id
        let projectID = project.id
        let descriptor = FetchDescriptor<Meeting>(
            predicate: #Predicate { $0.calendarEventID == eventID },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        let siblings = ((try? context.fetch(descriptor)) ?? [])
            .filter { $0.id != meetingID && canSuggestProject(for: $0) && !$0.declinedProjectIDs.contains(projectID) }
            .prefix(Self.seriesFollowUpLimit)
        for sibling in siblings {
            sibling.suggestedProjectID = projectID
            sibling.suggestionReasonRaw = ProjectSuggestionReason.series.rawValue
        }
    }

    // MARK: - Dock presence

    // Memoir is an agent app (LSUIElement). While one of its real windows is open it behaves
    // like a regular app, with Dock icon and main menu, and goes back to the menu bar after.

    func regularWindowAppeared() {
        // Previews show the onboarding window and then suppress it, and going back to the
        // menu bar on the way out would stall the preview (see isRunningForPreviews).
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
        regularWindowCount += 1
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
    }

    func regularWindowDisappeared() {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
        regularWindowCount = max(0, regularWindowCount - 1)
        if regularWindowCount == 0 {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

#if DEBUG
extension AppModel {
    /// Fakes a running recording for previews, no audio capture. Has to live in this file
    /// because the state is `private(set)`.
    func simulateRecording(
        _ meeting: Meeting,
        elapsed: TimeInterval = 754,
        lines: [TranscriptLine] = [],
        volatile: [Speaker: String] = [:],
        levels: AudioLevels = AudioLevels(microphone: 0.55, system: 0.3),
        unavailable: Set<AudioSource> = [],
        microphoneMuted: Bool = false
    ) {
        meeting.status = .recording
        context.insert(meeting)
        recordingState = .recording(meeting.id)
        recordingStartDate = .now.addingTimeInterval(-elapsed)
        liveLines = lines
        volatileText = volatile
        self.levels = levels
        unavailableSources = unavailable
        isMicrophoneMuted = microphoneMuted
        mutedSince = microphoneMuted ? elapsed : nil
        levelHistory.simulateConversation { [weak self] in self?.silencedSources ?? [] }
    }

    /// For the transitional states that have no data of their own.
    func simulate(_ state: RecordingState) {
        recordingState = state
    }

    func simulateTranscribing(_ meeting: Meeting) {
        retranscribing.insert(meeting.id)
    }

    func simulateEnhancing(_ meeting: Meeting, step: EnhancementActivity.Step = .identifyingSpeakers, progress: Double? = 0.4) {
        enhancing[meeting.id] = EnhancementActivity(step: step, progress: progress)
    }

    func simulateEnhancementError(_ meeting: Meeting, message: String) {
        enhancementErrors[meeting.id] = message
    }

    func simulateUpcoming(_ event: CalendarMeeting?) {
        upcomingMeeting = event
    }

    func simulateFinished(_ meeting: Meeting, summarizing: Bool = false) {
        lastRecording = FinishedRecording(meetingID: meeting.id, date: .now.addingTimeInterval(-40))
        if summarizing { summaryActivity[meeting.id] = SummaryActivity() }
    }
}
#endif

/// Resumes a continuation with whichever result comes first and ignores the rest.
private nonisolated final class FirstResult<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ value: Value) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }
}

/// Read access to the store for chat retrieval and the MCP tools, callable from any isolation.
@MainActor
final class StoreCorpus: MeetingLibrary {
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    @MainActor func meetings() async -> [MeetingDigest] {
        let descriptor = FetchDescriptor<Meeting>(sortBy: [SortDescriptor(\.startDate, order: .reverse)])
        return ((try? container.mainContext.fetch(descriptor)) ?? []).map(\.digest)
    }

    @MainActor func lines(of meetingID: UUID) async -> [TranscriptLine] {
        var descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == meetingID })
        descriptor.fetchLimit = 1
        return (try? container.mainContext.fetch(descriptor).first)?.sortedLines ?? []
    }

    @MainActor func completedActionItems(of meetingID: UUID) async -> Set<String> {
        var descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == meetingID })
        descriptor.fetchLimit = 1
        return Set((try? container.mainContext.fetch(descriptor).first)?.completedActionItems ?? [])
    }

    @MainActor func projects() async -> [ProjectRef] {
        ((try? container.mainContext.fetch(FetchDescriptor<Project>())) ?? []).map(\.ref)
    }
}
