#!/usr/bin/env bash
# Checks the Blood engine: its own tests, then its C interface from Swift.
# Usage: script/test_engine.sh [<16 kHz mono 16-bit wav> <model file>...]
# Each model transcribes the wav; its text is printed.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/speakeasy-engine.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT

"$ROOT_DIR/script/build_engine.sh" "$TEMP_DIR"
toolchain="$HOME/.blood/toolchains/v0.0.28"
[[ -x "$toolchain/blood" ]] || toolchain="$ROOT_DIR/build/vendor/blood-0.0.28"
(cd "$ROOT_DIR/blood/engine" && "$toolchain/blood" test .)

cat > "$TEMP_DIR/main.swift" <<'SWIFT'
import Foundation

let arguments = CommandLine.arguments
let detector = URL(fileURLWithPath: arguments[1])

func open(_ path: String) throws -> BloodTranscriber {
    try BloodTranscriber(
        model: ASRModelConfiguration(kind: .parakeet110M, url: URL(fileURLWithPath: path)),
        voiceDetector: detector
    )
}

func refuses(_ path: String, because part: String) {
    do {
        _ = try open(path)
        fatalError("\(path) was opened")
    } catch BloodTranscriberError.modelLoadFailed(let reason) {
        precondition(reason.contains(part), "unexpected reason: \(reason)")
    } catch {
        fatalError("unexpected error: \(error)")
    }
}

refuses("/nowhere/model.gguf", because: "cannot be read")
// Neither is a model: the detector's own file under the name of one.
for name in ["model.gguf", "model.tzf.gz"] {
    let path = NSTemporaryDirectory() + "speakeasy-\(getpid())-\(name)"
    try FileManager.default.copyItem(atPath: detector.path, toPath: path)
    defer { try? FileManager.default.removeItem(atPath: path) }
    refuses(path, because: name)
}
precondition(!speakeasy_hear(0, nil, 0) && !speakeasy_warm(0) && speakeasy_text(0, nil, 0) == 0)

for model in arguments.dropFirst(3) {
    let engine = try open(model)
    try engine.warmUp(runID: 1)
    let silence = ContiguousArray<Float>(repeating: 0, count: 32_000)
    let nothing = try engine.transcribe(samples: silence)
    precondition(nothing.isEmpty, "silence has words: \(nothing)")

    let wav = try Data(contentsOf: URL(fileURLWithPath: arguments[2])).dropFirst(44)
    let samples = ContiguousArray(wav.withUnsafeBytes { raw in
        raw.bindMemory(to: Int16.self).map { Float($0) / 32768 }
    })
    let (text, timings) = try engine.transcribeWithTimings(samples: samples, runID: 2)
    precondition(!text.isEmpty, "no words")
    print(text)
    print(String(format: "%.0f ms for %.1f s", timings!.totalMs, timings!.audioMs / 1000))

    engine.cancel(runID: 3)
    do {
        _ = try engine.transcribe(samples: samples, runID: 3)
        fatalError("a cancelled run went on")
    } catch BloodTranscriberError.cancelled {}
}
print("engine checks passed")
SWIFT

swiftc -import-objc-header "$TEMP_DIR/engine.h" -target arm64-apple-macosx15.0 \
  -framework Metal "$TEMP_DIR/libengine.a" \
  "$ROOT_DIR"/Sources/{BloodTranscriber,CancelledRuns,Transcriber,NativeASRTimings,ModelPathResolver}.swift \
  "$TEMP_DIR/main.swift" -o "$TEMP_DIR/check"
"$TEMP_DIR/check" "$ROOT_DIR/blood/engine/assets/silero_vad.onnx" "$@"
