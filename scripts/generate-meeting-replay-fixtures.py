#!/usr/bin/env python3
"""Generate a small, scripted meeting replay corpus with local macOS voices."""

from __future__ import annotations

import argparse
from array import array
from dataclasses import dataclass
import json
from pathlib import Path
import platform
import random
import subprocess
import sys
import tempfile
import wave


SAMPLE_RATE = 16_000
PLAYBACK = "call"
MICROPHONE = "microphone"
REMOTE_VOICE = "Samantha"
LOCAL_VOICE = "Daniel"
POLISH_VOICE = "Zosia"
VOICE_RATES = {REMOTE_VOICE: 172, LOCAL_VOICE: 163, POLISH_VOICE: 156}
ECHO_TAPS = ((64, 0.48), (71, -0.17), (88, 0.12), (119, 0.06))
MIC_NOISE_PEAK = 0.00015


@dataclass(frozen=True)
class Speech:
    source: str
    start: float
    voice: str
    text: str
    peak: float = 0.22


@dataclass(frozen=True)
class Scenario:
    id: str
    seconds: float
    tags: tuple[str, ...]
    speech: tuple[Speech, ...] = ()
    has_playback: bool = True
    pauses: tuple[float, ...] = ()
    gaps: tuple[tuple[str, float, float], ...] = ()


SCENARIOS = (
    Scenario("silence", 9.0, ("silence",)),
    Scenario("playback-only", 21.0, ("playback-only", "chunk-boundary"), (
        Speech(PLAYBACK, 0.3, REMOTE_VOICE,
               "In the morning we reviewed the schedule with the design team and agreed to send "
               "the updated plan to the whole group after everyone had enough time to check "
               "the figures and prepare their comments for the afternoon meeting."),
        Speech(PLAYBACK, 17.4, REMOTE_VOICE, "Please keep a copy for next week."),
    )),
    Scenario("microphone-only", 12.0, ("microphone-only",), (
        Speech(MICROPHONE, 0.4, LOCAL_VOICE, "I reviewed the draft for the first time this morning."),
        Speech(MICROPHONE, 6.7, LOCAL_VOICE, "Let's schedule a follow-up when the figures are ready."),
    ), has_playback=False),
    Scenario("quiet-double-talk", 20.0, ("double-talk", "quiet-reply", "genuine-repeat", "chunk-boundary"), (
        Speech(PLAYBACK, 0.4, REMOTE_VOICE,
               "Right. The team reviewed the plan this morning and decided to keep the current "
               "schedule so the next group can check the numbers before the end of the week."),
        Speech(MICROPHONE, 1.05, LOCAL_VOICE, "Right.", peak=0.052),
        Speech(MICROPHONE, 6.2, LOCAL_VOICE, "I can check the figures.", peak=0.044),
        Speech(PLAYBACK, 12.5, REMOTE_VOICE, "We can start again when the next report arrives."),
        Speech(MICROPHONE, 13.4, LOCAL_VOICE, "That works.", peak=0.044),
        Speech(MICROPHONE, 17.1, LOCAL_VOICE, "Send me the final copy."),
    )),
    Scenario("polish-english", 25.0, ("bilingual", "chunk-boundary"), (
        Speech(PLAYBACK, 0.4, POLISH_VOICE, "Na spotkaniu omówiliśmy plan na przyszły tydzień."),
        Speech(MICROPHONE, 4.0, LOCAL_VOICE, "I'll send the English summary after lunch."),
        Speech(PLAYBACK, 7.3, REMOTE_VOICE, "The team can check the results before the afternoon meeting."),
        Speech(PLAYBACK, 12.6, POLISH_VOICE, "Proszę sprawdzić, czy wszystkie zmiany są gotowe."),
        Speech(MICROPHONE, 17.2, POLISH_VOICE, "Tak, wyślę poprawiony dokument jutro rano."),
        Speech(PLAYBACK, 21.3, REMOTE_VOICE, "Thank you for checking this."),
    )),
    Scenario("capture-events", 15.0, ("pause-resume", "packet-gap"), (
        Speech(PLAYBACK, 0.4, REMOTE_VOICE, "Let's pause after the first update."),
        Speech(MICROPHONE, 4.6, LOCAL_VOICE, "I can continue now."),
        Speech(PLAYBACK, 8.5, REMOTE_VOICE, "Here is the second part of the update."),
        Speech(MICROPHONE, 12.0, LOCAL_VOICE, "I'll save the notes."),
    ), pauses=(4.4,), gaps=((PLAYBACK, 7.6, 8.0),)),
)


def run_command(arguments: list[str], purpose: str) -> None:
    try:
        subprocess.run(arguments, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       text=True, timeout=30)
    except subprocess.CalledProcessError as error:
        detail = error.stderr.strip()
        message = f"{purpose} failed"
        if detail:
            message += f" ({detail})"
        raise ValueError(message) from error
    except subprocess.TimeoutExpired as error:
        raise ValueError(f"{purpose} timed out") from error


def pcm_data(samples: array) -> array:
    if sys.byteorder == "big":
        samples.byteswap()
    return samples


def synthesize(speech: Speech, scratch: Path) -> list[float]:
    aiff = scratch / "voice.aiff"
    wav = scratch / "voice.wav"
    aiff.unlink(missing_ok=True)
    wav.unlink(missing_ok=True)
    run_command(["/usr/bin/say", "-v", speech.voice, "-r", str(VOICE_RATES[speech.voice]),
                 "-o", str(aiff), speech.text],
                f"Local voice {speech.voice!r} synthesis")
    run_command(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{SAMPLE_RATE}",
                 "-c", "1", str(aiff), str(wav)], "16 kHz audio conversion")
    with wave.open(str(wav), "rb") as audio:
        if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, SAMPLE_RATE):
            raise ValueError("Speech conversion must produce mono 16 kHz PCM16 audio")
        samples = pcm_data(array("h", audio.readframes(audio.getnframes())))
    peak = max((abs(sample) for sample in samples), default=0)
    if peak == 0:
        raise ValueError(f"Local voice {speech.voice!r} produced silent audio")

    threshold = max(1, round(peak * 0.008))
    first = next(index for index, value in enumerate(samples) if abs(value) >= threshold)
    last = next(index for index in range(len(samples) - 1, -1, -1)
                if abs(samples[index]) >= threshold)
    padding = SAMPLE_RATE // 20
    gain = speech.peak / peak
    return [sample * gain for sample in samples[max(0, first - padding):last + padding + 1]]


def add_echo(playback: list[float], microphone: list[float]) -> None:
    # Band-limit the loudspeaker path, then add delayed direct and reflected copies.
    previous = 0.0
    bass = 0.0
    filtered = []
    for sample in playback:
        bass += 0.035 * (sample - bass)
        previous += 0.52 * (sample - bass - previous)
        filtered.append(previous)

    for delay_ms, gain in ECHO_TAPS:
        delay = delay_ms * SAMPLE_RATE // 1_000
        for index, sample in enumerate(filtered[:len(filtered) - delay], start=delay):
            microphone[index] += sample * gain


def write_wav(path: Path, track: list[float]) -> None:
    if any(abs(sample) > 1 for sample in track):
        raise ValueError(f"Mix would clip {path.name}")
    samples = pcm_data(array("h", (round(sample * 32_767) for sample in track)))
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, SAMPLE_RATE, 0, "NONE", "not compressed"))
        audio.writeframes(samples.tobytes())


def render(scenario: Scenario, destination: Path, scratch: Path) -> dict:
    frame_count = round(scenario.seconds * SAMPLE_RATE)
    tracks = {MICROPHONE: [0.0] * frame_count}
    if scenario.has_playback:
        tracks[PLAYBACK] = [0.0] * frame_count

    references = []
    ends = {}
    for speech in sorted(scenario.speech, key=lambda span: span.start):
        samples = synthesize(speech, scratch)
        start = round(speech.start * SAMPLE_RATE)
        end = start + len(samples)
        if end > frame_count or start < ends.get(speech.source, 0):
            raise ValueError(f"Speech clips overlap on {speech.source} or exceed case {scenario.id!r}")
        ends[speech.source] = end
        tracks[speech.source][start:end] = samples
        references.append({"source": speech.source, "start": start / SAMPLE_RATE,
                           "end": end / SAMPLE_RATE, "text": speech.text})

    if PLAYBACK in tracks:
        add_echo(tracks[PLAYBACK], tracks[MICROPHONE])
    if scenario.speech:
        noise = random.Random(scenario.id)
        microphone = tracks[MICROPHONE]
        for index, sample in enumerate(microphone):
            microphone[index] = sample + noise.uniform(-MIC_NOISE_PEAK, MIC_NOISE_PEAK)

    case = {"id": scenario.id, "tags": scenario.tags, "reference": references,
            "pauses": scenario.pauses,
            "gaps": [{"source": source, "start": start, "end": end}
                     for source, start, end in scenario.gaps],
            "route": "synthetic loudspeaker and microphone" if scenario.has_playback else "synthetic microphone",
            "rights": "Project fixture text and locally synthesized speech. No meeting recording."}
    for source, track in tracks.items():
        key = "playback" if source == PLAYBACK else "microphone"
        filename = f"{scenario.id}-{key}.wav"
        write_wav(destination / filename, track)
        case[key] = filename
    return case


def generate(destination: Path) -> None:
    if not destination.parent.is_dir():
        raise ValueError(f"Output parent directory does not exist: {destination.parent}")
    # Reserve a private destination so another run cannot overwrite the same corpus.
    destination.mkdir(mode=0o700)
    try:
        with tempfile.TemporaryDirectory(prefix="kbdcmd-meeting-voices-") as directory:
            scratch = Path(directory)
            cases = [render(scenario, destination, scratch) for scenario in SCENARIOS]
        manifest = {"schemaVersion": 1, "annotationVersion": "macos-synthetic-v1",
                    "generator": {"macOS": platform.mac_ver()[0], "sampleRate": SAMPLE_RATE,
                                  "voiceWordsPerMinute": VOICE_RATES,
                                  "echoTapsDelayMillisecondsAndGain": ECHO_TAPS,
                                  "microphoneNoisePeak": MIC_NOISE_PEAK},
                    "cases": cases}
        pending_manifest = destination / "manifest.json.tmp"
        pending_manifest.write_text(
            json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        pending_manifest.replace(destination / "manifest.json")
    except BaseException:
        for path in destination.iterdir():
            path.unlink()
        destination.rmdir()
        raise


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new directory for manifest.json and WAV files")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("this generator needs the local macOS voices Samantha, Daniel, and Zosia")
    try:
        destination = args.destination.expanduser().absolute()
        generate(destination)
    except FileExistsError:
        parser.exit(1, f"Output directory already exists: {args.destination}\n")
    except (OSError, ValueError, wave.Error) as error:
        parser.exit(1, f"Could not generate meeting fixtures: {error}\n")
    print(destination / "manifest.json")


if __name__ == "__main__":
    main()
