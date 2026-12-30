import AVFoundation
import Foundation
import os

/// Opt-in switch for keeping dictations that were dropped as "no speech".
enum RejectedAudioPreference {
    static let key = "keepRejectedAudio"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }
}

/// Why a finished dictation produced no text.
enum RejectedAudioReason: String, Codable, Equatable, Sendable {
    /// Fewer active samples than the minimum dictation length.
    case tooShort
    /// The speech gate found no run of voiced frames.
    case speechGate
    /// The model returned nothing, or corrections removed everything.
    case emptyTranscript
    /// The hallucination filter rejected the model's text.
    case hallucination
}

/// Metadata written beside each kept WAV. Never holds transcript text.
struct RejectedAudioSidecar: Codable, Equatable, Sendable {
    struct Gate: Codable, Equatable, Sendable {
        let noiseFloorRMS: Float
        let voicedFrameCount: Int
        let analyzedFrameCount: Int
        let longestVoicedRun: Int
    }

    static let schema = "speakeasy.rejected-audio.v1"

    let schema: String
    let recordedAt: Date
    let reason: RejectedAudioReason
    /// Filter reason name for `.hallucination`; nil otherwise.
    let filterReason: String?
    let sampleRate: Int
    let sampleCount: Int
    let prependedSampleCount: Int
    let activeRMS: Float
    let gate: Gate?
}

/// Keeps the audio of rejected dictations so soft or whispered takes that
/// were dropped can be replayed through `SPEAKEASY_E2E_AUDIO`, the speech
/// gate tests, and the benchmark corpus. Off unless the user enables it;
/// only the newest `limit` takes are kept. Writes run on a utility queue.
final class RejectedAudioStore: @unchecked Sendable {
    static let sampleRate = 16_000

    let directory: URL
    private let limit: Int
    private let isEnabled: () -> Bool
    private let queue: DispatchQueue
    private let now: () -> Date
    private let logger = Logger(subsystem: "com.speakeasy.app", category: "rejected-audio")

    init(
        directory: URL,
        limit: Int = 50,
        isEnabled: @escaping () -> Bool = { RejectedAudioPreference.isEnabled() },
        queue: DispatchQueue = DispatchQueue(label: "com.speakeasy.rejected-audio", qos: .utility),
        now: @escaping () -> Date = Date.init
    ) {
        self.directory = directory
        self.limit = max(1, limit)
        self.isEnabled = isEnabled
        self.queue = queue
        self.now = now
    }

    /// `Application Support/<bundle id>/rejected-audio`.
    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let identifier = Bundle.main.bundleIdentifier ?? "Speakeasy"
        return base
            .appendingPathComponent(identifier, isDirectory: true)
            .appendingPathComponent("rejected-audio", isDirectory: true)
    }

    /// Queues one rejected take for writing when the preference is on.
    func keep(
        samples: ContiguousArray<Float>,
        prependedSampleCount: Int,
        reason: RejectedAudioReason,
        filterReason: HallucinationFilterReason? = nil,
        activeRMS: Float,
        gate: SpeechGateResult?
    ) {
        guard isEnabled(), !samples.isEmpty else { return }
        let sidecar = RejectedAudioSidecar(
            schema: RejectedAudioSidecar.schema,
            recordedAt: now(),
            reason: reason,
            filterReason: filterReason.map(Self.name(of:)),
            sampleRate: Self.sampleRate,
            sampleCount: samples.count,
            prependedSampleCount: prependedSampleCount,
            activeRMS: activeRMS,
            gate: gate.map {
                RejectedAudioSidecar.Gate(
                    noiseFloorRMS: $0.noiseFloorRMS,
                    voicedFrameCount: $0.voicedFrameCount,
                    analyzedFrameCount: $0.analyzedFrameCount,
                    longestVoicedRun: $0.longestVoicedRun
                )
            }
        )
        queue.async { [self] in
            do {
                try write(samples: samples, sidecar: sidecar)
                prune()
            } catch {
                logger.error("Could not keep rejected audio: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Blocks until queued writes finish. Tests only.
    func waitForPendingWrites() {
        queue.sync {}
    }

    private func write(samples: ContiguousArray<Float>, sidecar: RejectedAudioSidecar) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stem = "\(Self.stampFormatter.string(from: sidecar.recordedAt))-\(sidecar.reason.rawValue)"
        let wavURL = directory.appendingPathComponent(stem).appendingPathExtension("wav")
        let jsonURL = directory.appendingPathComponent(stem).appendingPathExtension("json")

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: false
        ),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0] else {
            throw CocoaError(.fileWriteUnknown)
        }
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel.update(from: base, count: source.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)

        // Scoped so the file is closed before the sidecar marks it complete.
        do {
            let file = try AVAudioFile(
                forWriting: wavURL,
                settings: format.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(sidecar).write(to: jsonURL, options: .atomic)
    }

    /// Keeps the newest `limit` takes; names sort by time.
    private func prune() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        let stems = Set(files.map { $0.deletingPathExtension().lastPathComponent }).sorted()
        guard stems.count > limit else { return }
        for stem in stems.prefix(stems.count - limit) {
            for ext in ["wav", "json"] {
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(stem).appendingPathExtension(ext)
                )
            }
        }
    }

    private static func name(of reason: HallucinationFilterReason) -> String {
        switch reason {
        case .exactPattern: "exactPattern"
        case .nearSilenceInvention: "nearSilenceInvention"
        case .excessiveTokenDensity: "excessiveTokenDensity"
        case .excessiveCharacterDensity: "excessiveCharacterDensity"
        case .repeatedNGram: "repeatedNGram"
        case .repeatedSentence: "repeatedSentence"
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()
}
