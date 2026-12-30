#!/usr/bin/env python3
"""Synthesize the dictation prompts with Kokoro voices (directional corpus).

Run with a Python that has `kokoro` and `soundfile` installed, e.g.
  uv venv -p 3.12 /tmp/kokoro-env/.venv && uv pip install -p /tmp/kokoro-env/.venv/bin/python kokoro soundfile
  /tmp/kokoro-env/.venv/bin/python script/kokoro_corpus.py
Writes benchmarks/fixtures/audio/dictation-v1-kokoro/ (git-ignored). Clean,
standard pronunciation only: use it to compare models, never to accept a
change that your own recordings do not also support.
"""
import pathlib
import subprocess
import sys
import tempfile

import numpy as np
import soundfile
from kokoro import KPipeline

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import corpus_lib  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent
FFMPEG = "/opt/zerobrew/prefix/bin/ffmpeg"
VOICES = {"a": ["af_heart", "am_michael", "am_puck"], "b": ["bf_emma"]}


def main():
    prompts = corpus_lib.load_prompts(ROOT / "benchmarks/fixtures/prompts/dictation-v1.json")
    out = ROOT / "benchmarks/fixtures/audio/dictation-v1-kokoro"
    out.mkdir(parents=True, exist_ok=True)
    fixtures = []
    for lang, voices in VOICES.items():
        pipeline = KPipeline(lang_code=lang, repo_id="hexgrad/Kokoro-82M")
        for voice in voices:
            for prompt in prompts["prompts"]:
                fid = f"{voice}-{prompt['id']}"
                wav = out / f"{fid}.wav"
                if not wav.exists():
                    audio = np.concatenate([np.asarray(chunk.audio) for chunk in pipeline(prompt["text"], voice=voice)])
                    # Lead/trail silence like a real push-to-talk take.
                    pad = np.zeros(int(0.3 * 24_000), dtype=np.float32)
                    with tempfile.NamedTemporaryFile(suffix=".wav") as raw:
                        soundfile.write(raw.name, np.concatenate([pad, audio, pad]), 24_000)
                        subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-i", raw.name,
                                        "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav)], check=True)
                fixtures.append(corpus_lib.fixture(out, wav.name, fid, prompt, ["synthetic", "kokoro", voice], ["kokoro"]))
                print(fid, flush=True)
    print(corpus_lib.write_manifest(out, f"{prompts['corpus_id']}-kokoro", fixtures))


if __name__ == "__main__":
    main()
