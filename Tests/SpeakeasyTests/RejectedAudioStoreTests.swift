import AVFoundation
@testable import Speakeasy
import XCTest

final class RejectedAudioStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = testScratchDirectory
            .appendingPathComponent("rejected-audio-\(UUID().uuidString)", isDirectory: true)
    }

    func testKeptTakeRoundTripsSamplesAndSidecar() throws {
        let store = makeStore(enabled: true)
        let samples = ContiguousArray<Float>((0..<3_200).map { Float($0 % 64) / 640 })
        let gate = SpeechGateResult(
            hasSpeech: false,
            noiseFloorRMS: 0.001,
            voicedFrameCount: 2,
            analyzedFrameCount: 10,
            longestVoicedRun: 1
        )

        store.keep(samples: samples, prependedSampleCount: 400, reason: .speechGate, activeRMS: 0.0015, gate: gate)
        store.waitForPendingWrites()

        let stems = try stems()
        XCTAssertEqual(stems.count, 1)
        let stem = try XCTUnwrap(stems.first)
        XCTAssertTrue(stem.hasSuffix("-speechGate"))

        let file = try AVAudioFile(forReading: directory.appendingPathComponent("\(stem).wav"))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), Array(samples))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sidecar = try decoder.decode(
            RejectedAudioSidecar.self,
            from: Data(contentsOf: directory.appendingPathComponent("\(stem).json"))
        )
        XCTAssertEqual(sidecar.schema, RejectedAudioSidecar.schema)
        XCTAssertEqual(sidecar.reason, .speechGate)
        XCTAssertNil(sidecar.filterReason)
        XCTAssertEqual(sidecar.sampleCount, 3_200)
        XCTAssertEqual(sidecar.prependedSampleCount, 400)
        XCTAssertEqual(sidecar.gate?.longestVoicedRun, 1)
    }

    func testHallucinationKeepsFilterReasonName() throws {
        let store = makeStore(enabled: true)
        store.keep(
            samples: [0.1, 0.2],
            prependedSampleCount: 0,
            reason: .hallucination,
            filterReason: .nearSilenceInvention,
            activeRMS: 0.001,
            gate: nil
        )
        store.waitForPendingWrites()

        let stem = try XCTUnwrap(try stems().first)
        let json = try String(contentsOf: directory.appendingPathComponent("\(stem).json"), encoding: .utf8)
        XCTAssertTrue(json.contains("\"filterReason\" : \"nearSilenceInvention\""))
    }

    func testDisabledPreferenceWritesNothing() {
        let store = makeStore(enabled: false)
        store.keep(samples: [0.1, 0.2], prependedSampleCount: 0, reason: .tooShort, activeRMS: 0.1, gate: nil)
        store.waitForPendingWrites()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testPruneKeepsNewestTakes() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = RejectedAudioStore(
            directory: directory,
            limit: 3,
            isEnabled: { true },
            now: {
                clock.addTimeInterval(1)
                return clock
            }
        )
        let reasons: [RejectedAudioReason] = [.tooShort, .speechGate, .emptyTranscript, .hallucination, .speechGate]
        for reason in reasons {
            store.keep(samples: [0.1], prependedSampleCount: 0, reason: reason, activeRMS: 0.1, gate: nil)
        }
        store.waitForPendingWrites()

        let stems = try stems()
        XCTAssertEqual(stems.map { $0.split(separator: "-").last.map(String.init) }, ["emptyTranscript", "hallucination", "speechGate"])
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 6, "each kept take has a WAV and a sidecar")
    }

    private func makeStore(enabled: Bool) -> RejectedAudioStore {
        RejectedAudioStore(directory: directory, isEnabled: { enabled })
    }

    private func stems() throws -> [String] {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return Set(files.map { ($0 as NSString).deletingPathExtension }).sorted()
    }
}
