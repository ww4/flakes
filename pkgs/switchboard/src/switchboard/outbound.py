"""Outbound: make a handset ring and speak a message.

Asterisk call files — drop a text file into /var/spool/asterisk/outgoing and
Asterisk originates the call. Written to a temp name in the same directory
and renamed in, because the spool is polled and a half-written file would be
picked up. This is the mechanism behind both "I'll call you back" from the
agent path and any future escalation (the sentinel's fire/flood/electrical
tier is the only thing allowed to ring a phone overnight — nothing network).
"""

from __future__ import annotations

import logging
import os
import tempfile
import time
from pathlib import Path

from . import audio
from .config import Settings

log = logging.getLogger(__name__)


def call_file(channel: str, prompt: Path, *, retries: int = 2, wait_s: int = 30, alert_id: str = "") -> str:
    """Contents of a call file that rings `channel` and plays `prompt`
    (a path WITHOUT extension, as Asterisk's Playback wants it). With an
    alert_id the announce context offers "press 1 to acknowledge", and the
    file is archived: Asterisk moves it to outgoing_done with a final
    "Status: Completed|Failed|Expired" line, which is how alerts.py learns
    whether the phone actually rang and was answered."""
    return (
        f"Channel: {channel}\n"
        f"MaxRetries: {retries}\n"
        f"RetryTime: 60\n"
        f"WaitTime: {wait_s}\n"
        f"Context: switchboard-announce\n"
        f"Extension: s\n"
        f"Priority: 1\n"
        f"Setvar: MESSAGE={prompt}\n"
        f"Setvar: ALERTID={alert_id}\n"
        + ("Archive: yes\n" if alert_id else "")
    )


def spool(settings: Settings, contents: str) -> Path:
    """Queue a call file; returns its path in the Asterisk spool.

    With the staging directory present (the NixOS module creates it), the file
    is written THERE and a path unit running as asterisk copies it into the
    spool, so Asterisk OWNS it. Asterisk schedules retries by setting the
    file's mtime (utime), which only the owner may do: on a claude-owned file
    it logged "Unable to set utime ... Operation not permitted", saw the call
    as due again at once, and ran it twice in parallel -- then retried after
    the alert was acknowledged (2026-12-07 live test)."""
    outgoing = settings.asterisk_outgoing
    staging = settings.asterisk_staging
    if not outgoing.is_dir():
        raise FileNotFoundError(f"asterisk outgoing spool missing: {outgoing}")
    dest = staging if staging is not None and staging.is_dir() else outgoing
    fd, tmp = tempfile.mkstemp(prefix=".call-", dir=dest)
    # mkstemp gives 0600 and Asterisk is another user: it saw "Permission
    # denied" and DELETED the first real escalation call file (2026-09-13).
    # The spool is setgid asterisk; group-writable so Asterisk can append its
    # StartRetry/EndRetry lines — read-only ignored MaxRetries and retried forever.
    os.fchmod(fd, 0o660)   # group-WRITABLE: Asterisk appends retry state to the file (MaxRetries was ignored at 0640)
    with os.fdopen(fd, "w") as fh:
        fh.write(contents)
    name = f"switchboard-{int(time.time() * 1000)}.call"
    os.rename(tmp, dest / name)
    log.info("spooled %s%s", dest / name, " (staged for asterisk)" if dest != outgoing else "")
    return outgoing / name


def cancel(settings: Settings, name: str) -> bool:
    """Withdraw a queued call file (staged or in the spool) so Asterisk places
    no further attempt of it. True if something was removed. A call already
    ringing is not hung up; only its remaining retries are dropped."""
    removed = False
    for d in (settings.asterisk_staging, settings.asterisk_outgoing):
        if d is None:
            continue
        try:
            (d / name).unlink()
            removed = True
        except FileNotFoundError:
            pass
    return removed


async def call_and_say(settings: Settings, text: str, channel: str | None = None, *, alert_id: str = "") -> Path:
    """Render `text` and ring `channel` (default: the callback handset)."""
    stamp = int(time.time() * 1000)
    out = await audio.say(settings, text, settings.outbox / f"announce-{stamp}", style="announce")
    prompt = out.with_name(out.name.removesuffix(out.suffix))   # Asterisk adds the extension itself
    return spool(settings, call_file(channel or settings.callback_channel, prompt, alert_id=alert_id))
