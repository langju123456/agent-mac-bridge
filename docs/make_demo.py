#!/usr/bin/env python3
"""Record a real round trip against a local bare repo and draw it as docs/demo.svg.

Nothing here touches GitHub or a real queue: a bare repo in a temp folder plays the private queue, one clone
plays the cloud side, and bridge.sh runs one round on this machine. The commands and outputs in the picture are
the ones this script actually ran; only the temp paths are shortened.

    python3 docs/make_demo.py
"""

from __future__ import annotations

import html
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run(args: list[str], env: dict, cwd: Path | None = None) -> str:
    return subprocess.run(args, env=env, cwd=cwd, check=True, capture_output=True, text=True).stdout


def record() -> list[tuple[str, str]]:
    """Returns (kind, text) lines: kind is 'cmd', 'out', or 'note'."""
    lines: list[tuple[str, str]] = []
    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = Path(tmp_name)
        home, bare, cloud = tmp / "home", tmp / "queue.git", tmp / "cloud"
        bridge_home = home / ".mac-bridge"
        mac = bridge_home / "queue"
        (home / "code").mkdir(parents=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("MAC_BRIDGE_")}
        env.update(HOME=str(home), BRIDGE_HOME=str(bridge_home), MAC_BRIDGE_ROUND="0", MAC_BRIDGE_WAIT_JOBS="1",
                   MAC_BRIDGE_POLL="0.2", GIT_CONFIG_NOSYSTEM="1")
        run(["git", "init", "-q", "--bare", "-b", "main", str(bare)], env)
        for clone in (cloud, mac):
            run(["git", "clone", "-q", str(bare), str(clone)], env)
            run(["git", "-C", str(clone), "config", "user.name", "Demo"], env)
            run(["git", "-C", str(clone), "config", "user.email", "demo@example.com"], env)
            run(["git", "-C", str(clone), "checkout", "-q", "-B", "main"], env)
        mb = [sys.executable, str(ROOT / "mb.py"), "--queue", str(cloud)]
        run(mb + ["init"], env)
        run(["git", "-C", str(mac), "pull", "-q", "origin", "main"], env)
        run(["git", "-C", str(mac), "branch", "-q", "--set-upstream-to=origin/main", "main"], env)

        command = 'python3 -c "print(sum(range(10**6)))"'
        lines.append(("note", "# cloud side: no access to the Mac, only to the private queue repo"))
        lines.append(("cmd", f"mb.py shell '{command}' --cwd ~/code/demo --label hello"))
        job = run(mb + ["shell", command, "--cwd", "~/code/demo", "--label", "hello"], env).strip()
        lines.append(("out", job))
        lines.append(("note", "# Mac side: the launchd agent pulls, runs the job, pushes results/" + job + "/"))
        run(["/bin/bash" if Path("/bin/bash").exists() else "bash", str(ROOT / "bridge.sh")], env)
        lines.append(("cmd", f"mb.py wait {job}"))
        out = run(mb + ["wait", job, "--minutes", "0.1"], env)
        status_text, _, log_text = out.partition("--- output ---")
        status = json.loads(status_text)
        keep = {k: status[k] for k in ("id", "type", "status", "exit_code", "timed_out") if k in status}
        for line in json.dumps(keep, indent=2).splitlines():
            lines.append(("out", line))
        lines.append(("out", "--- output ---"))
        for line in log_text.strip().splitlines():
            lines.append(("out", line))
        lines.append(("cmd", "mb.py list"))
        for line in run(mb + ["list"], env).splitlines():
            lines.append(("out", re.sub(r"\s+", "  ", line.strip())))
    return lines


def draw(lines: list[tuple[str, str]], path: Path) -> None:
    line_h, pad, top = 22, 22, 46
    longest = max(len(text) + (2 if kind == "cmd" else 0) for kind, text in lines)
    width = max(760, int(longest * 8.5) + 2 * pad)
    height = top + pad + line_h * len(lines) + pad
    colour = {"cmd": "#E6EDF3", "out": "#9DA7B3", "note": "#7EE787"}
    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}" '
        'role="img" aria-label="agent-mac-bridge round trip: submit a job, the Mac runs it, read the result">',
        "<style>",
        ".t{font:14px ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;white-space:pre}",
        ".l{opacity:0;animation:show .01s linear forwards}",
        "@keyframes show{to{opacity:1}}",
        "@media (prefers-reduced-motion:reduce){.l{opacity:1;animation:none}}",
        "</style>",
        f'<rect width="{width}" height="{height}" rx="10" fill="#0D1117"/>',
        '<circle cx="22" cy="22" r="6" fill="#FF5F57"/><circle cx="42" cy="22" r="6" fill="#FEBC2E"/>'
        '<circle cx="62" cy="22" r="6" fill="#28C840"/>',
    ]
    delay = 0.3
    for i, (kind, text) in enumerate(lines):
        y = top + pad + i * line_h
        shown = ("$ " + text) if kind == "cmd" else text
        delay += 1.0 if kind in ("cmd", "note") else 0.12
        parts.append(f'<text class="t l" x="{pad}" y="{y}" fill="{colour[kind]}" '
                     f'style="animation-delay:{delay:.2f}s">{html.escape(shown)}</text>')
    parts.append("</svg>")
    path.write_text("\n".join(parts) + "\n")


if __name__ == "__main__":
    out = ROOT / "docs" / "demo.svg"
    draw(record(), out)
    print(f"wrote {out}")
