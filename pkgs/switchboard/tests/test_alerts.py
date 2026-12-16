"""House-alert escalation clock (alerts.py). No phone, no ntfy: both injected."""

import asyncio
import json
import time
from pathlib import Path

import pytest

from switchboard import alerts, escalation
from switchboard.config import Settings


def local(h: int, m: int = 0) -> float:
    """A timestamp at h:m local time on a fixed day (quiet hours are local)."""
    return time.mktime((2026, 12, 7, h, m, 0, 0, 0, -1))


NOON = local(12)
NIGHT = local(2)


class Rig:
    def __init__(self, tmp: Path, targets: list[str] | None = None, **kw) -> None:
        self.s = Settings(state_dir=tmp, alert_targets=targets if targets is not None else ["PJSIP/101"],
                          alert_ring_gap_s=90, **kw)
        self.calls: list[tuple[str, str, str]] = []
        self.pushes: list[tuple[str, str]] = []
        self.fail_call = False
        self.fail_push = False

    async def call(self, settings, text, channel, alert_id):
        if self.fail_call:
            raise FileNotFoundError("asterisk outgoing spool missing")
        self.calls.append((channel, alert_id, text))

    def post(self, settings, title, text, severity):
        if self.fail_push:
            raise RuntimeError("ntfy down")
        self.pushes.append((severity, title))

    def tick(self, now: float) -> list[str]:
        return asyncio.run(alerts.tick(self.s, now, call=self.call, post=self.post))

    def raise_(self, now: float, **payload) -> tuple[str, alerts.Alert]:
        base = {"id": "freezer", "severity": "wake", "title": "Mudroom freezer warming", "message": "12 degrees and rising",
                "escalate_after_min": 10, "repeat_every_min": 30, "max_calls": 2}
        base.update(payload)
        return asyncio.run(alerts.raise_alert(self.s, base, now))


def test_ack_before_escalation_means_no_call(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    assert r.raise_(NOON)[0] == "raised"
    r.tick(NOON + 5)
    assert r.pushes == [("wake", "Mudroom freezer warming")]
    assert asyncio.run(alerts.acknowledge(r.s, "freezer", "Home Assistant", NOON + 60))
    r.tick(NOON + 3600)
    assert r.calls == []
    assert alerts.load(r.s, "freezer").acked_by == "Home Assistant"


def test_escalates_rounds_then_exhausts(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    r.raise_(NOON)
    r.tick(NOON + 599)
    assert r.calls == []                                   # not yet 10 min
    r.tick(NOON + 600)
    assert [c[0] for c in r.calls] == ["PJSIP/101"]
    assert "Press 1 to acknowledge, or I will call again." in r.calls[0][2]
    r.tick(NOON + 600 + 1799)
    assert len(r.calls) == 1                               # repeat is 30 min
    r.tick(NOON + 600 + 1800)
    assert len(r.calls) == 2 and r.calls[1][2].endswith("Press 1 to acknowledge.")   # last round
    r.tick(NOON + 600 + 1800 + 89)
    assert not alerts.load(r.s, "freezer").exhausted       # grace for the 1
    r.tick(NOON + 600 + 1800 + 90)
    a = alerts.load(r.s, "freezer")
    assert a.exhausted and a.next_at is None and a.active
    assert ("wake", "Nobody acknowledged: Mudroom freezer warming") in r.pushes
    r.tick(NOON + 99999)
    assert len(r.calls) == 2                               # silence after exhaustion


def test_ack_during_a_round_stops_the_remaining_phones(tmp_path: Path) -> None:
    r = Rig(tmp_path, targets=["PJSIP/101", "PJSIP/102", "PJSIP/trunk-cell"])
    r.raise_(NOON, escalate_after_min=0)
    r.tick(NOON)
    assert [c[0] for c in r.calls] == ["PJSIP/101"]
    r.tick(NOON + 89)
    assert len(r.calls) == 1                               # ring gap
    r.tick(NOON + 90)
    assert [c[0] for c in r.calls] == ["PJSIP/101", "PJSIP/102"]
    # the 1 pressed on the second phone, through the dialplan's route
    asyncio.run(alerts.acknowledge(r.s, "freezer", "phone (pressed 1)", NOON + 120))
    r.tick(NOON + 180)
    r.tick(NOON + 5000)
    assert [c[0] for c in r.calls] == ["PJSIP/101", "PJSIP/102"]
    assert ("info", "Acknowledged: Mudroom freezer warming") in r.pushes


def test_clear_cancels_and_a_new_raise_starts_fresh(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    r.raise_(NOON, escalate_after_min=0)
    r.tick(NOON)
    assert len(r.calls) == 1
    assert asyncio.run(alerts.clear(r.s, "freezer", NOON + 60))
    r.tick(NOON + 99999)
    assert len(r.calls) == 1
    assert ("wake", "Resolved: Mudroom freezer warming") in r.pushes
    assert asyncio.run(alerts.clear(r.s, "freezer", NOON + 70)) is None   # already cleared
    status, a = r.raise_(NOON + 100000, escalate_after_min=0)
    assert status == "raised" and a.calls == [] and a.rounds == 0
    r.tick(NOON + 100000)
    assert len(r.calls) == 2


def test_duplicate_raise_keeps_the_clock(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    r.raise_(NOON)
    r.tick(NOON)
    status, a = r.raise_(NOON + 540, message="14 degrees and rising")   # HA re-evaluates
    assert status == "exists" and a.raised_at == NOON and a.message == "14 degrees and rising"
    r.tick(NOON + 600)
    assert len(r.calls) == 1 and "14 degrees" in r.calls[0][2]          # first call at 10 min, not 19
    assert len([p for p in r.pushes if p[1] == "Mudroom freezer warming"]) == 1   # one push, not two
    asyncio.run(alerts.acknowledge(r.s, "freezer", "Home Assistant", NOON + 700))
    status, a = r.raise_(NOON + 800)
    assert status == "exists" and a.acked_at                          # acked stays acked
    r.tick(NOON + 99999)
    assert len(r.calls) == 1


def test_restart_mid_escalation_neither_drops_nor_repeats(tmp_path: Path) -> None:
    r = Rig(tmp_path, targets=["PJSIP/101", "PJSIP/102"])
    r.raise_(NOON, escalate_after_min=0)
    r.tick(NOON)
    assert len(r.calls) == 1
    # "restart": a fresh process with fresh Settings, same state dir
    r2 = Rig(tmp_path, targets=["PJSIP/101", "PJSIP/102"])
    r2.tick(NOON + 30)
    assert r2.calls == []                                  # no repeat of PJSIP/101
    r2.tick(NOON + 90)
    assert [c[0] for c in r2.calls] == ["PJSIP/102"]       # picks up where it left off


def test_call_is_recorded_before_spooling(tmp_path: Path) -> None:
    """A crash between the record and the spool skips a call, never repeats one."""
    r = Rig(tmp_path)
    r.raise_(NOON, escalate_after_min=0)

    async def crash(settings, text, channel, alert_id):
        a = alerts.load(settings, alert_id)
        assert len(a.calls) == 1 and a.calls[0]["ok"] is None   # already on disk
        raise SystemExit("power cut")

    with pytest.raises(SystemExit):
        asyncio.run(alerts.tick(r.s, NOON, call=crash, post=r.post))
    r.tick(NOON + 30)
    assert r.calls == []


def test_quiet_hours_warn_waits_wake_does_not(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    r.raise_(NIGHT, id="dryer", severity="warn", title="Dryer done", escalate_after_min=0)
    r.raise_(NIGHT, id="freezer", escalate_after_min=0)
    r.tick(NIGHT)
    assert [c[1] for c in r.calls] == ["freezer"]
    assert r.pushes == [("wake", "Mudroom freezer warming")]           # the warn push is held
    morning = local(7, 0)
    r.tick(morning)
    assert ("warn", "Overnight: Dryer done") in r.pushes
    assert [c[1] for c in r.calls].count("dryer") == 1                  # its clock resumes at 07:00


def test_failures_are_loud(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    r.raise_(NOON, escalate_after_min=0)
    r.fail_call = True
    out = r.tick(NOON)
    assert any("CALL FAILED" in line for line in out)
    a = alerts.load(r.s, "freezer")
    assert a.calls[-1]["ok"] is False and "spool missing" in a.calls[-1]["error"]
    assert ("wake", "Alert call FAILED: Mudroom freezer warming") in r.pushes
    # ntfy down: nothing lost, delivered on recovery
    r.fail_push = True
    r.raise_(NOON + 10, id="other", severity="info", title="Other", ack_required=False)
    r.tick(NOON + 10)
    assert ("info", "Other") not in r.pushes
    r.fail_push = False
    r.tick(NOON + 25)
    assert ("info", "Other") in r.pushes


def test_no_targets_is_reported_not_silent(tmp_path: Path) -> None:
    r = Rig(tmp_path, targets=[])
    r.raise_(NOON)
    r.tick(NOON)
    assert ("wake", "Alert can't call anyone: Mudroom freezer warming") in r.pushes


def test_validation(tmp_path: Path) -> None:
    r = Rig(tmp_path)
    for bad in ({"id": "../x"}, {"id": "ok", "title": ""}, {"id": "ok", "title": "t", "severity": "loud"},
                {"id": "ok", "title": "t", "max_calls": 99}, {"id": "ok", "title": "t", "escalate_after_min": "soon"}):
        with pytest.raises(alerts.AlertError):
            asyncio.run(alerts.raise_alert(r.s, {"title": "t", **bad}, NOON))


def test_http_routes_and_dialplan_ack(tmp_path: Path) -> None:
    s = Settings(state_dir=tmp_path, alert_targets=["PJSIP/101"], alerts_dry_run=True, hook_port=0)

    async def scenario() -> list:
        server = await asyncio.start_server(lambda rd, wr: escalation._handle(s, rd, wr), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]

        async def req(method: str, path: str, body: dict | None = None) -> tuple[int, str]:
            rd, wr = await asyncio.open_connection("127.0.0.1", port)
            data = json.dumps(body).encode() if body is not None else b""
            wr.write(f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(data)}\r\n\r\n".encode() + data)
            await wr.drain()
            resp = (await rd.read()).decode()
            wr.close()
            return int(resp.split(" ", 2)[1]), resp.split("\r\n\r\n", 1)[1]

        out = []
        out.append(await req("POST", "/v1/alert", {"id": "t1", "severity": "warn", "title": "Test", "escalate_after_min": 1, "max_calls": 1}))
        out.append(await req("POST", "/v1/alert", {"id": "t1", "severity": "warn", "title": "Test"}))
        out.append(await req("POST", "/ack/t1"))                 # what the dialplan sends on DTMF 1
        out.append(await req("GET", "/v1/alerts"))
        out.append(await req("POST", "/v1/alert/t1/clear"))
        out.append(await req("POST", "/v1/alert/t1/clear"))
        out.append(await req("POST", "/v1/alert", {"id": "bad id!", "title": "x"}))
        out.append(await req("POST", "/v1/ack-all"))
        server.close()
        return out

    res = asyncio.run(scenario())
    assert res[0][0] == 201 and json.loads(res[0][1])["status"] == "raised"
    assert res[1][0] == 200 and json.loads(res[1][1])["status"] == "exists"
    assert res[2][0] == 200
    listed = json.loads(res[3][1])["alerts"]
    assert listed[0]["id"] == "t1" and listed[0]["acked_by"] == "phone (pressed 1)"
    assert res[4][0] == 200 and json.loads(res[4][1])["status"] == "cleared"
    assert res[5][0] == 404
    assert res[6][0] == 400
    assert res[7][0] == 200


# --- call outcomes: spooling is not ringing (2026-12-07 live test) ---

class SpoolRig(Rig):
    """call() returns a call-file Path, as outbound.call_and_say does; the test
    plays Asterisk by archiving it into outgoing_done with a Status line."""

    def __init__(self, tmp: Path, **kw) -> None:
        super().__init__(tmp, asterisk_outgoing=tmp / "spool" / "outgoing", asterisk_staging=None, **kw)
        self.s.asterisk_outgoing_done.mkdir(parents=True)
        self.files: list[Path] = []

    async def call(self, settings, text, channel, alert_id):
        await super().call(settings, text, channel, alert_id)
        p = settings.asterisk_outgoing / f"switchboard-{len(self.files)}.call"
        self.files.append(p)
        return p

    def asterisk_finishes(self, n: int, status: str, at: float) -> None:
        done = self.s.asterisk_outgoing_done / self.files[n].name
        done.write_text(f"Channel: PJSIP/101\nArchive: yes\nStatus: {status}\n")
        import os
        os.utime(done, (at, at))


def test_call_that_never_got_through_is_pushed(tmp_path: Path) -> None:
    r = SpoolRig(tmp_path)
    r.raise_(NOON, escalate_after_min=0, max_calls=1)
    r.tick(NOON)
    assert alerts.load(r.s, "freezer").calls[0]["outcome"] is None
    r.tick(NOON + 30)
    assert not any("FAILED" in t for _, t in r.pushes)    # still in progress
    r.asterisk_finishes(0, "Failed", NOON + 210)
    out = r.tick(NOON + 215)
    assert any("DID NOT GET THROUGH" in line for line in out)
    assert ("wake", "Alert call FAILED: Mudroom freezer warming") in r.pushes
    assert alerts.load(r.s, "freezer").calls[0]["outcome"] == "failed"


def test_nobody_acknowledged_waits_for_the_call_to_end(tmp_path: Path) -> None:
    # The live failure: spooled, the first attempt failed, Asterisk's retry rang
    # 61 s later -- the spool-time clock said "nobody acknowledged" mid-call.
    r = SpoolRig(tmp_path)
    r.raise_(NOON, escalate_after_min=0, max_calls=1)
    r.tick(NOON)
    r.tick(NOON + 90)                                      # old verdict time
    assert not alerts.load(r.s, "freezer").exhausted       # call still in progress
    r.asterisk_finishes(0, "Completed", NOON + 67)         # answered on the retry
    r.tick(NOON + 100)
    assert not alerts.load(r.s, "freezer").exhausted       # grace for the 1 after it ended
    r.tick(NOON + 67 + 90)
    a = alerts.load(r.s, "freezer")
    assert a.exhausted and a.calls[0]["outcome"] == "answered"
    assert ("wake", "Nobody acknowledged: Mudroom freezer warming") in r.pushes
    assert not any("FAILED" in t for _, t in r.pushes)


def test_missing_archive_does_not_hang_the_clock(tmp_path: Path) -> None:
    r = SpoolRig(tmp_path)
    r.raise_(NOON, escalate_after_min=0, max_calls=1)
    r.tick(NOON)
    r.tick(NOON + 200)
    assert not alerts.load(r.s, "freezer").exhausted
    r.tick(NOON + alerts.CALL_WINDOW_S + 1)                # outcome now "unknown"
    r.tick(NOON + alerts.CALL_WINDOW_S + 1 + 90)
    a = alerts.load(r.s, "freezer")
    assert a.exhausted and a.calls[0]["outcome"] == "unknown"


def test_ack_mid_call_suppresses_the_failed_push(tmp_path: Path) -> None:
    r = SpoolRig(tmp_path)
    r.raise_(NOON, escalate_after_min=0, max_calls=1)
    r.tick(NOON)
    asyncio.run(alerts.acknowledge(r.s, "freezer", "Home Assistant", NOON + 20))
    r.asterisk_finishes(0, "Failed", NOON + 60)
    r.tick(NOON + 70)
    assert not any("FAILED" in t for _, t in r.pushes)


def test_alert_call_files_are_archived() -> None:
    from switchboard import outbound
    assert "Archive: yes" in outbound.call_file("PJSIP/101", Path("/x"), alert_id="freezer")
    assert "Archive" not in outbound.call_file("PJSIP/101", Path("/x"))


def test_spool_stages_for_asterisk_and_returns_the_spool_path(tmp_path: Path) -> None:
    from switchboard import outbound
    s = Settings(state_dir=tmp_path, asterisk_outgoing=tmp_path / "outgoing",
                 asterisk_staging=tmp_path / "staging")
    s.asterisk_outgoing.mkdir()
    s.asterisk_staging.mkdir()
    p = outbound.spool(s, "Channel: PJSIP/101\n")
    assert p.parent == s.asterisk_outgoing and not p.exists()          # Asterisk's copy, made later
    assert (s.asterisk_staging / p.name).read_text() == "Channel: PJSIP/101\n"
    assert not list(s.asterisk_outgoing.iterdir())
    # no staging dir: straight into the spool, as before
    s2 = Settings(state_dir=tmp_path, asterisk_outgoing=tmp_path / "outgoing", asterisk_staging=None)
    assert outbound.spool(s2, "x").exists()


def test_ack_withdraws_the_queued_call_file(tmp_path: Path) -> None:
    r = SpoolRig(tmp_path)
    r.s.asterisk_outgoing.mkdir(parents=True)
    r.raise_(NOON, escalate_after_min=0, max_calls=1)
    r.tick(NOON)
    r.files[0].write_text("Channel: PJSIP/101\n")                      # Asterisk still holds it (retries pending)
    asyncio.run(alerts.acknowledge(r.s, "freezer", "phone (pressed 1)", NOON + 17))
    assert not r.files[0].exists()
