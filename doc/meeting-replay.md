# Meeting Transcript quality replay

Use the developer replay command to compare Meeting Transcript changes on the same pair of audio tracks and reference transcripts. The run uses the production audio buffer, echo cleanup, the selected speech recognizer, transcript echo filtering, and optional pyannote Community-1 labeling. It runs locally on file inputs with locally installed models and emits a JSON report to stdout.

## Run the synthetic baseline

Run these commands from the repository root. Parakeet INT8 must already be downloaded. The fixture generator uses the macOS Samantha, Daniel and Zosia voices. Use the same generated WAV files when comparing runs, since installed voices can change across macOS versions.

```sh
python3 scripts/generate-meeting-replay-fixtures.py /tmp/kbdcmd-meeting-fixtures
swift run -c release kbdcmd-meeting-replay /tmp/kbdcmd-meeting-fixtures/manifest.json > /tmp/kbdcmd-standard.json
swift run -c release kbdcmd-meeting-replay /tmp/kbdcmd-meeting-fixtures/manifest.json --neural-echo > /tmp/kbdcmd-neural.json
```

On Apple silicon with Cohere Transcribe 2 Nano installed, the same fixtures can exercise its Core ML recognizer. This opt-in test runs dictation and a different live recording together, checks word timings and verifies that the models unload. It uses no microphone or network access.

```sh
KBDCMD_SPEECH_FIXTURES=/tmp/kbdcmd-meeting-fixtures swift run kbdcmd-tests
```

With Parakeet TDT v3 INT8 and pyannote Community-1 installed, set `KBDCMD_SPEAKER_FIXTURES` to the same directory. This checks live labels, final labels and the two alternating voices in the Polish and English replay. The recorded microphone track should always keep its **You** label.

```sh
KBDCMD_SPEAKER_FIXTURES=/tmp/kbdcmd-meeting-fixtures swift run kbdcmd-tests --filter 'MeetingOptionalModelLifecycleTests|MeetingSpeakerDiarizerTests'
```

With LocalVQE, Community-1, Parakeet TDT v3 INT8 and Cohere Transcribe 2 Nano installed, run the combined tests. These also check that the final words of the bilingual reply retain their speaker when playback ends in digital silence.

```sh
KBDCMD_SPEAKER_FIXTURES=/tmp/kbdcmd-meeting-fixtures \
KBDCMD_SPEECH_FIXTURES=/tmp/kbdcmd-meeting-fixtures swift run kbdcmd-tests
```

To compare recognizers, replay the same files with `--speech-model`. The default is `parakeet-tdt-0.6b-v3`. The other choices are `parakeet-ultra`, `cohere-transcribe-2-nano`, and `apple-speech-analyzer`. Download the models or Apple speech language in **Settings → Speech models** first. Replay reports include the selected model and, for Apple, the resolved language. Running a replay leaves the app's two selections unchanged.

```sh
manifest=/tmp/kbdcmd-meeting-fixtures/manifest.json
swift run -c release kbdcmd-meeting-replay "$manifest" --speech-model parakeet-ultra > /tmp/kbdcmd-ultra.json
swift run -c release kbdcmd-meeting-replay "$manifest" --speech-model cohere-transcribe-2-nano > /tmp/kbdcmd-nano.json
swift run -c release kbdcmd-meeting-replay "$manifest" --speech-model apple-speech-analyzer --apple-language en_US > /tmp/kbdcmd-apple.json
```

The neural run requires a downloaded LocalVQE model. Add `--speaker-labels` to exercise the installed pyannote Community-1 model, or `--precision int4` to test the installed Parakeet TDT v3 INT4 encoder. Repeat `--case <id>` to select cases by their manifest IDs. The runner compares standard compute placements and uses default text normalization without custom vocabulary. Diagnostics and progress go to stderr. The report on stdout includes decoded speech, model revisions, and the settings used for the replay.

To compare the acoustic evidence and chunk context independently, use the same manifest and echo filter for each run.

```sh
manifest=/tmp/kbdcmd-meeting-fixtures/manifest.json
swift run -c release kbdcmd-meeting-replay "$manifest" --no-acoustic-echo-evidence --no-chunk-context > /tmp/kbdcmd-before.json
swift run -c release kbdcmd-meeting-replay "$manifest" --no-chunk-context > /tmp/kbdcmd-acoustic-only.json
swift run -c release kbdcmd-meeting-replay "$manifest" --no-acoustic-echo-evidence > /tmp/kbdcmd-context-only.json
swift run -c release kbdcmd-meeting-replay "$manifest" > /tmp/kbdcmd-combined.json
```

The acoustic check uses aligned playback and microphone samples after standard cleanup. It can remove residual echo with mismatched wording and preserve a reply when there is independent speech at the word's time. LocalVQE uses its own acoustic cleanup when it succeeds. Chunk context uses up to 1.28 seconds of surrounding audio on each side of an active speech cut. It keeps words associated with the chunk that owns their time and reconciles copies that straddle the cut.

The generated cases exercise silence, speaker playback with the user silent, microphone-only speech, quiet speech and real repetitions during simultaneous talk, and English–Polish speech. A capture-events case exercises a pause boundary and a packet gap. The generator provides repeatable audio for troubleshooting. A decision about a default filter also needs held-out audio from actual setups, including the intended mic and speaker combination.

## Add a recorded case

Use aligned **16 kHz, mono, PCM WAV** tracks from one sample timeline. The playback file is the digital reference from the selected app. The mic file contains what the microphone received, including room echo. Trim or pad the two files to the same length and keep time zero aligned. A missing track can be omitted. For a playback-only echo test, include the mic file and omit only the mic reference. Use recordings you have permission to evaluate, and keep private audio and reports outside the repository.

```json
{
  "schemaVersion": 1,
  "annotationVersion": "studio-display-round-1",
  "cases": [
    {
      "id": "playback-only",
      "playback": "playback.wav",
      "microphone": "microphone.wav",
      "reference": [
        { "source": "call", "start": 0.8, "end": 2.4, "text": "The meeting starts now." }
      ],
      "tags": ["playback-only"],
      "route": "Studio Display Microphone and speakers, Brave",
      "rights": "Consented evaluation recording"
    }
  ]
}
```

Paths resolve relative to the manifest. Use `call` and `microphone` for the two reference sources. `start` and `end` are seconds on the active-audio timeline. Include every audible word actually spoken on each source, including short replies. Annotate only independent speech on the mic track. Use an empty reference for pure silence.

Optional fields include `pauses`, an array of active-audio times at which to drain and resume, and `gaps`, an array of `{ "source": "call", "start": 3.2, "end": 3.5 }` ranges where packets should be dropped. A gap is kept on the timeline. A pause splits capture at a boundary without adding idle time. To replay a known delay calibration, set `preferredEchoDelaySamples` in 16 kHz samples. Omit it for automatic delay estimation. Record the route and annotation version, and use distinct recordings for tuning and final comparisons.

## Read the report

- **False You.** On cases with zero reference mic words, the report counts words attributed to `microphone` and divides by the recording duration in minutes. This catches invented words during silence as well as leaked playback speech. A zero denominator for WER is represented by an absent rate. The insertion count is still available.
- **Recognition.** Word error rate fixes the `call` and `microphone` sources and counts substitutions, insertions, and deletions. The scorer compares case-insensitive Unicode words, keeping diacritics. The scorer ignores punctuation apart from apostrophes inside words and evaluates numbers as written. Reference spelling should follow the intended spoken text consistently across variants.
- **Quiet overlap and seams.** The report also shows word recall for annotated mic replies that overlap remote speech, a short-reply subset, and reference spans crossing commit boundaries. These slices credit an exact word match when the reference and decoded turn intervals overlap or the gap between them is at most 0.5 seconds. Overall WER uses a time-unconstrained alignment. Use the full case and the slices together.
- **Replay diagnostics.** Turn timings, packet coverage, dropped samples, preview and commit counts, and inference time help locate discrepancies. The deterministic schedule runs faster or slower than real time depending on inference speed. `firstTextSeconds` is an audio timestamp and `inferenceSeconds` is measured wall time. Evaluate device latency and live app responsiveness in a live session. Inspect the optional speaker labels in the reported turns.

Use the same manifest and input files for both reports. Compare each case independently before summarizing a corpus. Prefer fewer false **You** words with comparable recall on genuine short replies.

Capture coverage distinguishes received silence from leading, interior, and trailing packet loss on each source. **Test echo setup** requires usable microphone audio for all three phases and permits playback packets to stop after the final pause. **Refine after Stop** uses a track only through the committed samples covered by capture.

## Initial baseline

The first run used the `macos-synthetic-v1` corpus generated on macOS 27.2.1, the pinned Parakeet INT8 encoder, and automatic echo delay. Both runs processed the same six cases and 102 seconds of audio.

| Metric | Standard cleanup | LocalVQE |
| --- | ---: | ---: |
| False **You** words in 21 seconds of playback-only audio | 30 | 0 |
| Correctly timed short-reply words during double-talk | 1 of 3 | 3 of 3 |
| Correctly timed local words during all double-talk | 6 of 8 | 8 of 8 |
| Mic word error rate in the Polish–English case | 30.8% | 0% |

These are synthetic-clip results. Measure actual playback, room acoustics, and quiet replies on the intended Mac before using them to choose a default. In the capture-events case, both runs drained at the 4.4 s pause and counted 6,400 dropped playback samples.

## Acoustic evidence and chunk context replay

Replayed the six baseline cases and three additional synthetic cases for low-level inverted echo, genuine overlapping repetitions, and a continuous bilingual seam. With standard cleanup, the new path reduced false **You** words in the playback-only clip from 30 to 7, kept 6 of 8 overlapping mic words in quiet double-talk, and kept both genuine repetitions in the separate repeat clip. The capture-events case still had zero mic word errors.

At the continuous bilingual seam, the new path transcribed “the original spreadsheet” once. The previous standard decoder inserted “array” at that seam. The new path reduced mic errors in that case from 1 to 0 with standard cleanup and from 5 to 0 with LocalVQE. LocalVQE retained all 8 overlapping mic words in quiet double-talk. The context trade-off was one additional remote word error in each of the low-level inverted echo and repetition clips. These are replay results on synthetic audio. Test the actual audio routes before generalizing the gains.

A follow-up uses the previous chunk’s lookahead to check for a dropped phrase at the start of the next chunk. The committed pass adds the missing words when a separate decode agrees on their text and timing. It also checks the surrounding words before removing a duplicate whose timestamp drifted past the join. Over the same nine clips with standard cleanup, remote errors were 12 with acoustic-only cleanup, 13 with the earlier context logic, and 9 with the follow-up. Mic errors were 16, 15, and 15. The follow-up recovered “the new door,” removed the extra “to,” kept both genuine “Take your time” replies, and preserved the bilingual improvement. It needed one extra decode at commit across the nine clips.

## Deferred speaker-label replay

With `--speaker-labels`, the report includes absolute sample indices for each word and `speakerCoverage` counts at commit and at Stop. Unresolved labels can update in place as pyannote processes more playback. Stop applies the remaining revisions before the report or archive is written.

For the [current model and results](meeting-speaker-models.md), see the Community-1 comparison.

### Earlier LS-EEND baseline

The same Parakeet INT8 and LS-EEND AMI revisions processed nine synthetic cases and the first 180 seconds of the AMI ES2004a headset mix. On that excerpt, numbered labels covered 211 of 283 displayed words before the change and 262 of 283 after it. Using manual single-speaker annotations and matching anonymous speaker IDs one-to-one, correct 100 ms points rose from 695 of 1,155 (60.2%) to 894 of 1,155 (77.4%). In the last 1.4 seconds before each unchanged ASR cut, correct points rose from 106 of 214 (49.5%) to 167 of 214 (78.0%). [AMI audio and annotations, CC BY 4.0](https://groups.inf.ed.ac.uk/ami/download/)

All ten replays kept the same word-error counts. Some synthetic clips had fewer numbered words where evidence stayed ambiguous. These figures measure attribution in the rendered transcript on one AMI excerpt. Broader claims about accuracy need additional meetings and overlap-aware scoring.

The [browser speaker benchmark](meeting-browser-speaker-benchmark.md) compares displayed labels and model output against per-speaker annotations from four VoxConverse playback excerpts.

## Refinement after Stop

Run the same manifest with and without `--refine-after-stop`. The refined report includes the pass duration and whether the transcript changed. Replay uses the app's same bounded pass after speaker labels settle. It revisits spoken joins with longer audio windows and requires agreement on the correction and surrounding timed words.

```sh
manifest=/tmp/kbdcmd-meeting-fixtures/manifest.json
swift run -c release kbdcmd-meeting-replay "$manifest" --speaker-labels > /tmp/meeting-live.json
swift run -c release kbdcmd-meeting-replay "$manifest" --speaker-labels --refine-after-stop > /tmp/meeting-refined.json
```

In the app, enable **Refine after Stop** before **Start**. Temporary PCM for the first hour of recorded audio stays local and remains available in longer meetings. The pass reads available audio from one capture span at a time. The archive stores the final text and timings. If you cancel the pass or temporary audio becomes unavailable, **Stop** saves the live transcript.

On the ten-clip holdout used for the speaker-label replay, refinement corrected one duplicated “to” at the 8.07-second join in the overlapping-replies clip. The other nine transcripts stayed the same, including the AMI excerpt. The edited clip retained both genuine repeated replies.

The [recognizer comparison](meeting-asr-comparison.md) covers separate Apple SpeechTranscriber and whisper.cpp runs on the same holdout audio.
