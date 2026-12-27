"""LAYER 2, part one — getting Ryan Hall's words off YouTube.

Measured on 2026-09-05/06 rather than assumed:

  * auto-captions come back in ~3.9 s with no API key and no cookies
  * the /videos tab excludes Shorts and returns only long-form (640-860 s,
    1-2 uploads a day), so it is the right listing to poll
  * ⚠️ the caption endpoint returns HTTP 429 after roughly FOUR pulls

By December the 429 was close to permanent: transcripts landed days after the
upload, and the push waits on the transcript, so he was told about a storm on
the 26th from a video published on the 21st. The audio endpoint is not
throttled that way, so the words now come from the audio and the box's own
whisper-server (measured 2026-12-26: a ten-minute video in 97 s). Captions
remain as the fallback for when the audio or whisper is unavailable.

Deferral still matters. A transcript we cannot get right now is not an error;
it is a thing to try again later, and the backoff has to survive across process
runs, which means it lives in the database and not in a loop.
"""
from __future__ import annotations

import json
import re
import sqlite3
import subprocess
import sys
import tempfile
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from pathlib import Path

from .db import now

CHANNEL_ID = "UCJHAT3Uvv-g3I8H3GhHWV7w"
VIDEOS_URL = "https://www.youtube.com/@RyanHallYall/videos"
# The flat yt-dlp listing has no upload time; the channel feed does.
FEED_URL = f"https://www.youtube.com/feeds/videos.xml?channel_id={CHANNEL_ID}"

# ⚠️ The language filter is load-bearing. His videos carry about twenty
# auto-dubbed tracks beside the original, and asking for "the smallest audio"
# returned a dub that whisper rendered as "(speaking in foreign language)".
# The bare `ba` is for a video with no language tags, i.e. no dubs.
AUDIO_FORMAT = "ba[language^=en][abr<80]/ba[language^=en]/ba"

# whisper-server is shared with the phone switchboard. Sending a minute at a
# time leaves gaps for a caller's request between ours. (That the server
# handles one request at a time is assumed, not tested.)
CHUNK_SECONDS = 60

# Below this, whatever came back is not a forecast: music, a dub, a truncated
# download. He talks at roughly 200 words a minute and MIN_DURATION is 4 min.
MIN_WORDS_PER_MINUTE = 40

# Anything shorter is a Short or a channel bumper, not a forecast. The /videos
# tab already excludes Shorts; this is the belt to that pair of braces.
MIN_DURATION = 240

MAX_ATTEMPTS = 6
BASE_BACKOFF = timedelta(minutes=30)
# Uncapped, the doubling reached 8 h, which is a third of the time a video
# stays fresh enough to push about (rules.MAX_VIDEO_AGE).
MAX_BACKOFF = timedelta(hours=2)

# How many transcripts one run may pull. The whole point of the 429 finding:
# a run that tries to catch up on ten videos gets nothing at all.
PER_RUN_LIMIT = 2


def list_recent(*, ytdlp: str = "yt-dlp", limit: int = 8,
                timeout: int = 120) -> list[dict]:
    """Recent long-form uploads: id, title, duration. One network call."""
    proc = subprocess.run(
        # --no-update: suppress the >90-days version warning. It is advice for
        # a human at a terminal, and here it is 365 characters of stderr ahead
        # of anything that matters (see _salient).
        [ytdlp, "--no-update", "--flat-playlist", "--playlist-end", str(limit),
         "-J", VIDEOS_URL],
        capture_output=True, text=True, timeout=timeout, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"yt-dlp listing failed: {proc.stderr.strip()[:300]}")
    payload = json.loads(proc.stdout)
    out = []
    for entry in payload.get("entries") or []:
        duration = int(entry.get("duration") or 0)
        if duration < MIN_DURATION:
            continue
        out.append({
            "id": entry.get("id"),
            "title": (entry.get("title") or "").strip(),
            "duration": duration,
        })
    return [v for v in out if v["id"]]


def parse_feed(raw: bytes | str) -> dict[str, str]:
    """Channel feed -> {video id: ISO upload time}."""
    ns = {"a": "http://www.w3.org/2005/Atom",
          "yt": "http://www.youtube.com/xml/schemas/2015"}
    out = {}
    for entry in ET.fromstring(raw).findall("a:entry", ns):
        vid = entry.findtext("yt:videoId", namespaces=ns)
        published = entry.findtext("a:published", namespaces=ns)
        if vid and published:
            out[vid] = published
    return out


def fetch_published(*, timeout: int = 30) -> dict[str, str]:
    """Upload times for the channel's recent videos. One small public GET."""
    with urllib.request.urlopen(FEED_URL, timeout=timeout) as resp:
        return parse_feed(resp.read())


def parse_json3(raw: str) -> str:
    """Flatten YouTube's json3 caption format into plain prose.

    Auto-captions arrive as overlapping timed segments; joining the events and
    collapsing whitespace is enough, and it keeps the text small enough that a
    12-minute video is only a few thousand tokens.
    """
    payload = json.loads(raw)
    parts: list[str] = []
    for event in payload.get("events") or []:
        for seg in event.get("segs") or []:
            text = seg.get("utf8") or ""
            if text.strip():
                parts.append(text)
    return re.sub(r"\s+", " ", "".join(parts)).strip()


def _whisper(wav: bytes, *, url: str, timeout: int) -> str:
    """One chunk through whisper.cpp's /inference."""
    boundary = uuid.uuid4().hex
    body = (f"--{boundary}\r\n"
            'Content-Disposition: form-data; name="response_format"\r\n\r\n'
            f"text\r\n--{boundary}\r\n"
            'Content-Disposition: form-data; name="file"; filename="a.wav"\r\n'
            "Content-Type: audio/wav\r\n\r\n").encode() + wav + (
            f"\r\n--{boundary}--\r\n").encode()
    req = urllib.request.Request(
        url.rstrip("/") + "/inference", data=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", "replace")


def transcribe_audio(video_id: str, *, whisper_url: str, duration: int = 0,
                     ytdlp: str = "yt-dlp", ffmpeg: str = "ffmpeg",
                     timeout: int = 300) -> str:
    """Download the original-language audio and transcribe it on this box."""
    with tempfile.TemporaryDirectory() as tmp:
        proc = subprocess.run(
            [ytdlp, "--no-update", "-f", AUDIO_FORMAT,
             "-o", str(Path(tmp) / "audio.%(ext)s"),
             f"https://www.youtube.com/watch?v={video_id}"],
            capture_output=True, text=True, timeout=timeout, check=False)
        files = sorted(Path(tmp).glob("audio.*"))
        if proc.returncode != 0 or not files:
            raise RuntimeError(f"audio download failed: {_salient(proc.stderr or '')}")
        cut = subprocess.run(
            [ffmpeg, "-nostdin", "-v", "error", "-i", str(files[0]),
             "-ar", "16000", "-ac", "1", "-f", "segment",
             "-segment_time", str(CHUNK_SECONDS), str(Path(tmp) / "chunk%04d.wav")],
            capture_output=True, text=True, timeout=timeout, check=False)
        chunks = sorted(Path(tmp).glob("chunk*.wav"))
        if cut.returncode != 0 or not chunks:
            raise RuntimeError(f"ffmpeg failed: {cut.stderr.strip()[-200:]}")
        text = " ".join(_whisper(c.read_bytes(), url=whisper_url, timeout=timeout)
                        for c in chunks)
    text = re.sub(r"\s+", " ", text).strip()
    words, floor = len(text.split()), MIN_WORDS_PER_MINUTE * duration / 60
    if words < max(floor, 1):
        raise RuntimeError(f"transcription too short: {words} words for {duration} s")
    return text


def fetch_transcript(video_id: str, *, whisper_url: str = "", duration: int = 0,
                     ytdlp: str = "yt-dlp") -> str:
    """Local transcription first, YouTube's captions if that fails.

    When both fail the message leads with the caption error, because
    record_failure looks for "429" in it and the stored copy is truncated.
    """
    audio_error = "no whisper server configured"
    if whisper_url:
        try:
            return transcribe_audio(video_id, whisper_url=whisper_url,
                                    duration=duration, ytdlp=ytdlp)
        except Exception as exc:                  # noqa: BLE001
            audio_error = str(exc)[:200]
            print(f"wx: {video_id} local transcription failed, trying captions:"
                  f" {audio_error}", file=sys.stderr)
    try:
        return fetch_captions(video_id, ytdlp=ytdlp)
    except Exception as exc:
        raise RuntimeError(f"{exc} | audio: {audio_error}") from exc


def fetch_captions(video_id: str, *, ytdlp: str = "yt-dlp",
                   timeout: int = 120) -> str:
    """Auto-captions for one video, as prose. Raises on 429 so the caller defers."""
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "sub"
        proc = subprocess.run(
            [ytdlp, "--no-update", "--skip-download", "--write-auto-subs",
             "--sub-langs", "en", "--sub-format", "json3", "-o", str(out),
             f"https://www.youtube.com/watch?v={video_id}"],
            capture_output=True, text=True, timeout=timeout, check=False)
        files = sorted(Path(tmp).glob("*.json3"))
        if not files:
            err = (proc.stderr or proc.stdout or "").strip()
            # ⚠️ THE ERROR LINES FIRST, not the head of stderr.
            #
            # `record_failure` decides deferral-vs-failure by looking for
            # "429" in this message, and the message used to be `err[:300]` —
            # the raw head of stderr. On 2026-10-02 yt-dlp passed 90 days old
            # and began printing a 365-character version WARNING ahead of
            # everything else, so the real line
            #
            #   ERROR: Unable to download video subtitles for 'en':
            #          HTTP Error 429: Too Many Requests
            #
            # sat at character 428 of 450 and was cut off. "429" stopped
            # appearing, every throttle was recorded as a hard failure, and
            # four videos burned their six attempts and parked in `failed`
            # where nothing retries them. Measured, not inferred: '429' in
            # err[:300] was False while '429' in err was True.
            #
            # Hoisting the ERROR: lines guarantees the signal survives any
            # truncation, whatever upstream decides to print before it.
            raise RuntimeError(f"no captions for {video_id}: {_salient(err)[:300]}")
        return parse_json3(files[0].read_text(encoding="utf-8"))


def _salient(stderr: str, limit: int = 300) -> str:
    """Reorder yt-dlp's stderr so the diagnosis survives truncation.

    yt-dlp prints warnings before errors and its version warning alone is 365
    characters, which is longer than anything we store. Any line mentioning an
    error or an HTTP status is pulled to the front; the rest follows as
    context for a human reading it later.
    """
    lines = [ln.strip() for ln in (stderr or "").splitlines() if ln.strip()]
    loud, quiet = [], []
    for line in lines:
        upper = line.upper()
        (loud if upper.startswith("ERROR") or "HTTP ERROR" in upper
         else quiet).append(line)
    return " ".join(loud + quiet)[:limit] if (loud or quiet) else ""


def _due(row: sqlite3.Row, when: datetime) -> bool:
    """Has this deferred video waited out its backoff?"""
    if not row["last_attempt"]:
        return True
    try:
        last = datetime.fromisoformat(row["last_attempt"])
    except ValueError:
        return True
    wait = BASE_BACKOFF * (2 ** max(0, row["attempts"] - 1))
    return when >= last + min(wait, MAX_BACKOFF)


def sync_listing(con: sqlite3.Connection, videos: list[dict]) -> int:
    """Record uploads we have not seen before. Returns how many are new.

    An upload time is filled in whenever it is known, including on a row first
    seen while the feed was unreachable.
    """
    added = 0
    for v in videos:
        cur = con.execute(
            "INSERT OR IGNORE INTO video (id, title, duration, first_seen, state)"
            " VALUES (?,?,?,?, 'pending')",
            (v["id"], v["title"], v["duration"], now()))
        added += cur.rowcount
        if v.get("published"):
            con.execute("UPDATE video SET published = ? WHERE id = ?"
                        " AND published IS NULL", (v["published"], v["id"]))
    con.commit()
    return added


def pending_videos(con: sqlite3.Connection, *, when: datetime | None = None,
                   limit: int = PER_RUN_LIMIT) -> list[sqlite3.Row]:
    """Videos wanting a transcript, newest first, respecting per-video backoff."""
    when = when or datetime.now(timezone.utc)
    rows = con.execute(
        "SELECT * FROM video WHERE state IN ('pending','deferred')"
        " AND attempts < ? ORDER BY first_seen DESC", (MAX_ATTEMPTS,)).fetchall()
    return [r for r in rows if _due(r, when)][:limit]


def reset_failed(con: sqlite3.Connection) -> list[str]:
    """Put `failed` videos back in the queue. Returns the ids revived.

    Deliberately manual (`wx retry`) rather than automatic. A video reaches
    `failed` after six real attempts, and a module that quietly revived them
    on every run would hammer an endpoint that has already said no six times.

    It exists because a classification bug can strand videos that were never
    hard failures: between 2026-10-02 and 2026-10-19 four uploads were parked
    here by rate limits that should have been deferrals (see _salient). After
    a fix like that, something has to let them back in.
    """
    rows = con.execute("SELECT id FROM video WHERE state = 'failed'").fetchall()
    ids = [r["id"] for r in rows]
    if ids:
        con.execute("UPDATE video SET state = 'pending', attempts = 0,"
                    " last_attempt = NULL, last_error = NULL WHERE state = 'failed'")
        con.commit()
    return ids


def store_transcript(con: sqlite3.Connection, video_id: str, text: str) -> None:
    con.execute("UPDATE video SET transcript = ?, state = 'have', last_error = NULL"
                " WHERE id = ?", (text, video_id))
    con.commit()


def record_failure(con: sqlite3.Connection, video_id: str, error: str) -> str:
    """Defer (retryable) or give up. Returns the new state.

    A 429 is explicitly NOT a failure — it is the expected steady state of
    pulling captions from a datacentre address, and burning the attempt budget
    on it would mean losing videos to a rate limit that clears on its own.
    """
    row = con.execute("SELECT attempts FROM video WHERE id = ?", (video_id,)).fetchone()
    attempts = (row["attempts"] if row else 0) + 1
    throttled = "429" in error or "too many requests" in error.lower()
    state = "deferred" if (throttled or attempts < MAX_ATTEMPTS) else "failed"
    # Throttling costs half an attempt's worth of budget, so a long throttled
    # spell still eventually gives up rather than retrying forever.
    if throttled:
        attempts = min(attempts, MAX_ATTEMPTS - 1)
    con.execute("UPDATE video SET state = ?, attempts = ?, last_attempt = ?,"
                " last_error = ? WHERE id = ?",
                (state, attempts, now(), error[:500], video_id))
    con.commit()
    return state
