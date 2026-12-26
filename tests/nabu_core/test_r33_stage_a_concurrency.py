"""Concurrent shell-script checks against a disposable local sandbox."""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "scripts" / "install_stage_a.sh"
ROLLBACK = ROOT / "scripts" / "rollback_stage_a.sh"


@dataclass
class Lab:
    tmp: Path
    root: Path
    config: Path
    current: Path
    stage: Path
    fake: Path
    ha_log: Path
    ha_state: Path
    old: bytes
    new: bytes
    versions: dict[str, tuple[bytes, bytes]]

    @property
    def lock(self) -> Path:
        return self.config / "backups/nabu-stage-a.lock"

    def env(self, **extra: str) -> dict[str, str]:
        return dict(
            os.environ,
            PATH=f"{self.fake}{os.pathsep}{os.environ['PATH']}",
            SANDBOX=str(self.root),
            HA_LOG=str(self.ha_log),
            SSH_LOG=str(self.tmp / "ssh.log"),
            HA_STATE=str(self.ha_state),
            HA_TARGET="root@localhost",
            HA_SSH_KEY="/nonexistent/test-key",
            HA_LAB_ROOT="",
            PAUSE_REACHED=str(self.tmp / "pause.reached"),
            PAUSE_RELEASE=str(self.tmp / "pause.release"),
            FAIL_ONCE=str(self.tmp / "fail.once"),
            **extra,
        )

    def install(self, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["/bin/bash", str(INSTALL), str(self.stage)],
            env=self.env(**extra),
            text=True,
            capture_output=True,
            timeout=20,
        )

    def settle(self, token: str, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["/bin/bash", str(INSTALL), "--settle", token],
            env=self.env(**extra),
            text=True,
            capture_output=True,
            timeout=20,
        )

    def rollback(self, mode: str, token: str, **extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                "/bin/bash",
                str(ROLLBACK),
                mode,
                f"/config/backups/nabu-stage-a/{token}",
                token,
                str(self.stage),
            ],
            env=self.env(ROLLBACK_LOCK_WAIT="0", ROLLBACK_START_WAIT="0", **extra),
            text=True,
            capture_output=True,
            timeout=20,
        )


def _hashes(stage: Path, names: list[str]) -> None:
    (stage / "SHA256SUMS").write_text(
        "".join(
            f"{hashlib.sha256((stage / name).read_bytes()).hexdigest()}  {name}\n" for name in names
        )
    )


def _write_helpers(fake: Path) -> None:
    ssh = fake / "ssh"
    ssh.write_text(
        """#!/usr/bin/python3
import os
import pathlib
import subprocess
import sys
import time

original = sys.argv[-1]
pathlib.Path(os.environ['SSH_LOG']).open('a').write(original + '\\n---\\n')
script = sys.stdin.buffer.read()
text = script.decode(errors='surrogateescape')
needle = os.environ.get('PAUSE_AFTER', '')
if needle and needle in text:
    injected = '\\ntouch "$PAUSE_REACHED"\\nwhile [ ! -e "$PAUSE_RELEASE" ]; do sleep 0.02; done\\n'
    text = text.replace(needle, needle + injected, 1)
    script = text.encode()
elif os.environ.get('PAUSE_MATCH', '') in original and os.environ.get('PAUSE_MATCH'):
    pathlib.Path(os.environ['PAUSE_REACHED']).touch()
    while not pathlib.Path(os.environ['PAUSE_RELEASE']).exists():
        time.sleep(0.02)

exit_after = os.environ.get('EXIT_AFTER', '')
if exit_after and exit_after in text:
    text = text.replace(exit_after, exit_after + '\\nexit 255\\n', 1)
    script = text.encode()

fail_match = os.environ.get('FAIL_MATCH', '')
fail_once = pathlib.Path(os.environ.get('FAIL_ONCE', '/nonexistent'))
if fail_match and fail_match in original and not fail_once.exists():
    fail_once.touch()
    sys.exit(255)

break_before = os.environ.get('BREAK_BEFORE', '')
break_after = os.environ.get('BREAK_AFTER', '')
if break_before and break_before in original:
    original = original.replace(break_before, 'exit 255\\n' + break_before, 1)
if break_after and break_after in original:
    original = original.replace(break_after, break_after + '\\nexit 255', 1)
command = original.replace('/config', os.environ['SANDBOX'] + '/config')
if '/bin/sh -s' in original:
    # Scripts sent on stdin carry their own absolute paths; keep them inside the sandbox too.
    script = script.replace(b'/config', os.environ['SANDBOX'].encode() + b'/config')
result = subprocess.run(['/bin/sh', '-c', command], input=script)

pathlib.Path(os.environ['SSH_LOG']).open('a').write(f"RC={result.returncode}\\n===\\n")
fail_after_match = os.environ.get('FAIL_AFTER_MATCH', '')
if fail_after_match and fail_after_match in original and not fail_once.exists():
    fail_once.touch()
    sys.exit(255)
sys.exit(result.returncode)
"""
    )
    ha = fake / "ha"
    ha.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >> "$HA_LOG"
case "$*" in
  'core stop'*) printf stopped > "$HA_STATE"; printf '{"result":"ok","data":{}}\\n' ;;
  'core start'*) printf started > "$HA_STATE"; printf '{"result":"ok","data":{}}\\n' ;;
  'core stats'*)
    if [ "$(cat "$HA_STATE")" = stopped ]; then
      printf '{"result":"error","error_key":"homeassistant_not_running_error"}\\n'
    else
      printf '{"result":"ok","data":{"memory_usage":1}}\\n'
    fi ;;
  'supervisor info'*) printf '{"result":"ok","data":{"healthy":true}}\\n' ;;
  'core logs'*) printf 'router is healthy\\n' ;;
  *) exit 1 ;;
esac
"""
    )
    sleep = fake / "sleep"
    sleep.write_text("#!/bin/sh\nexit 0\n")
    timeout = fake / "timeout"
    timeout.write_text(
        """#!/bin/sh
if [ "${1:-}" = --version ]; then printf 'timeout (GNU coreutils) 9.0\n'; exit 0; fi
while [ $# -gt 0 ]; do
  case "$1" in --signal=*|--kill-after=*) shift ;; *s) shift; break ;; *) break ;; esac
done
"$@"
rc=$?
printf 'timeout rc=%s\n' "$rc" >> "$SSH_LOG"
exit "$rc"
"""
    )
    for path in (ssh, ha, sleep, timeout):
        path.chmod(0o755)


@pytest.fixture
def lab(tmp_path: Path) -> Lab:
    root = tmp_path / "sandbox"
    config = root / "config"
    current = config / "custom_components/kinetic_voice_router"
    (current / "nabu_core").mkdir(parents=True)
    (current / "translations").mkdir()
    old = b"old module\n"
    new = b"new module\n"
    files: dict[str, bytes] = {
        "manifest.json": b'{"domain":"kinetic_voice_router"}\n',
        "const.py": b"CONST = 1\n",
        "config_flow.py": b"FLOW = 'old'\n",
        "strings.json": b"{}\n",
        "translations/de.json": b"{}\n",
        "nabu_core/module.py": old,
    }
    for number in range(36):
        files[f"nabu_core/filler_{number:02d}.py"] = f"VALUE = {number}\n".encode()
    assert len(files) == 42
    for name, body in files.items():
        destination = current / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(body)
    (config / "nabu_core").mkdir()
    (config / "nabu_core/state.sqlite").write_bytes(b"database")
    (config / ".storage").mkdir()
    (config / ".storage/core.config_entries").write_text('{"data":{"entries":[]}}\n')
    stage = tmp_path / "stage"
    (stage / "nabu_core").mkdir(parents=True)
    versions = {
        "nabu_core/module.py": (old, new),
        "nabu_core/filler_00.py": (files["nabu_core/filler_00.py"], b"VALUE = 'new'\n"),
    }
    for name, (_, body) in versions.items():
        (stage / name).write_bytes(body)
    _hashes(stage, list(versions))
    fake = tmp_path / "bin"
    fake.mkdir()
    _write_helpers(fake)
    ha_log = tmp_path / "ha.log"
    ha_state = tmp_path / "ha.state"
    ha_state.write_text("started")
    return Lab(tmp_path, root, config, current, stage, fake, ha_log, ha_state, old, new, versions)


def _token(result: subprocess.CompletedProcess[str]) -> str:
    for line in result.stdout.splitlines():
        if line.startswith("RUN_ID="):
            return line.partition("=")[2]
    raise AssertionError((result.stdout, result.stderr))


def _wait(path: Path) -> None:
    deadline = time.monotonic() + 20
    while not path.exists():
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {path}")
        time.sleep(0.02)


def _start(command: list[str], env: dict[str, str]) -> subprocess.Popen[str]:
    return subprocess.Popen(
        command,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )


def _finish(process: subprocess.Popen[str], release: Path) -> subprocess.CompletedProcess[str]:
    release.touch()
    stdout, stderr = process.communicate(timeout=20)
    return subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)


def _live_versions(lab: Lab) -> set[str]:
    """Return which versions the swapped files show: old, new, or both when mixed."""
    seen = set()
    for name, (old, new) in lab.versions.items():
        body = (lab.current / name).read_bytes()
        assert body in (old, new), name
        seen.add("new" if body == new else "old")
    return seen


def _assert_consistent(lab: Lab, token: str | None = None) -> None:
    mixed = len(_live_versions(lab)) > 1
    state = lab.config / f"backups/nabu-stage-a/{token}/swap-state"
    partial = state.exists() and state.read_text().strip() == "partial"
    if mixed:
        assert state.exists() and state.read_text().strip() in ("armed", "partial")
        assert lab.lock.is_dir()
    if mixed or partial:
        assert lab.ha_state.read_text() == "stopped"


def _installed(lab: Lab) -> str:
    result = lab.install()
    assert result.returncode == 10, (result.stdout, result.stderr)
    token = _token(result)
    assert (lab.current / "nabu_core/module.py").read_bytes() == lab.new
    return token


def test_sandbox_commands_precede_system_and_never_create_host_config(lab: Lab) -> None:
    host_config_existed = Path("/config").exists()
    env = lab.env()
    assert shutil.which("ssh", path=env["PATH"]) == str(lab.fake / "ssh")
    assert shutil.which("ha", path=env["PATH"]) == str(lab.fake / "ha")
    result = lab.install()
    assert result.returncode == 10, (result.stdout, result.stderr)
    if not host_config_existed:
        assert not Path("/config").exists()


def test_install_then_settle_succeeds(lab: Lab) -> None:
    token = _installed(lab)
    settled = lab.settle(token)
    assert settled.returncode == 0, (settled.stdout, settled.stderr)
    assert not lab.lock.exists()
    assert (lab.current / "nabu_core/module.py").read_bytes() == lab.new


def test_install_then_rollback_restores_every_file(lab: Lab) -> None:
    token = _installed(lab)
    result = lab.rollback("--confirmed-failure", token)
    assert _live_versions(lab) == {"old"}, (result.returncode, result.stdout, result.stderr)
    _assert_consistent(lab, token)


def test_two_installs_allow_only_one_before_core_stop(lab: Lab) -> None:
    first = _start(
        ["/bin/bash", str(INSTALL), str(lab.stage)],
        lab.env(PAUSE_MATCH="echo active"),
    )
    _wait(lab.tmp / "pause.reached")
    before = (lab.current / "nabu_core/module.py").read_bytes()
    second = lab.install()
    assert second.returncode != 0
    assert (lab.current / "nabu_core/module.py").read_bytes() == before == lab.old
    assert not lab.ha_log.exists() or "core stop" not in lab.ha_log.read_text()
    finished = _finish(first, lab.tmp / "pause.release")
    assert finished.returncode == 10, (finished.stdout, finished.stderr)
    _assert_consistent(lab, _token(finished))


@pytest.mark.parametrize("winner", ["settle", "rollback"])
def test_settle_and_rollback_keep_the_other_claim_intact(lab: Lab, winner: str) -> None:
    token = _installed(lab)
    if winner == "settle":
        first = _start(
            ["/bin/bash", str(INSTALL), "--settle", token],
            lab.env(PAUSE_AFTER="trap 'release' EXIT"),
        )
        _wait(lab.tmp / "pause.reached")
        holder_before = (lab.lock / "claim.d/holder").read_text()
        assert "op=settle" in holder_before
        loser = lab.rollback("--confirmed-failure", token)
        assert loser.returncode != 0
        assert "claim" in loser.stderr.lower(), loser.stderr
        holder = (lab.lock / "claim.d/holder").read_text()
        assert holder == holder_before
        assert (lab.lock / "owner").read_text() == token
        finished = _finish(first, lab.tmp / "pause.release")
        assert finished.returncode == 0, (finished.stdout, finished.stderr)
    else:
        generation = (lab.lock / "gen").read_text()
        claim = lab.lock / "claim.d"
        claim.mkdir()
        holder_before = f"op=rollback token={token} gen={generation} pid=1 at=now\n"
        (claim / "holder").write_text(holder_before)
        loser = lab.settle(token)
        assert loser.returncode != 0
        assert "claim" in loser.stderr.lower(), loser.stderr
        holder = (lab.lock / "claim.d/holder").read_text()
        assert holder == holder_before
        assert (lab.lock / "owner").read_text() == token
    _assert_consistent(lab, token)


@pytest.mark.parametrize(
    "failure_key",
    ["ha core stop", "echo armed >"],
)
def test_interrupted_install_keeps_lock_and_core_stopped(lab: Lab, failure_key: str) -> None:
    result = lab.install(FAIL_AFTER_MATCH=failure_key)
    assert result.returncode != 0
    token = _token(result)
    assert lab.lock.is_dir()
    run_state = (lab.config / f"backups/nabu-stage-a/{token}/run.state").read_text()
    assert not run_state.startswith("finished")
    assert lab.ha_state.read_text() == "stopped"
    assert "core start" not in lab.ha_log.read_text()
    _assert_consistent(lab, token)


def test_break_while_preparing_the_swap_leaves_every_file_old(lab: Lab) -> None:
    result = lab.install(BREAK_BEFORE='test "$(sha256sum "$live/$f.r32.new"')
    assert result.returncode == 255
    token = _token(result)
    assert _live_versions(lab) == {"old"}
    assert lab.lock.is_dir()
    assert "core start" not in lab.ha_log.read_text()
    _assert_consistent(lab, token)


def test_break_in_the_middle_of_the_swap_keeps_core_stopped(lab: Lab) -> None:
    result = lab.install(BREAK_AFTER='mv "$live/$f.r32.new" "$live/$f"')
    assert result.returncode == 255
    token = _token(result)
    assert _live_versions(lab) == {"old", "new"}
    run_state = (lab.config / f"backups/nabu-stage-a/{token}/run.state").read_text()
    assert run_state.startswith("unknown")
    assert "core start" not in lab.ha_log.read_text()
    _assert_consistent(lab, token)


@pytest.mark.parametrize("state", ["active", "unknown interrupted"])
def test_recover_rejects_unproven_completion_without_changes(lab: Lab, state: str) -> None:
    # A real mid-swap break leaves the claim, the lock and a mixed set of files behind.
    broken = lab.install(BREAK_AFTER='mv "$live/$f.r32.new" "$live/$f"')
    token = _token(broken)
    generation = (lab.lock / "gen").read_text()
    (lab.config / f"backups/nabu-stage-a/{token}/run.state").write_text(
        f"{state} gen={generation} token={token}\n"
    )
    holder = (lab.lock / "claim.d/holder").read_text()
    before = {name: (lab.current / name).read_bytes() for name in lab.versions}
    log_before = lab.ha_log.read_text()
    result = lab.rollback("--recover", token)
    assert result.returncode != 0
    assert "Stillstand nicht belegt" in result.stderr
    assert "RECOVERY_LIFECYCLE" not in result.stdout
    assert {name: (lab.current / name).read_bytes() for name in lab.versions} == before
    assert lab.ha_log.read_text() == log_before
    assert (lab.lock / "claim.d/holder").read_text() == holder
    _assert_consistent(lab, token)


def test_interrupted_settle_releases_its_own_claim_before_retry(lab: Lab) -> None:
    token = _installed(lab)
    interrupted = lab.settle(
        token,
        EXIT_AFTER="trap 'release' EXIT",
    )
    assert interrupted.returncode == 255
    assert lab.lock.is_dir()
    retried = lab.settle(token)
    assert retried.returncode == 0, (retried.stdout, retried.stderr)
    assert not lab.lock.exists()
    _assert_consistent(lab, token)
