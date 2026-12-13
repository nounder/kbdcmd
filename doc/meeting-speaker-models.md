# Speaker labels for Live Transcribe

**Label speakers** uses [pyannote Community-1 converted to Core ML by Fluid Inference](https://huggingface.co/FluidInference/speaker-diarization-coreml). Kbdcmd downloads 21.60 MB on demand, verifies each file and runs the models locally. All four speech recognizers use the same speaker tracker. It sees only playback from the selected app. Microphone speech keeps the **You** label.

## Live and saved labels

- Every two seconds, [Kbdcmd analyzes](../Sources/Core/Dictation/CommunitySpeakerModels.swift) up to ten seconds of recent playback. It separates solo speech from detected overlaps and extracts an embedding for each stretch of solo speech. A long pause can separate different people even when they share the same local speaker slot.
- [The live tracker](../Sources/Core/Dictation/MeetingSpeakerDiarizer.swift) compares embeddings with the current meeting's voice profiles using cosine similarity and a PLDA likelihood score. It can reuse a number across local slots when their voices match closely and they never overlap. A second of solo speech is required to establish a new profile. Shorter replies can match existing profiles. These rules replace the whole-recording clustering step in the upstream batch pipeline.
- [Transcript revisions](../Sources/Core/Dictation/MeetingTranscriptRevision.swift) let text appear before the latest labels settle. At most four recent chunks wait for evidence, and each word has a three-second deadline on the recording clock. Stop processes the remaining audio and resolves pending labels before saving. Only the transcript, timings and labels go into the archive. Voice profiles expire with the session.

## Why a word can get its own row

1. The [speaker timeline](../Sources/Core/Dictation/MeetingSpeakerDiarizer.swift) uses 20 ms frames. Kbdcmd normally requires a single voice across at least 60% of a word. When the recognizer starts a word early, nearby consistent speech can supply the label. When it stretches a word across a pause, continuous speech at the word's onset can supply the label. A competing voice or detected overlap within the word vetoes either correction.
2. The [line builder](../Sources/Core/Dictation/MeetingTranscriptLine.swift) starts a new row when either the speaker number or the assignment status changes. One unresolved word between two words from Speaker 1 can therefore produce three rows. The generic [Speaker label](../Sources/Core/Dictation/MeetingTranscriptLine.swift) carries no evidence of a new voice.
3. [Each recognition chunk is rendered separately](../Sources/Core/Dictation/ParakeetTranscriber.swift). The [merge step](../Sources/Core/Dictation/MeetingTranscriptLine.swift) requires matching sources, speaker IDs, chunk IDs and statuses within the submitted lines. Even perfect identification can leave consecutive rows with the same speaker.

Word timestamps describe the recognizer's timing estimate. Two touching or overlapping word spans alone cannot establish that the voices match or that people talked over each other.

## Live replay results

The same Parakeet TDT v3 INT8 recognizer produced identical text and timestamps for all 5,060 playback words on these 23 recordings. Both runs used the release replay tool on an Apple M1 Pro with the default compute policy, speaker labels on and refinement off. The baseline uses LS-EEND AMI and the previous word assignment rules. The new run includes both the model change and Kbdcmd’s new assignment rules.

| Audio | One-speaker words | Correct before | Correct now | Wrong before → now | No number before → now | Short unnumbered rows before → now |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [Four VoxConverse excerpts](meeting-browser-speaker-benchmark.md), 5 min | 638 | 442 | 603 | 119 → 24 | 77 → 11 | 24 → 8 |
| 18 additional VoxConverse excerpts, 27 min | 3,921 | 3,374 | 3,789 | 347 → 70 | 200 → 62 | 85 → 39 |
| [AMI ES2004a headset mix](meeting-replay.md), first 3 min | 265 | 254 | 256 | 0 → 3 | 11 → 6 | 10 → 3 |
| **Total** | **4,824** | **4,070 (84.4%)** | **4,648 (96.4%)** | **466 → 97** | **288 → 79** | **119 → 50** |

The [scorer](../scripts/meeting-speaker-benchmark.py) maps visible speaker numbers to reference speakers one-to-one per recording at 100 ms intervals. It then scores the visible label at each recognized word’s midpoint when exactly one person was annotated there. The last column counts all generic playback rows of one or two words. These development recordings helped tune the tracker. Results measure attribution on this sample and do not estimate transcription accuracy or general diarization error.

**Processing time.** On the same M1 Pro, the optimized CPU-only tracker processed the four browser excerpts and the AMI excerpt in 12.44 seconds of computation for eight minutes of audio. The 240 two-second updates took 37 ms at the median, 97 ms at the 95th percentile and 153 ms at most. This isolated run excluded model loading, file decoding, speech recognition and echo cleanup. Live labels still need time to accumulate speech.

**Remaining errors.** On AMI, three previously unnumbered or correctly labeled words now have the wrong speaker. Of 59 word midpoints in annotated overlap, 35 received a single number, up from 16. Of 177 midpoints in annotated silence, 147 received a number, up from 81. A word timestamp can extend into a pause. Neither group has a unique reference speaker at the midpoint. The live tracker can also miss brief interjections and voices the segmenter merges into one slot.

To reproduce the first row, prepare the [four browser excerpts](meeting-browser-speaker-benchmark.md#reproduce) and run the replay and scorer with `--speaker-labels` and `--replay`. For the second row, use the first 90 seconds of each remaining clip from the same audio shard. The replay used the speaker intervals in that shard. The preparation tool also accepts the original RTTM files with repeated `--clip ID=90` options.

```text
otmpf myjoe jrfaz kgjaa mxduo uqxlg sxqvt gmmwm mxdpo
xmyyy zqidv zzyyo ytmef svxzm vdlvr ylgug zzsba cqfmj
```

For AMI use the transcriber start and end times in the four `ES2004a.*.segments.xml` files, clipped at 180 seconds.

## Compatibility with speech recognition and echo cleanup

We replayed the [generated audio](meeting-replay.md#run-the-synthetic-baseline) with `--neural-echo --speaker-labels` for each recognizer. All four kept the same speaker number for all 46 words in `playback-only` and returned no text for `silence`.

In `polish-english`, Zosia and Samantha alternate on the app track, with two microphone replies. All four recognizers produced **Speaker 1 → Speaker 2 → Speaker 1 → Speaker 2** for the app track and **You** for both microphone replies. After Stop, every recognized playback word had a speaker number. This checks speaker attribution only. Apple Speech Analyzer used English (US) and returned 33 words on the bilingual app track. Parakeet TDT v3, Parakeet Ultra and Cohere Transcribe 2 Nano each returned 29.

## Earlier model comparison

These are decimal MB of selected model files. They exclude the executable, runtime memory and caches. Shipping one model on demand keeps its weights out of the app bundle, as [Kbdcmd does today](../Sources/Core/Dictation/MeetingOptionalModels.swift). Any increase in executable size needs a separate release build measurement.

| Candidate | Download | What it would take |
| --- | ---: | --- |
| [LS-EEND AMI, previous](https://huggingface.co/FluidInference/ls-eend-coreml) | 44.67 MB | Four live speaker slots, 500 ms steps and 900 ms of lookahead. [MIT](https://huggingface.co/FluidInference/ls-eend-coreml) |
| [Community-1 converted by Fluid Inference](https://huggingface.co/FluidInference/speaker-diarization-coreml) | 21.60 MB | Batch processing with [segmentation, filter bank, embeddings, PLDA and clustering](https://github.com/FluidInference/FluidAudio/blob/a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb/Documentation/Diarization/GettingStarted.md). The [CC BY 4.0 notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/7eab74f3463c736418d0eb10296261ae581146c9/NOTICE.md) specifies the covered files and attribution. |
| [Argmax SpeakerKit pyannote export](https://huggingface.co/argmaxinc/speakerkit-coreml) | 11.24 MB | Smaller batch candidate. The [macOS 15 defaults](https://github.com/argmaxinc/argmax-oss-swift/blob/10a0d01ba42b20c9438864a46a6b2fcb9c921bf7/Sources/SpeakerKit/Pyannote/PyannoteConfig.swift#L10-L33) combine quantized v3 segmentation and embedding with v4 PLDA. CC BY 4.0 models. The [Swift target](https://github.com/argmaxinc/argmax-oss-swift/blob/10a0d01ba42b20c9438864a46a6b2fcb9c921bf7/Package.swift#L79-L85) also pulls in ArgmaxCore and WhisperKit. |
| [LS-EEND DIHARD III](https://huggingface.co/FluidInference/ls-eend-coreml) | 44.71 MB | Ten live slots. Recovered some additional voices but scored below AMI overall on the [four browser excerpts](meeting-browser-speaker-benchmark.md). |
| [Nemotron 3 diarization, low latency](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml) | 199.12 MB | Streaming, OpenMDW-1.1. On [five minutes of browser audio](meeting-browser-speaker-benchmark.md), the raw diarizer labeled 2,359 of 2,441 single-speaker points correctly against LS-EEND AMI's 1,641. It took 22.35 seconds versus 1.51 seconds on the M1 Pro, excluding loading. LS-EEND scored better on an earlier AMI meeting trial. |

Community-1 replaces LS-EEND AMI and saves about 23 MB of model downloads. Existing LS-EEND files on disk are separate from the new cache. Neither Core ML export requires downloading the original PyTorch weights too. [Upstream Community-1](https://huggingface.co/pyannote/speaker-diarization-community-1) is licensed under CC BY 4.0 and requires accepting access conditions and an initial Hugging Face token. Both converted repositories above are public.

## Earlier analysis of short phrases

The original analysis rescored the [VoxConverse browser replays](meeting-browser-speaker-benchmark.md) at the same Parakeet word timestamps for each raw speaker model. Of 89 playback rows, 24 had no number and contained only one or two words. Of the 31 words in those rows, the annotations put 19 midpoints within a single voice, 10 in silence and two in overlapping speech.

| Raw model | Correct on the 19 single-voice midpoints | Wrong | No unique voice | Correct across all 639 single-voice midpoints |
| --- | ---: | ---: | ---: | ---: |
| LS-EEND AMI | 7 | 1 | 11 | 424 |
| LS-EEND DIHARD III | 11 | 0 | 8 | 419 |
| Nemotron 3 low | 18 | 0 | 1 | 628 |

To reproduce, use the [benchmark scorer](../scripts/meeting-speaker-benchmark.py#L91-L171) to match each model's speakers to the reference once per clip at 100 ms intervals. For each playback word in the saved replay, query both timelines at its midpoint and count correct, wrong and unassigned as in `tally`. For the short subset, keep rows without a `speakerID` and with one or two words. The subset deliberately selects cases where the LS-EEND implementation withheld a label, which favors alternatives. The last column includes all row lengths and label states.

These are four English excerpts. The scores describe raw speaker activity at estimated word times. They cannot predict how many lines the app would join. Even the raw LS-EEND AMI model had a correct voice at seven of those midpoints while the rendered words remained unnumbered. The [live assignment rules](../Sources/Core/Dictation/MeetingSpeakerDiarizer.swift) consider the whole word.

## Comparing batch and live results

[Segmentation](https://huggingface.co/pyannote/segmentation-3.0) detects local voices and overlap within short windows. Voice embeddings and [clustering across windows](https://github.com/argmaxinc/argmax-oss-swift/blob/10a0d01ba42b20c9438864a46a6b2fcb9c921bf7/Sources/SpeakerKit/Pyannote/PyannoteModelManager.swift#L132-L145) link the same person throughout a recording. The [official pipeline](https://huggingface.co/pyannote/speaker-diarization-community-1) can also produce an exclusive timeline for assigning each recognized word to one speaker. Keep overlap evidence for real interruptions.

There is a practical difference between implementations. [Upstream pyannote](https://github.com/pyannote/pyannote-audio/blob/8edacbbfe59c081a444ea86af2c3bf70ba4a8e1d/src/pyannote/audio/pipelines/speaker_diarization.py#L708-L721) reconstructs the exclusive timeline with at most one speaker per frame. The [FluidAudio option](https://github.com/FluidInference/FluidAudio/blob/a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb/Sources/FluidAudio/Diarizer/Offline/Core/OfflineDiarizerTypes.swift#L218-L230) trims the later segment during overlaps and can drop a short reply entirely. Evaluate the intended Mac implementation directly.

On the AMI headset mix, [pyannote reports 17.0% diarization error](https://huggingface.co/pyannote/speaker-diarization-community-1#benchmark). The [Core ML port](https://github.com/FluidInference/FluidAudio/blob/a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb/Documentation/Benchmarks.md#L744-L754) reports 20.3% with defaults and 18.3% with denser processing. These scores include overlap and count timing errors at boundaries. Kbdcmd's browser benchmark scores only single-speaker intervals. None measures sentence fragmentation. The [older streaming pipeline](https://github.com/FluidInference/FluidAudio/blob/a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb/Documentation/Benchmarks.md#L756-L831) uses different clustering and illustrates the risk of applying batch results to live audio.

## Limits

Preserve [formatted amounts](../Sources/Core/Dictation/MeetingTranscriptLine.swift) and the original word times when changing speaker assignments. A word can remain generic when the evidence is weak. Numbering every pause or merging across interruptions would hide that uncertainty. [Refine after Stop](../Readme.md#live-meeting-transcription) checks recognition boundaries separately. Existing [saved transcripts](../Sources/Core/Dictation/MeetingTranscriptArchive.swift) have no recording to relabel.

## Download accounting

- [Fluid Inference file sizes](https://huggingface.co/api/models/FluidInference/speaker-diarization-coreml/revision/7eab74f3463c736418d0eb10296261ae581146c9?blobs=true) total 21,599,417 bytes for the [offline loader's required files](https://github.com/FluidInference/FluidAudio/blob/a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb/Sources/FluidAudio/ModelNames.swift#L615-L639). Count `Segmentation`, `FBank`, `Embedding`, `PldaRho` and `plda-parameters.json` once.
- [Argmax file sizes](https://huggingface.co/api/models/argmaxinc/speakerkit-coreml/revision/556fc52a13327837688f02289457cded017802e9?blobs=true) total 11,242,906 bytes for the W8A16 segmenter, preprocessor and embedder plus the W32A32 PLDA projector.
- The [LS-EEND](https://huggingface.co/api/models/FluidInference/ls-eend-coreml/revision/28ce1b1f8ef186729df63b3886fbaae7bc10c4a1?blobs=true) and [Nemotron](https://huggingface.co/api/models/FluidInference/nemotron-3-diarization-coreml/revision/25a90f97f254428d4b30374b76af9c74fdee8327?blobs=true) totals use the [replay's file lists](meeting-browser-speaker-benchmark.md), including Nemotron's silence vector.
