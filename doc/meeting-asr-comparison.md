# Meeting recognizer comparison

The developer comparator reads the same manifest and uses the same scorer as [Meeting Transcript quality replay](meeting-replay.md). Apple SpeechTranscriber and whisper.cpp decode each source file independently. The Kbdcmd replay includes its normal echo cleanup and uses live-size recognition windows. Compare playback and clean microphone-only cases for recognition quality. Treat the raw-mic overlap and false **You** counts as end-to-end comparisons with different echo processing.

## Reproduce

Build the standalone comparator with the macOS 26 SDK or later, then pass the same manifest and case IDs to each recognizer. Use version 1 manifests with uninterrupted audio files. Apple requires macOS 26 or later and installed assets for the requested locale. The Whisper command takes an existing local CLI and model. The comparator runs locally and emits JSON with the recognizer, locale or language request, timed segments, per-track wall time, and scorer output. [Apple SpeechAnalyzer file input](https://developer.apple.com/documentation/speech/speechanalyzer/start%28inputaudiofile%3Afinishafterfile%3A%29), [Apple model availability](https://developer.apple.com/documentation/speech/assetinventory), [whisper.cpp build and usage](https://github.com/ggml-org/whisper.cpp/tree/v1.9.6)

```sh
xcrun swiftc -O -parse-as-library \
  scripts/MeetingASRComparison.swift Sources/Core/Dictation/MeetingReplayScoring.swift \
  -o /tmp/kbdcmd-meeting-asr-comparison

manifest=/tmp/kbdcmd-meeting-fixtures/manifest.json
whisper_cli=/path/to/whisper-cli
whisper_model=/path/to/ggml-base-q5_1.bin
swift run -c release kbdcmd-meeting-replay "$manifest" > /tmp/meeting-parakeet.json
/tmp/kbdcmd-meeting-asr-comparison apple en_US "$manifest" \
  silence playback-only microphone-only quiet-double-talk > /tmp/meeting-apple.json
/tmp/kbdcmd-meeting-asr-comparison whisper "$whisper_cli" "$whisper_model" auto "$manifest" \
  silence playback-only microphone-only quiet-double-talk polish-english > /tmp/meeting-whisper.json
```

Generate that manifest with the replay guide, or select the same unchanged input files from a previous replay. For the trial below, whisper.cpp v1.9.6 used the multilingual `ggml-base-q5_1.bin` artifact (59.7 MB, SHA-256 `422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898`) with language detection for each input track. Apple used the existing English asset on the test Mac. The system API reported no Polish equivalent on that Mac. [Whisper release](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.6), [Pinned model artifact](https://huggingface.co/ggerganov/whisper.cpp/blob/f281eb4/ggml-base-q5_1.bin), [Apple supported locales API](https://developer.apple.com/documentation/speech/speechtranscriber/supportedlocales)

## Same-file results

Executed on macOS 27.2.1 using the preceding meeting replay baseline, including the first 180 seconds of the AMI ES2004a headset mix. Counts are word errors over reference words unless labeled otherwise. [AMI audio and annotations, CC BY 4.0](https://groups.inf.ed.ac.uk/ami/download/)

| Case and measure | Kbdcmd Parakeet INT8 | Apple en_US | Whisper base Q5_1 |
| --- | ---: | ---: | ---: |
| Silence, false **You** words | 0 | 0 | 0 |
| Playback only, playback track | 0/46 | 0/46 | 0/46 |
| Playback only, false **You** words | 7 | 46 | 46 |
| Clean microphone only | 0/20 | 0/20 | 0/20 |
| Quiet double-talk, reference mic words recognized during overlap | 6/8 | 4/8 | 4/8 |
| Low inverted playback, playback track | 3/32 | 1/32 | 0/32 |
| Low inverted playback, false **You** words | 0 | 32 | 32 |
| Polish–English, playback track | 0/29 | — | 2/29 |
| Clean bilingual overlap, playback track | 9/36 | — | 6/36 |
| Clean bilingual overlap, mic track | 0/31 | — | 7/31 |
| AMI ES2004a headset mix, playback track | 49/305 | 60/305 | 93/305 |

Apple and Whisper performed competitively on several isolated English inputs. Kbdcmd retained more mic speech in the overlap case and had fewer errors on the AMI excerpt. The Whisper trial recovered more remote words in one clean bilingual clip and lost local words in the same clip. The echo results reflect the value of cleanup before recognition. This replay supports keeping Parakeet as the app's primary recognizer while evaluating targeted refinement of its output.

The comparator reports per-file elapsed time, including recognizer setup for that file. Kbdcmd reports inference accumulated across live-size replay windows, including applicable audio processing. Use those times as workflow diagnostics on this machine.
