#!/usr/bin/env python3
"""Prepare matched FLEURS utterances and longer streams for SpeechModelComparison.swift."""

import argparse
from collections import Counter
import hashlib
import io
import json
from pathlib import Path
import tarfile

import numpy as np
import soundfile as sf


RATE = 16_000
LOCALES = ("en_us", "pl_pl")


def recordings(path):
    rows = (line.split("\t") for line in path.read_text(encoding="utf-8").splitlines())
    clips = {}
    for prompt, name, _, ref, _, frames, gender in sorted(rows, key=lambda row: row[1]):
        if 2 * RATE <= int(frames) <= 12 * RATE:
            clips.setdefault(prompt, dict(prompt=prompt, source=name, ref=ref, gender=gender))
    return clips


def paired_prompts(english, polish):
    # Fixed ordering independent of the recognizers. Balance speaker gender
    # in both languages while keeping the same set of sentence IDs.
    counts = Counter()
    for key in sorted(english.keys() & polish.keys(), key=lambda k: hashlib.sha256(k.encode()).digest()):
        pair = english[key]["gender"], polish[key]["gender"]
        if counts[pair] < (30 if pair[0] == pair[1] else 20):
            counts[pair] += 1
            yield key


def read_audio(path, selected):
    clips = {}
    with tarfile.open(path, "r|gz") as archive:
        for member in archive:
            name = Path(member.name).name
            if not member.isfile() or name not in selected:
                continue
            audio, rate = sf.read(io.BytesIO(archive.extractfile(member).read()), dtype="float32")
            if rate != RATE or audio.ndim != 1 or not np.any(audio):
                raise ValueError(f"Expected nonempty mono 16 kHz audio in {name}")
            audio *= min(0.85 / np.max(np.abs(audio)), 0.045 / np.sqrt(np.mean(audio**2)))
            clips[name] = audio
    return clips


def trim(audio):
    # Retain up to 150 ms of room tone at each edge for the continuous replay.
    frames = audio[:len(audio) // 160 * 160].reshape((-1, 160))
    active = np.flatnonzero(np.sqrt(np.mean(frames**2, axis=1)) > 0.006)
    if not len(active):
        raise ValueError("No speech found in a selected recording")
    return audio[max(0, active[0] - 15) * 160:(active[-1] + 16) * 160]


def prepare(directory, language, records):
    dest = directory / language
    dest.mkdir(exist_ok=True)
    audio = read_audio(directory / f"{language}.tar.gz", {r["source"] for r in records})
    manifest = []

    def save(name, samples, **metadata):
        sf.write(dest / name, samples, RATE, subtype="FLOAT")
        manifest.append(dict(file=name, seconds=len(samples) / RATE, **metadata))

    for i, record in enumerate(records):
        save(f"dict-{i:03}.wav", audio[record["source"]], **record)
    for i in range(0, len(records), 10):
        group = records[i:i + 10]
        stream = np.concatenate([trim(audio[r["source"]]) for r in group])
        save(f"live-{i // 10:02}.wav", stream, ref=" ".join(r["ref"] for r in group))
    (dest / "reference.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Local FLEURS test files, see doc/speech-model-comparison.md")
    root = parser.parse_args().directory
    sources = [recordings(root / f"{language}.tsv") for language in LOCALES]
    prompts = list(paired_prompts(*sources))
    if len(prompts) != 100:
        raise ValueError("Expected 100 paired prompts. Check the FLEURS revision.")
    for locale, source in zip(LOCALES, sources):
        prepare(root, locale, [source[key] for key in prompts])
