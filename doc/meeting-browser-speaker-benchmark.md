# Browser-playback speaker benchmark

This page records the earlier LS-EEND baseline. See [the Community-1 replay](meeting-speaker-models.md#live-replay-results) for the current speaker tracker. Running the playback command below on the current code exercises Community-1.

This benchmark replays 300 seconds from four annotated VoxConverse test videos through Kbdcmd's meeting pipeline. The selected app's playback is the only input. The fixtures cover a dominant voice with short interruptions (`uedkc`), three voices in the same excerpt (`heolf`), frequent overlap with six solo speakers (`ralnu`), and seven solo speakers in one minute (`byapz`). Excerpts were picked using the published annotations before scoring the models. The raw comparison uses the same WAVs and the public Core ML exports for LS-EEND AMI, LS-EEND DIHARD III, and Nemotron 3 low streaming. [VoxConverse dataset and research license](https://mm.kaist.ac.kr/datasets/voxconverse/) · [Chung et al., Interspeech 2020](https://arxiv.org/abs/2007.01216)

## What the user saw

The Kbdcmd replay assigned every numbered word to **Speaker 1** in both `heolf` (129 words, three annotated voices) and `byapz` (103 words, seven voices). In `heolf`, 55 of those words were spoken by the two other voices in annotated single-speaker intervals. In `byapz`, that count was 61. The standalone AMI model also emitted a single speaker on both examples, before the transcript could assign display labels. The end-to-end replay used the integrated release build with the capture coverage and chunk-join fixes, `--speaker-labels`, default chunk context, acoustic echo evidence, and Parakeet INT8. The earlier `c710290` build reproduced the same collapse. [Playback replay](meeting-replay.md)

| Clip | Single-speaker points | Kbdcmd display | Raw AMI | Raw DIHARD III | Raw Nemotron 3 |
| --- | ---: | ---: | ---: | ---: | ---: |
| uedkc | 569 | 381 | 552 | 422 | 553 |
| heolf | 539 | 140 | 253 | 235 | 515 |
| ralnu | 859 | 396 | 683 | 700 | 834 |
| byapz | 474 | 96 | 153 | 248 | 457 |
| **Correct** | **2,441** | **1,013** | **1,641** | **1,605** | **2,359** |
| Assigned to the wrong speaker | | 272 | 521 | 491 | 9 |
| Unassigned | | 1,156 | 279 | 345 | 73 |

DIHARD III recovered two additional voices in `byapz` and the brief voice in `uedkc`, with 36 fewer correct points across the four excerpts. Nemotron 3 recovered all annotated solo speakers in these excerpts. On `heolf`, its correct points by speaker were **56/58**, **248/269**, and **211/212**. Raw AMI got **0/58**, **253/269**, and **0/212**. On the prior AMI meeting trial the models also showed a trade-off. Nemotron identified part of a speaker AMI had missed, while AMI assigned more points correctly overall. A model change needs an end-to-end replay of the actual live labeling path on both kinds of recordings. [AMI test corpus](https://groups.inf.ed.ac.uk/ami/download/) · [Pinned LS-EEND exports](https://huggingface.co/FluidInference/ls-eend-coreml/tree/28ce1b1f8ef186729df63b3886fbaae7bc10c4a1) · [Pinned Nemotron 3 exports](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml/tree/25a90f97f254428d4b30374b76af9c74fdee8327)

The processing measurements exclude model loading. Both LS-EEND variants used the 500 ms exports, CPU only, and the same 0.5 onset threshold. Nemotron used the low monolithic v2 model with CPU/GPU compute and its streaming defaults. Kbdcmd includes both recognition and speaker labeling. All reproductions ran on the same M1 Pro.

| Clip | Duration | Kbdcmd inference | Raw AMI | Raw DIHARD III | Raw Nemotron 3 |
| --- | ---: | ---: | ---: | ---: | ---: |
| uedkc | 60 s | 13.58 s | 0.30 s | 0.37 s | 4.38 s |
| heolf | 60 s | 10.39 s | 0.30 s | 0.37 s | 4.66 s |
| ralnu | 120 s | 14.61 s | 0.59 s | 0.75 s | 8.72 s |
| byapz | 60 s | 7.51 s | 0.32 s | 0.37 s | 4.59 s |

## Scoring

The scorer checks midpoints of non-overlapping 100 ms bins. It aligns anonymous predicted IDs to reference IDs one-to-one per clip, maximizing correct points with exactly one annotated speaker. A missing label, a generic **Speaker** line, or simultaneous predicted speakers count as unassigned on those points. A different numbered speaker counts as wrong. The JSON reports counts for every reference speaker, observed labels during silence or overlap, and, for Kbdcmd, the visible label at each recognized word midpoint. Overlap and silence stay outside the single-speaker denominator. The displayed-word timeline covers recognized word spans, so gaps between words lower coverage even when raw diarization detects speech there. These counts measure speaker attribution and coverage without a boundary collar.

The WAVs exercise browser-like content through deterministic playback replay. They bypass ScreenCaptureKit and have no microphone track. The four excerpts cover part of the test partition and reflect English-language browser-playback content. Evaluate actual browser capture and additional meetings before using them to choose a default for other recording types.

## Reproduce

Keep the audio, model files, and outputs in a scratch directory. The audio shard here is a mirror of the public test audio. The ground truth comes directly from the VoxConverse authors' RTTM files. `uv` and PyArrow are needed only to extract the WAVs. [Pinned audio shard](https://huggingface.co/datasets/diarizers-community/voxconverse/blob/3acfa1b45ca4b7419aee999d67d94c617f9c9d47/data/test-00000-of-00011.parquet) · [Pinned author annotations](https://github.com/joonson/voxconverse/tree/24bf60be297701cd7e4ef18550c6d390c1b87365/test)

```sh
work=$(mktemp -d)
audio=https://huggingface.co/datasets/diarizers-community/voxconverse/resolve/3acfa1b45ca4b7419aee999d67d94c617f9c9d47
curl -fLS "$audio/data/test-00000-of-00011.parquet" -o "$work/vox.parquet"
printf '%s  %s\n' 487d66b75a2edc808407a6aa3b344bdd492b326f6a5b78b580d250e203f0860f "$work/vox.parquet" |
  shasum -a 256 -c
git clone https://github.com/joonson/voxconverse.git "$work/rttm"
git -C "$work/rttm" checkout --detach 24bf60be297701cd7e4ef18550c6d390c1b87365
uv run --no-project --with pyarrow -- python scripts/meeting-speaker-benchmark.py prepare \
  "$work/vox.parquet" "$work/rttm/test" "$work/clips"
swift run -c release kbdcmd-meeting-replay "$work/clips/manifest.json" --speaker-labels > "$work/kbdcmd.json"
```

The raw benchmark uses a pinned FluidAudio source revision and compiled Core ML models. Fetch only the bundles used for this comparison. [Pinned FluidAudio source](https://github.com/FluidInference/FluidAudio/tree/21da845be254c736aa7f02e68e0b5e129f8deb6f)

```sh
lseend=https://huggingface.co/FluidInference/ls-eend-coreml/resolve/28ce1b1f8ef186729df63b3886fbaae7bc10c4a1
nemotron=https://huggingface.co/FluidInference/nemotron-3-diarization-coreml/resolve/25a90f97f254428d4b30374b76af9c74fdee8327
fetch() {
  mkdir -p "$(dirname "$work/models/$2")"
  curl -fLS "$1/$2" -o "$work/models/$2"
}
for variant in ami dih3; do
  for file in coremldata.bin metadata.json model.mil weights/weight.bin analytics/coremldata.bin; do
    fetch "$lseend" "optimized/$variant/500ms/ls_eend_${variant}_500ms.mlmodelc/$file"
  done
done
for file in coremldata.bin model.mil weights/weight.bin analytics/coremldata.bin; do
  fetch "$nemotron" "monolithic/v2/Nemotron3Diarizer_low.mlmodelc/$file"
done
fetch "$nemotron" learnable_sil_emb.bin
ln -s ../../learnable_sil_emb.bin "$work/models/monolithic/v2/learnable_sil_emb.bin"

upstream="$work/FluidAudio"
git clone https://github.com/FluidInference/FluidAudio.git "$upstream"
git -C "$upstream" checkout --detach 21da845be254c736aa7f02e68e0b5e129f8deb6f
swift build --package-path "$upstream" -c release --product fluidaudiocli
products="$upstream/.build/release"
cat > "$work/module.modulemap" <<EOF
module FastClusterWrapper {
  umbrella "$upstream/Sources/FastClusterWrapper/include"
  export *
}
module MachTaskSelfWrapper {
  umbrella "$upstream/Sources/MachTaskSelfWrapper/include"
  export *
}
EOF
xcrun swiftc -parse-as-library -O -I "$products" -I "$products/include" -I "$work" \
  scripts/MeetingSpeakerBenchmark.swift "$products/FluidAudio.o" "$products/FastClusterWrapper.o" \
  "$products/MachTaskSelfWrapper.o" "$products/LuxTtsG2pResources.o" "$products/libtext_processing_rs.a" \
  -lc++ -o "$work/meeting-speaker-model"

mkdir -p "$work/ami" "$work/dih3" "$work/nemotron"
for clip in uedkc heolf ralnu byapz; do
  for variant in ami dih3; do
    "$work/meeting-speaker-model" "$work/clips/$clip.wav" \
      "$work/models/optimized/$variant/500ms/ls_eend_${variant}_500ms.mlmodelc" \
      "$work/$variant/$clip.json"
  done
  "$products/fluidaudiocli" nemotron3-diarize "$work/clips/$clip.wav" --streaming --variant low \
    --compute-units gpu --models "$work/models/monolithic/v2" --output "$work/nemotron/$clip.rttm"
done
python3 scripts/meeting-speaker-benchmark.py score "$work/clips/speaker-reference.json" \
  --replay "$work/kbdcmd.json" --model ami="$work/ami" --model dih3="$work/dih3" \
  --model nemotron="$work/nemotron" > "$work/summary.json"
```
