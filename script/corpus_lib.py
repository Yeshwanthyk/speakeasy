"""Shared helpers for building speech-bench fixture manifests from prompt files."""
import hashlib
import json
import pathlib
import wave

SCHEMA = "speakeasy.fixtures.v1"
NORMALIZATION = "wer-en-v1"


def load_prompts(path):
    return json.loads(pathlib.Path(path).read_text())


def bucket(duration_ms):
    if duration_ms < 2_000:
        return "short"
    if duration_ms < 8_000:
        return "medium"
    return "long"


def fixture(directory, wav_name, fixture_id, prompt, conditions, tags):
    path = pathlib.Path(directory) / wav_name
    with wave.open(str(path)) as wav:
        assert wav.getframerate() == 16_000 and wav.getnchannels() == 1, f"{path} must be 16 kHz mono"
        frames = wav.getnframes()
    duration_ms = round(frames * 1000 / 16_000)
    return {
        "id": fixture_id,
        "audio": wav_name,
        "audio_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "reference": prompt["text"],
        "sample_rate_hz": 16_000,
        "channels": 1,
        "frames": frames,
        "duration_ms": duration_ms,
        "bucket": bucket(duration_ms),
        "locale": "en-US",
        "conditions": conditions,
        "tags": tags,
        "include_in_wer": True,
        "terms": prompt.get("terms", []),
        "distractors": prompt.get("distractors", []),
    }


def write_manifest(directory, corpus_id, fixtures):
    manifest = {
        "schema": SCHEMA,
        "corpus_id": corpus_id,
        "normalization_version": NORMALIZATION,
        "fixtures": sorted(fixtures, key=lambda f: f["id"]),
    }
    out = pathlib.Path(directory) / "manifest.json"
    tmp = out.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(manifest, indent=2) + "\n")
    tmp.replace(out)
    return out
