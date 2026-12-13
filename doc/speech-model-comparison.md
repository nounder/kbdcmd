# Speech recognition in English and Polish

Choose **Parakeet Ultra** for fast English and Polish dictation. It scored highest for dictation in both languages and took about 0.1 seconds to decode a typical recording. It also led both Polish live tests by a narrow margin.

Choose **Cohere Transcribe 2 Nano** for English meetings if accuracy matters most. It made the fewest errors on both English live tests. Ultra processed the English replay about three times faster. Kbdcmd lets you make these choices independently under **Settings → Speech models**.

## Matched read speech

Each model heard the same 100 [FLEURS](https://huggingface.co/datasets/google/fleurs) recordings per supported language, first individually and then in longer streams. Scores are out of 10. Parentheses show word errors. Apple Speech Analyzer did not offer Polish on the test Mac.

| Model | Dictation EN | Dictation PL | Live EN | Live PL |
| --- | ---: | ---: | ---: | ---: |
| Parakeet Ultra | 9.57 (80) | 9.36 (103) | 9.40 (113) | 9.31 (112) |
| Cohere Transcribe 2 Nano | 9.55 (85) | 9.35 (105) | 9.53 (88) | 9.30 (114) |
| Parakeet TDT v3 | 9.53 (87) | 9.22 (127) | 9.00 (186) | 9.06 (152) |
| Apple Speech Analyzer | 9.30 (130) | — | 9.26 (138) | — |

On English dictation, Ultra and Cohere tied on 72 of 100 recordings and each won 14. For Polish, they differed by only two errors across 1,618 words in each mode. In English live replay, Cohere did better on six of ten streams, with 25 fewer errors overall. Small score differences may disappear with a different set of voices or topics.

## Speed

Dictation times are medians after loading the recognizer. The median recording lasted 8.9 seconds in English and 8.3 seconds in Polish. Live figures show how many seconds of audio the replay processed per second of inference. These are measurements from one Mac. Other work on the Mac temporarily slowed some passes, particularly the Polish Cohere replay.

| Model | Dictation EN | Dictation PL | Live EN | Live PL |
| --- | ---: | ---: | ---: | ---: |
| Parakeet Ultra | 87 ms | 102 ms | 9.26× | 7.85× |
| Cohere Transcribe 2 Nano | 275 ms | 355 ms | 3.04× | 1.84× |
| Parakeet TDT v3 | 89 ms | 98 ms | 9.35× | 7.36× |
| Apple Speech Analyzer | 232 ms | — | 3.91× | — |

## Conversation and longer speech

Two longer recordings went through the same live pipeline. Each cell shows the score and word errors. Compare models within each column. The recordings differ in subject matter, speaker overlap and reference conventions.

- **English** used the first 180 seconds of the [AMI ES2004a headset mix](https://groups.inf.ed.ac.uk/ami/corpus/) (CC BY 4.0), with the same time-ordered reference as the [previous meeting comparison](meeting-asr-comparison.md). The scorer splits “user-friendly” into two words, giving 306 scored words from 305 annotations. Overlapping voices and short acknowledgements make a single sequence of reference words an imperfect measure.
- **Polish** used the first 20 gold transcripts and recordings in the [Polish VoxPopuli test split](https://huggingface.co/datasets/facebook/voxpopuli) (revision `42f01879c780b4a2e90ec0b4f616c2ece526e4f1`, file `pl/test-00000-of-00001.parquet`). These contain 197.63 seconds of European Parliament speech from 16 speakers. The recordings were concatenated in dataset order at 16 kHz, with the original levels and no added silence. The reference joins their `normalized_text` fields.

| Model | English meeting | Polish debate |
| --- | ---: | ---: |
| Parakeet Ultra | 8.17 (56/306) | 9.00 (38/381) |
| Cohere Transcribe 2 Nano | 8.79 (37/306) | 8.98 (39/381) |
| Parakeet TDT v3 | 8.43 (48/306) | 8.06 (74/381) |
| Apple Speech Analyzer | 7.94 (63/306) | — |

On the English meeting, Cohere made 19 fewer word errors than Ultra. On Polish parliamentary speech, they differed by one error. Each recording is a single example, so these checks have less coverage than the matched test.

## Silence and noise

The recognizers also received three clips of digital silence and three of white noise at −67 dBFS RMS, each set lasting 1.56, 2.4 and 3.8 seconds. All live replays stayed empty. In the direct dictation test, TDT v3 returned “Thank you.” on the shortest silent clip and Apple returned “Mhm.” on the longest noise clip. Both results also occurred in the previous build. The other two recognizers returned empty text on all six clips. These checks exercise decoding directly, outside the microphone capture controls. They have no reference words and do not enter the accuracy scores.

## Checks on the native Core ML implementation

- Cohere returned the same final text as the previous FluidAudio implementation for all 200 individual recordings and 20 longer FLEURS replays. The inputs and cached model revisions were identical across builds.
- Before the speaker-label update, all 433 Cohere word timings matched the previous implementation within 0.1 ms on 12 of those recordings per language. The current aligner excludes frames made entirely of digital silence when locating words. This can move a word out of a pause without changing the text. Neither check measures alignment accuracy against human annotations.
- Parakeet TDT v3 skipped some English phrases on the longer replays. Both Parakeet variants returned the same text as the previous build on the four affected streams.
- The [model integration tests](meeting-replay.md#run-the-synthetic-baseline) also exercise simultaneous dictation and meeting audio with Cohere. Separate replays check playback speaker labels and microphone attribution.

## Method

- The score is `max(0, 10 × (1 − WER))`. The [replay scorer](../Sources/Core/Dictation/MeetingReplayScoring.swift) adds substitutions, deletions and insertions for each file and divides the total by all reference words in that language. A score of 9.5 means five word errors per 100 reference words. Case and most punctuation are ignored. Polish diacritics count, as do differences such as writing “five” as “5”.
- Each language used 100 recordings from the [Google FLEURS test split](https://huggingface.co/datasets/google/fleurs) (CC BY 4.0). Both languages used the same 100 prompt IDs. The selection balanced the dataset’s male and female labels 50/50 in each language, kept recordings 2–12 seconds long, and used a fixed hash order. There were 1,869 reference words in English and 1,618 in Polish.
- **Dictation** measured the recognizer Kbdcmd uses for Fn dictation. Each file ran once through the warmed transcriber. The timings exclude file I/O, model loading, keyboard handling and pasting. A previous preview can make an actual Fn release faster. Custom vocabulary and Apple Intelligence cleanup were off.
- **Live Transcribe** replayed those recordings in ten groups of ten per language, trimming excess silence between utterances. Each group ran through the production [meeting replay](meeting-replay.md) in 20 ms packets, with preview updates every 750 ms. Scoring used the final text including chunk joins. Throughput divides audio duration by total inference time, including previews. A 2× result means one minute of audio needed 30 seconds of processing. Display latency also depends on when a preview becomes available.
- Live replays used the selected app's audio track alone. Microphone echo, speaker labels, optional postprocessing and mixed-language speech were outside these scores. The live and dictation columns reuse the same speech, so they are paired comparisons.
- This was a release build on an M1 Pro with 32 GB of memory, macOS 27.2.1 and Swift 6.4.2. The four downloadable recognizers used their pinned exports, including INT8 for Parakeet TDT v3. Apple Speech Analyzer used `en_US`. The system's on-device SpeechTranscriber reported no supported Polish locale. A dash means unavailable.

## Reproduce the matched comparison

Install the four speech models and the English (US) system speech asset under **Settings → Speech models**. Run the following from the repository root on Apple silicon. The downloads are public test data. Python, NumPy and SoundFile are only needed to prepare the fixtures.

```sh
work=.build/speech-comparison
mkdir -p "$work"
source_url=https://huggingface.co/datasets/google/fleurs/resolve/70bb2e84b976b7e960aa89f1c648e09c59f894dd/data
for lang in en_us pl_pl; do
  curl -fsSL "$source_url/$lang/test.tsv" -o "$work/$lang.tsv"
  curl -fsSL "$source_url/$lang/audio/test.tar.gz" -o "$work/$lang.tar.gz"
done
python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install numpy soundfile
"$work/venv/bin/python" scripts/prepare-speech-comparison.py "$work"
```

Build and run the standalone driver using the Swift 6.4 release build layout. It uses the app's Core module and does not change either model selection.

```sh
swift build -c release --product kbdcmd-app
xcrun swiftc -parse-as-library -O -target "$(uname -m)-apple-macosx15.0" \
  -I .build/release -I .build/release/include \
  -Xcc -fmodule-map-file="$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps/MeetingEchoDSP.modulemap" \
  .build/release/Core.o .build/release/MeetingEchoDSP.o \
  scripts/SpeechModelComparison.swift -o "$work/compare-speech"
for model in parakeet-ultra parakeet-tdt-0.6b-v3 cohere-transcribe-2-nano \
  apple-speech-analyzer; do
  "$work/compare-speech" "$work" "$model"
done
```
