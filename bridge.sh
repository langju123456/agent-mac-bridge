#!/bin/bash
# agent-mac-bridge worker. One round: pull the private queue repo, run new jobs/*.json on this machine,
# push results/<id>/ back. launchd (see install.sh) starts a round every minute; a round keeps polling
# for MAC_BRIDGE_ROUND seconds so a job pushed mid-round starts within ~5 s.
#
# A job is a JSON file in the queue repo's jobs/ folder:
#   shell   run a command                     {"type":"shell","cwd":"~/code/x","run":"bash scripts/a.sh"}
#   claude  run Claude Code headless          {"type":"claude","cwd":"~/code/x","prompt":"..."}
#   codex   run Codex headless (codex exec)   {"type":"codex","cwd":"~/code/x","prompt":"..."}
# Optional: "repo":"owner/name" (clone or pull into cwd first), "args":[...],
#           "timeout_minutes":N (default 120, max 720) or "timeout_seconds":N.
#
# Settings (environment, or KEY=value lines in $BRIDGE_HOME/config):
#   MAC_BRIDGE_ROOTS     colon-separated folders a job may run in   (default: ~/code and $BRIDGE_HOME/work)
#   MAC_BRIDGE_TYPES     job types this machine accepts            (default: "shell claude codex")
#   MAC_BRIDGE_PARALLEL  jobs that may run at the same time         (default: 6)
#   MAC_BRIDGE_ROUND     seconds one round keeps polling            (default: 270)
#   MAC_BRIDGE_NAME / MAC_BRIDGE_EMAIL   commit identity            (default: the queue repo's git config)
# touch $BRIDGE_HOME/PAUSE to stop taking jobs. Written for the stock macOS bash 3.2; also runs on Linux.
set -o pipefail

BRIDGE_HOME="${BRIDGE_HOME:-$HOME/.mac-bridge}"
# shellcheck disable=SC1091
[ -f "$BRIDGE_HOME/config" ] && . "$BRIDGE_HOME/config"
QUEUE="${MAC_BRIDGE_QUEUE:-$BRIDGE_HOME/queue}"
LOCK="$BRIDGE_HOME/lock"
LOG="$BRIDGE_HOME/bridge.log"
GITLOCK="$BRIDGE_HOME/gitlock"       # every change to the queue's work tree or history happens under this lock
ROOTS="${MAC_BRIDGE_ROOTS:-$HOME/code:$BRIDGE_HOME/work}"
TYPES="${MAC_BRIDGE_TYPES:-shell claude codex}"
MAX_PARALLEL="${MAC_BRIDGE_PARALLEL:-6}"
ROUND_SECONDS="${MAC_BRIDGE_ROUND:-270}"
MAX_LOG_BYTES=1048576
export GIT_TERMINAL_PROMPT=0  # never wait for a password nobody will type

# Codex may only exist inside a desktop app bundle, not on PATH.
if ! command -v codex >/dev/null 2>&1; then
  for c in /Applications/*.app/Contents/Resources/codex-cli/bin/codex /Applications/*.app/Contents/Resources/codex \
           "$HOME"/.codex/plugins/.plugin-appserver/codex-cli/bin/codex; do
    if [ -x "$c" ]; then PATH="$PATH:$(dirname "$c")"; export PATH; break; fi
  done
fi

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >>"$LOG"; }
iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
mtime() { if [ "$(uname)" = Darwin ]; then stat -f %m "$1"; else stat -c %Y "$1"; fi; }
host_name() { hostname -s 2>/dev/null || hostname; }

[ -f "$BRIDGE_HOME/PAUSE" ] && exit 0
mkdir -p "$BRIDGE_HOME/work"
if ! mkdir "$LOCK" 2>/dev/null; then
  # Another round holds the lock. If its process is gone (killed, rebooted), the lock is stale: take it over.
  holder="$(cat "$LOCK/pid" 2>/dev/null)"
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then exit 0; fi
  if [ -z "$holder" ] && [ $(( $(date +%s) - $(mtime "$LOCK") )) -lt 60 ]; then exit 0; fi  # just being created
  rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ >"$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT
trap 'exit 143' TERM INT HUP

cd "$QUEUE" || { log "queue repo missing at $QUEUE"; exit 1; }
NAME="${MAC_BRIDGE_NAME:-$(git config user.name || echo agent-mac-bridge)}"
EMAIL="${MAC_BRIDGE_EMAIL:-$(git config user.email || echo agent-mac-bridge@localhost)}"

git_lock() {  # wait for the queue lock; a lock older than 3 minutes is left over from a killed process
  local waited=0 since
  while ! mkdir "$GITLOCK" 2>/dev/null; do
    since="$(mtime "$GITLOCK" 2>/dev/null || date +%s)"
    if [ $(( $(date +%s) - since )) -gt 180 ]; then rm -rf "$GITLOCK"; continue; fi
    sleep 1; waited=$((waited + 1))
    if [ "$waited" -gt 600 ]; then log "queue lock: gave up after 600 s"; return 1; fi
  done
}
git_unlock() { rm -rf "$GITLOCK"; }

# Jobs of an earlier round may still be running and publishing: take the lock for this pull too.
git_lock || exit 0
pulled=true; git pull --rebase -q 2>>"$LOG" || pulled=false
git_unlock
$pulled || { log "git pull failed"; exit 0; }

publish() {  # $1 commit message; the caller holds git_lock
  git add results/ >/dev/null 2>&1
  git diff --cached --quiet && return 0
  git -c user.name="$NAME" -c user.email="$EMAIL" commit -q -m "$1"
  local i
  for i in 1 2 3; do
    git push -q 2>>"$LOG" && return 0
    git pull --rebase -q 2>>"$LOG"
    sleep 3
  done
  log "push failed: $1"
}

field() {  # $1 job file, $2 key -> value (strings as-is, lists one item per line); empty if missing
  python3 - "$1" "$2" <<'PY'
import json, sys
value = json.load(open(sys.argv[1])).get(sys.argv[2])
if isinstance(value, list):
    print("\n".join(str(v) for v in value))
elif value is not None:
    print(value)
PY
}

status() {  # $1 file, then key=value pairs; numbers and true/false stay JSON literals
  python3 - "$@" <<'PY'
import json, sys
out = {}
for pair in sys.argv[2:]:
    key, _, value = pair.partition("=")
    if value in ("true", "false"):
        out[key] = value == "true"
    elif value.lstrip("-").isdigit():
        out[key] = int(value)
    else:
        out[key] = value
json.dump(out, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
PY
}

clone_url() {  # owner/name -> URL in the same scheme the queue was cloned with
  case "$(git -C "$QUEUE" remote get-url origin)" in
    git@*) echo "git@github.com:$1.git" ;;
    *) echo "https://github.com/$1.git" ;;
  esac
}

allowed_cwd() {  # $1 absolute path -> success if it is one of ROOTS or below one
  local IFS=: root
  for root in $ROOTS; do
    root="${root/#\~/$HOME}"; root="${root%/}"
    [ -n "$root" ] || continue
    case "$1" in "$root"|"$root/"*) return 0 ;; esac
  done
  return 1
}

allowed_type() {  # $1 type -> success if this machine accepts it
  case " $TYPES " in *" $1 "*) return 0 ;; esac
  return 1
}

refuse() {  # $1 id, $2 reason
  git_lock || return
  mkdir -p "results/$1"
  status "results/$1/status.json" id="$1" status=refused reason="$2" finished_at="$(iso)" host="$(host_name)"
  log "job $1 refused: $2"
  publish "bridge: $1 refused"
  git_unlock
}

run_job() {  # $1 job file, $2 id; runs in the background, one per job
  local job="$1" id="$2" out="results/$2"
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$job" 2>/dev/null; then
    refuse "$id" "job file is not valid JSON"; return
  fi
  local type cwd repo run prompt timeout_min timeout_s
  type="$(field "$job" type)"; cwd="$(field "$job" cwd)"; repo="$(field "$job" repo)"
  run="$(field "$job" run)"; prompt="$(field "$job" prompt)"
  timeout_min="$(field "$job" timeout_minutes)"; timeout_s="$(field "$job" timeout_seconds)"
  case "$timeout_min" in ''|*[!0-9]*) timeout_min=120 ;; esac
  case "$timeout_s" in ''|*[!0-9]*) timeout_s=$((timeout_min * 60)) ;; esac
  [ "$timeout_s" -gt 43200 ] && timeout_s=43200
  [ -n "$cwd" ] || cwd="$BRIDGE_HOME/work/$id"
  cwd="${cwd/#\~/$HOME}"

  case "$type" in
    shell|claude|codex) ;;
    *) refuse "$id" "unknown type: $type"; return ;;
  esac
  allowed_type "$type" || { refuse "$id" "type $type is not enabled on this machine"; return; }
  case "$cwd" in
    *..*) refuse "$id" "cwd may not contain .."; return ;;
    /*) ;;
    *) refuse "$id" "cwd must be an absolute path or start with ~"; return ;;
  esac
  allowed_cwd "$cwd" || { refuse "$id" "cwd must be under one of: $ROOTS"; return; }
  case "$type" in
    shell) [ -n "$run" ] || { refuse "$id" "shell job needs run"; return; } ;;
    *) [ -n "$prompt" ] || { refuse "$id" "$type job needs prompt"; return; } ;;
  esac

  local started host
  started="$(iso)"; host="$(host_name)"
  git_lock || return
  mkdir -p "$out"
  status "$out/started.json" id="$id" type="$type" status=running started_at="$started" host="$host"
  publish "bridge: $id started"
  git_unlock
  log "job $id ($type) in $cwd"

  local log_file="$BRIDGE_HOME/work/$id.log"
  : >"$log_file"
  if [ -n "$repo" ]; then
    if [ -d "$cwd/.git" ]; then
      git -C "$cwd" pull --rebase -q >>"$log_file" 2>&1 || echo "[bridge] git pull in $cwd failed" >>"$log_file"
    else
      mkdir -p "$(dirname "$cwd")"
      git clone -q "$(clone_url "$repo")" "$cwd" >>"$log_file" 2>&1 || echo "[bridge] git clone $repo failed" >>"$log_file"
    fi
  fi
  mkdir -p "$cwd"

  local args=() line
  while IFS= read -r line; do [ -n "$line" ] && args+=("$line"); done < <(field "$job" args)
  if [ "${#args[@]}" -eq 0 ]; then
    case "$type" in
      claude) args=(--permission-mode acceptEdits) ;;
      codex) args=(--sandbox workspace-write --skip-git-repo-check) ;;
    esac
  fi

  set -m  # the job gets its own process group, so a timeout stops everything it started
  case "$type" in
    shell)  ( cd "$cwd" && exec bash -lc "$run" ) </dev/null >>"$log_file" 2>&1 & ;;
    claude) ( cd "$cwd" && exec claude -p "$prompt" "${args[@]}" ) </dev/null >>"$log_file" 2>&1 & ;;
    codex)  ( cd "$cwd" && exec codex exec "${args[@]}" "$prompt" ) </dev/null >>"$log_file" 2>&1 & ;;
  esac
  local pid=$! deadline=$(( $(date +%s) + timeout_s )) timed_out=false
  set +m
  # Keep a Mac from idle-sleeping while the job runs (closing the lid on battery still sleeps it).
  command -v caffeinate >/dev/null 2>&1 && caffeinate -i -w "$pid" >/dev/null 2>&1 &
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      timed_out=true
      echo "[bridge] stopped after $timeout_s seconds" >>"$log_file"
      kill -TERM -- "-$pid" 2>/dev/null; sleep 5; kill -KILL -- "-$pid" 2>/dev/null
      break
    fi
    sleep 1
  done
  wait "$pid" 2>/dev/null
  local code=$?
  local result=failed
  [ "$code" = 0 ] && [ "$timed_out" = false ] && result=done
  git_lock || return
  mkdir -p "$out"
  tail -c "$MAX_LOG_BYTES" "$log_file" >"$out/output.log"
  status "$out/status.json" id="$id" type="$type" status="$result" exit_code="$code" timed_out="$timed_out" \
    started_at="$started" finished_at="$(iso)" host="$host"
  rm -f "$out/started.json"
  log "job $id finished: exit $code, timed out $timed_out"
  publish "bridge: $id finished (exit $code)"
  git_unlock
  rm -f "$BRIDGE_HOME/work/$id.pid" "$BRIDGE_HOME/work/$id.claimed"
}

running() {  # jobs of this or an earlier round whose process is still alive
  local n=0 f
  for f in "$BRIDGE_HOME"/work/*.pid; do
    [ -e "$f" ] && kill -0 "$(cat "$f" 2>/dev/null)" 2>/dev/null && n=$((n + 1))
  done
  echo "$n"
}

end=$(( $(date +%s) + ROUND_SECONDS ))
while :; do
  for job in jobs/*.json; do
    [ -e "$job" ] || continue
    id="$(basename "$job" .json)"
    [ -f "results/$id/status.json" ] && continue
    pidf="$BRIDGE_HOME/work/$id.pid"
    if [ -f "$pidf" ] && kill -0 "$(cat "$pidf" 2>/dev/null)" 2>/dev/null; then continue; fi  # running
    if [ -f "$BRIDGE_HOME/work/$id.claimed" ] && [ ! -f "$pidf" ]; then continue; fi  # being launched
    if [ -f "results/$id/started.json" ] || [ -f "$pidf" ]; then
      # Started earlier and its process is gone without a result (machine slept, rebooted, agent reinstalled).
      # Never re-run on its own: submit it again under a new id if it should run.
      if git_lock; then
        mkdir -p "results/$id"
        status "results/$id/status.json" id="$id" status=interrupted finished_at="$(iso)" host="$(host_name)"
        rm -f "results/$id/started.json"
        publish "bridge: $id interrupted"
        git_unlock
      fi
      rm -f "$pidf" "$BRIDGE_HOME/work/$id.claimed"
      continue
    fi
    [ "$(running)" -ge "$MAX_PARALLEL" ] && break
    touch "$BRIDGE_HOME/work/$id.claimed"
    ( trap - EXIT; run_job "$job" "$id" ) &
    echo $! >"$pidf"
  done
  [ "$(date +%s)" -ge "$end" ] && break
  sleep 5
  if git_lock; then git pull --rebase -q 2>>"$LOG"; git_unlock; fi  # new jobs, and results of other jobs
done
# Tests (and anyone running a single round by hand) can wait for this round's jobs before the script exits.
[ -n "$MAC_BRIDGE_WAIT_JOBS" ] && wait
exit 0
