import XCTest
@testable import Speakeasy

final class TranscriptPostProcessorTests: XCTestCase {
    func testExpectedWordsAreTheNamesTheDictionaryWrites() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            .init(heard: "work tree", written: "worktree"),
            .init(heard: "work three", written: "worktree"),
            .init(heard: "cloud code", written: " Claude  Code "),
            .init(heard: "Tailscale", written: "Tailscale"),
            .init(heard: "word", written: "Work"),
            .init(heard: "um", written: ""),
            .init(heard: "pee are", written: "PR"),
            .init(heard: "my address", written: "one two three four"),
            .init(heard: "off", written: "Hetzner", isEnabled: false)
        ])

        XCTAssertEqual(processor.expectedWords, ["worktree", "Claude Code", "Tailscale"])
    }

    func testStageChangesAreOrderedAndIdentityHasNone() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "kudo", written: "CUDA")
        ])
        XCTAssertEqual(processor.process("plain text").stageChanges, [])
        let result = processor.process("kudo question mark")
        XCTAssertEqual(result.finalText, "CUDA?")
        XCTAssertEqual(result.stageChanges, [
            StageChange(stage: "commands", count: 1),
            StageChange(stage: "exactCorrections", count: 1)
        ])
    }

    func testReportsWhichCorrectionsFiredOnlyForPersonalCorrections() throws {
        let cuda = TranscriptCorrection(heard: "kudo", written: "CUDA")
        let debug = TranscriptCorrection(heard: "deepug", written: "debug")
        let processor = try TranscriptPostProcessor(corrections: [cuda, debug])
        XCTAssertEqual(processor.process("plain text comma done").firedCorrectionIDs, [])
        let result = processor.process("kudo and deepug and kudo question mark")
        XCTAssertEqual(result.finalText, "CUDA and debug and CUDA?")
        XCTAssertEqual(result.firedCorrectionIDs, [cuda.id, debug.id, cuda.id])
    }

    func testCommandsFormatPunctuationAndLineBreaks() {
        let processor = TranscriptPostProcessor()

        let result = processor.process(
            "hello comma world new paragraph left parenthesis next question mark right parenthesis"
        )

        XCTAssertEqual(result.rawText, "hello comma world new paragraph left parenthesis next question mark right parenthesis")
        XCTAssertEqual(result.finalText, "hello, world\n\n(next?)")
    }

    func testCommandsWinBeforePersonalCorrections() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "question mark", written: "the words question mark")
        ])

        XCTAssertEqual(processor.process("Is this question mark").finalText, "Is this?")
    }

    func testCorrectionsAreCaseAndDiacriticInsensitive() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "café", written: "coffee shop")
        ])

        XCTAssertEqual(processor.process("Meet me at CAFE").finalText, "Meet me at coffee shop")
    }

    func testLongestWholePhraseWins() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "project", written: "workstream"),
            TranscriptCorrection(heard: "project status", written: "workstream update")
        ])

        XCTAssertEqual(processor.process("project status today").finalText, "workstream update today")
        XCTAssertEqual(processor.process("projector status").finalText, "projector status")
    }

    func testReplacementOutputIsNotRecursivelyCorrected() throws {
        let processor = try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "alpha", written: "beta"),
            TranscriptCorrection(heard: "beta", written: "gamma")
        ])

        XCTAssertEqual(processor.process("alpha").finalText, "beta")
    }

    func testDuplicateNormalizedHeardValuesAreRejected() {
        XCTAssertThrowsError(try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "Resume", written: "one"),
            TranscriptCorrection(heard: "résumé", written: "two")
        ])) { error in
            XCTAssertEqual(error as? TranscriptPostProcessorError, .duplicateHeard(index: 1, duplicateOf: 0))
        }
    }

    func testBoundsRejectOversizedConfigurations() {
        let tooMany = (0...TranscriptPostProcessor.maxCorrections).map { index in
            TranscriptCorrection(heard: "heard \(index)", written: "written", isEnabled: false)
        }
        XCTAssertThrowsError(try TranscriptPostProcessor(corrections: tooMany)) { error in
            XCTAssertEqual(
                error as? TranscriptPostProcessorError,
                .tooManyCorrections(TranscriptPostProcessor.maxCorrections + 1)
            )
        }

        XCTAssertThrowsError(try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: String(repeating: "h", count: 129), written: "written")
        ]))
        XCTAssertThrowsError(try TranscriptPostProcessor(corrections: [
            TranscriptCorrection(heard: "heard", written: String(repeating: "w", count: 129))
        ]))
    }

    func testMaximumCorrectionSetHasBoundedRuntime() throws {
        let corrections = (0..<TranscriptPostProcessor.maxEnabledCorrections).map { index in
            TranscriptCorrection(heard: "heard phrase \(index)", written: "written \(index)")
        }
        let processor = try TranscriptPostProcessor(corrections: corrections)
        let input = (0..<64).map { "heard phrase \($0)" }.joined(separator: " ")

        measure {
            for _ in 0..<100 {
                _ = processor.process(input).finalText
            }
        }
    }
}
