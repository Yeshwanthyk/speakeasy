#!/usr/bin/env python3
"""Record your own voice reading the dictation prompts, normal then whispered.

Usage: ./script/record_corpus.py [--device N] [--only whisper|normal] [--redo ID]
Writes benchmarks/fixtures/audio/dictation-v1-<you>/<id>.wav plus manifest.json
(git-ignored). Rerunning skips takes already recorded, so you can stop anytime.
"""
import argparse
import getpass
import json
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import corpus_lib  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent
FFMPEG = "/opt/zerobrew/prefix/bin/ffmpeg"
STYLES = {
    "normal": "your normal dictation voice",
    "whisper": "WHISPER, as softly as you would want it to still work",
}


def list_devices():
    out = subprocess.run([FFMPEG, "-hide_banner", "-f", "avfoundation", "-list_devices", "true", "-i", ""],
                         capture_output=True, text=True).stderr
    audio, devices = False, []
    for line in out.splitlines():
        if "audio devices" in line:
            audio = True
        elif audio and "] [" in line:
            index, name = line.split("] [", 1)[1].split("] ", 1)
            devices.append((index, name))
    return devices


def record(device, path):
    process = subprocess.Popen(
        [FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-f", "avfoundation", "-i", f":{device}",
         "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(path)],
        stdin=subprocess.PIPE)
    input("  recording... press Enter when done ")
    process.communicate(b"q")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--device")
    parser.add_argument("--only", choices=list(STYLES))
    parser.add_argument("--redo", action="append", default=[])
    parser.add_argument("--speaker", default=getpass.getuser())
    args = parser.parse_args()

    prompts = corpus_lib.load_prompts(ROOT / "benchmarks/fixtures/prompts/dictation-v1.json")
    out = ROOT / f"benchmarks/fixtures/audio/dictation-v1-{args.speaker}"
    out.mkdir(parents=True, exist_ok=True)

    device = args.device
    if device is None:
        for index, name in list_devices():
            print(f"  [{index}] {name}")
        device = input("Mic to record with (use the one you dictate with): ").strip()
    name = dict(list_devices()).get(device, f"device-{device}")
    print(f"\nRecording with: {name}\nFor each line: press Enter, read it, press Enter. "
          "Type s to skip, r to redo the previous take, q to quit.\n")

    takes = [(style, p) for style in STYLES if args.only in (None, style) for p in prompts["prompts"]]

    def save_manifest():
        fixtures = []
        for style, prompt in takes:
            fid = f"{style}-{prompt['id']}"
            if (out / f"{fid}.wav").exists():
                fixtures.append(corpus_lib.fixture(out, f"{fid}.wav", fid, prompt,
                                                   ["real", args.speaker, name, style], [style]))
        if fixtures:
            corpus_lib.write_manifest(out, f"{prompts['corpus_id']}-{args.speaker}", fixtures)
        return fixtures

    previous = None
    banner = None
    i = 0
    while i < len(takes):
        style, prompt = takes[i]
        fid = f"{style}-{prompt['id']}"
        wav = out / f"{fid}.wav"
        if wav.exists() and fid not in args.redo:
            i += 1
            continue
        if banner != style:
            banner = style
            part = list(STYLES).index(style) + 1
            print(f"\n===== Part {part} of {len(STYLES)}: {style.upper()} =====\n"
                  f"Same lines again, read in {STYLES[style]}.\n" if part > 1 else
                  f"\n===== Part {part} of {len(STYLES)}: {style.upper()} =====\n")
        print(f"[{i + 1}/{len(takes)}] {STYLES[style]}:\n\n    {prompt['text']}\n")
        choice = input("  Enter to start (s skip, r redo previous, q quit): ").strip().lower()
        if choice == "q":
            break
        if choice == "s":
            i += 1
            continue
        if choice == "r" and previous is not None:
            args.redo.append(takes[previous][0] + "-" + takes[previous][1]["id"])
            i = previous
            continue
        record(device, wav)
        save_manifest()
        previous = i
        i += 1

    fixtures = save_manifest()
    print(f"\n{len(fixtures)} of {len(takes)} takes recorded in {out}")


if __name__ == "__main__":
    main()
