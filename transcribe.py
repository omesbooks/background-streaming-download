"""Transcribe one local Douyin or ViralHog video into timestamped text."""

import argparse
import json
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("video", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--model", default="small")
    parser.add_argument("--language", default=None, help="Whisper language code or auto")
    args = parser.parse_args()

    import numpy as np
    from faster_whisper import WhisperModel

    pcm = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", str(args.video), "-vn", "-ac", "1",
        "-ar", "16000", "-f", "f32le", "pipe:1",
    ])
    model = WhisperModel(args.model, device="cpu", compute_type="int8")
    language = args.language or ("auto" if args.video.name.startswith("viralhog-") else "zh")
    segments, info = model.transcribe(
        np.frombuffer(pcm, dtype=np.float32), language=None if language == "auto" else language, vad_filter=True,
    )
    cues = [
        {"start": round(s.start, 3), "end": round(s.end, 3), "text": s.text.strip()}
        for s in segments if s.text.strip()
    ]
    target = args.output or args.video.with_suffix(f".{language}.json")
    target.write_text(json.dumps(cues, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Detected language: {info.language}")
    print(target)


if __name__ == "__main__":
    main()
