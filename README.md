# agent-mac-bridge

[![tests](https://github.com/langju123456/agent-mac-bridge/actions/workflows/test.yml/badge.svg)](https://github.com/langju123456/agent-mac-bridge/actions/workflows/test.yml)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**Let a cloud agent run jobs on your Mac, using nothing but a private Git repo.**

A cloud coding agent (or CI, or another laptop) can't reach your Mac: no SSH, no open ports, no tunnel.
It can push to Git. agent-mac-bridge turns a **private** Git repo into a job queue: the cloud side pushes
`jobs/<id>.json`, a small launchd agent on your Mac pulls every minute, runs the job (a shell command,
Claude Code headless, or Codex headless), and pushes `results/<id>/` back.

![A job submitted from the cloud side, run on the Mac, result read back](docs/demo.svg)

<sub>Recorded by [`docs/make_demo.py`](docs/make_demo.py) against a local bare repo: real commands, real output.</sub>

## How it works

```mermaid
sequenceDiagram
    autonumber
    participant C as Cloud agent / CI<br/>(mb.py)
    participant Q as Private queue repo<br/>(GitHub)
    participant M as Mac<br/>(launchd → bridge.sh)
    C->>Q: push jobs/<id>.json
    loop every minute, then every 5 s within a round
        M->>Q: git pull
    end
    M->>Q: push results/<id>/started.json
    M->>M: run job in its own process group<br/>(cwd checked, timeout enforced)
    M->>Q: push results/<id>/status.json + output.log
    C->>Q: git pull (mb.py wait / show)
```

- **No inbound connection.** The Mac only makes outbound `git pull` / `git push` calls, with the Git
  credentials it already has. No GitHub Actions runner, no tokens stored by this tool.
- **The code is public, the queue is private.** This repo holds the tool. Your jobs and their output live in
  a separate private repo that only you (and the agent you allow) can push to.
- **Plain files as the protocol.** A job is a JSON file, a result is a folder. `git log` of the queue is
  your audit trail.

## Quick start

**1. Create the queue.** Make an empty **private** repo on GitHub, e.g. `you/mac-queue`. Clone it on the
cloud side and add the two folders:

```bash
git clone https://github.com/you/mac-queue && cd mac-queue
python3 /path/to/agent-mac-bridge/mb.py init
```

**2. Install the worker on the Mac:**

```bash
git clone https://github.com/langju123456/agent-mac-bridge ~/.mac-bridge/app
bash ~/.mac-bridge/app/install.sh git@github.com:you/mac-queue.git
```

It clones the queue to `~/.mac-bridge/queue`, writes a launchd agent that starts at login, and prints which
tools (`git`, `python3`, `claude`, `codex`) it can see. To upgrade later:
`git -C ~/.mac-bridge/app pull && bash ~/.mac-bridge/app/install.sh`.

**3. Send jobs** from anywhere that can push to the queue:

```bash
export MAC_BRIDGE_QUEUE=~/mac-queue        # or pass --queue, or run inside the clone

mb.py shell  "uname -a; ollama list" --wait 5
mb.py claude "run the tests and fix what fails" --cwd ~/code/app --repo you/app --wait 60
mb.py codex  "add a usage section to the README" --cwd ~/code/app --wait 60
mb.py list
mb.py show <id>
```

A short job usually comes back in one to two minutes.

## Jobs and results

| field | meaning |
| --- | --- |
| `type` | `shell` (runs `bash -lc`), `claude` (`claude -p`), `codex` (`codex exec`) |
| `run` | the command, for `shell` |
| `prompt` | the instruction, for `claude` and `codex` |
| `cwd` | working folder on the Mac; must be under an allowed root (default `~/code` or `~/.mac-bridge/work`); default is a scratch folder |
| `repo` | optional `owner/name`: clone or pull it into `cwd` first |
| `args` | optional extra CLI arguments. Defaults: claude `--permission-mode acceptEdits`, codex `--sandbox workspace-write --skip-git-repo-check` |
| `timeout_minutes` / `timeout_seconds` | default 120 minutes, max 720; on timeout the job's whole process group is stopped |

`results/<id>/status.json` ends as `done`, `failed`, `refused` (with the reason) or `interrupted`, with the
exit code, start and end time. `output.log` keeps the last 1 MB. `started.json` exists while a job runs.
A job whose process disappears (the Mac slept, rebooted) is marked `interrupted` and **never re-run on its
own**: submit it again if it should run.

| `mb.py` command | what it does |
| --- | --- |
| `init` | add `jobs/` and `results/` to a fresh queue repo |
| `shell` / `claude` / `codex` `TEXT [--cwd] [--repo] [--arg] [--timeout] [--label] [--wait MIN]` | submit a job, optionally wait for it |
| `wait ID [--minutes N]` | pull until the job has a result, print it; exit 0 only if `done` |
| `show ID` | status and the end of the output |
| `list` | every job and where it stands |

## Settings (on the Mac)

`~/.mac-bridge/config` is read at the start of every round:

| setting | default | |
| --- | --- | --- |
| `MAC_BRIDGE_ROOTS` | `~/code:~/.mac-bridge/work` | colon-separated folders a job may run in |
| `MAC_BRIDGE_TYPES` | `shell claude codex` | job types this Mac accepts, e.g. `"claude"` to refuse raw shell |
| `MAC_BRIDGE_PARALLEL` | `6` | jobs running at the same time |
| `MAC_BRIDGE_ROUND` | `270` | seconds one round keeps polling (new jobs start within ~5 s) |
| `MAC_BRIDGE_NAME` / `MAC_BRIDGE_EMAIL` | the queue clone's git config | commit identity of result commits |

Pause: `touch ~/.mac-bridge/PAUSE` (remove it to resume). Log: `~/.mac-bridge/bridge.log`.
Remove: `bash ~/.mac-bridge/app/uninstall.sh`.

## Security: read this before installing

**This is remote command execution by design.** Anyone who can push to the queue repo can run commands on
your Mac as your user. Treat push access to the queue exactly like an SSH key to your machine.

What to do:

- **Keep the queue repo private**, with no collaborators besides you. Never point the worker at a public repo.
- **Give the cloud side a fine-grained token scoped to that one repo** (contents: read and write), with an
  expiry. Not a classic token, not your account.
- **Narrow what a job can do**: set `MAC_BRIDGE_TYPES` (e.g. `claude` only, no raw shell) and keep
  `MAC_BRIDGE_ROOTS` to the folders the agent actually needs.
- **Read the queue's `git log` now and then.** Every job and every result is a commit.
- **Pause it** (`touch ~/.mac-bridge/PAUSE`) when you don't need it.

What the worker enforces: the working folder must sit under an allowed root (paths with `..` and relative
paths are refused); only enabled job types run; unknown types and malformed JSON are refused with a reason;
every job has a timeout that stops its whole process group; an interrupted job is never re-run silently.

What it does **not** protect against:

- A leaked token or a compromised GitHub account that can push to the queue: the attacker gets your user's
  shell. Jobs are not signed.
- A job escaping its working folder. `cwd` is where a job starts, not a sandbox: `cd /` works. For real
  isolation run the worker as a separate macOS user, or only enable `claude` / `codex` with their own sandbox
  settings.
- Secrets in output. Whatever a job prints is committed to the queue repo, including anything sensitive it
  reads. Keep secrets out of job output.
- Prompt injection. A `claude` or `codex` job that reads untrusted content can be steered by it, within the
  permissions you gave that tool.

## Notes and limits

- **macOS privacy (TCC):** a launchd agent can't read `~/Documents`, `~/Desktop` or `~/Downloads`
  (`Operation not permitted`). Keep projects under `~/code`. Granting Full Disk Access to `/bin/bash` works
  but opens it for every bash script, so it isn't recommended.
- **Sleep:** jobs wait while the Mac sleeps or is offline and start when it's back. While a job runs, the
  worker holds a `caffeinate` assertion against idle sleep (closing the lid on battery still sleeps the Mac).
- **Linux:** `bridge.sh` also runs on Linux (the tests run there); start it from cron or a systemd timer
  instead of `install.sh`.
- Written for the stock macOS bash 3.2; needs `git` and `python3` on the Mac.

## Tests

```bash
python3 -m pytest -q tests
```

The suite runs the whole loop offline: a bare Git repo plays the queue, one clone plays the cloud side, and
`bridge.sh` runs real rounds on the machine. It covers results, exit codes, refusals (folders, types, bad
JSON), timeouts that kill the whole process group, pause, interrupted jobs, parallel jobs and `mb.py wait`.
CI runs it on Ubuntu and on macOS (bash 3.2).

## License

[MIT](LICENSE)
