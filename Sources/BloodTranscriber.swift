import Foundation
import os

enum BloodTranscriberError: Error {
    case modelLoadFailed(String)
    case transcriptionFailed
    case cancelled
}

/// Swift owner of one open model in the Blood engine (`blood/engine`).
///
/// The engine runs one call at a time. `session` serializes them, so this
/// instance can move between the coordinator's worker tasks.
final class BloodTranscriber {
    private let engine: UInt64
    private let session = NSLock()
    private let cancellations = CancelledRuns()
    /// Words the engine has not been told about yet.
    private let newWords = OSAllocatedUnfairLock<[String]?>(initialState: nil)
    private let logger = Logger(subsystem: "com.speakeasy.app", category: "asr-engine")

    init(model: ASRModelConfiguration, voiceDetector: URL? = nil) throws {
        guard let voiceDetector = voiceDetector
            ?? Bundle.main.url(forResource: "silero_vad", withExtension: "onnx") else {
            throw BloodTranscriberError.modelLoadFailed("silero_vad.onnx is missing from the app")
        }
        let detector = [UInt8](try Data(contentsOf: voiceDetector))
        let path = Array(model.url.path.utf8)
        var reason = [UInt8](repeating: 0, count: 512)
        engine = speakeasy_open(path, path.count, detector, detector.count, &reason, reason.count)
        guard engine != 0 else {
            throw BloodTranscriberError.modelLoadFailed(
                String(decoding: reason.prefix { $0 != 0 }, as: UTF8.self)
            )
        }
        logger.info("Loaded ASR model: \(model.kind.displayName, privacy: .public)")
    }

    deinit {
        // An initializer that throws never gets here with an open engine.
        if engine != 0 { speakeasy_close(engine) }
    }

    func transcribe(samples: ContiguousArray<Float>) throws -> String {
        try transcribe(samples: samples, runID: 0)
    }

    func transcribe(samples: ContiguousArray<Float>, runID: UInt64) throws -> String {
        try transcribeWithTimings(samples: samples, runID: runID).0
    }

    func transcribeWithTimings(samples: ContiguousArray<Float>, runID: UInt64) throws -> (String, NativeASRTimings?) {
        guard !samples.isEmpty else { return ("", nil) }

        let start = ProcessInfo.processInfo.systemUptime
        return try exclusively(runID: runID) {
            let entered = ProcessInfo.processInfo.systemUptime
            let heard = samples.withUnsafeBufferPointer { speakeasy_hear(engine, $0.baseAddress, $0.count) }
            guard heard else { throw BloodTranscriberError.transcriptionFailed }
            // A run that was cancelled while it went on has nobody waiting for it.
            if cancellations.contains(runID) { throw BloodTranscriberError.cancelled }
            var bytes = [UInt8](repeating: 0, count: Int(speakeasy_text(engine, nil, 0)))
            _ = speakeasy_text(engine, &bytes, bytes.count)

            let timings = NativeASRTimings(
                totalMs: (ProcessInfo.processInfo.systemUptime - start) * 1000,
                waitMs: (entered - start) * 1000,
                audioMs: Double(samples.count) / 16
            )
            logger.info(
                "native_timings total_ms=\(timings.totalMs, format: .fixed(precision: 1), privacy: .public) wait_ms=\(timings.waitMs, format: .fixed(precision: 1), privacy: .public) audio_ms=\(timings.audioMs, format: .fixed(precision: 1), privacy: .public) rtf=\(timings.realtimeFactor, format: .fixed(precision: 2), privacy: .public)"
            )
            return (String(decoding: bytes, as: UTF8.self), timings)
        }
    }

    /// Stops a run that waits, and drops the result of one that is under way:
    /// the engine is not interrupted, a run is at most a minute of sound.
    func cancel(runID: UInt64) {
        cancellations.insert(runID)
    }

    func expect(words: [String]) {
        newWords.withLock { $0 = words }
    }

    func warmUp(runID: UInt64) throws {
        try exclusively(runID: runID) {
            guard speakeasy_warm(engine) else { throw BloodTranscriberError.transcriptionFailed }
        }
        logger.info("ASR warmup completed")
    }

    private func exclusively<T>(runID: UInt64, _ body: () throws -> T) throws -> T {
        session.lock()
        defer { session.unlock() }
        if cancellations.contains(runID) { throw BloodTranscriberError.cancelled }
        let words = newWords.withLock { words in
            defer { words = nil }
            return words
        }
        if let words {
            let lines = Array(words.joined(separator: "\n").utf8)
            if !speakeasy_expect(engine, lines, lines.count) {
                logger.error("The engine did not take the dictionary's words")
            }
        }
        return try body()
    }
}

extension BloodTranscriber: Transcriber {}
extension BloodTranscriber: @unchecked Sendable {}
