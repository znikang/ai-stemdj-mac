#!/usr/bin/env python3
"""Cohere Transcribe 2 / 2 Nano on a vocal stem, for StemDJ's 歌詞辨識 (模型比較).

    python cohere_transcribe.py <in.wav 16 kHz mono> <out.json> <model id> [language|auto] [device] [dtype]

model id: CohereLabs/cohere-transcribe-2.0 or CohereLabs/cohere-transcribe-2.0-nano
language: one of the 14 (en fr de it es pt el nl pl zh ja ko vi ar), or auto (detected per chunk)
device:   auto (mps if there, else cpu) / mps / cpu
dtype:    auto (float32; float16 for the 2B model on mps) / float32 / float16 / bfloat16

Runs the official transformers implementation (word timestamps from its CTC head).
The song is cut into chunks of at most 30 s at quiet points (the same way StemDJ cuts it
for SenseVoice), each transcribed with word times, then grouped into lines at gaps over
a second. Prints "P <0..1>" progress lines and "S <text>" status lines on stdout; writes
{"lines": [{"text", "words": [{"text", "start", "end"}]}], "device", "dtype", "seconds"}.
"""
import json
import os
import sys
import tempfile
import time

import numpy as np
import soundfile as sf
import torch
from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

LANGS = {"en", "fr", "de", "it", "es", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar"}
SR = 16000


def say(*a):
    print(*a, flush=True)


def guess_language(text):
    """kana -> ja, hangul -> ko, han -> zh, greek -> el, arabic -> ar, else en."""
    kana = hangul = han = latin = greek = arabic = 0
    for ch in text:
        o = ord(ch)
        if 0x3040 <= o <= 0x30FF:
            kana += 1
        elif 0xAC00 <= o <= 0xD7AF:
            hangul += 1
        elif 0x4E00 <= o <= 0x9FFF or 0x3400 <= o <= 0x4DBF:
            han += 1
        elif 0x370 <= o <= 0x3FF:
            greek += 1
        elif 0x600 <= o <= 0x6FF:
            arabic += 1
        elif ch.isascii() and ch.isalpha():
            latin += 1
    cjk = kana + hangul + han
    if cjk:
        if kana * 10 >= cjk:
            return "ja"
        if hangul > han:
            return "ko"
        return "zh" if cjk * 3 >= latin else "en"
    if greek > latin:
        return "el"
    if arabic > latin:
        return "ar"
    return "en"


def chunks(pcm, max_sec=30.0):
    """[start, end) sample pairs of at most max_sec, each ending at the quietest 200 ms
    in its last third; silent chunks skipped (as SenseVoiceEngine.chunks in the app)."""
    hop = 1600
    nb = len(pcm) // hop + 1
    rms = np.zeros(nb, dtype=np.float32)
    for b in range(nb):
        seg = pcm[b * hop:(b + 1) * hop]
        if len(seg):
            rms[b] = float(np.sqrt(np.mean(seg * seg)))
    loud = np.sort(rms)[min(nb - 1, nb * 9 // 10)]
    silent = max(loud * 0.05, 1e-4)
    max_b = int(max_sec * 10)
    out = []
    start = 0
    while start < nb:
        end = min(nb, start + max_b)
        if end < nb:
            best, level = end, float("inf")
            b = start + max_b * 2 // 3
            while b + 2 <= end:
                l = rms[b] + rms[b + 1]
                if l < level:
                    level, best = l, b + 1
                b += 1
            end = best
        if (rms[start:end] > silent).any():
            out.append((start * hop, min(len(pcm), end * hop)))
        start = end
    return out


def is_cjk(ch):
    o = ord(ch) if ch else 0
    return 0x3040 <= o <= 0x30FF or 0x3400 <= o <= 0x9FFF or 0xAC00 <= o <= 0xD7AF


def to_words(text, pieces):
    """Pieces (text, start, end) from the aligner -> words.

    In CJK mode the aligner cuts English words into bits ("c", "age"); each bit is found
    in the model's own transcript and bits with nothing between them become one word."""
    words, cur = [], 0
    for t, a, b in pieces:
        k = text.find(t, cur)
        k0, k1 = (k, k + len(t)) if k >= 0 else (None, None)
        if k >= 0:
            cur = k1
        latin = t[:1].isascii() and (t[:1].isalnum() or t[:1] in "'-")
        prev = words[-1] if words else None
        gap = text[prev["k1"]:k0] if (prev and k0 is not None and prev["k1"] is not None) else None
        if (gap in ("", "'", "\u2019") and latin
                and prev["text"][-1:].isascii() and prev["text"][-1:].isalnum()):
            prev["text"] += gap + t; prev["end"] = b; prev["k1"] = k1
        else:
            words.append({"text": t, "start": a, "end": b, "k0": k0, "k1": k1})
    return [{"text": w["text"], "start": w["start"], "end": w["end"]} for w in words]


def join_words(ws):
    out = ""
    for w in ws:
        t = w["text"]
        if out and not (is_cjk(out[-1]) and is_cjk(t[:1])):
            out += " "
        out += t
    return out


def to_lines(words):
    """Lines = stretches of singing, split at gaps over a second."""
    lines, cur = [], []
    for w in sorted(words, key=lambda w: w["start"]):
        if cur and w["start"] - cur[-1]["end"] > 1.0:
            lines.append({"text": join_words(cur), "words": cur})
            cur = []
        cur.append(w)
    if cur:
        lines.append({"text": join_words(cur), "words": cur})
    return lines


def fill_in(main_words, extra_words):
    """Adds the English words of `extra_words` where `main_words` heard nothing (some
    models drop English lines entirely when told the song is Japanese)."""
    out = list(main_words)
    latin = [m for m in main_words if not is_cjk(m["text"][:1])]
    for w in extra_words:
        if is_cjk(w["text"][:1]):
            continue
        # only where main heard nothing at all nearby (not in the little gaps between its
        # characters, or the two passes' words get shuffled together)
        clear_of_main = all(w["end"] <= m["start"] - 0.8 or w["start"] >= m["end"] + 0.8 for m in main_words)
        # main already heard English around here: it's the same line, don't double it
        near_english = any(m["start"] - 1.0 < w["start"] < m["end"] + 1.0 for m in latin)
        if clear_of_main and not near_english:
            out.append(w)
    return out


def main():
    wav, out_path, model_id = sys.argv[1], sys.argv[2], sys.argv[3]
    lang = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] in LANGS else None
    device = sys.argv[5] if len(sys.argv) > 5 else "auto"
    dtype_name = sys.argv[6] if len(sys.argv) > 6 else "auto"
    if device == "auto":
        device = "mps" if torch.backends.mps.is_available() else "cpu"
    if dtype_name == "auto":
        big = "nano" not in model_id
        dtype_name = "float16" if (device == "mps" and big) else "float32"
    dtype = getattr(torch, dtype_name)

    pcm, sr = sf.read(wav, dtype="float32")
    if pcm.ndim > 1:
        pcm = pcm.mean(axis=1)
    assert sr == SR, f"need {SR} Hz, got {sr}"

    say("S loading")
    processor = AutoProcessor.from_pretrained(model_id)
    model = AutoModelForSpeechSeq2Seq.from_pretrained(model_id, dtype=dtype, attn_implementation="eager")
    model = model.to(device).eval()

    t0 = time.time()
    parts = chunks(pcm)

    def listen(path, language):
        inputs = processor.apply_transcription_request(path, language=language).to(model.device, dtype=model.dtype)
        with torch.inference_mode():
            outputs = model.generate(**inputs, return_alignment_logits=True)
        text = processor.decode(outputs.sequences, skip_special_tokens=True)[0].strip()
        return inputs, outputs, text

    with tempfile.TemporaryDirectory() as tmp:
        paths = []
        for i, (s, e) in enumerate(parts):
            path = os.path.join(tmp, f"c{i}.wav")
            sf.write(path, pcm[s:e], SR, subtype="FLOAT")
            paths.append(path)

        # Pass 1 (only without a language hint): Cohere picks ONE language per chunk, so in a
        # Japanese song with English lines most chunks come out as English and the Japanese
        # is lost. If any chunk comes out in a CJK language, that's the song's language:
        # listen to every chunk again in it (the CJK modes keep English words as they are).
        first = [None] * len(parts)
        song_lang = lang
        if song_lang is None:
            votes = {}
            for i, path in enumerate(paths):
                say(f"P {0.5 * i / max(1, len(parts)):.3f}")
                first[i] = listen(path, None)
                g = guess_language(first[i][2]) if first[i][2] else None
                if g in ("ja", "zh", "ko"):
                    votes[g] = votes.get(g, 0) + 1
            if votes:
                song_lang = max(votes, key=votes.get)
                say(f"S song language {song_lang}; listening again in it")
        again = lang is None and song_lang is not None
        base = 0.5 if lang is None else 0.0

        def words_of(heard, language, s, e):
            inputs, outputs, text = heard
            if not text:
                return []
            pieces = []
            try:
                ts = processor.align_word_timestamps(
                    [text], outputs.alignment_logits, inputs["attention_mask"],
                    language=language, audio_chunk_index=inputs.get("audio_chunk_index"))
                for w in ts[0]["chunks"]:
                    a, b = w["timestamp"]
                    t = str(w["text"]).strip()
                    if t and a is not None:
                        b = a + 0.3 if b is None else b
                        pieces.append((t, s / SR + float(a), s / SR + float(b)))
            except Exception as ex:  # no timing: spread the text over the chunk
                say(f"S align failed ({type(ex).__name__}: {ex}); spreading the text evenly")
                toks = list(text.replace(" ", "")) if language in ("zh", "ja") else text.split()
                span = (e - s) / SR
                for k, t in enumerate(toks):
                    pieces.append((t, s / SR + span * k / len(toks), s / SR + span * (k + 1) / len(toks)))
            return to_words(text, pieces)

        all_words = []
        for i, (s, e) in enumerate(parts):
            say(f"P {base + (1 - base) * i / max(1, len(parts)):.3f}")
            if again:
                main = words_of(listen(paths[i], song_lang), song_lang, s, e)
                extra = words_of(first[i], guess_language(first[i][2] or "a"), s, e)
                all_words += fill_in(main, extra)
            else:
                h = first[i] or listen(paths[i], song_lang)
                all_words += words_of(h, song_lang or guess_language(h[2] or "a"), s, e)
        lines = to_lines(all_words)
    say("P 1")
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump({"lines": lines, "language": song_lang, "device": device, "dtype": dtype_name, "seconds": time.time() - t0},
                  f, ensure_ascii=False)


if __name__ == "__main__":
    main()
