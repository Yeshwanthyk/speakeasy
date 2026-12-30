import Foundation
@testable import Speakeasy
import XCTest

/// Offline lever for dictionary experiments: runs a corrections document over
/// benchmark transcripts with the production post-processor, writes the
/// corrected transcripts for scoring, and reports per-dictation cost.
/// Skipped unless `SPEAKEASY_CORRECTION_EVAL_DICT`, `_IN`, and `_OUT` are set.
final class CorrectionEvalTests: XCTestCase {
    private struct Transcript: Codable {
        let fixture_id: String
        let text: String
    }

    func testApplyDictionaryToBenchmarkTranscripts() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let dictionaryPath = environment["SPEAKEASY_CORRECTION_EVAL_DICT"],
              let inputPath = environment["SPEAKEASY_CORRECTION_EVAL_IN"],
              let outputPath = environment["SPEAKEASY_CORRECTION_EVAL_OUT"] else {
            throw XCTSkip("set SPEAKEASY_CORRECTION_EVAL_DICT, _IN, and _OUT to run")
        }

        let corrections = try TranscriptCorrectionDocument.validatedCorrections(
            from: Data(contentsOf: URL(fileURLWithPath: dictionaryPath))
        )
        let processor = try TranscriptPostProcessor(corrections: corrections)
        let decoder = JSONDecoder()
        let transcripts = try String(contentsOfFile: inputPath, encoding: .utf8)
            .split(separator: "\n")
            .map { try decoder.decode(Transcript.self, from: Data($0.utf8)) }
        XCTAssertFalse(transcripts.isEmpty)

        let encoder = JSONEncoder()
        let lines = try transcripts.map { transcript -> String in
            let corrected = Transcript(fixture_id: transcript.fixture_id, text: processor.process(transcript.text).finalText)
            return String(decoding: try encoder.encode(corrected), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(toFile: outputPath, atomically: true, encoding: .utf8)

        // Cost of the post-processor per dictation, compiled dictionary included.
        let rounds = 200
        var perDictation: [Double] = []
        for _ in 0..<rounds {
            let start = DispatchTime.now().uptimeNanoseconds
            for transcript in transcripts {
                _ = processor.process(transcript.text)
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start)
            perDictation.append(elapsed / Double(transcripts.count) / 1_000)
        }
        perDictation.sort()
        let compileStart = DispatchTime.now().uptimeNanoseconds
        _ = try TranscriptPostProcessor(corrections: corrections)
        let compileMicros = Double(DispatchTime.now().uptimeNanoseconds - compileStart) / 1_000
        print(String(
            format: "correction-eval: %d rules, %d transcripts, per dictation p50 %.1f µs p95 %.1f µs, compile %.1f µs",
            corrections.count,
            transcripts.count,
            perDictation[rounds / 2],
            perDictation[rounds * 95 / 100],
            compileMicros
        ))
    }
}
