"""House alerts with their own escalation clock: notify, then ring phones.

The Alertmanager path (escalation.py) leans on Alertmanager's own repeat
interval. Home Assistant has no such thing, so this module keeps the clock
itself. HA (rest_command) POSTs an alert here; from then on this module owns
what happens:

  1. a push notification through the local ntfy, honouring quiet hours
     (22:00-07:00) unless severity is "wake" (Chris, 2026-11-29: a freezer
     failure may wake him at any hour; nothing else may);
  2. if ack_required and nobody acknowledges within escalate_after_min, a
     ROUND of phone calls: every target in `alert_targets`, in order, a
     ring_gap apart, each saying what is wrong and "press 1 to acknowledge";
  3. another round every repeat_every_min, up to max_calls rounds, then one
     "nobody acknowledged" notification and silence;
  4. an "announce" step (radio etc.) -- a no-op for now, see ANNOUNCERS.

Ack: DTMF 1 on any call (the dialplan POSTs /ack/<id>, escalation.py routes it
here first), or POST /v1/alert/<id>/ack (HA's Acknowledge button).
Clear: POST /v1/alert/<id>/clear when the condition resolves; stops everything.

Raising an id that is already active is idempotent: the clock does NOT restart
(HA re-evaluates its conditions at every start and periodically, so it will
re-send). An acknowledged alert stays acknowledged until it is cleared. After a
clear, the same id starts fresh.

State: one JSON file per alert in <state>/alerts, plus <state>/alerts/outbox.json
(notifications not yet delivered: deferred by quiet hours, or ntfy was down).
Every call is recorded in the alert BEFORE its call file is spooled, so a crash
can skip a call but never repeat one; a failed spool is logged and pushed.

Spooling is not ringing. Alert call files are archived by Asterisk with their
outcome (outbound.call_file), and every tick reads it back: a call that never
got through (phone app asleep, Tailscale off, no answer after the retries)
gets the same wake-level "Alert call FAILED" push as a failed spool. And the
"nobody acknowledged" verdict waits for the last round's calls to END, plus
ring_gap for the 1: Asterisk's own retries can put the real ring minutes after
the spool (2026-12-07 test: spooled 21:52:02, failed, rang on the 21:53 retry;
the old spool-based clock said "nobody acknowledged" 24 s into that call).
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Awaitable, Callable

import httpx

from . import outbound
from .config import Settings

log = logging.getLogger(__name__)

SEVERITIES = ("info", "warn", "wake")
_PRIORITY = {"info": "default", "warn": "high", "wake": "urgent"}
_TAGS = {"info": "information_source", "warn": "warning", "wake": "rotating_light"}
_ID = re.compile(r"^[A-Za-z0-9_-]{1,80}$")


@dataclass
class Alert:
    id: str
    severity: str
    title: str
    message: str
    ack_required: bool = True
    escalate_after_min: float = 10.0
    repeat_every_min: float = 30.0
    max_calls: int = 3                 # call ROUNDS; each round rings every target in order
    raised_at: float = 0.0
    updated_at: float = 0.0
    notified_at: float = 0.0
    acked_at: float = 0.0
    acked_by: str = ""
    cleared_at: float = 0.0
    rounds: int = 0
    round_target: int = 0              # next target index in the current round
    next_at: float | None = None       # when the escalation clock next acts; None = done
    exhausted: bool = False
    calls: list = field(default_factory=list)   # [{at, target, round, ok, error, file, outcome, ended_at}]

    @property
    def active(self) -> bool:
        return not self.cleared_at


class AlertError(ValueError):
    pass


# ---------------------------------------------------------------- storage

def _dir(settings: Settings) -> Path:
    return settings.alerts_dir


def _path(settings: Settings, alert_id: str) -> Path:
    return _dir(settings) / f"{alert_id}.json"


def _write(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.part")
    tmp.write_text(json.dumps(data, indent=1))
    tmp.replace(path)


def load(settings: Settings, alert_id: str) -> Alert | None:
    if not _ID.match(alert_id or ""):
        return None
    try:
        return Alert(**json.loads(_path(settings, alert_id).read_text()))
    except (OSError, ValueError, TypeError):
        return None


def save(settings: Settings, a: Alert) -> None:
    _write(_path(settings, a.id), asdict(a))


def all_alerts(settings: Settings) -> list[Alert]:
    out = []
    for p in sorted(_dir(settings).glob("*.json")) if _dir(settings).is_dir() else []:
        if p.name == "outbox.json":
            continue
        try:
            out.append(Alert(**json.loads(p.read_text())))
        except (OSError, ValueError, TypeError):
            log.error("alerts: unreadable state file %s (left in place)", p)
    return out


# ---------------------------------------------------------------- notifications (outbox)

def _outbox_path(settings: Settings) -> Path:
    return _dir(settings) / "outbox.json"


def _outbox(settings: Settings) -> list[dict]:
    try:
        return json.loads(_outbox_path(settings).read_text())
    except (OSError, ValueError):
        return []


def queue_notification(settings: Settings, title: str, text: str, severity: str, now: float | None = None) -> None:
    box = _outbox(settings)
    box.append({"title": title, "text": text, "severity": severity, "queued_at": now or time.time()})
    _write(_outbox_path(settings), box[-50:])


def is_quiet(settings: Settings, now: float) -> bool:
    hour = int(time.strftime("%H", time.localtime(now)))
    return hour >= settings.quiet_start_h or hour < settings.quiet_end_h


def post_ntfy(settings: Settings, title: str, text: str, severity: str) -> None:
    """Raises on failure: the caller keeps the item and retries."""
    if settings.alerts_dry_run:
        log.info("alerts: DRY RUN ntfy priority=%s title=%r", _PRIORITY[severity], title)
        return
    r = httpx.post(settings.ntfy_post_url, content=text.encode("utf-8"),
                   headers={"Title": title.encode("ascii", "replace").decode(),
                            "Priority": _PRIORITY[severity], "Tags": _TAGS[severity]},
                   timeout=5.0)
    r.raise_for_status()
    log.info("alerts: ntfy sent priority=%s title=%r", _PRIORITY[severity], title)


def flush_outbox(settings: Settings, now: float, post: Callable[..., None] = post_ntfy) -> int:
    """Deliver queued notifications that may be delivered now. A wake item goes
    out at any hour; anything else waits for 07:00. Failures stay queued."""
    box = _outbox(settings)
    if not box:
        return 0
    quiet = is_quiet(settings, now)
    keep, sent = [], 0
    for item in box:
        if quiet and item["severity"] != "wake":
            keep.append(item)
            continue
        title = item["title"]
        if item["severity"] != "wake" and is_quiet(settings, item.get("queued_at", now)):
            title = "Overnight: " + title
        try:
            post(settings, title, item["text"], item["severity"])
            sent += 1
        except Exception as exc:   # noqa: BLE001 -- ntfy down must not lose the item
            log.error("alerts: ntfy FAILED for %r: %s (kept, will retry)", item["title"], exc)
            keep.append(item)
    if keep != box:
        _write(_outbox_path(settings), keep)
    return sent


# ---------------------------------------------------------------- announce (radio, later)

async def _announce_noop(settings: Settings, alert: Alert, event: str) -> None:
    return None


# The radio integration (netradio speaking alerts when it is playing) plugs in
# here: an async callable(settings, alert, event) with event in
# {"raised", "escalating", "acked", "cleared"}. Errors are logged, never fatal.
ANNOUNCERS: list[Callable[[Settings, Alert, str], Awaitable[None]]] = [_announce_noop]


async def _announce(settings: Settings, alert: Alert, event: str) -> None:
    for fn in ANNOUNCERS:
        try:
            await fn(settings, alert, event)
        except Exception:   # noqa: BLE001
            log.exception("alerts: announcer %s failed for %s/%s", getattr(fn, "__name__", fn), alert.id, event)


# ---------------------------------------------------------------- API operations

def _num(payload: dict, key: str, default: float, lo: float, hi: float) -> float:
    v = payload.get(key, default)
    try:
        v = float(v)
    except (TypeError, ValueError):
        raise AlertError(f"{key} must be a number")
    if not lo <= v <= hi:
        raise AlertError(f"{key} must be between {lo} and {hi}")
    return v


async def _raise_alert(settings: Settings, payload: dict, now: float | None = None) -> tuple[str, Alert]:
    now = now or time.time()
    aid = str(payload.get("id") or "")
    if not _ID.match(aid):
        raise AlertError("id must be 1-80 chars of A-Z a-z 0-9 _ -")
    sev = payload.get("severity", "warn")
    if sev not in SEVERITIES:
        raise AlertError(f"severity must be one of {', '.join(SEVERITIES)}")
    title = " ".join(str(payload.get("title") or "").split())
    if not title:
        raise AlertError("title is required")
    message = " ".join(str(payload.get("message") or "").split())

    existing = load(settings, aid)
    if existing and existing.active:
        # Idempotent: keep the clock, refresh the words (a temperature in the
        # message may have moved).
        existing.title, existing.message, existing.updated_at = title, message, now
        save(settings, existing)
        log.info("alerts: %s re-raised while active (clock kept; %s)", aid,
                 "acknowledged" if existing.acked_at else f"round {existing.rounds}")
        return "exists", existing

    ack = payload.get("ack_required", True)
    if isinstance(ack, str):
        ack = ack.strip().lower() in ("1", "true", "yes", "on")
    a = Alert(
        id=aid, severity=sev, title=title, message=message, ack_required=bool(ack),
        escalate_after_min=_num(payload, "escalate_after_min", 10, 0, 24 * 60),
        repeat_every_min=_num(payload, "repeat_every_min", 30, 1, 24 * 60),
        max_calls=int(_num(payload, "max_calls", 3, 0, 20)),
        raised_at=now, updated_at=now,
    )
    targets = settings.alert_targets
    a.round_target = len(targets)              # "no round in progress"
    if a.ack_required and a.max_calls > 0:
        if targets:
            a.next_at = now + a.escalate_after_min * 60
        else:
            log.error("alerts: %s needs calls but no targets are configured", aid)
            queue_notification(settings, f"Alert can't call anyone: {title}",
                               "No phone targets are configured (services.switchboard.alerts.targets).", "wake", now)
    save(settings, a)
    body = message or title
    if a.ack_required and a.next_at:
        body += f" -- I'll start calling in {a.escalate_after_min:g} min unless acknowledged."
    queue_notification(settings, title, body, sev, now)
    log.info("alerts: %s RAISED severity=%s ack_required=%s escalate=%gmin repeat=%gmin max_calls=%d",
             aid, sev, a.ack_required, a.escalate_after_min, a.repeat_every_min, a.max_calls)
    await _announce(settings, a, "raised")
    return "raised", a


async def _acknowledge(settings: Settings, aid: str, by: str, now: float | None = None) -> Alert | None:
    now = now or time.time()
    a = load(settings, aid)
    if a is None or not a.active:
        return None
    if not a.acked_at:
        a.acked_at, a.acked_by, a.next_at = now, by, None
        # Drop Asterisk's remaining retries of any call still queued: after
        # the 1 is pressed, nothing may ring again.
        for rec in a.calls:
            if rec.get("file") and not rec.get("outcome"):
                try:
                    if outbound.cancel(settings, rec["file"]):
                        log.info("alerts: %s: withdrew queued call file %s", aid, rec["file"])
                except OSError as exc:
                    log.error("alerts: %s: could not withdraw %s: %s", aid, rec["file"], exc)
        save(settings, a)
        log.info("alerts: %s ACKNOWLEDGED by %s after %d call(s)", aid, by, len(a.calls))
        if a.calls:   # somebody was being called: tell the phone too
            queue_notification(settings, f"Acknowledged: {a.title}", f"Acknowledged by {by}. Calls stopped.", "info", now)
        await _announce(settings, a, "acked")
    return a


async def _clear(settings: Settings, aid: str, now: float | None = None) -> Alert | None:
    now = now or time.time()
    a = load(settings, aid)
    if a is None or not a.active:
        return None
    a.cleared_at, a.next_at = now, None
    save(settings, a)
    log.info("alerts: %s CLEARED (%d call(s), %s)", aid, len(a.calls),
             f"acknowledged by {a.acked_by}" if a.acked_at else "never acknowledged")
    # A wake alert that may have woken someone deserves a wake-level all-clear;
    # anything else follows quiet hours like its raise did.
    queue_notification(settings, f"Resolved: {a.title}", "The condition has cleared.", a.severity, now)
    await _announce(settings, a, "cleared")
    return a


async def _ack_all(settings: Settings, by: str, now: float | None = None) -> list[str]:
    done = []
    for a in all_alerts(settings):
        if a.active and not a.acked_at:
            if await _acknowledge(settings, a.id, by, now):
                done.append(a.id)
    return done


# ---------------------------------------------------------------- the clock

def spoken(a: Alert, more_rounds: bool) -> str:
    level = {"wake": "an urgent", "warn": "a", "info": "an informational"}[a.severity]
    tail = "Press 1 to acknowledge, or I will call again." if more_rounds else "Press 1 to acknowledge."
    msg = f" {a.message}." if a.message and not a.message.endswith(".") else (f" {a.message}" if a.message else "")
    return f"This is Gromit with {level} alert. {a.title}.{msg} {tail}"


CallFn = Callable[..., Awaitable[object]]

# How long a spooled alert call can take before its outcome must be known:
# outbound.call_file's defaults are 2 retries, 60 s apart, 30 s of ringing
# each = 3 x 30 + 2 x 60 = 210 s, plus slack. Past this with no archived file
# the outcome is "unknown" (logged) and the clock carries on as before.
CALL_WINDOW_S = 300.0

_STATUS = {"Completed": "answered", "Failed": "failed", "Expired": "failed"}


def _read_outcome(settings: Settings, name: str) -> tuple[str, float] | None:
    """(outcome, ended_at) from Asterisk's archived call file, or None while
    the call is still in progress. Asterisk appends the Status line last."""
    p = settings.asterisk_outgoing_done / name
    try:
        text, ended = p.read_text(errors="replace"), p.stat().st_mtime
    except OSError:
        return None
    status = ""
    for line in text.splitlines():
        if line.startswith("Status:"):
            status = line.split(":", 1)[1].strip()
    if not status:
        return None                     # caught mid-write; next tick
    return _STATUS.get(status, "failed"), ended


def _resolve_outcomes(settings: Settings, a: Alert, now: float) -> list[str]:
    """Fill in the outcome of every spooled call that has finished."""
    out = []
    for rec in a.calls:
        if not rec.get("file") or rec.get("outcome"):
            continue
        got = _read_outcome(settings, rec["file"])
        if got is None:
            if now - rec["at"] > CALL_WINDOW_S:
                rec["outcome"] = "unknown"
                log.warning("alerts: %s: no outcome for the call to %s after %.0f s (%s not archived?)",
                            a.id, rec["target"], now - rec["at"], rec["file"])
            continue
        rec["outcome"], rec["ended_at"] = got
        if rec["outcome"] == "answered":
            out.append(f"{a.id}: {rec['target']} answered")
            continue
        out.append(f"{a.id}: CALL DID NOT GET THROUGH to {rec['target']}")
        if not a.acked_at:
            queue_notification(settings, f"Alert call FAILED: {a.title}",
                               f"Rang {rec['target']} but the call did not get through after its retries "
                               "(phone app asleep or offline, or not answered).", "wake", now)
    return out


def _round_settled_at(a: Alert) -> float | None:
    """When the current round's calls ended (the latest of them), or None if
    one is still in progress. Calls with no file (dry run, tests, failed
    spool) count as ended when placed."""
    ends = []
    for rec in a.calls:
        if rec.get("round") != a.rounds:
            continue
        if rec.get("file") and not rec.get("outcome"):
            return None
        ends.append(rec.get("ended_at") or rec["at"])
    return max(ends) if ends else 0.0


async def _place_call(settings: Settings, text: str, channel: str, alert_id: str) -> object:
    if settings.alerts_dry_run:
        log.info("alerts: DRY RUN call %s for %s: %r", channel, alert_id, text)
        return None
    return await outbound.call_and_say(settings, text, channel, alert_id=alert_id)


def _calls_allowed(settings: Settings, a: Alert, now: float) -> bool:
    return a.severity == "wake" or not is_quiet(settings, now)


async def _tick(settings: Settings, now: float | None = None, *, call: CallFn = _place_call,
               post: Callable[..., None] = post_ntfy) -> list[str]:
    """Advance every active alert's clock by one step; deliver notifications.
    Returns a line per action (also logged)."""
    now = now or time.time()
    targets = settings.alert_targets
    out: list[str] = []
    for a in all_alerts(settings):
        if a.active and not a.acked_at and any(r.get("file") and not r.get("outcome") for r in a.calls):
            out += _resolve_outcomes(settings, a, now)
            save(settings, a)
        if not a.active or a.acked_at or a.next_at is None or now < a.next_at:
            continue
        if not _calls_allowed(settings, a, now):
            continue   # a warn alert overnight waits for 07:00; its clock resumes then
        if a.round_target >= len(targets):          # no round in progress: start one, or stop
            if a.rounds >= a.max_calls or not targets:
                settled = _round_settled_at(a)
                if settled is None or now < settled + settings.alert_ring_gap_s:
                    continue          # a call is still ringing/playing, or the grace for its 1 runs
                a.next_at, a.exhausted = None, True
                save(settings, a)
                queue_notification(settings, f"Nobody acknowledged: {a.title}",
                                   f"{len(a.calls)} call(s) placed, no acknowledgement. Calls stopped; the alert stays open until cleared.",
                                   a.severity, now)
                out.append(f"{a.id}: exhausted after {a.rounds} round(s)")
                continue
            a.rounds += 1
            a.round_target = 0
            if a.rounds == 1:
                await _announce(settings, a, "escalating")
        target = targets[a.round_target]
        a.round_target += 1
        more_in_round = a.round_target < len(targets)
        more_rounds = a.rounds < a.max_calls
        # The next step: the next phone in this round, the next round, or (after
        # the last call) one ring-gap's grace for the 1 to come back, then "exhausted".
        if more_in_round or not more_rounds:
            a.next_at = now + settings.alert_ring_gap_s
        else:
            a.next_at = now + a.repeat_every_min * 60
        rec = {"at": now, "target": target, "round": a.rounds, "ok": None, "error": ""}
        a.calls.append(rec)
        save(settings, a)                            # recorded BEFORE spooling: never call twice
        try:
            spooled = await call(settings, spoken(a, more_rounds or more_in_round), target, a.id)
            rec["ok"] = True
            if isinstance(spooled, Path):
                rec["file"], rec["outcome"] = spooled.name, None
            out.append(f"{a.id}: called {target} (round {a.rounds}/{a.max_calls})")
        except Exception as exc:   # noqa: BLE001 -- a dead spool must be LOUD, not fatal
            rec["ok"], rec["error"] = False, str(exc)[:300]
            log.exception("alerts: call to %s for %s FAILED", target, a.id)
            queue_notification(settings, f"Alert call FAILED: {a.title}",
                               f"Could not ring {target}: {exc}", "wake", now)
            out.append(f"{a.id}: CALL FAILED to {target}: {exc}")
        save(settings, a)
    sent = flush_outbox(settings, now, post)
    if sent:
        out.append(f"ntfy: {sent} sent")
    for line in out:
        log.info("alerts: %s", line)
    return out


def summary(a: Alert) -> dict:
    d = asdict(a)
    d["active"] = a.active
    return d


# ---------------------------------------------------------------- serialised entry points
#
# The HTTP handlers and the ticker share one event loop, and a tick awaits TTS
# rendering mid-way. Without a lock, a tick holding a stale copy of an alert
# could save over an acknowledgement that arrived during that await (losing
# the ack) or two ticks could both place the same call. Every state change
# goes through this one lock; it is held for at most one TTS render.

_LOCKS: dict[int, asyncio.Lock] = {}


def _lock() -> asyncio.Lock:
    # One per event loop (the service has one; tests run several).
    return _LOCKS.setdefault(id(asyncio.get_running_loop()), asyncio.Lock())


async def raise_alert(settings: Settings, payload: dict, now: float | None = None) -> tuple[str, Alert]:
    async with _lock():
        return await _raise_alert(settings, payload, now)


async def acknowledge(settings: Settings, aid: str, by: str, now: float | None = None) -> Alert | None:
    async with _lock():
        return await _acknowledge(settings, aid, by, now)


async def clear(settings: Settings, aid: str, now: float | None = None) -> Alert | None:
    async with _lock():
        return await _clear(settings, aid, now)


async def ack_all(settings: Settings, by: str, now: float | None = None) -> list[str]:
    async with _lock():
        return await _ack_all(settings, by, now)


async def tick(settings: Settings, now: float | None = None, *, call: CallFn = _place_call,
               post: Callable[..., None] = post_ntfy) -> list[str]:
    async with _lock():
        return await _tick(settings, now, call=call, post=post)
