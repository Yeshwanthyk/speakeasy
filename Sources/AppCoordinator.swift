import Accelerate
import CoreGraphics
import Foundation
import os

protocol AudioCapturing {
    /// Arm the engine at startup. Must be called before `beginRecording()`.
    func prepare() throws
    /// Receive runtime capture recovery and interruption events.
    func setEventHandler(_ handler: @escaping @Sendable (AudioCaptureEvent) -> Void)
    /// Begin accumulating audio only when the engine and input callback are healthy.
    func beginRecording() throws
    /// Stop accumulating; flush and return all captured samples plus capture metadata.
    func endRecording() -> AudioCaptureResult
    /// Stop accumulating and discard the active recording without flushing audio.
    func discardRecording()
    /// Stop the engine entirely. Call at app termination.
    func shutdown()
    func availableInputDevices() -> [MicrophoneDevice]
    func selectedInputDeviceUID() -> String?
    func selectInputDevice(uid: String)
    func microphoneLevelSnapshot() -> MicrophoneLevelSnapshot
    func recordingSampleCount() -> Int
    func recordingSamples(in range: Range<Int>) -> ContiguousArray<Float>
}

extension AudioCapturing {
    /// Re-resolves "System Default" after a routing preference changes.
    func refreshSystemRoute() {}
    func setSampleObserver(_ observer: ((UnsafeBufferPointer<Float>) -> Void)?) {}
    func recordingSampleCount() -> Int { 0 }
    func recordingSamples(in range: Range<Int>) -> ContiguousArray<Float> { [] }
}

protocol Pasting {
    func copy(_ text: String) -> TranscriptDeliveryOutcome
    func paste(_ text: String) -> TranscriptDeliveryOutcome
    func paste(_ text: String, target: TranscriptDeliveryTarget?) -> TranscriptDeliveryOutcome
    /// Called at key-up, while inference runs, so a paste moments later can
    /// skip work it would otherwise do on its critical path.
    func preparePaste()
}

extension Pasting {
    func preparePaste() {}

    func paste(
        _ text: String,
        target: TranscriptDeliveryTarget?
    ) -> TranscriptDeliveryOutcome {
        paste(text)
    }
}

protocol AccessibilityChecking {
    func hasAccessibilityAccess() -> Bool
}

typealias KeyMonitorFactory = (_ callback: @escaping (DictationIntent) -> Void) -> DictationKeyMonitoring?
typealias ASRModelResolver = (_ kind: ASRModelKind) async throws -> ASRModelConfiguration
typealias TranscriberFactory = (_ model: ASRModelConfiguration) throws -> Transcriber
typealias ASRModelArtifactVerifier = (_ model: ASRModelConfiguration) throws -> Void
typealias ASRModelSelectionStore = (_ kind: ASRModelKind) -> Void
typealias InputDeviceSelectionStore = (_ uid: String?) -> Void
typealias DictationShortcutSelectionStore = (_ shortcut: DictationShortcut) -> Void

enum TranscriptCorrectionUpdateError: Error, Equatable {
    case storeUnavailable
}

extension AudioCapture: AudioCapturing {}

struct SystemAccessibilityChecker: AccessibilityChecking {
    func hasAccessibilityAccess() -> Bool {
        Permissions.hasAccessibilityAccess()
    }
}

final class AppCoordinator: @unchecked Sendable {
    private enum State {
        case idle
        case startingCapture(UUID)
        case recording
        case transcribing(UUID, runID: UInt64, didTimeOut: Bool, didCancel: Bool)
        /// A markup session owns the microphone until it finishes or cancels.
        case annotating(UUID)
    }

    /// Readiness of the transcription model.
    private enum WarmupState {
        /// Warmup has not started yet.
        case pending
        /// Warmup is in progress.
        case warming
        /// Model ready — warmup succeeded.
        case ready
        /// Warmup threw; model may still be usable for real transcriptions.
        case failed(Error)

        var isReady: Bool {
            switch self {
            case .ready, .failed: return true
            case .pending, .warming: return false
            }
        }
    }

    private enum Transition {
        case start(UUID, TranscriptionTrace, TranscriptDeliveryTarget)
        case stop(UUID, UInt64, TranscriptionTrace, TranscriptDeliveryTarget)
        case discardCapture(TranscriptionTrace?, notify: Bool)
        case cancelTranscription(UInt64, TranscriptionTrace)
        case finishAnnotation(UUID, cuts: [Int])
        case blocked(TranscriptionTrace, String)
        case ignore(String?)
    }

    private enum TranscriptionSettlement: Equatable {
        case eligible
        case timedOut
        case cancelled
        case stale
    }

    private enum RecordingFeedbackTransition {
        case recording
        case processing
        case hidden
    }

    private enum ModelSwitchStart {
        case start(id: UUID, previousWarmupState: WarmupState)
        case alreadySelected
        case reject(String)
    }

    private static let transcriptionSampleRate: Double = 16_000
    private static let minTranscriptionTimeout: TimeInterval = 30
    /// Minimum active (non-preroll) samples required. 4800 = 300ms at 16kHz.
    private static let minActiveSamples = 4_800

    private let logger = Logger(subsystem: "com.speakeasy.app", category: "app")
    private let audioCapture: AudioCapturing
    private var transcriber: Transcriber
    let paster: Pasting
    let transcriptStore: TranscriptStore?
    let diagnosticsStore: DiagnosticsStore?
    /// Persistent keyboard-to-insertion latency log; nil disables tracing.
    private let e2eTraceStore: E2ETraceStore?
    private let feedback: UserFeedback
    private let accessibilityChecker: AccessibilityChecking
    private let deliveryTargetProvider: DeliveryTargetProviding
    private let hallucinationFilter: HallucinationFilter
    private var transcriptPostProcessor: TranscriptPostProcessor
    private let transcriptCorrectionStore: TranscriptCorrectionStore?
    private var currentASRModelKind: ASRModelKind
    private let asrModelResolver: ASRModelResolver?
    private let transcriberFactory: TranscriberFactory?
    private let modelArtifactVerifier: ASRModelArtifactVerifier
    private let modelSelectionStore: ASRModelSelectionStore
    private let inputDeviceSelectionStore: InputDeviceSelectionStore
    private let shortcutSelectionStore: DictationShortcutSelectionStore
    private let transcriptionTimeoutProvider: (ContiguousArray<Float>) -> TimeInterval
    private static let timebase: mach_timebase_info_data_t = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase
    }()

    private static func continuousNanoseconds() -> UInt64 {
        let ticks = mach_continuous_time()
        let denominator = UInt64(timebase.denom)
        return ticks / denominator * UInt64(timebase.numer)
            + ticks % denominator * UInt64(timebase.numer) / denominator
    }

    private let nativeClock: @Sendable () -> UInt64
    private let rewarmThresholdNs: UInt64
    private var lastNativeInferenceAt: UInt64?
    private var rewarmRunID: UInt64?
    private var rewarmIsRunning = false
    private let rewarmQueue = DispatchQueue(label: "com.speakeasy.app.rewarm", qos: .userInteractive)
    private let failedCaptureReplayBuffer: FailedCaptureReplayBuffer
    /// Opt-in archive of dictations dropped as no speech; nil in tests.
    private let rejectedAudioStore: RejectedAudioStore?
    private let stateLock = UnfairLock()
    private let intentLock = UnfairLock()
    private var state: State = .idle
    private var nextTranscriptionID: UInt64 = 0
    private var warmupState: WarmupState = .pending
    private var activeModelSwitchID: UUID?
    private var activeInputDeviceSwitchUID: String?
    private var suppressRecoverySuccessStatus = false
    /// Partial trace built during a recording session; nil when idle or transcribing.
    private var activeTrace: TranscriptionTrace?
    /// Trace retained while native work is settling so user cancellation can
    /// record the terminal outcome before the completion callback arrives.
    private var activeTranscriptionTrace: TranscriptionTrace?
    /// Owns a replay lease while a retry's native call is settling.
    private var activeReplayLease: FailedCaptureReplayBuffer.Lease?
    private var isShuttingDown = false
    /// Target captured before automatic recording starts. Recovery actions do
    /// not use this value; they resolve a fresh external target.
    private var activeDeliveryTarget: TranscriptDeliveryTarget?
    private var invocationMode: DictationInvocationMode = .toggle
    private var dictationShortcut: DictationShortcut
    private let transcriptionQueue: DispatchQueue
    /// Live preview scheduling/state for the active recording; nil disables.
    private let livePreviewController: LivePreviewController?
    /// Serial queue for preview inference; separate from transcriptionQueue
    /// so a settling preview never blocks finalization bookkeeping.
    private let previewQueue = DispatchQueue(label: "com.speakeasy.app.live-preview", qos: .utility)
    private var previewTimer: DispatchSourceTimer?
    private let segmentQueue = DispatchQueue(label: "com.speakeasy.app.segment-scan", qos: .userInitiated)
    private var segmentTimer: DispatchSourceTimer?
    private var segmenter = OnlineSegmenter()
    private var segmentCommit: OnlineSegmentCommit?
    private var segmentScanOffset = 0
    private var previewCommittedEnd = 0
    /// Latest adopted preview text, published for UI/tests.
    private(set) var livePreviewText: String?
    /// Callback fired on main when an adopted preview replaces the previous.
    var onLivePreviewTextChange: ((String) -> Void)?
    private let recordingFeedback: RecordingFeedbackPresenting
    private var recordingFeedbackGeneration: UInt64 = 0
    /// Tells the menu bar icon when recording starts and stops.
    @MainActor var onRecordingChange: ((Bool) -> Void)?
    private var keyMonitor: DictationKeyMonitoring?
    /// Recording offsets of marks made during the active recording.
    /// Any mark turns the stop into a markup instead of a paste.
    private var annotationCuts: [Int] = []
    /// Main-actor observer that draws marks and builds the markup bundle.
    weak var annotationObserver: AnnotationRecordingObserving?
    /// The most recent automatic paste, undoable with the target's Command-Z.
    private var pasteUndoWindow = PasteUndoWindow()
    /// How the latest dictation ended, for setup's practice step.
    private var lastAttempt: DictationAttempt?
    private var attemptSequence: UInt64 = 0
    /// Hand fixes made in History, counted to suggest correction rules.
    /// Loaded on first use and only touched on the main actor.
    private var loadedCorrectionTally: CorrectionTally?

    var isRecording: Bool {
        stateLock.withLock {
            if case .recording = state {
                return true
            }
            return false
        }
    }

    init(
        audioCapture: AudioCapturing,
        transcriber: Transcriber,
        paster: Pasting,
        recordingFeedback: RecordingFeedbackPresenting,
        feedback: UserFeedback,
        accessibilityChecker: AccessibilityChecking,
        hallucinationFilter: HallucinationFilter = HallucinationFilter(),
        asrModelKind: ASRModelKind = .parakeet110M,
        asrModelResolver: ASRModelResolver? = nil,
        transcriberFactory: TranscriberFactory? = nil,
        modelArtifactVerifier: @escaping ASRModelArtifactVerifier = { model in
            try ModelPathResolver.verifyModelArtifact(kind: model.kind, at: model.url)
        },
        modelSelectionStore: @escaping ASRModelSelectionStore = { _ in },
        inputDeviceSelectionStore: @escaping InputDeviceSelectionStore = { _ in },
        dictationShortcut: DictationShortcut = .defaultShortcut,
        shortcutSelectionStore: @escaping DictationShortcutSelectionStore = { _ in },
        transcriptionTimeoutProvider: @escaping (ContiguousArray<Float>) -> TimeInterval,
        keyMonitorFactory: KeyMonitorFactory?,
        transcriptStore: TranscriptStore? = nil,
        diagnosticsStore: DiagnosticsStore? = nil,
        e2eTraceStore: E2ETraceStore? = nil,
        transcriptPostProcessor: TranscriptPostProcessor = TranscriptPostProcessor(),
        livePreviewController: LivePreviewController? = nil,
        transcriptCorrectionStore: TranscriptCorrectionStore? = nil,
        transcriptionQueue: DispatchQueue = DispatchQueue(label: "com.speakeasy.app.transcription", qos: .userInteractive),
        deliveryTargetProvider: DeliveryTargetProviding = SystemDeliveryTargetProvider(),
        failedCaptureReplayBuffer: FailedCaptureReplayBuffer = FailedCaptureReplayBuffer(),
        rejectedAudioStore: RejectedAudioStore? = nil,
        nativeClock: @escaping @Sendable () -> UInt64 = { AppCoordinator.continuousNanoseconds() },
        rewarmThreshold: TimeInterval = 90
    ) {
        self.audioCapture = audioCapture
        self.transcriber = transcriber
        self.paster = paster
        self.recordingFeedback = recordingFeedback
        self.feedback = feedback
        self.accessibilityChecker = accessibilityChecker
        self.deliveryTargetProvider = deliveryTargetProvider
        self.hallucinationFilter = hallucinationFilter
        self.transcriptPostProcessor = transcriptPostProcessor
        self.e2eTraceStore = e2eTraceStore
        self.livePreviewController = livePreviewController
        self.transcriptCorrectionStore = transcriptCorrectionStore
        self.currentASRModelKind = asrModelKind
        self.asrModelResolver = asrModelResolver
        self.transcriberFactory = transcriberFactory
        self.modelArtifactVerifier = modelArtifactVerifier
        self.modelSelectionStore = modelSelectionStore
        self.inputDeviceSelectionStore = inputDeviceSelectionStore
        self.dictationShortcut = dictationShortcut
        self.shortcutSelectionStore = shortcutSelectionStore
        self.transcriptionTimeoutProvider = transcriptionTimeoutProvider
        self.failedCaptureReplayBuffer = failedCaptureReplayBuffer
        self.rejectedAudioStore = rejectedAudioStore
        self.transcriptStore = transcriptStore
        self.diagnosticsStore = diagnosticsStore
        self.transcriptionQueue = transcriptionQueue
        self.nativeClock = nativeClock
        self.rewarmThresholdNs = UInt64(max(0, rewarmThreshold) * 1_000_000_000)
        transcriber.expect(words: transcriptPostProcessor.expectedWords)

        audioCapture.setEventHandler { [weak self] event in
            self?.handleAudioCaptureEvent(event)
        }

        keyMonitor = keyMonitorFactory? { [weak self] intent in
            self?.handle(intent)
        }

        logger.debug("AppCoordinator ready")
    }

    /// Arm the audio engine so it's hot before the first hotkey press.
    /// Called once at startup, in parallel with or before `warmUpModel()`.
    func prepareCapture() throws {
        try audioCapture.prepare()
        logger.info("Audio capture prepared")
    }

    /// Warm up the transcription model; blocks hotkey until complete.
    /// Must be called once at startup. Safe to `await` from any context.
    /// Returns whether warmup succeeded; a failed warmup still permits
    /// transcription attempts.
    @discardableResult
    func warmUpModel() async -> Bool {
        stateLock.withLock { warmupState = .warming }
        logger.info("Model warmup started")

        let model = stateLock.withLock { transcriber }
        do {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy model warmup")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            try await model.warmUp()
            stateLock.withLock {
                lastNativeInferenceAt = nativeClock()
                warmupState = .ready
            }
            logger.info("Model warmup completed successfully")
            return true
        } catch {
            stateLock.withLock { warmupState = .failed(error) }
            // Distinct failure log — model may still handle real transcriptions
            logger.error("Model warmup failed (will still attempt transcription): \(error)")
            return false
        }
    }

    /// Shut down the audio engine. Call from `applicationWillTerminate`.
    func shutdown() {
        stateLock.withLock {
            isShuttingDown = true
            state = .idle
            activeTrace = nil
            activeTranscriptionTrace = nil
            activeReplayLease = nil
            activeDeliveryTarget = nil
        }
        failedCaptureReplayBuffer.clear()
        transitionRecordingFeedback(to: .hidden)
        stateLock.withLock { segmentCommit?.cancel(); segmentCommit = nil }
        audioCapture.shutdown()
    }

    /// Mark the model ready without running warmup. Used in tests and SWIFT_PACKAGE builds
    /// where warmup is not needed or not available.
    func skipWarmup() {
        stateLock.withLock { warmupState = .ready }
    }

    /// Wake and key-down share the same non-periodic idle check.
    func rewarmIfIdle() {
        let request = stateLock.withLock { () -> (Transcriber, UInt64)? in
            let now = nativeClock()
            guard !isShuttingDown, warmupState.isReady, activeModelSwitchID == nil,
                  rewarmRunID == nil, let last = lastNativeInferenceAt,
                  now >= last, now - last > rewarmThresholdNs else { return nil }
            if case .transcribing = state { return nil }
            let runID = nextRunID()
            rewarmRunID = runID
            return (transcriber, runID)
        }
        guard let (model, runID) = request else { return }
        rewarmQueue.async { [weak self] in
            guard let self else { return }
            // Check and mark running under one lock so a concurrent stop either
            // skips this rewarm or observes it as in flight and cancels it.
            let shouldRun = self.stateLock.withLock { () -> Bool in
                let blocked: Bool
                if case .transcribing = self.state {
                    blocked = true
                } else {
                    blocked = self.isShuttingDown || self.activeModelSwitchID != nil
                }
                guard !blocked else {
                    self.rewarmRunID = nil
                    return false
                }
                self.rewarmIsRunning = true
                self.activeTrace?.rewarmStarted = true
                return true
            }
            guard shouldRun else { return }
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy idle model rewarm")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                try model.warmUp(runID: runID)
                self.stateLock.withLock { self.lastNativeInferenceAt = self.nativeClock() }
            } catch {
                self.logger.error("Idle model rewarm failed: \(String(describing: error))")
            }
            self.stateLock.withLock {
                self.rewarmIsRunning = false
                self.rewarmRunID = nil
            }
        }
    }

    func latestAttempt() -> DictationAttempt? {
        stateLock.withLock { lastAttempt }
    }

    private func noteAttempt(_ result: DictationAttemptResult) {
        stateLock.withLock {
            attemptSequence &+= 1
            lastAttempt = DictationAttempt(sequence: attemptSequence, result: result)
        }
    }

    func selectedASRModelKind() -> ASRModelKind {
        stateLock.withLock { currentASRModelKind }
    }

    func selectedInvocationMode() -> DictationInvocationMode {
        stateLock.withLock { invocationMode }
    }

    func selectedDictationShortcut() -> DictationShortcut {
        stateLock.withLock { dictationShortcut }
    }

    @MainActor
    func transcriptCorrections() -> [TranscriptCorrection] {
        transcriptCorrectionStore?.allCorrections() ?? []
    }

    /// Persists and compiles settings work before atomically publishing the
    /// immutable matcher used by future accepted transcripts.
    @MainActor
    func replaceTranscriptCorrections(
        _ corrections: [TranscriptCorrection]
    ) throws -> Task<Bool, Never> {
        guard let transcriptCorrectionStore else {
            throw TranscriptCorrectionUpdateError.storeUnavailable
        }
        let nextProcessor = try Self.makePostProcessor(corrections: corrections)
        let persistence = try transcriptCorrectionStore.replace(corrections)

        return Task { @MainActor [weak self] in
            guard await persistence.value else { return false }
            if let self {
                self.stateLock.withLock {
                    self.transcriptPostProcessor = nextProcessor
                    self.transcriber.expect(words: nextProcessor.expectedWords)
                }
            }
            return true
        }
    }

    func availableInputDevices() -> [MicrophoneDevice] {
        audioCapture.availableInputDevices()
    }

    func selectedInputDeviceUID() -> String? {
        audioCapture.selectedInputDeviceUID()
    }

    func selectInputDevice(uid: String) {
        let rejection = stateLock.withLock { () -> String? in
            guard !isShuttingDown else { return "Microphone selection unavailable" }
            guard activeInputDeviceSwitchUID == nil else { return "Microphone change already in progress" }
            guard activeModelSwitchID == nil else { return "Wait for model switching to finish" }
            guard case .idle = state else { return "Finish dictation before changing microphones" }
            guard (audioCapture.selectedInputDeviceUID() ?? "") != uid else { return nil }
            activeInputDeviceSwitchUID = uid
            return nil
        }
        if let rejection {
            feedback.notify(event: .error(rejection))
            return
        }
        guard stateLock.withLock({ activeInputDeviceSwitchUID == uid }) else {
            return
        }
        audioCapture.selectInputDevice(uid: uid)
    }

    // MARK: - Meetings

    /// Meeting segments take run IDs from their own high-bit space so a
    /// dictation cancel can never hit them.
    private static let meetingRunIDFlag: UInt64 = 1 << 62
    private var meetingRunSequence: UInt64 = 0

    func setMeetingSampleObserver(_ observer: ((UnsafeBufferPointer<Float>) -> Void)?) {
        audioCapture.setSampleObserver(observer)
    }

    /// Transcribes one meeting segment through the speech gate, the shared
    /// model, the hallucination filter, and the user's corrections. Runs on
    /// the caller's thread; the native session serializes it with dictation.
    func transcribeMeetingSegment(_ samples: ContiguousArray<Float>) -> String? {
        guard Self.spanHasSpeech(samples) else { return nil }
        let (transcriber, postProcessor, runID) = stateLock.withLock { () -> (Transcriber, TranscriptPostProcessor, UInt64) in
            meetingRunSequence &+= 1
            return (self.transcriber, self.transcriptPostProcessor, Self.meetingRunIDFlag | meetingRunSequence)
        }
        let raw: String
        do {
            raw = try transcriber.transcribe(samples: samples, runID: runID)
        } catch {
            logger.error("Meeting segment transcription failed: \(String(describing: error))")
            return nil
        }
        stateLock.withLock { lastNativeInferenceAt = nativeClock() }
        return acceptedText(raw, samples: samples, postProcessor: postProcessor)
    }

    /// Length and speech-gate check shared by every span transcribed on its own.
    private static func spanHasSpeech(_ samples: ContiguousArray<Float>) -> Bool {
        samples.count >= minActiveSamples && SpeechGate.analyze(samples).hasSpeech
    }

    /// Runs one transcribed span through the same filter and corrections as
    /// dictation. Nil when nothing survives.
    private func acceptedText(
        _ raw: String,
        samples: ContiguousArray<Float>,
        postProcessor: TranscriptPostProcessor
    ) -> String? {
        let decision = DictationTextDecision.evaluate(
            raw,
            filter: hallucinationFilter,
            postProcessor: postProcessor,
            activeDurationSeconds: Double(samples.count) / Self.transcriptionSampleRate,
            activeRMS: Self.rms(of: samples)
        )
        guard case .accepted(let processed) = decision else { return nil }
        return processed.finalText
    }

    /// Applies a changed Bluetooth preference when no microphone is pinned.
    func refreshSystemMicrophoneRoute() {
        guard canSelectInputDevice(), audioCapture.selectedInputDeviceUID() == nil else { return }
        audioCapture.refreshSystemRoute()
    }

    func canSelectInputDevice() -> Bool {
        stateLock.withLock {
            guard !isShuttingDown,
                  activeInputDeviceSwitchUID == nil,
                  activeModelSwitchID == nil,
                  case .idle = state else {
                return false
            }
            return true
        }
    }

    func microphoneLevelSnapshot() -> MicrophoneLevelSnapshot {
        audioCapture.microphoneLevelSnapshot()
    }

    func setInvocationMode(_ mode: DictationInvocationMode) {
        guard stateLock.withLock({ invocationMode != mode }) else { return }
        do {
            try keyMonitor?.setInvocationMode(mode)
            stateLock.withLock { invocationMode = mode }
        } catch let error as KeyComboMonitorError {
            feedback.notify(event: .error(error.userMessage))
        } catch {
            feedback.notify(event: .error("Could not change dictation mode"))
        }
    }

    func canChangeDictationShortcut() -> Bool {
        stateLock.withLock {
            guard !isShuttingDown,
                  activeInputDeviceSwitchUID == nil,
                  activeModelSwitchID == nil,
                  case .idle = state else {
                return false
            }
            return keyMonitor != nil
        }
    }

    func setShortcutCaptureActive(_ isActive: Bool) {
        keyMonitor?.setSuspended(isActive)
    }

    func setDictationShortcut(_ shortcut: DictationShortcut) -> DictationShortcutUpdateResult {
        guard shortcut.isValid else {
            return .failure("Choose a key with Command, Control, or Option")
        }
        guard canChangeDictationShortcut(), let keyMonitor else {
            return .failure("Finish dictation before changing the shortcut")
        }
        guard stateLock.withLock({ dictationShortcut != shortcut }) else {
            return .success
        }

        do {
            try keyMonitor.updateShortcut(shortcut)
            stateLock.withLock { dictationShortcut = shortcut }
            shortcutSelectionStore(shortcut)
            feedback.notify(event: .status("Shortcut changed to \(shortcut.displayName)"))
            return .success
        } catch let error as KeyComboMonitorError {
            return .failure(error.userMessage)
        } catch {
            return .failure("Could not register that shortcut")
        }
    }

    func canCancelDictation() -> Bool {
        stateLock.withLock {
            guard !isShuttingDown else { return false }
            switch state {
            case .idle, .annotating:
                return false
            case .startingCapture, .recording, .transcribing:
                return true
            }
        }
    }

    func canRetryFailedCapture() -> Bool {
        stateLock.withLock {
            guard !isShuttingDown, warmupState.isReady, case .idle = state else {
                return false
            }
            return failedCaptureReplayBuffer.hasCapture
        }
    }

    func canDiscardFailedCapture() -> Bool {
        stateLock.withLock {
            guard !isShuttingDown, case .idle = state else { return false }
            return failedCaptureReplayBuffer.hasCapture
        }
    }

    /// Retry the one retained failed capture without touching AudioCapture.
    func retryLastFailedCapture() {
        let retry = stateLock.withLock { () -> (
            lease: FailedCaptureReplayBuffer.Lease,
            token: UUID,
            runID: UInt64,
            trace: TranscriptionTrace,
            target: TranscriptDeliveryTarget
        )? in
            guard !isShuttingDown, warmupState.isReady, case .idle = state,
                  let lease = failedCaptureReplayBuffer.acquireLease() else {
                return nil
            }

            let token = UUID()
            let runID = nextRunID()
            var trace = TranscriptionTrace(
                hotkeyPressedAt: TranscriptionTrace.timestamp(),
                backend: currentASRModelKind.preferenceValue
            )
            trace.markStopReturned(sampleCount: lease.samples.count)
            let target = deliveryTargetProvider.currentTarget()
            state = .transcribing(token, runID: runID, didTimeOut: false, didCancel: false)
            activeTranscriptionTrace = trace
            activeReplayLease = lease
            return (lease, token, runID, trace, target)
        }

        guard let retry else {
            feedback.notify(event: .error("No failed capture available"))
            return
        }

        transitionRecordingFeedback(to: .processing)
        beginNativeTranscription(
            samples: retry.lease.samples,
            activeSampleCount: retry.lease.samples.count,
            rms: Self.rms(of: retry.lease.samples),
            token: retry.token,
            runID: retry.runID,
            trace: retry.trace,
            target: retry.target
        )
    }

    func discardFailedCapture() {
        let didDiscard = stateLock.withLock { () -> Bool in
            guard !isShuttingDown, case .idle = state else { return false }
            activeReplayLease = nil
            return failedCaptureReplayBuffer.hasCapture
        }
        guard didDiscard else { return }
        failedCaptureReplayBuffer.clear()
        feedback.notify(event: .status("Failed capture discarded"))
    }

    func switchASRModel(to kind: ASRModelKind) {
        guard let asrModelResolver, let transcriberFactory else {
            logger.error("Model switching requested without a transcriber factory")
            feedback.notify(event: .modelSwitchFailed("Model switching unavailable"))
            return
        }

        let start = stateLock.withLock { () -> ModelSwitchStart in
            guard currentASRModelKind != kind else {
                return .alreadySelected
            }

            guard activeModelSwitchID == nil else {
                return .reject("Model switching already in progress")
            }

            guard activeInputDeviceSwitchUID == nil else {
                return .reject("Wait for microphone change to finish")
            }

            guard warmupState.isReady else {
                return .reject("Model warming up, please wait")
            }

            switch state {
            case .idle:
                let previousWarmupState = warmupState
                let switchID = UUID()
                activeModelSwitchID = switchID
                warmupState = .warming
                return .start(id: switchID, previousWarmupState: previousWarmupState)
            case .startingCapture:
                return .reject("Wait for microphone reconnection")
            case .recording:
                return .reject("Stop recording before switching models")
            case .transcribing:
                return .reject("Wait for transcription to finish")
            case .annotating:
                return .reject("Finish the markup before switching models")
            }
        }

        switch start {
        case .alreadySelected:
            return

        case .reject(let message):
            logger.info("Ignoring ASR model switch to \(kind.displayName): \(message)")
            feedback.notify(event: .modelSwitchFailed(message))

        case .start(let switchID, let previousWarmupState):
            Task.detached(priority: .userInitiated) { [asrModelResolver, transcriberFactory, modelArtifactVerifier] in
                let result: Result<(ASRModelConfiguration, Transcriber), Error>
                do {
                    let model = try await asrModelResolver(kind)
                    if !model.artifactVerified {
                        try modelArtifactVerifier(model)
                    }
                    let transcriber = try transcriberFactory(model)
                    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy replacement model warmup")
                    defer { ProcessInfo.processInfo.endActivity(activity) }
                    try await transcriber.warmUp()
                    result = .success((model, transcriber))
                } catch {
                    result = .failure(error)
                }

                DispatchQueue.main.async { [weak self] in
                    self?.completeASRModelSwitch(
                        id: switchID,
                        to: kind,
                        restoring: previousWarmupState,
                        result: result
                    )
                }
            }
        }
    }

    #if !SWIFT_PACKAGE
    @MainActor
    convenience init(feedback: UserFeedback) async throws {
        let (model, transcriber) = try await Task.detached(priority: .userInitiated) {
            let kind = try ModelPathResolver.configuredASRModelKind()
            let model = try await ASRModelInstaller().resolveOrInstall(kind: kind)
            let transcriber = try BloodTranscriber(model: model)
            return (model, transcriber)
        }.value

        let audioCapture = try AudioCapture(
            onLimitReached: { [feedback] in
                feedback.notify(event: .error("Recording stopped at the 60-minute memory safety limit"))
            },
            initialInputDeviceUID: MicrophoneSelectionStore.selectedUID(),
            e2eAudio: E2EAudioFixtureSource.fromEnvironment()
        )
        let paster = PasteboardPaster()
        let recordingFeedback = RecordingIndicator {
            audioCapture.microphoneLevelSnapshot()
        }
        let correctionStore = TranscriptCorrectionStore()
        let postProcessor = (try? Self.makePostProcessor(corrections: correctionStore.allCorrections()))
            ?? TranscriptPostProcessor()

        let dictationShortcut = DictationShortcutStore.selected()
        let keyMonitorFactory: KeyMonitorFactory = { callback in
            KeyComboMonitor(
                shortcut: dictationShortcut,
                callback: callback
            )
        }

        self.init(
            audioCapture: audioCapture,
            transcriber: transcriber,
            paster: paster,
            recordingFeedback: recordingFeedback,
            feedback: feedback,
            accessibilityChecker: SystemAccessibilityChecker(),
            asrModelKind: model.kind,
            asrModelResolver: {
                try await ASRModelInstaller().resolveOrInstall(kind: $0)
            },
            transcriberFactory: { try BloodTranscriber(model: $0) },
            modelSelectionStore: { ModelPathResolver.persistSelectedModelKind($0) },
            inputDeviceSelectionStore: { MicrophoneSelectionStore.persist(uid: $0) },
            dictationShortcut: dictationShortcut,
            shortcutSelectionStore: { DictationShortcutStore.persist($0) },
            transcriptionTimeoutProvider: Self.defaultTranscriptionTimeout,
            keyMonitorFactory: keyMonitorFactory,
            transcriptStore: TranscriptStore(),
            diagnosticsStore: DiagnosticsStore(),
            e2eTraceStore: Self.defaultE2ETraceStore(),
            transcriptPostProcessor: postProcessor,
            livePreviewController: LivePreviewController(),
            transcriptCorrectionStore: correctionStore,
            rejectedAudioStore: RejectedAudioStore(directory: RejectedAudioStore.defaultDirectory())
        )
        recordingFeedback.configure(
            invocationMode: { [weak self] in self?.selectedInvocationMode() ?? .toggle }
        )
        onLivePreviewTextChange = { [weak recordingFeedback] in recordingFeedback?.updatePreview($0) }
    }

    /// Production e2e latency log under Application Support, beside the
    /// other stores. Returns nil on path failure; tracing never blocks
    /// dictation startup.
    private static func defaultE2ETraceStore() -> E2ETraceStore? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let identifier = Bundle.main.bundleIdentifier ?? "Speakeasy"
        let url = base
            .appendingPathComponent(identifier, isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("dictation-e2e.jsonl")
        return E2ETraceStore(fileURL: url)
    }
    #endif

    private static func makePostProcessor(corrections: [TranscriptCorrection]) throws -> TranscriptPostProcessor {
        let terms = FuzzyCorrectionPreference.isEnabled
            ? TranscriptPostProcessor.phoneticTerms(for: corrections)
            : []
        return try TranscriptPostProcessor(corrections: corrections, phoneticTerms: terms)
    }

    // MARK: - State Machine
    //
    // Hotkey input advances the coordinator through a single linear recording
    // session: idle -> startingCapture -> recording -> transcribing(token) -> idle. The token
    // prevents timeout and transcription callbacks from completing stale work
    // after a later session has already moved the state forward.

    func toggleRecording() {
        handle(.toggle)
    }

    /// Accepts all external dictation input. Input monitors translate device
    /// events into this intent surface; this coordinator remains the only
    /// owner of recording and transcription state.
    func handle(_ intent: DictationIntent) {
        intentLock.withLock {
            handleIntent(intent)
        }
    }

    private func handleIntent(_ intent: DictationIntent) {
        let now = TranscriptionTrace.timestamp()

        let transition = stateLock.withLock { () -> Transition in
            guard !isShuttingDown else { return .ignore(nil) }
            if activeInputDeviceSwitchUID != nil, intent != .cancel {
                return .ignore("Microphone changing, please wait")
            }

            func start() -> Transition {
                failedCaptureReplayBuffer.clear()
                activeReplayLease = nil
                let captureID = UUID()
                var trace = TranscriptionTrace(
                    hotkeyPressedAt: now,
                    backend: currentASRModelKind.preferenceValue
                )
                if let last = lastNativeInferenceAt, nativeClock() >= last {
                    trace.idleGapSinceLastNativeInferenceMs = Double(nativeClock() - last) / 1_000_000
                }
                state = .startingCapture(captureID)
                annotationCuts = []
                activeTrace = trace
                activeDeliveryTarget = deliveryTargetProvider.currentTarget()
                return .start(captureID, trace, activeDeliveryTarget ?? .unavailable)
            }

            guard warmupState.isReady || intent == .cancel else {
                return .blocked(
                    TranscriptionTrace(
                        hotkeyPressedAt: now,
                        backend: currentASRModelKind.preferenceValue
                    ),
                    "Model warming up, please wait"
                )
            }

            func stop() -> Transition {
                if !annotationCuts.isEmpty {
                    let id = UUID()
                    let cuts = annotationCuts.sorted()
                    annotationCuts = []
                    state = .annotating(id)
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return .finishAnnotation(id, cuts: cuts)
                }
                let token = UUID()
                let runID = nextRunID()
                state = .transcribing(token, runID: runID, didTimeOut: false, didCancel: false)
                var trace = activeTrace ?? TranscriptionTrace(hotkeyPressedAt: now)
                trace.markHotkeyReleased(at: now)
                trace.rewarmInFlightAtFinalStart = rewarmIsRunning
                let target = activeDeliveryTarget ?? .unavailable
                activeTrace = nil
                activeDeliveryTarget = nil
                activeTranscriptionTrace = trace
                return .stop(token, runID, trace, target)
            }

            switch intent {
            case .toggle:
                switch state {
                case .idle:
                    return start()
                case .startingCapture:
                    return .ignore("Microphone reconnecting, please wait")
                case .recording:
                    return stop()
                case .transcribing:
                    return .ignore(nil)
                case .annotating:
                    return .ignore("Finish the markup first")
                }

            case .pushToTalkBegan:
                guard invocationMode == .pushToTalk else { return .ignore(nil) }
                switch state {
                case .idle:
                    return start()
                case .startingCapture, .recording, .transcribing, .annotating:
                    return .ignore(nil)
                }

            case .pushToTalkEnded:
                guard invocationMode == .pushToTalk else { return .ignore(nil) }
                switch state {
                case .recording:
                    return stop()
                case .idle, .startingCapture, .transcribing, .annotating:
                    return .ignore(nil)
                }

            case .cancel:
                failedCaptureReplayBuffer.clear()
                activeReplayLease = nil
                switch state {
                case .idle, .annotating:
                    // The markup control bar owns cancelling its own session.
                    return .ignore(nil)
                case .startingCapture:
                    let trace = activeTrace
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return .discardCapture(trace, notify: true)
                case .recording:
                    let trace = activeTrace
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return .discardCapture(trace, notify: true)
                case .transcribing(let token, let runID, let didTimeOut, let didCancel):
                    guard !didTimeOut, !didCancel, let trace = activeTranscriptionTrace else {
                        return .ignore(nil)
                    }
                    state = .transcribing(token, runID: runID, didTimeOut: false, didCancel: true)
                    return .cancelTranscription(runID, trace)
                }
            }
        }

        switch transition {
        case .start(let captureID, var trace, let target):
            rewarmIfIdle()
            do {
                try audioCapture.beginRecording()
                trace.markCaptureStarted()
                let didStart = stateLock.withLock { () -> Bool in
                    guard case .startingCapture(let currentID) = state, currentID == captureID else {
                        return false
                    }
                    state = .recording
                    trace.rewarmStarted = activeTrace?.rewarmStarted ?? trace.rewarmStarted
                    activeTrace = trace
                    activeDeliveryTarget = target
                    return true
                }
                guard didStart else {
                    audioCapture.discardRecording()
                    return
                }

                stateLock.withLock {
                    segmentCommit = OnlineSegmentCommit(transcriber: transcriber, filter: hallucinationFilter) { [weak self] in
                        self?.stateLock.withLock { self?.nextRunID() ?? 0 } ?? 0
                    }
                }
                startLivePreviewLoop()
                transitionRecordingFeedback(to: .recording)
                notifyAnnotationObserver { $0.annotationRecordingDidStart() }
            } catch {
                stateLock.withLock {
                    if case .startingCapture = state {
                        state = .idle
                    }
                    activeTrace = nil
                    activeDeliveryTarget = nil
                }
                logger.error("Recording start rejected: audio capture unavailable")
                feedback.notify(event: .error("Microphone reconnecting, try again shortly"))
            }

        case .stop(let token, let runID, let trace, let target):
            // The engine does not stop mid-run: the final run waits for one
            // already in the engine, and a rewarm still queued is refused.
            if let rewarm = stateLock.withLock({ rewarmIsRunning ? rewarmRunID : nil }) {
                stateLock.withLock { transcriber }.cancel(runID: rewarm)
            }
            stopLivePreviewLoop()
            paster.preparePaste()
            transitionRecordingFeedback(to: .processing)
            stateLock.withLock { segmentCommit?.beginStopping() }
            segmentQueue.sync {}
            notifyAnnotationObserver { $0.annotationRecordingDidEnd() }
            // The commit worker keeps its capture until finalization joins it.
            stopAndTranscribe(token: token, runID: runID, trace: trace, target: target)

        case .finishAnnotation(let id, let cuts):
            if let rewarm = stateLock.withLock({ rewarmIsRunning ? rewarmRunID : nil }) {
                stateLock.withLock { transcriber }.cancel(runID: rewarm)
            }
            stopLivePreviewLoop()
            stateLock.withLock { segmentCommit?.cancel(); segmentCommit = nil }
            segmentQueue.sync {}
            transitionRecordingFeedback(to: .processing)
            finishAnnotation(id: id, cuts: cuts)

        case .discardCapture(let trace, let notify):
            stopLivePreviewLoop()
            audioCapture.discardRecording()
            stateLock.withLock { segmentCommit?.cancel(); segmentCommit = nil }
            transitionRecordingFeedback(to: .hidden)
            notifyAnnotationObserver { $0.annotationRecordingDidEnd() }
            if let trace {
                recordTerminal(trace: trace, outcome: .cancelled)
            }
            noteAttempt(.cancelled)
            if notify {
                feedback.notify(event: .error("Recording cancelled"))
            }

        case .cancelTranscription(let runID, let trace):
            transitionRecordingFeedback(to: .hidden)
            let transcriber = stateLock.withLock { self.transcriber }
            transcriber.cancel(runID: runID)
            stateLock.withLock { segmentCommit?.cancel(excluding: runID) }
            recordTerminal(trace: trace, outcome: .cancelled)
            feedback.notify(event: .error("Transcription cancelled"))

        case .blocked(let trace, let message):
            recordTerminal(trace: trace, outcome: .warmupBlocked)
            feedback.notify(event: .error(message))

        case .ignore(let message):
            guard let message else {
                logger.debug("Ignoring hotkey while transcribing")
                return
            }
            logger.info("Ignoring hotkey: \(message, privacy: .public)")
            feedback.notify(event: .error(message))
        }
    }

    // MARK: - Markup

    /// Current recording position (including pre-roll) for a mark that may
    /// still be discarded; nil when no recording is active.
    func currentAnnotationOffset() -> Int? {
        guard isRecording else { return nil }
        return audioCapture.recordingSampleCount()
    }

    /// Registers a mark; once any mark exists the stop builds a markup.
    func commitAnnotationMark(at offset: Int) -> Bool {
        stateLock.withLock {
            guard case .recording = state else { return false }
            annotationCuts.append(offset)
            return true
        }
    }

    /// Drops the cut a mark registered; marks can be removed out of order.
    func removeAnnotationMark(at offset: Int) {
        stateLock.withLock {
            guard case .recording = state, let index = annotationCuts.lastIndex(of: offset) else { return }
            annotationCuts.remove(at: index)
        }
    }

    /// Saves a finished markup to history, then pastes it into the front app;
    /// false leaves it unpasted. A posted paste can still land nowhere when no
    /// text field has focus, so the markup stays on the clipboard afterwards.
    @MainActor
    func pasteMarkup(_ text: String) -> Bool {
        let record = TranscriptRecord(
            rawText: text,
            finalText: text,
            backend: "markup",
            outcome: .transcriptPersisted
        )
        transcriptStore?.append(record)
        guard accessibilityChecker.hasAccessibilityAccess() else { return false }
        let outcome = paster.paste(text, target: deliveryTargetProvider.currentTarget())
        transcriptStore?.update(id: record.id, outcome: outcome.traceOutcome, timings: nil)
        guard outcome == .eventsPosted else { return false }
        // Runs after the paster restores the previous clipboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + PasteboardPaster.maximumSettleDelay + 0.25) { [paster] in
            _ = paster.copy(text)
        }
        return true
    }

    private func notifyAnnotationObserver(_ body: @escaping @MainActor (AnnotationRecordingObserving) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let observer = self?.annotationObserver else { return }
                body(observer)
            }
        }
    }

    private func finishAnnotation(id: UUID, cuts: [Int]) {
        // `endRecording` waits on the grace window; keep it off-main.
        transcriptionQueue.async { [weak self] in
            guard let self else { return }
            let capture = self.audioCapture.endRecording()
            let result = self.transcribeAnnotationSegments(capture: capture, cuts: cuts)
            self.stateLock.withLock {
                if case .annotating(let current) = self.state, current == id {
                    self.state = .idle
                }
            }
            self.transitionRecordingFeedback(to: .hidden)
            self.notifyAnnotationObserver { $0.annotationRecordingDidFinish(result) }
        }
    }

    private func transcribeAnnotationSegments(
        capture: AudioCaptureResult,
        cuts: [Int]
    ) -> Result<AnnotationTranscript, AnnotationCaptureError> {
        guard !capture.wasInterrupted else { return .failure(.interrupted) }
        let samples = capture.samples
        let (transcriber, postProcessor) = stateLock.withLock { (self.transcriber, self.transcriptPostProcessor) }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy markup transcription")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        var segments: [String] = []
        var failedSegmentCount = 0
        for range in MarkupTranscriptCutter.ranges(cuts: cuts, samples: samples) {
            let segment = ContiguousArray(samples[range])
            guard Self.spanHasSpeech(segment) else {
                segments.append("")
                continue
            }
            do {
                let runID = stateLock.withLock { nextRunID() }
                let (raw, _) = try FinalTranscription.run(
                    samples: segment,
                    transcriber: transcriber,
                    runID: runID,
                    isCancelled: { [weak self] in self?.stateLock.withLock { self?.isShuttingDown ?? true } ?? true }
                )
                stateLock.withLock { lastNativeInferenceAt = nativeClock() }
                segments.append(acceptedText(raw, samples: segment, postProcessor: postProcessor) ?? "")
            } catch {
                logger.error("Markup segment transcription failed: \(String(describing: error))")
                failedSegmentCount += 1
                segments.append("")
            }
        }
        return .success(AnnotationTranscript(segments: segments, failedSegmentCount: failedSegmentCount))
    }

    /// Request cancellation of the active native transcription. The
    /// coordinator remains transcribing until the native call settles, so a
    /// late completion cannot overlap a later session.
    func cancelTranscription() {
        handle(.cancel)
    }

    private func handleAudioCaptureEvent(_ event: AudioCaptureEvent) {
        DispatchQueue.main.async { [weak self] in
            self?.applyAudioCaptureEvent(event)
        }
    }

    private func applyAudioCaptureEvent(_ event: AudioCaptureEvent) {
        dispatchPrecondition(condition: .onQueue(.main))

        switch event {
        case .recoveryStarted(let interruptedRecording):
            guard interruptedRecording else {
                feedback.notify(event: .status("Microphone reconnecting…"))
                return
            }

            let interruption = stateLock.withLock { () -> (shouldNotify: Bool, shouldHideFeedback: Bool) in
                suppressRecoverySuccessStatus = true
                switch state {
                case .idle:
                    return (false, false)
                case .startingCapture:
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return (true, false)
                case .recording:
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return (true, true)
                case .transcribing:
                    // `endRecording()` still owns the capture buffers. Keep the
                    // token until its interrupted result releases that ownership.
                    return (false, false)
                case .annotating:
                    // Like transcribing: the markup's capture result reports
                    // the interruption and still delivers its keyframes.
                    return (false, false)
                }
            }
            guard interruption.shouldNotify else {
                return
            }
            if interruption.shouldHideFeedback {
                stopLivePreviewLoop()
                stateLock.withLock { segmentCommit?.cancel(); segmentCommit = nil }
                transitionRecordingFeedback(to: .hidden)
                notifyAnnotationObserver { $0.annotationRecordingDidEnd() }
            }
            logger.error("Recording interrupted by microphone configuration change")
            feedback.notify(event: .error("Recording interrupted by microphone change"))

        case .recoverySucceeded:
            let shouldNotify = stateLock.withLock { () -> Bool in
                let shouldNotify = !suppressRecoverySuccessStatus
                suppressRecoverySuccessStatus = false
                return shouldNotify
            }
            logger.info("Microphone reconnected")
            if shouldNotify {
                feedback.notify(event: .status("Microphone reconnected"))
            }

        case .recoveryFailed:
            let shouldHideFeedback = stateLock.withLock { () -> Bool in
                suppressRecoverySuccessStatus = false
                switch state {
                case .startingCapture:
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return false
                case .recording:
                    state = .idle
                    activeTrace = nil
                    activeDeliveryTarget = nil
                    return true
                case .idle, .transcribing, .annotating:
                    return false
                }
            }
            if shouldHideFeedback {
                stopLivePreviewLoop()
                stateLock.withLock { segmentCommit?.cancel(); segmentCommit = nil }
                transitionRecordingFeedback(to: .hidden)
                notifyAnnotationObserver { $0.annotationRecordingDidEnd() }
            }
            logger.error("Microphone reconnection failed")
            feedback.notify(event: .error("Microphone reconnection failed"))

        case .inputDeviceSelectionSucceeded(let uid):
            let isCurrent = stateLock.withLock { () -> Bool in
                guard activeInputDeviceSwitchUID == uid else { return false }
                activeInputDeviceSwitchUID = nil
                return true
            }
            guard isCurrent else { return }
            inputDeviceSelectionStore(uid.isEmpty ? nil : uid)
            feedback.notify(event: .status("Microphone changed"))

        case .inputDeviceSelectionFailed(let uid, let rollback):
            let isCurrent = stateLock.withLock { () -> Bool in
                guard activeInputDeviceSwitchUID == uid else { return false }
                activeInputDeviceSwitchUID = nil
                return true
            }
            guard isCurrent else { return }
            switch rollback {
            case .restored:
                feedback.notify(event: .error("Microphone selection failed; previous microphone kept"))
            case .unavailable:
                feedback.notify(event: .error("Microphone selection failed; audio capture unavailable"))
            }
        }
    }

    private func stopAndTranscribe(
        token: UUID,
        runID: UInt64,
        trace: TranscriptionTrace,
        target: TranscriptDeliveryTarget
    ) {
        // `endRecording` blocks on a grace-window semaphore (up to ~220ms)
        // waiting for the trailing audio frame. Run it off-main so the UI
        // stays responsive during the wait.
        transcriptionQueue.async { [weak self] in
            guard let self else { return }
            let captureResult = self.audioCapture.endRecording()
            let rms = Self.rms(
                of: captureResult.samples,
                startingAt: captureResult.prependedSampleCount
            )
            // Speech gating scans every sample; keep it off the main queue.
            let speech = SpeechGate.analyze(
                captureResult.samples,
                startingAt: captureResult.prependedSampleCount
            )
            DispatchQueue.main.async { [weak self] in
                self?.processCaptureResult(
                    token: token,
                    runID: runID,
                    trace: trace,
                    captureResult: captureResult,
                    rms: rms,
                    speech: speech,
                    target: target
                )
            }
        }
    }

    private func processCaptureResult(
        token: UUID,
        runID: UInt64,
        trace: TranscriptionTrace,
        captureResult: AudioCaptureResult,
        rms: Float,
        speech: SpeechGateResult,
        target: TranscriptDeliveryTarget
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let samples = captureResult.samples
        let commit = stateLock.withLock { segmentCommit }

        var trace = trace
        trace.markStopReturned(
            sampleCount: samples.count,
            prependedSampleCount: captureResult.prependedSampleCount,
            graceDurationMs: captureResult.graceDurationMs
        )
        stateLock.withLock { activeTranscriptionTrace = trace }

        guard stateLock.withLock({
            guard case let .transcribing(current, currentRunID, didTimeOut, didCancel) = state,
                  current == token,
                  currentRunID == runID else {
                return false
            }
            if didCancel || didTimeOut {
                return false
            }
            return true
        }) else {
            _ = finishTranscription(token: token)
            return
        }

        guard !captureResult.wasInterrupted else {
            commit?.cancel()
            noteAttempt(.interrupted)
            if case .eligible = finishTranscription(token: token) {
                recordTerminal(trace: trace, outcome: .captureInterrupted)
                feedback.notify(event: .error("Recording interrupted by microphone change"))
            }
            return
        }

        guard !samples.isEmpty else {
            if case .eligible = finishTranscription(token: token) {
                recordTerminal(trace: trace, outcome: .emptyAudio)
            }
            return
        }

        let activeSampleCount = max(0, samples.count - captureResult.prependedSampleCount)
        logger.info(
            "Audio stats: \(samples.count) samples (\(activeSampleCount) active, \(captureResult.prependedSampleCount) preroll), RMS=\(rms, format: .fixed(precision: 4))"
        )

        guard activeSampleCount >= Self.minActiveSamples else {
            // Accidental taps are discarded silently; the outcome is still traced.
            noteAttempt(.tooShort)
            rejectedAudioStore?.keep(
                samples: samples,
                prependedSampleCount: captureResult.prependedSampleCount,
                reason: .tooShort,
                activeRMS: rms,
                gate: speech
            )
            logger.debug("Recording too short: \(activeSampleCount) active samples < \(Self.minActiveSamples) minimum")
            if case .eligible = finishTranscription(token: token) {
                recordTerminal(trace: trace, outcome: .noSpeech)
            }
            return
        }

        guard speech.hasSpeech else {
            logger.debug(
                "Speech gate rejected audio: rms=\(rms, format: .fixed(precision: 4)) floor=\(speech.noiseFloorRMS, format: .fixed(precision: 4)) voiced=\(speech.voicedFrameCount)/\(speech.analyzedFrameCount) longestRun=\(speech.longestVoicedRun)"
            )
            feedback.notify(event: .status("No speech detected"))
            noteAttempt(.rejectedSpeech(rms: rms))
            rejectedAudioStore?.keep(
                samples: samples,
                prependedSampleCount: captureResult.prependedSampleCount,
                reason: .speechGate,
                activeRMS: rms,
                gate: speech
            )
            if case .eligible = finishTranscription(token: token) {
                recordTerminal(trace: trace, outcome: .noSpeech)
            }
            return
        }

        beginNativeTranscription(
            samples: samples,
            activeSampleCount: activeSampleCount,
            rms: rms,
            token: token,
            runID: runID,
            trace: trace,
            target: target,
            segmentCommit: commit
        )
    }

    private func beginNativeTranscription(
        samples: ContiguousArray<Float>,
        activeSampleCount: Int,
        rms: Float,
        token: UUID,
        runID: UInt64,
        trace: TranscriptionTrace,
        target: TranscriptDeliveryTarget,
        segmentCommit: OnlineSegmentCommit? = nil
    ) {
        let timeoutTrace = trace
        var trace = trace
        let timeout = transcriptionTimeoutProvider(samples)
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.handleTranscriptionTimeout(token: token, timeout: timeout, trace: timeoutTrace)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

        transcriptionQueue.async { [weak self] in
            guard let self else { return }

            let canStart = self.stateLock.withLock {
                guard case let .transcribing(current, currentRunID, didTimeOut, didCancel) = self.state,
                      current == token,
                      currentRunID == runID,
                      !didTimeOut,
                      !didCancel,
                      !self.isShuttingDown else {
                    return false
                }
                return true
            }
            guard canStart else {
                DispatchQueue.main.async {
                    timeoutWorkItem.cancel()
                    if case .timedOut = self.finishTranscription(token: token) {
                        self.retainFailedCapture(samples: samples, reason: .timedOut)
                    }
                }
                return
            }

            trace.markTranscriptionStarted()
            let result: Result<String, Error>
            do {
                let transcriber = self.stateLock.withLock { self.transcriber }
                let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy native transcription")
                defer { ProcessInfo.processInfo.endActivity(activity) }
                let cancelled = {
                    self.stateLock.withLock {
                        guard case let .transcribing(current, currentRunID, didTimeOut, didCancel) = self.state else {
                            return true
                        }
                        return current != token || currentRunID != runID || didTimeOut || didCancel || self.isShuttingDown
                    }
                }
                let text: String
                if let segmentCommit {
                    let end = segmentCommit.committedEnd
                    let tailStart = max(0, end - segmentCommit.tailOverlapSamples)
                    let tail = ContiguousArray(samples[min(tailStart, samples.count)...])
                    let completed = try segmentCommit.finish(tail: tail, tailStart: tailStart, finalRunID: runID, isCancelled: cancelled)
                    text = completed.text
                    trace.segmentCount = completed.count
                    trace.committedAudioSeconds = completed.committedSeconds
                    trace.tailSeconds = completed.tailSeconds
                    trace.segmentWaitMs = completed.waitMs
                    trace.nativeTimings = completed.tailTimings
                } else {
                    let (raw, timings) = try FinalTranscription.run(samples: samples, transcriber: transcriber, runID: runID, isCancelled: cancelled)
                    text = raw
                    trace.nativeTimings = timings
                }
                result = .success(text)
            } catch {
                result = .failure(error)
            }
            if case .success = result {
                self.stateLock.withLock { self.lastNativeInferenceAt = self.nativeClock() }
            }
            trace.markTranscriptionEnded()
            // Immutable snapshot for the async hop below.
            let settledTrace = trace
            let activeDurationSeconds = Double(activeSampleCount) / Self.transcriptionSampleRate
            // Filtering and corrections are pure; finish them here so the
            // main-actor hop below only applies the decision and pastes.
            let decision = result.map { text -> DictationTextDecision in
                let postProcessor = self.stateLock.withLock { self.transcriptPostProcessor }
                return DictationTextDecision.evaluate(
                    text,
                    filter: self.hallucinationFilter,
                    postProcessor: postProcessor,
                    activeDurationSeconds: activeDurationSeconds,
                    activeRMS: rms
                )
            }

            // One main-actor task keeps settlement and delivery in the same
            // sequential order the previous main-queue hop provided.
            Task { @MainActor [weak self] in
                guard let self else { return }
                timeoutWorkItem.cancel()
                let settlement = self.finishTranscription(token: token)

                switch settlement {
                case .eligible:
                    switch decision {
                    case .success(let textDecision):
                        self.failedCaptureReplayBuffer.clear()
                        self.keepRejectedTranscript(
                            textDecision,
                            samples: samples,
                            activeSampleCount: activeSampleCount,
                            rms: rms
                        )
                        self.handleTranscriptionResult(
                            textDecision,
                            trace: settledTrace,
                            target: target
                        )
                    case .failure(let error):
                        self.retainFailedCapture(samples: samples, reason: .transcriptionFailed)
                        self.recordTerminal(trace: settledTrace, outcome: .transcriptionFailed)
                        self.noteAttempt(.failed)
                        self.logger.error("Transcription failed: \(String(describing: error))")
                        self.feedback.notify(event: .error("Transcription failed"))
                        self.recordingFeedback.showError("Transcription failed")
                    }
                case .timedOut:
                    self.retainFailedCapture(samples: samples, reason: .timedOut)
                case .cancelled, .stale:
                    break
                }
            }
        }
    }

    /// Archives the audio behind an empty or filtered transcript when the
    /// user opted in. The gate already passed, so no gate stats are attached.
    private func keepRejectedTranscript(
        _ decision: DictationTextDecision,
        samples: ContiguousArray<Float>,
        activeSampleCount: Int,
        rms: Float
    ) {
        let reason: RejectedAudioReason
        let filterReason: HallucinationFilterReason?
        switch decision {
        case .empty:
            (reason, filterReason) = (.emptyTranscript, nil)
        case .hallucination(let rejection):
            (reason, filterReason) = (.hallucination, rejection)
        case .accepted:
            return
        }
        rejectedAudioStore?.keep(
            samples: samples,
            prependedSampleCount: max(0, samples.count - activeSampleCount),
            reason: reason,
            filterReason: filterReason,
            activeRMS: rms,
            gate: nil
        )
    }

    @MainActor
    private func handleTranscriptionResult(
        _ decision: DictationTextDecision,
        trace: TranscriptionTrace,
        target: TranscriptDeliveryTarget = .unavailable
    ) {
        var trace = trace
        let settledTranscript: ProcessedTranscript
        switch decision {
        case .empty:
            recordTerminal(trace: trace, outcome: .noSpeech)
            noteAttempt(.noSpeech)
            feedback.notify(event: .status("No speech detected"))
            return
        case .hallucination(let reason):
            logger.notice("Filtered transcript (\(String(describing: reason), privacy: .public))")
            trace.stageChanges = [StageChange(stage: "hallucinationFilter", count: 1)]
            recordTerminal(trace: trace, outcome: .noSpeech)
            noteAttempt(.noSpeech)
            feedback.notify(event: .status("No speech detected"))
            return
        case .accepted(let transcript):
            settledTranscript = transcript
        }
        trace.stageChanges = settledTranscript.stageChanges
        trace.firedCorrectionIDs = settledTranscript.firedCorrectionIDs

        guard let transcriptStore else {
            deliverTranscript(
                settledTranscript,
                trace: trace,
                recordID: nil,
                target: target
            )
            return
        }

        let record = TranscriptRecord(
            id: trace.id,
            rawText: settledTranscript.rawText,
            finalText: settledTranscript.finalText,
            backend: trace.backend,
            outcome: .transcriptPersisted,
            timings: trace.timingSnapshot,
            stageChanges: settledTranscript.stageChanges
        )
        // The record is in memory and its snapshot write is already enqueued
        // on the store's serial writer, ahead of the outcome update that
        // delivery schedules. Pasting does not wait for the disk: a crash in
        // the few milliseconds before the write lands leaves the text in the
        // target app or on the clipboard, whereas waiting delayed every paste.
        let persistence = transcriptStore.append(record)
        deliverTranscript(
            settledTranscript,
            trace: trace,
            recordID: record.id,
            target: target
        )
        Task { @MainActor [weak self] in
            guard !(await persistence.value), let self else { return }
            self.logger.error("Transcript could not be saved to history")
            self.feedback.notify(event: .error("Transcript could not be saved to history"))
        }
    }

    @discardableResult
    private func deliverTranscript(
        _ transcript: ProcessedTranscript,
        trace: TranscriptionTrace,
        recordID: UUID?,
        target: TranscriptDeliveryTarget
    ) -> TranscriptDeliveryOutcome? {
        let text = transcript.finalText
        guard accessibilityChecker.hasAccessibilityAccess() else {
            recordTerminal(trace: trace, outcome: .accessibilityDenied, text: text)
            noteAttempt(.accessibilityDenied)
            if let recordID {
                MainActor.assumeIsolated {
                    _ = transcriptStore?.update(
                        id: recordID,
                        outcome: .accessibilityDenied,
                        timings: trace.timingSnapshot
                    )
                }
            }
            logger.error("Accessibility permission missing")
            feedback.notify(event: .error("Accessibility permission required"))
            return nil
        }

        var trace = trace
        trace.markPasteRequested()
        let outcome = paster.paste(text, target: target)
        if case .external(let application) = target {
            trace.deliveryBundleID = application.bundleIdentifier
        }
        stateLock.withLock {
            if outcome == .eventsPosted, case .external(let application) = target {
                pasteUndoWindow.record(target: application, at: ProcessInfo.processInfo.systemUptime)
            } else {
                pasteUndoWindow.clear()
            }
        }
        recordTerminal(trace: trace, outcome: outcome.traceOutcome, text: text)
        noteAttempt(.delivered)
        if let recordID {
            MainActor.assumeIsolated {
                _ = transcriptStore?.update(
                    id: recordID,
                    outcome: outcome.traceOutcome,
                    timings: trace.timingSnapshot
                )
            }
        }

        // After the paste, so the check never delays the text.
        if outcome == .eventsPosted {
            MainActor.assumeIsolated { recordingFeedback.showInserted() }
        }
        notifyDeliveryOutcome(outcome, operation: .paste, target: target)
        return outcome
    }

    /// Copy the newest retained transcript without invoking ASR.
    @MainActor
    @discardableResult
    func copyLastTranscript() -> TranscriptDeliveryOutcome? {
        guard let text = lastTranscript() else {
            feedback.notify(event: .error("No transcript available"))
            return nil
        }

        let outcome = paster.copy(text)
        notifyDeliveryOutcome(outcome, operation: .copy, target: nil)
        return outcome
    }

    @MainActor
    func undoLastCorrections() {
        guard let record = transcriptStore?.allRecords().last else {
            feedback.notify(event: .error("No transcript available"))
            return
        }
        _ = paster.copy(record.rawText)
        let target = deliveryTargetProvider.currentTarget()
        let outcome = pasteTranscript(record.rawText, operation: .pasteLast, target: target)
        if outcome == .eventsPosted { _ = transcriptStore?.markCorrectionsUndone(id: record.id) }
    }

    /// Whether the last automatic paste can still be undone in the front app.
    func canUndoLastPaste() -> Bool {
        let current = deliveryTargetProvider.currentTarget()
        return stateLock.withLock {
            pasteUndoWindow.canUndo(current: current, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Sends Command-Z to the app that received the last dictation, only
    /// while it is still in front and the paste is recent. The app's own
    /// undo removes the pasted text; macOS gives no confirmation.
    @MainActor
    func undoLastPaste() {
        let current = deliveryTargetProvider.currentTarget()
        let allowed = stateLock.withLock {
            pasteUndoWindow.consume(current: current, now: ProcessInfo.processInfo.systemUptime)
        }
        guard allowed else {
            feedback.notify(event: .error("Nothing to undo in this app"))
            return
        }
        guard accessibilityChecker.hasAccessibilityAccess(),
              let events = PasteboardPaster.makeShortcutEvents(
                keyCode: PasteKeyCodeCache.shared.keyCode(for: "z", fallback: PasteKeyResolver.undoFallbackKeyCode)
              ) else {
            feedback.notify(event: .error("Could not send Undo"))
            return
        }
        events.post()
        feedback.notify(event: .status("Undo sent"))
    }

    /// Saves the user's fixed transcript and learns short word swaps.
    /// Returns the correction rules now worth offering.
    @MainActor
    @discardableResult
    func fixTranscript(id: UUID, fixedText: String) -> [LearnedSubstitution] {
        let fixed = fixedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixed.isEmpty,
              let record = transcriptStore?.allRecords().first(where: { $0.id == id }),
              record.finalText != fixed else {
            return correctionSuggestions()
        }
        transcriptStore?.replaceFinalText(id: id, with: fixed)
        updateCorrectionTally { $0.record(CorrectionDiff.substitutions(from: record.finalText, to: fixed)) }
        return correctionSuggestions()
    }

    @MainActor
    func correctionSuggestions() -> [LearnedSubstitution] {
        let tally = loadedCorrectionTally ?? CorrectionTallyStore.load()
        loadedCorrectionTally = tally
        return tally.suggestions(existing: transcriptCorrections())
    }

    @MainActor
    func dismissCorrectionSuggestion(_ suggestion: LearnedSubstitution) {
        updateCorrectionTally { $0.dismiss(suggestion) }
    }

    @MainActor
    private func updateCorrectionTally(_ change: (inout CorrectionTally) -> Void) {
        var tally = loadedCorrectionTally ?? CorrectionTallyStore.load()
        change(&tally)
        loadedCorrectionTally = tally
        CorrectionTallyStore.save(tally)
    }

    /// Adds a suggested rule to the user's corrections.
    @MainActor
    func acceptCorrectionSuggestion(_ suggestion: LearnedSubstitution) async -> Bool {
        var corrections = transcriptCorrections()
        corrections.append(TranscriptCorrection(heard: suggestion.heard, written: suggestion.written))
        do {
            guard try await replaceTranscriptCorrections(corrections).value else { return false }
        } catch {
            feedback.notify(event: .error("Could not add the correction"))
            return false
        }
        updateCorrectionTally { $0.accept(suggestion) }
        feedback.notify(event: .status("Correction added: \(suggestion.heard) → \(suggestion.written)"))
        return true
    }

    /// Post a new paste request for the newest transcript without retranscribing it.
    @MainActor
    @discardableResult
    func pasteLastTranscript() -> TranscriptDeliveryOutcome? {
        guard let text = lastTranscript() else {
            feedback.notify(event: .error("No transcript available"))
            return nil
        }

        return pasteTranscript(
            text,
            operation: .pasteLast,
            target: deliveryTargetProvider.currentTarget()
        )
    }

    /// Paste a stored transcript without invoking ASR. Used for history rows
    /// and by the explicit last-transcript recovery action.
    @MainActor
    @discardableResult
    func pasteTranscript(_ text: String) -> TranscriptDeliveryOutcome? {
        pasteTranscript(
            text,
            operation: .pasteLast,
            target: deliveryTargetProvider.currentTarget()
        )
    }

    @discardableResult
    @MainActor
    private func pasteTranscript(
        _ text: String,
        operation: DeliveryOperation,
        target: TranscriptDeliveryTarget
    ) -> TranscriptDeliveryOutcome? {
        guard accessibilityChecker.hasAccessibilityAccess() else {
            logger.error("Accessibility permission missing for last transcript")
            feedback.notify(event: .error("Accessibility permission required"))
            return nil
        }

        let outcome = paster.paste(text, target: target)
        notifyDeliveryOutcome(outcome, operation: operation, target: target)
        return outcome
    }

    private enum DeliveryOperation {
        case copy
        case paste
        case pasteLast
    }

    @MainActor
    private func lastTranscript() -> String? {
        transcriptStore?.allEntries().last
    }

    private func notifyDeliveryOutcome(
        _ outcome: TranscriptDeliveryOutcome,
        operation: DeliveryOperation,
        target: TranscriptDeliveryTarget?
    ) {
        switch (operation, outcome) {
        case (.copy, .clipboardUpdated):
            feedback.notify(event: .status("Last transcript copied"))
        case (.pasteLast, .eventsPosted):
            feedback.notify(event: .status("Paste events posted"))
        case (_, .clipboardWriteFailed):
            feedback.notify(event: .error("Could not update clipboard"))
        case (.paste, .clipboardUpdated), (.pasteLast, .clipboardUpdated):
            if case .external = target {
                feedback.notify(event: .error("Clipboard updated, but paste could not be posted"))
            } else {
                feedback.notify(event: .status("Transcript copied; no external paste target"))
            }
        case (.copy, .eventsPosted):
            // Copy operations do not post events, but handle this defensively
            // if another Pasting implementation returns a broader outcome.
            feedback.notify(event: .status("Last transcript copied"))
        case (.paste, .eventsPosted):
            break
        }
    }

    /// Returns whether the completed result is still eligible for delivery.
    /// A cancelled native inference keeps ownership of the serial worker until
    /// it settles; only then does the app become idle.
    @discardableResult
    private func finishTranscription(token: UUID) -> TranscriptionSettlement {
        let settlement = stateLock.withLock { () -> TranscriptionSettlement in
            guard case let .transcribing(current, _, didTimeOut, didCancel) = state,
                  current == token else {
                return .stale
            }

            state = .idle
            segmentCommit?.cancel()
            segmentCommit = nil
            activeTranscriptionTrace = nil
            activeReplayLease = nil
            if didTimeOut { return .timedOut }
            if didCancel { return .cancelled }
            return .eligible
        }

        if settlement != .stale {
            transitionRecordingFeedback(to: .hidden)
        }
        return settlement
    }

    private func transitionRecordingFeedback(to transition: RecordingFeedbackTransition) {
        let generation = stateLock.withLock { () -> UInt64 in
            recordingFeedbackGeneration &+= 1
            return recordingFeedbackGeneration
        }

        Task { @MainActor [self, recordingFeedback] in
            let isCurrent = stateLock.withLock {
                recordingFeedbackGeneration == generation
            }
            guard isCurrent else { return }

            onRecordingChange?(transition == .recording)
            switch transition {
            case .recording:
                recordingFeedback.showRecording()
            case .processing:
                recordingFeedback.showProcessing()
            case .hidden:
                recordingFeedback.hide()
            }
        }
    }

    private func retainFailedCapture(
        samples: ContiguousArray<Float>,
        reason: FailedCaptureReplayReason
    ) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard failedCaptureReplayBuffer.install(samples: samples, reason: reason) else {
            logger.error("Failed capture exceeded the in-memory replay bound")
            return
        }
    }

    private func nextRunID() -> UInt64 {
        nextTranscriptionID &+= 1
        if nextTranscriptionID == 0 {
            nextTranscriptionID = 1
        }
        return nextTranscriptionID
    }

    private func handleTranscriptionTimeout(token: UUID, timeout: TimeInterval, trace: TranscriptionTrace) {
        let cancellation = stateLock.withLock { () -> (runID: UInt64, shouldNotify: Bool)? in
            guard case let .transcribing(current, runID, didTimeOut, didCancel) = state,
                  current == token,
                  !didTimeOut,
                  !didCancel else {
                return nil
            }

            state = .transcribing(current, runID: runID, didTimeOut: true, didCancel: false)
            return (runID, true)
        }

        guard let cancellation, cancellation.shouldNotify else { return }

        transitionRecordingFeedback(to: .hidden)
        let transcriber = stateLock.withLock { self.transcriber }
        transcriber.cancel(runID: cancellation.runID)
        stateLock.withLock { segmentCommit?.cancel(excluding: cancellation.runID) }
        recordTerminal(trace: trace, outcome: .timedOut)
        noteAttempt(.failed)
        logger.error("Transcription timed out after \(timeout)s")
        feedback.notify(event: .error("Transcription timed out"))
    }

    // MARK: - Live preview

    /// Distinct run-ID space for preview passes so a stale final-run cancel
    /// can never hit an in-flight preview or vice versa.
    private static let previewRunIDFlag: UInt64 = 1 << 63
    private var previewRunSequence: UInt64 = 0
    /// The preview pass dispatched to `previewQueue` and not yet settled.
    /// Guarded by `stateLock`.
    private var previewRunInFlight: UInt64?

    private func startLivePreviewLoop() {
        livePreviewController?.reset()
        stateLock.withLock { previewCommittedEnd = 0 }
        stateLock.withLock { livePreviewText = nil }

        let timer = DispatchSource.makeTimerSource(queue: previewQueue)
        timer.schedule(deadline: .now() + LivePreviewController.defaultMinimumIntervalMs / 1000,
                       repeating: 0.35)
        timer.setEventHandler { [weak self] in
            self?.pollLivePreview(nowMs: Self.millisSinceLaunch())
        }
        timer.resume()
        stateLock.withLock { previewTimer = timer }
        segmentQueue.async { [weak self] in
            guard let self else { return }
            self.segmenter = OnlineSegmenter()
            self.segmentScanOffset = 0
        }
        let segmentTimer = DispatchSource.makeTimerSource(queue: segmentQueue)
        segmentTimer.schedule(deadline: .now() + 0.35, repeating: 0.35)
        segmentTimer.setEventHandler { [weak self] in self?.pollSegments() }
        segmentTimer.resume()
        stateLock.withLock { self.segmentTimer = segmentTimer }
    }

    /// A preview pass holds the native session mutex, so final inference
    /// would otherwise wait for a pass whose text is about to be discarded.
    /// Late or queued cancels are inert: preview run IDs are never reused.
    private func cancelInFlightPreview() {
        let pending = stateLock.withLock { () -> (UInt64, Transcriber)? in
            guard let runID = previewRunInFlight else { return nil }
            previewRunInFlight = nil
            return (runID, transcriber)
        }
        guard let (runID, transcriber) = pending else { return }
        transcriber.cancel(runID: runID)
    }

    private func stopLivePreviewLoop() {
        let timer = stateLock.withLock { () -> DispatchSourceTimer? in
            let timer = previewTimer
            previewTimer = nil
            return timer
        }
        timer?.cancel()
        cancelInFlightPreview()
        let segmentTimer = stateLock.withLock { () -> DispatchSourceTimer? in
            defer { self.segmentTimer = nil }
            return self.segmentTimer
        }
        segmentTimer?.cancel()
        if let controller = livePreviewController {
            _ = controller.finishPass(candidate: nil) // clear in-flight flag only
            controller.reset()
        }
        stateLock.withLock { livePreviewText = nil }
    }

    private func pollSegments() {
        let allowed = stateLock.withLock { () -> Bool in
            guard case .recording = state else { return false }
            return segmentCommit?.canAcceptCut == true
        }
        guard allowed else { return }
        let count = audioCapture.recordingSampleCount()
        let frame = OnlineSegmenter.frameSamples
        // At most one second of PCM per tick; never copy the full recording.
        let end = min(count / frame * frame, segmentScanOffset + 50 * frame)
        guard end > segmentScanOffset else { return }
        let chunk = audioCapture.recordingSamples(in: segmentScanOffset..<end)
        guard chunk.count == end - segmentScanOffset else { return }
        chunk.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for offset in stride(from: 0, to: chunk.count, by: frame) {
                let energy = vDSP.meanSquare(UnsafeBufferPointer(start: base + offset, count: frame)).squareRoot()
                segmenter.feed(offset: segmentScanOffset + offset, rms: energy)
            }
        }
        segmentScanOffset = end
        while let cut = segmenter.nextCut {
            let samples = audioCapture.recordingSamples(in: cut.start..<cut.end)
            guard let commit = stateLock.withLock({ segmentCommit }),
                  commit.enqueue(cut, samples: samples) else { break }
            segmenter.acceptCut()
        }
    }

    func pollLivePreview(nowMs: Double) {
        guard let controller = livePreviewController else { return }
        let recordingCount = audioCapture.recordingSampleCount()
        let committedEnd = stateLock.withLock { segmentCommit?.committedEnd ?? 0 }
        let changedWindow = stateLock.withLock { () -> Bool in
            guard committedEnd != previewCommittedEnd else { return false }
            previewCommittedEnd = committedEnd
            return true
        }
        if changedWindow {
            controller.rebaseAudioCursor()
        }
        // After endRecording transfers the buffer the count can drop below
        // committedEnd; clamp so the range never inverts.
        let previewStart = min(max(committedEnd, recordingCount - 240_000), recordingCount)
        let samples = audioCapture.recordingSamples(in: previewStart..<recordingCount)
        guard !stateLock.withLock({ segmentCommit?.hasWork ?? false }) else { return }
        let prefix = stateLock.withLock { segmentCommit?.committedText ?? "" }
        guard controller.shouldTranscribe(nowMs: nowMs, bufferedSampleCount: samples.count) else {
            return
        }
        controller.beginPass(nowMs: nowMs, bufferedSampleCount: samples.count)

        // Recording carries no run ID; previews get their own sequence in a
        // dedicated high-bit space so they never collide with final runs.
        let sequence = stateLock.withLock { () -> UInt64 in
            previewRunSequence &+= 1
            return previewRunSequence
        }
        let previewRunID = Self.previewRunIDFlag | sequence
        stateLock.withLock { previewRunInFlight = previewRunID }

        previewQueue.async { [weak self] in
            guard let self else { return }
            // Key-up may have landed between scheduling and now; a pass that
            // starts after it would only delay final inference.
            let transcriber = self.stateLock.withLock { () -> Transcriber? in
                guard case .recording = self.state, self.previewRunInFlight == previewRunID else {
                    return nil
                }
                return self.transcriber
            }
            guard let transcriber else { return }
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speakeasy live preview inference")
            let text = try? transcriber.transcribe(samples: samples, runID: previewRunID)
            ProcessInfo.processInfo.endActivity(activity)
            self.stateLock.withLock {
                if self.previewRunInFlight == previewRunID {
                    self.previewRunInFlight = nil
                }
            }
            if text != nil {
                self.stateLock.withLock { self.lastNativeInferenceAt = self.nativeClock() }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillRecording = self.stateLock.withLock { () -> Bool in
                    if case .recording = self.state { return true }
                    return false
                }
                guard stillRecording else { return }
                let combined = [prefix, text ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                let adopted = self.livePreviewController?.finishPass(candidate: combined)
                if let adopted, !adopted.isEmpty {
                    let changed = self.stateLock.withLock { () -> Bool in
                        let previous = self.livePreviewText
                        self.livePreviewText = adopted
                        return previous != adopted
                    }
                    if changed {
                        self.onLivePreviewTextChange?(adopted)
                        self.logger.debug("Live preview adopted (\(adopted.count) chars)")
                    }
                }
            }
        }
    }

    fileprivate static func millisSinceLaunch() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }

    private func recordTerminal(
        trace: TranscriptionTrace,
        outcome: TranscriptionTrace.Outcome,
        text: String? = nil
    ) {
        trace.log(logger: logger, outcome: outcome)
        MainActor.assumeIsolated {
            _ = diagnosticsStore?.record(trace: trace, outcome: outcome, text: text)
        }
        if let e2eTraceStore = stateLock.withLock({ self.e2eTraceStore }) {
            if let record = E2ETraceRecordFactory.record(
                from: trace,
                outcome: outcome,
                deliveredText: text
            ) {
                e2eTraceStore.append(record)
            }
        }
    }

    private func completeASRModelSwitch(
        id switchID: UUID,
        to kind: ASRModelKind,
        restoring previousWarmupState: WarmupState,
        result: Result<(ASRModelConfiguration, Transcriber), Error>
    ) {
        switch result {
        case .success(let (model, newTranscriber)):
            let previousTranscriber = stateLock.withLock { () -> Transcriber? in
                guard activeModelSwitchID == switchID,
                      case .idle = state else {
                    return nil
                }

                let previousTranscriber = transcriber
                transcriber = newTranscriber
                newTranscriber.expect(words: transcriptPostProcessor.expectedWords)
                currentASRModelKind = kind
                warmupState = .ready
                activeModelSwitchID = nil
                lastNativeInferenceAt = nativeClock()
                return previousTranscriber
            }

            guard let previousTranscriber else {
                logger.info("Ignoring stale ASR model switch to \(kind.displayName)")
                return
            }

            transcriptionQueue.async {
                withExtendedLifetime(previousTranscriber) {}
            }
            modelSelectionStore(kind)
            feedback.notify(event: .status("Switched to \(kind.displayName)"))
            logger.info("Switched ASR model to \(kind.displayName) at \(model.url.path)")

        case .failure(let error):
            failASRModelSwitch(
                id: switchID,
                to: kind,
                restoring: previousWarmupState,
                error: error
            )
        }
    }

    private func failASRModelSwitch(
        id switchID: UUID,
        to kind: ASRModelKind,
        restoring previousWarmupState: WarmupState,
        error: Error
    ) {
        let didRestore = stateLock.withLock { () -> Bool in
            guard activeModelSwitchID == switchID else {
                return false
            }

            activeModelSwitchID = nil
            warmupState = previousWarmupState
            return true
        }
        guard didRestore else {
            logger.info("Ignoring stale failed ASR model switch to \(kind.displayName)")
            return
        }

        logger.error("Failed to switch ASR model to \(kind.displayName, privacy: .public): \(String(describing: error), privacy: .public)")
        feedback.notify(event: .modelSwitchFailed("Failed to switch audio model"))
    }

    static func defaultTranscriptionTimeout(
        samples: ContiguousArray<Float>
    ) -> TimeInterval {
        let duration = Double(samples.count) / transcriptionSampleRate
        return max(minTranscriptionTimeout, duration + 30)
    }

    private static func rms(of samples: ContiguousArray<Float>, startingAt start: Int = 0) -> Float {
        let clampedStart = min(max(start, 0), samples.count)
        let sampleCount = samples.count - clampedStart
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            for sample in buffer[clampedStart...] {
                sumSquares += sample * sample
            }
        }
        return (sumSquares / Float(sampleCount)).squareRoot()
    }
}
