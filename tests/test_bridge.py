"""The whole loop, offline: a bare Git repo plays the private queue on GitHub.

    "cloud" clone --mb.py submit--> queue.git <--bridge.sh pull / run / push-- "mac" clone

Every test runs one real round of bridge.sh (MAC_BRIDGE_ROUND=0, MAC_BRIDGE_WAIT_JOBS=1) with HOME and
BRIDGE_HOME inside a temp folder, then pulls the cloud clone and reads results/<id>/ the way a user would.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


def sh(*args: str, cwd: Path | None = None, env: dict | None = None) -> str:
    return subprocess.run(list(args), cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


class Rig:
    def __init__(self, tmp: Path) -> None:
        self.tmp = tmp
        self.home = tmp / "home"
        self.bridge_home = self.home / ".mac-bridge"
        self.bare = tmp / "queue.git"
        self.cloud = tmp / "cloud"
        self.mac = self.bridge_home / "queue"
        (self.home / "code").mkdir(parents=True)
        sh("git", "init", "-q", "--bare", "-b", "main", str(self.bare))
        for clone in (self.cloud, self.mac):
            sh("git", "clone", "-q", str(self.bare), str(clone))
            sh("git", "-C", str(clone), "config", "user.name", "Test User")
            sh("git", "-C", str(clone), "config", "user.email", "test@example.com")
            sh("git", "-C", str(clone), "checkout", "-q", "-B", "main")
        self.mb("init")
        sh("git", "-C", str(self.mac), "pull", "-q", "origin", "main")
        sh("git", "-C", str(self.mac), "branch", "-q", "--set-upstream-to=origin/main", "main")

    def env(self, **extra: str) -> dict:
        env = {k: v for k, v in os.environ.items() if not k.startswith("MAC_BRIDGE_")}
        env.update(HOME=str(self.home), BRIDGE_HOME=str(self.bridge_home), MAC_BRIDGE_ROUND="0",
                   MAC_BRIDGE_WAIT_JOBS="1", GIT_CONFIG_NOSYSTEM="1")
        env.update(extra)
        return env

    def mb(self, *args: str) -> str:
        return sh(sys.executable, str(ROOT / "mb.py"), "--queue", str(self.cloud), *args, env=self.env())

    def submit(self, kind: str, text: str, *extra: str) -> str:
        return self.mb(kind, text, *extra).strip().splitlines()[-1]

    def push_job(self, job_id: str, body: str) -> None:
        """Write a raw job file, for jobs mb.py would never produce (bad JSON, odd fields)."""
        path = self.cloud / "jobs" / f"{job_id}.json"
        path.write_text(body)
        sh("git", "-C", str(self.cloud), "add", str(path))
        sh("git", "-C", str(self.cloud), "commit", "-q", "-m", f"job: {job_id}")
        sh("git", "-C", str(self.cloud), "push", "-q")

    def round(self, **extra: str) -> None:
        subprocess.run([BASH, str(ROOT / "bridge.sh")], env=self.env(**extra), check=True, timeout=120)

    def result(self, job_id: str) -> dict:
        sh("git", "-C", str(self.cloud), "pull", "-q", "--rebase")
        path = self.cloud / "results" / job_id / "status.json"
        return json.loads(path.read_text()) if path.exists() else {}

    def output(self, job_id: str) -> str:
        return (self.cloud / "results" / job_id / "output.log").read_text()


@pytest.fixture
def rig(tmp_path: Path) -> Rig:
    return Rig(tmp_path)


def test_shell_job_runs_and_result_comes_back(rig: Rig) -> None:
    job = rig.submit("shell", "echo hello from the mac; pwd", "--cwd", "~/code/demo", "--label", "hello")
    assert rig.result(job) == {}  # queued, nothing ran yet
    rig.round()
    status = rig.result(job)
    assert status["status"] == "done" and status["exit_code"] == 0 and status["timed_out"] is False
    assert "hello from the mac" in rig.output(job)
    assert str(rig.home / "code" / "demo") in rig.output(job)
    assert not (rig.cloud / "results" / job / "started.json").exists()


def test_failing_job_reports_exit_code(rig: Rig) -> None:
    job = rig.submit("shell", "echo about to fail; exit 3")
    rig.round()
    status = rig.result(job)
    assert status["status"] == "failed" and status["exit_code"] == 3
    assert "about to fail" in rig.output(job)


def test_job_runs_once_only(rig: Rig) -> None:
    job = rig.submit("shell", "echo x >> ~/code/count.txt")
    rig.round()
    rig.round()
    assert rig.result(job)["status"] == "done"
    assert (rig.home / "code" / "count.txt").read_text() == "x\n"


@pytest.mark.parametrize("cwd", ["/tmp", "~/code/../.ssh", "relative/path", "~/Documents"])
def test_cwd_outside_allowed_roots_is_refused(rig: Rig, cwd: str) -> None:
    marker = rig.home / "ran.txt"
    job = rig.submit("shell", f"touch {marker}", "--cwd", cwd)
    rig.round()
    status = rig.result(job)
    assert status["status"] == "refused", status
    assert not marker.exists()


def test_extra_allowed_root(rig: Rig) -> None:
    (rig.home / "lab").mkdir()
    job = rig.submit("shell", "pwd", "--cwd", "~/lab")
    rig.round(MAC_BRIDGE_ROOTS=f"{rig.home}/code:{rig.home}/lab")
    assert rig.result(job)["status"] == "done"


def test_disabled_type_is_refused(rig: Rig) -> None:
    job = rig.submit("claude", "do something")
    rig.round(MAC_BRIDGE_TYPES="shell")
    status = rig.result(job)
    assert status["status"] == "refused" and "not enabled" in status["reason"]


def test_bad_json_and_unknown_type_are_refused(rig: Rig) -> None:
    rig.push_job("broken", "{not json")
    rig.push_job("weird", json.dumps({"type": "python", "run": "print(1)"}))
    rig.round()
    assert rig.result("broken")["reason"] == "job file is not valid JSON"
    assert rig.result("weird")["reason"] == "unknown type: python"


def test_timeout_stops_the_whole_process_group(rig: Rig) -> None:
    marker = rig.home / "code" / "late.txt"
    rig.push_job("slow", json.dumps({"type": "shell", "cwd": "~/code",
                                     "run": f"(sleep 20; touch {marker}) & sleep 30", "timeout_seconds": 2}))
    rig.round()
    status = rig.result("slow")
    assert status["status"] == "failed" and status["timed_out"] is True
    assert "stopped after 2 seconds" in rig.output("slow")
    subprocess.run(["sleep", "1"])
    assert not marker.exists()  # the background child was killed with its group


def test_pause_file_stops_taking_jobs(rig: Rig) -> None:
    job = rig.submit("shell", "echo should not run")
    rig.bridge_home.mkdir(parents=True, exist_ok=True)
    (rig.bridge_home / "PAUSE").touch()
    rig.round()
    assert rig.result(job) == {}
    (rig.bridge_home / "PAUSE").unlink()
    rig.round()
    assert rig.result(job)["status"] == "done"


def test_job_cut_off_midway_is_marked_interrupted_not_rerun(rig: Rig) -> None:
    job = rig.submit("shell", "echo x >> ~/code/count.txt")
    # Simulate a round that started the job and then died (machine slept, agent killed).
    started = rig.mac / "results" / job / "started.json"
    sh("git", "-C", str(rig.mac), "pull", "-q")
    started.parent.mkdir(parents=True)
    started.write_text(json.dumps({"id": job, "status": "running"}))
    sh("git", "-C", str(rig.mac), "add", "-A")
    sh("git", "-C", str(rig.mac), "commit", "-q", "-m", "started")
    sh("git", "-C", str(rig.mac), "push", "-q")
    rig.round()
    assert rig.result(job)["status"] == "interrupted"
    assert not (rig.home / "code" / "count.txt").exists()


def test_several_jobs_in_one_round_all_publish(rig: Rig) -> None:
    jobs = [rig.submit("shell", f"echo job {i}; sleep 1", "--label", f"p{i}") for i in range(4)]
    rig.round()
    for i, job in enumerate(jobs):
        status = rig.result(job)
        assert status["status"] == "done", (job, status)
        assert f"job {i}" in rig.output(job)


def test_mb_wait_and_list(rig: Rig) -> None:
    job = rig.submit("shell", "echo waited")
    rig.round()
    out = sh(sys.executable, str(ROOT / "mb.py"), "--queue", str(rig.cloud), "wait", job, "--minutes", "0.1",
             env=rig.env(MAC_BRIDGE_POLL="0.2"))
    assert '"status": "done"' in out and "waited" in out
    listing = rig.mb("list")
    assert job in listing and "done" in listing
