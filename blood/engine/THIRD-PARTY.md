# What comes from others

blood-stt is under the Apache License 2.0 (`LICENSE`, `NOTICE`).

## Changes made by Speakeasy

This is a trimmed copy of blood-stt at commit `5c70afa`. Speakeasy added the C interface (`capi.blood`), warming and freeing a
model (`ears/any.blood`, `ears/large.blood`), and ARM dot-product instructions, and fixed the end mark being cut out of
words (`ears/text.blood`). It also added TinyASR's second model, which writes commas, full stops and capitals
(`ears/marks.blood`), from tinyasr at commit `17d480f`.

## tinyasr

This program is a rewrite in Blood of parts of [tinyasr](https://github.com/dkaraush/tinyasr) 0.1.0, by dkaraush: the
recognizer, the live session, the voice detector and the language detector. It was written with tinyasr's Rust source at
hand, follows its methods and constants, and was checked against its results step by step. It is a derived work.

tinyasr was under the GNU General Public License, version 3 or later, when this was written. On 29 December 2026 its author
put it, models included, under the Apache License 2.0 (its commit `ded454f`), and this program followed. Every file named
below was changed from the original: it is in another language.

| Here | In tinyasr |
| --- | --- |
| `ears/linear.blood`, `ears/num.blood`, `ears/par.blood` | `kernels.rs`, `par.rs` |
| `ears/tensors.blood`, `ears/onnx.blood`, `ears/fbank.blood`, `ears/vad.blood` | the readers of the model files, the sound features and the voice detector |
| `ears/zip.blood`, `ears/model.blood` | `model.rs` |
| `ears/zap.blood` | `zapformer.rs` |
| `ears/session.blood`, `ears/text.blood`, `ears/langs.blood` | the live session and its text |
| `ears/lid.blood` | the language detector |
| `ears/marks.blood` | `tpnc.rs`, commas, full stops and capitals written by a second model |

`ears/voice.blood`, `ears/main.blood`, `bench/`, `examples/` and `tests/` come from the first version of this program, written in Rust.

What was left out: the pass over whole files, the quotes of the second model, the C, Android and
web interfaces, the language detector's exact mode, and choosing the code by the processor when the program starts.

## The engines for Parakeet, Whisper, Canary and Cohere Transcribe

`ears/large.blood`, `ears/fast.blood` and the files around them were written for this program. They follow what others
made public:

- **The designs of the models**: NVIDIA's [NeMo](https://github.com/NVIDIA/NeMo) (Apache-2.0) for Parakeet and Canary,
  OpenAI's [Whisper](https://github.com/openai/whisper) (MIT) for Whisper, with its rules for silences, for repeated text
  and its list of languages.
- **The formats of the files**, GGUF and the `.bin` of [whisper.cpp](https://github.com/ggml-org/whisper.cpp), and the
  way their numbers are packed: [ggml](https://github.com/ggml-org/ggml), MIT.
- **The way large tables are multiplied on a Mac's graphics card** (`ears/kernels.blood`): each thread reads its own
  values of an 8 by 8 block straight into the register that holds it. The idea, and which thread holds which values, come
  from the kernels of [Vein](https://github.com/aidengeungeun/vein), by Aiden Kim, MIT. The text of the kernels is ours.
- **Writing many pieces of a recording at once on the graphics card**, cut where nobody speaks: the idea comes from
  [whisper.blood](https://github.com/Heman10x-NGU/whisper.blood) (MIT). None of its code is here.
- **Cohere's design**, in the code Cohere and Hugging Face published in
  [transformers](https://github.com/huggingface/transformers) (Apache-2.0).

ggml and whisper.cpp are Copyright (c) 2023-2026 The ggml authors, Whisper is Copyright (c) 2022 OpenAI, Vein is
Copyright (c) 2026 Aiden Kim, all under the MIT License, whose text is the one below.

## Blood

A built program holds parts of Blood's standard library, some of it taken from others: see the `THIRD-PARTY-NOTICES.md`
that comes with Blood.

```
MIT License

Copyright (c) 2026 Anomaly

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## The files of the models

They are **not** in this repository, nor in the program. They are read from where the person put them.

| What | From | Licence |
| --- | --- | --- |
| The recognizers (`*.tzf.gz`) and the language detector (`tinylid.bin.gz`) | [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR) | Apache-2.0 |
| The voice detector (`silero_vad.onnx.gz`) | [Silero VAD](https://github.com/snakers4/silero-vad), Silero Team, in the same place | MIT |
| Parakeet TDT 0.6B v2 and v3, Canary 1B v2 | NVIDIA, GGUF files by [handy-computer](https://huggingface.co/handy-computer) | CC BY 4.0 |
| Cohere Transcribe 2 Nano | Cohere, GGUF file by handy-computer | Apache-2.0 |
| Parakeet Ultra | Moondream, GGUF file by handy-computer | CC BY 4.0 |
| Whisper | OpenAI, GGUF files by handy-computer | MIT for large-v3-turbo, Apache-2.0 for the others, as their pages say |

Their authors say that the recognizers learned mostly from [YODAS v3](https://huggingface.co/datasets/espnet/yodas3) (CC BY 3.0),
and that the language detector holds the encoder of Whisper tiny (OpenAI). Read the page of a model before you ship it.

blood-stt is not made by Telegram, nor approved by it.
