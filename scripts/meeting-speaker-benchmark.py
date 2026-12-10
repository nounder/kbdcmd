#!/usr/bin/env python3
"""Prepare VoxConverse playback excerpts or score speaker labels against RTTM."""

import argparse
from collections import Counter
from functools import lru_cache
import io
import json
import math
from pathlib import Path
import re
import wave


RATE = 16_000
POINTS_PER_SECOND = 10
DEFAULT_CLIPS = {"uedkc": 60, "heolf": 60, "ralnu": 120, "byapz": 60}


def read_rttm(path, clip, duration, *, require_speech=True):
    segments = []
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split()
        if len(fields) != 10 or fields[0] != "SPEAKER" or fields[1] != clip:
            raise ValueError(f"{path} contains an invalid RTTM record")
        start = float(fields[3])
        length = float(fields[4])
        if not math.isfinite(start) or not math.isfinite(length) or start < 0 or length <= 0:
            raise ValueError(f"{path} contains invalid speaker timing")
        if start < duration:
            segments.append((start, min(start + length, duration), fields[7]))
    if require_speech and not segments:
        raise ValueError(f"{path} has no labeled speech in the excerpt")
    return segments


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def prepare(args):
    import pyarrow.parquet as parquet

    clips = dict(args.clip) if args.clip else DEFAULT_CLIPS
    table = parquet.ParquetFile(args.parquet)
    paths = [row["audio"]["path"] for row in table.read(columns=["audio.path"]).to_pylist()]
    found = {Path(path).stem for path in paths}
    if missing := clips.keys() - found:
        raise ValueError(f"Clips absent from this shard: {', '.join(sorted(missing))}")
    args.output.mkdir(parents=True, exist_ok=True)
    cases = {}
    for batch in table.iter_batches(columns=["audio"], batch_size=1):
        audio = batch.column(0)[0].as_py()
        clip = Path(audio["path"]).stem
        if clip not in clips:
            continue
        duration = clips[clip]
        samples = round(duration * RATE)
        with wave.open(io.BytesIO(audio["bytes"]), "rb") as source:
            if (source.getframerate(), source.getnchannels(), source.getsampwidth()) != (RATE, 1, 2):
                raise ValueError(f"{clip} must be 16 kHz, mono, 16-bit PCM")
            if samples > source.getnframes():
                raise ValueError(f"{clip} is shorter than its requested excerpt")
            contents = source.readframes(samples)
        segments = read_rttm(args.rttm / f"{clip}.rttm", clip, samples / RATE)
        path = args.output / f"{clip}.wav"
        with wave.open(str(path), "wb") as target:
            target.setparams((1, 2, RATE, samples, "NONE", "not compressed"))
            target.writeframes(contents)
        cases[clip] = {"duration": samples / RATE, "segments": segments}
        if len(cases) == len(clips):
            break
    write_json(args.output / "speaker-reference.json", {clip: cases[clip] for clip in clips})
    write_json(args.output / "manifest.json", {
        "schemaVersion": 1,
        "annotationVersion": "voxconverse-test",
        "cases": [
            {
                "id": clip,
                "playback": f"{clip}.wav",
                "rights": "VoxConverse (Chung et al., Interspeech 2020), CC BY 4.0 research dataset",
                "reference": [],
            }
            for clip in clips
        ],
    })


def speakers_at(segments, instant):
    return {speaker for start, end, speaker in segments if start <= instant < end}


def align_speakers(pairs):
    """Find a one-to-one label mapping maximizing correct single-speaker points."""
    counts = Counter(
        (next(iter(hypothesis)), next(iter(reference)))
        for reference, hypothesis in pairs
        if len(reference) == len(hypothesis) == 1
    )
    labels = sorted({predicted for predicted, _ in counts})
    references = sorted({reference for _, reference in counts})
    if len(labels) > 16:
        raise ValueError("This benchmark supports at most 16 predicted speaker labels per clip")

    @lru_cache(maxsize=None)
    def best(reference_index, used):
        if reference_index == len(references):
            return 0, ()
        best_score, best_pairs = best(reference_index + 1, used)
        reference = references[reference_index]
        for index, label in enumerate(labels):
            bit = 1 << index
            matches = counts[label, reference]
            if not matches or used & bit:
                continue
            remaining_score, remaining_pairs = best(reference_index + 1, used | bit)
            if matches + remaining_score > best_score:
                best_score = matches + remaining_score
                best_pairs = ((label, reference),) + remaining_pairs
        return best_score, best_pairs

    return dict(best(0, 0)[1])


def tally(samples, mapping):
    speakers = {}
    overlap = silence = labels_during_overlap = labels_during_silence = 0
    for reference, hypothesis in samples:
        if len(reference) > 1:
            overlap += 1
            labels_during_overlap += len(hypothesis) == 1
        elif not reference:
            silence += 1
            labels_during_silence += len(hypothesis) == 1
        else:
            speaker = next(iter(reference))
            counts = speakers.setdefault(speaker, {"total": 0, "correct": 0, "wrong": 0, "unassigned": 0})
            counts["total"] += 1
            if len(hypothesis) != 1:
                counts["unassigned"] += 1
            elif mapping.get(next(iter(hypothesis))) == speaker:
                counts["correct"] += 1
            else:
                counts["wrong"] += 1
    return {
        "perSpeaker": speakers,
        "overlap": overlap,
        "singleLabelDuringOverlap": labels_during_overlap,
        "silence": silence,
        "singleLabelDuringSilence": labels_during_silence,
    }


def score_clip(case, segments, displayed_words=None):
    duration = case["duration"]
    reference = case["segments"]
    instants = ((index + 0.5) / POINTS_PER_SECOND for index in range(math.ceil(duration * POINTS_PER_SECOND)))
    points = [
        (speakers_at(reference, instant), speakers_at(segments, instant))
        for instant in instants if instant < duration
    ]
    mapping = align_speakers(points)
    result = {"mapping": mapping, "points": tally(points, mapping)}
    if displayed_words is not None:
        result["words"] = tally(
            ((speakers_at(reference, instant), {label} if label is not None else set())
             for instant, label in displayed_words),
            mapping,
        )
        result["displayedNumberedWordCounts"] = dict(Counter(
            label for _, label in displayed_words if label is not None
        ))
    return result


def score_replay(reference, path):
    report = json.loads(path.read_text())
    if not report["configuration"]["speakerLabels"]:
        raise ValueError(f"{path} must be produced with --speaker-labels")
    predictions = {case["id"]: case["replay"] for case in report["cases"]}
    results = {}
    for clip, case in reference.items():
        replay = predictions[clip]
        if abs(replay["durationSeconds"] - case["duration"]) > 1 / RATE:
            raise ValueError(f"{path} contains a different duration for {clip}")
        segments = []
        words = []
        for turn in replay["turns"]:
            if turn["source"] != "call":
                continue
            # Use the visible turn label even when the archive retains finer
            # word evidence inside an unsplit generic turn.
            label = str(turn["speakerID"]) if turn.get("speakerID") is not None else None
            for word in turn["words"]:
                start = word["startSample"] / RATE
                end = word["endSample"] / RATE
                if label is not None:
                    segments.append((start, end, label))
                words.append(((start + end) / 2, label))
        results[clip] = score_clip(case, segments, words)
    return {"configuration": report["configuration"], "clips": results}


def score_model(reference, directory):
    results = {}
    for clip, case in reference.items():
        path = directory / f"{clip}.json"
        if path.exists():
            report = json.loads(path.read_text())
            if abs(report["durationSeconds"] - case["duration"]) > 1 / RATE:
                raise ValueError(f"{path} contains a different duration for {clip}")
            segments = [
                (segment["startTimeSeconds"], segment["endTimeSeconds"], str(segment["speakerIndex"]))
                for segment in report["segments"]
            ]
        else:
            segments = read_rttm(directory / f"{clip}.rttm", clip, case["duration"], require_speech=False)
        results[clip] = score_clip(case, segments)
    return {"clips": results}


def score(args):
    reference = json.loads(args.reference.read_text())
    results = {}
    if args.replay:
        results["kbdcmd"] = score_replay(reference, args.replay)
    for name, directory in args.model:
        if name in results:
            raise ValueError(f"Duplicate report name: {name}")
        results[name] = score_model(reference, directory)
    if not results:
        raise ValueError("Provide --replay or --model to score predictions")
    print(json.dumps(results, ensure_ascii=False, indent=2))


def clip_spec(value):
    name, separator, seconds = value.partition("=")
    if not separator or not re.fullmatch(r"[a-z]{5}", name):
        raise argparse.ArgumentTypeError("Use a VoxConverse clip ID and duration, for example uedkc=60")
    try:
        duration = float(seconds)
    except ValueError as error:
        raise argparse.ArgumentTypeError("Clip duration must be in seconds") from error
    if not math.isfinite(duration) or duration <= 0:
        raise argparse.ArgumentTypeError("Clip duration must be positive")
    return name, duration


def model_spec(value):
    name, separator, directory = value.partition("=")
    if not separator or not name or not directory:
        raise argparse.ArgumentTypeError("Use NAME=DIRECTORY for model reports")
    return name, Path(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prep = commands.add_parser("prepare", help="Extract playback WAVs and annotations from a VoxConverse shard")
    prep.add_argument("parquet", type=Path)
    prep.add_argument("rttm", type=Path)
    prep.add_argument("output", type=Path)
    prep.add_argument("--clip", type=clip_spec, action="append", help="Clip ID and excerpt duration, such as uedkc=60")
    prep.set_defaults(run=prepare)
    scoring = commands.add_parser("score", help="Score playback against the prepared speaker annotations")
    scoring.add_argument("reference", type=Path)
    scoring.add_argument("--replay", type=Path, help="Meeting replay report from --speaker-labels")
    scoring.add_argument("--model", type=model_spec, action="append", default=[], help="NAME=DIRECTORY of segment reports")
    scoring.set_defaults(run=score)
    args = parser.parse_args()
    try:
        args.run(args)
    except (OSError, KeyError, ValueError, ImportError, wave.Error) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    main()
