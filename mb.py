#!/usr/bin/env python3
"""Send a job to your Mac through a private Git queue repo, and read its result.

Run it anywhere that can push to the queue repo (a cloud agent session, CI, another laptop):

    mb.py init                                                    # add jobs/ and results/ to a fresh queue repo
    mb.py shell  "uname -a; ollama list"            --wait 5      # run a command, wait up to 5 minutes
    mb.py claude "run the tests and fix what fails" --cwd ~/code/app --repo you/app
    mb.py codex  "add a CHANGELOG entry"            --cwd ~/code/app
    mb.py wait   <id> [--minutes 30]                              # pull until the result appears
    mb.py show   <id>                                             # status and the end of the output
    mb.py list                                                    # every job and where it stands

The queue is a local clone of your private queue repo: --queue PATH, or $MAC_BRIDGE_QUEUE, or the current folder.
The Mac starts a new round every minute, so a short job usually comes back in one to two minutes.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

KINDS = ("shell", "claude", "codex")


class Queue:
    """A local clone of the private queue repo: jobs/<id>.json go in, results/<id>/ come back."""

    def __init__(self, root: Path) -> None:
        self.root = root

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True,
                              text=True).stdout

    def identity(self) -> list[str]:
        name, email = os.environ.get("MAC_BRIDGE_NAME"), os.environ.get("MAC_BRIDGE_EMAIL")
        out: list[str] = []
        if name:
            out += ["-c", f"user.name={name}"]
        if email:
            out += ["-c", f"user.email={email}"]
        return out

    def pull(self) -> None:
        self.git("pull", "--rebase", "-q")

    def commit_and_push(self, paths: list[Path], message: str) -> None:
        self.git("add", *(str(p) for p in paths))
        self.git(*self.identity(), "commit", "-q", "-m", message)
        for _ in range(3):
            try:
                self.git("push", "-q", "-u", "origin", "HEAD")
                return
            except subprocess.CalledProcessError:
                self.pull()
        sys.exit("push failed")

    def init(self) -> None:
        added = []
        for folder in ("jobs", "results"):
            keep = self.root / folder / ".gitkeep"
            if not keep.exists():
                keep.parent.mkdir(exist_ok=True)
                keep.write_text("")
                added.append(keep)
        if added:
            self.commit_and_push(added, "queue: add jobs/ and results/")
        print(f"queue ready at {self.root}")

    def submit(self, kind: str, text: str, cwd: str | None, repo: str | None, args: list[str],
               minutes: int | None, label: str | None) -> str:
        self.pull()
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
        job_id = f"{stamp}-{label or kind}"
        path = self.root / "jobs" / f"{job_id}.json"
        n = 2
        while path.exists():  # two jobs with the same label in the same second
            job_id = f"{stamp}-{label or kind}-{n}"
            path = self.root / "jobs" / f"{job_id}.json"
            n += 1
        job: dict[str, object] = {"type": kind, "run" if kind == "shell" else "prompt": text}
        if cwd:
            job["cwd"] = cwd
        if repo:
            job["repo"] = repo
        if args:
            job["args"] = args
        if minutes:
            job["timeout_minutes"] = minutes
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(job, ensure_ascii=False, indent=2) + "\n")
        self.commit_and_push([path], f"job: {job_id}")
        return job_id

    def state(self, job_id: str) -> dict | None:
        for name in ("status.json", "started.json"):
            path = self.root / "results" / job_id / name
            if path.exists():
                return json.loads(path.read_text())
        return None

    def show(self, job_id: str, tail: int = 4000) -> None:
        print(json.dumps(self.state(job_id) or {"id": job_id, "status": "queued"}, ensure_ascii=False, indent=2))
        output = self.root / "results" / job_id / "output.log"
        if output.exists():
            text = output.read_text(errors="replace")
            print("--- output" + (f" (last {tail} chars)" if len(text) > tail else "") + " ---")
            print(text[-tail:])

    def wait(self, job_id: str, minutes: float, interval: float) -> int:
        deadline = time.time() + minutes * 60
        while True:
            self.pull()
            current = self.state(job_id)
            if current and current.get("status") not in (None, "running"):
                self.show(job_id)
                return 0 if current.get("status") == "done" else 1
            if time.time() >= deadline:
                break
            time.sleep(interval)
        print(f"still {(self.state(job_id) or {}).get('status', 'queued')} after {minutes:g} minutes")
        return 2

    def list(self) -> None:
        for path in sorted((self.root / "jobs").glob("*.json")):
            current = self.state(path.stem) or {"status": "queued"}
            print(f"{path.stem:40} {current.get('status', '?'):12} {current.get('exit_code', '')}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--queue", default=os.environ.get("MAC_BRIDGE_QUEUE", "."),
                        help="local clone of the private queue repo (default: $MAC_BRIDGE_QUEUE or .)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("init", help="add jobs/ and results/ to a fresh queue repo")
    for kind in KINDS:
        p = sub.add_parser(kind, help=f"submit a {kind} job")
        p.add_argument("text", help="the command (shell) or the prompt (claude, codex)")
        p.add_argument("--cwd", help="working directory on the Mac (default: a scratch folder)")
        p.add_argument("--repo", help="owner/name to clone or pull into --cwd first")
        p.add_argument("--arg", action="append", default=[], help="extra CLI argument, repeatable")
        p.add_argument("--timeout", type=int, help="minutes before the Mac stops the job (default 120, max 720)")
        p.add_argument("--label", help="short name for the job id")
        p.add_argument("--wait", type=float, metavar="MINUTES", help="wait this long for the result")
    p = sub.add_parser("wait", help="pull until a job has a result")
    p.add_argument("id")
    p.add_argument("--minutes", type=float, default=30)
    p = sub.add_parser("show", help="print a job's status and output")
    p.add_argument("id")
    sub.add_parser("list", help="every job and where it stands")
    a = parser.parse_args()

    queue = Queue(Path(a.queue).expanduser().resolve())
    if not (queue.root / ".git").exists():
        sys.exit(f"{queue.root} is not a git clone of your queue repo (use --queue or MAC_BRIDGE_QUEUE)")
    interval = float(os.environ.get("MAC_BRIDGE_POLL", "20"))

    if a.command == "init":
        queue.init()
        return 0
    if a.command in KINDS:
        job_id = queue.submit(a.command, a.text, a.cwd, a.repo, a.arg, a.timeout, a.label)
        print(job_id)
        return queue.wait(job_id, a.wait, interval) if a.wait else 0
    if a.command == "wait":
        return queue.wait(a.id, a.minutes, interval)
    queue.pull()
    if a.command == "show":
        queue.show(a.id)
    else:
        queue.list()
    return 0


if __name__ == "__main__":
    sys.exit(main())
