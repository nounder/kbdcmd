# Meeting Transcript quality replay

Use the developer replay command to compare Meeting Transcript changes on the same pair of audio tracks and reference transcripts. The run uses the production audio buffer, echo cleanup, Parakeet decoding, transcript echo filtering, and optional LS-EEND labeling. It runs locally on file inputs with downloaded, verified models and emits a JSON report to stdout.

## Run the synthetic baseline

Run these commands from the repository root. Parakeet INT8 must already be downloaded. The fixture generator uses the macOS Samantha, Daniel and Zosia voices. Use the same generated WAV files when comparing runs, since installed voices can change across macOS versions.

```sh
python3 scripts/generate-meeting-replay-fixtures.py /tmp/kbdcmd-meeting-fixtures
swift run -c release kbdcmd-meeting-replay /tmp/kbdcmd-meeting-fixtures/manifest.json > /tmp/kbdcmd-standard.json
swift run -c release kbdcmd-meeting-replay /tmp/kbdcmd-meeting-fixtures/manifest.json --neural-echo > /tmp/kbdcmd-neural.json
```

The neural run requires a downloaded LocalVQE model. Add `--speaker-labels` to exercise the installed LS-EEND AMI model, or `--precision int4` to test the installed INT4 encoder. Repeat `--case <id>` to select cases by their manifest IDs. The runner compares standard compute placements and uses default text normalization without custom vocabulary. Diagnostics and progress go to stderr. The report on stdout includes decoded speech, model revisions, and the settings used for the replay.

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

## Initial baseline

The first run used the `macos-synthetic-v1` corpus generated on macOS 27.2.1, the pinned Parakeet INT8 encoder, and automatic echo delay. Both runs processed the same six cases and 102 seconds of audio.

| Metric | Standard cleanup | LocalVQE |
| --- | ---: | ---: |
| False **You** words in 21 seconds of playback-only audio | 30 | 0 |
| Correctly timed short-reply words during double-talk | 1 of 3 | 3 of 3 |
| Correctly timed local words during all double-talk | 6 of 8 | 8 of 8 |
| Mic word error rate in the Polish–English case | 30.8% | 0% |

These are synthetic-clip results. Measure actual playback, room acoustics, and quiet replies on the intended Mac before using them to choose a default. In the capture-events case, both runs drained at the 4.4 s pause and counted 6,400 dropped playback samples.
