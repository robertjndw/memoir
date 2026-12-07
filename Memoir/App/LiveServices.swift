import Foundation

extension Services {
    static var live: Services {
        let calendar = EventKitCalendar()
        return Services(
            makeRecorder: { AudioRecorder(folder: $0, keepTracks: $1) },
            makeTranscriber: { SpeechTranscriptionPipeline() },
            speechModels: SpeechModelManager(),
            optionalModels: FluidModelStore(),
            enhancer: FluidEnhancer(),
            intelligence: IntelligenceRouter(),
            calendar: calendar,
            detector: MeetingDetector(calendar: calendar),
            hints: MeetingHintRouter(),
            alerts: RecordingAlertNotifier(),
            requestSystemAudioAccess: { await SystemAudioTap.requestAccess() }
        )
    }
}
