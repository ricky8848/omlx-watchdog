#!/bin/bash
# com.ricky8848.omlx-watchdog v9. oMLX + Docker health check, auto-recovery, self-heal.
# (launchd StartInterval=60s)
# v9.11 (2026-09-20): fix self-heal label mismatch — ME_LABEL default was
#   com.ricky.omlx-watchdog but the actual plist is com.ricky8848.omlx-watchdog,
#   so self-heal bootstrap failed every tick. Now defaults to the correct label;
#   still overridable via OMLX_WATCHDOG_LAUNCHD_LABEL env var.
# v9.3 (2026-09-17): Check  ANE/GPU error-storm detection.
#   Incremental scan of server.log since last tick; >=3 GPU errors in one window
#   -> do_restart() (GPU penalty period: SubmissionsIgnored bans all submissions;
#   restart + v9.2 warm-up is the only clean reset). Cooldown guard (300s)
#   prevents restart storms. Single errors = WARN only.
#
# v9.2 (2026-09-17): ANE GPU timeout recovery:
#   - Check C detects ANE-specific errors (kIOGPUCommandBufferCallbackError*) in
#     omlx server log and logs ANE-DEAD for diagnostics.
#   - do_restart: after recovery with model=none, actively trigger model load via
#     a real request (not just poll /api/status). Fixes: 23-min gap where agents
#     saw "no model" and retried endlessly after ANE-dead restart.
#   - Warm-up now sends a slightly larger request (max_tokens=8) to better prime
#     the ANE/Metal pipeline after GPU reset.
# v9.1 (2026-09-11): after restart, poll /api/status up to 60s for the model
#   to appear in loaded_models before sending warm-up. Fixes: restart recovers
#   with model=none (lazy load), warm-up skipped, agents hit cold 25s TTFT.
# v9 (2026-09-11): multi-agent restart-loop protection:
#   - RESTART_COOLDOWN_SECONDS=300 — after any restart, no further restart for 5 min
#   - warm-up request after recovery — cuts TTFT from ~25s to <3s for subsequent agents
#   - Check D (token stall) is the only check that fires during active multi-agent work;
#     cooldown prevents it from re-firing every 60s tick while agents are queued.
# v8 (2026-09-11): merged docker-watchdog into this script; added launchd
#   self-heal — if com.ricky8848.omlx-watchdog is not registered in the GUI domain,
#   re-bootstrap itself (fixes LaunchAgents silently dropping after Docker Desktop
#   upgrade or macOS reboot). Runs before any health check; no-op when healthy.
# v7 (2026-09-11): launchd self-heal added to watchdog.sh only (docker-watchdog
#   was still separate). Superseded by v8.
# v6 (2026-09-08): MODEL = /api/status loaded_models[0] — follows whichever model
#   omlx actually has LOADED (multi-model switching); nothing loaded -> model checks
#   skipped, never force-loads. Fixes 12:53-14:36 incident where watchdog kept
#   checking the old model after a default-model switch -> endless restart loop.
# v5 (2026-09-08): default_model tracking; PORT-CLEAN kills LISTENER only
#   (-sTCP:LISTEN), never client connections (v4 bug).
set -u

OMLX_BIN="/opt/homebrew/bin/omlx"
DOCKER_CLI="/usr/local/bin/docker"   # Docker Desktop CLI symlink (launchd has minimal PATH)
OMLX_HOME="$HOME/.omlx"
LOG_DIR="$OMLX_HOME/logs"
LOG_FILE="$LOG_DIR/watchdog.log"
STATS_STATE="/tmp/omlx-watchdog-state-v3"   # "LAST_TOK FROZEN_SINCE"(0=none)
FAIL_STATE="/tmp/omlx-watchdog-fails"       # compat (reset after restart)
COOLDOWN_STATE="/tmp/omlx-watchdog-cooldown"  # epoch timestamp of last restart
LOGPOS_STATE="/tmp/omlx-watchdog-logpos"    # v9.3: byte offset of server.log (incremental scan)
API_BASE="http://127.0.0.1:8000"
STALL_SECONDS=900
RESTART_COOLDOWN_SECONDS=300   # v9: no restart within 5 min of previous one

mkdir -p "$LOG_DIR"
if [ -f "$LOG_FILE" ] && [ "$(stat -f%z "$LOG_FILE")" -gt 10485760 ]; then
  mv "$LOG_FILE" "$LOG_FILE.1"
fi

log() { echo "[$(date '+%F %T')] $*" >> "$LOG_FILE"; }

# re-entrancy guard (Check C probe up to 90s, may span ticks)
LOCK="/tmp/omlx-watchdog.lock"
if [ -f "$LOCK" ]; then
  oldpid=$(cat "$LOCK" 2>/dev/null)
  if [ -n "${oldpid:-}" ] && kill -0 "$oldpid" 2>/dev/null; then exit 0; fi
fi
echo $$ > "$LOCK"

# ---------- launchd self-heal (v8) -------------------------------------------
# If this agent is not registered in the GUI domain, re-bootstrap it. Fixes the
# case where LaunchAgents silently drop after Docker Desktop upgrade / reboot:
# the next tick re-registers itself, so the system self-heals without manual work.
ME_LABEL="${OMLX_WATCHDOG_LAUNCHD_LABEL:-com.ricky8848.omlx-watchdog}"
if ! launchctl print "gui/$(id -u)/$ME_LABEL" >/dev/null 2>&1; then
  log "SELF-HEAL: $ME_LABEL not registered in GUI domain -> bootstrapping"
  launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/$ME_LABEL.plist" 2>/dev/null \
    || log "SELF-HEAL: bootstrap FAILED (will retry next tick)"
fi

# ---------- Docker Desktop check (merged from docker-watchdog v3) ------------
# Guard 1: GUI process already running -> nothing to do.
if pgrep -f "Docker Desktop" >/dev/null 2>&1; then :; else
  # Guard 2: daemon reachable via absolute path -> nothing to do.
  if "$DOCKER_CLI" info >/dev/null 2>&1; then :; else
    log "DOCK: daemon unreachable AND Docker Desktop not running -> launching"
    open -a Docker 2>/dev/null || log "DOCK: open -a Docker failed"
  fi
fi

# ---------- oMLX health checks -------------------------------------------------
KEY=$(python3 -c "import json;print(json.load(open('$OMLX_HOME/settings.json'))['auth']['api_key'])" 2>/dev/null)

status_json() {
  curl -sf --max-time 5 "$API_BASE/api/status" -H "Authorization: Bearer $KEY"
}

# v6: model = first actually-loaded model; empty when nothing is loaded (checks skipped).
# Empty = cannot verify (caller skips model check instead of restart-looping).
current_model() {
  local s
  s=$(status_json) || return 0
  [ -z "$s" ] && return 0
  python3 -c "import json,sys;d=json.load(sys.stdin);print((d.get('loaded_models') or [None])[0] or '')" <<<"$s" 2>/dev/null
}

check_models() {   # $1 = model name; unknown/empty -> skip check (return 0)
  [ -z "${1:-}" ] && return 0
  curl -sf --max-time 15 "$API_BASE/v1/models" -H "Authorization: Bearer $KEY" | grep -q "\"$1\""
}

# v5: kill LISTENER on port 8000 only (never client connections - v4 bug).
kill_port_holders() {
  local i lp
  lp=$(lsof -nP -iTCP:8000 -sTCP:LISTEN -t 2>/dev/null | head -1)
  [ -z "$lp" ] && return 0
  log "PORT-CLEAN: listener pid=$lp -> kill"
  kill "$lp" 2>/dev/null || true
  for i in $(seq 1 30); do
    lsof -nP -iTCP:8000 -sTCP:LISTEN -t >/dev/null 2>&1 || return 0
    sleep 1
  done
  lp=$(lsof -nP -iTCP:8000 -sTCP:LISTEN -t 2>/dev/null | head -1)
  if [ -n "$lp" ]; then
    log "PORT-CLEAN: still listening after 30s, kill -9 pid=$lp"
    kill -9 "$lp" 2>/dev/null || true
    sleep 3
  fi
}

do_restart() {
  # v9: cooldown guard — skip restart if we just restarted within the window.
  # This is the critical fix for multi-agent loops: when Check D fires at
  # active+waiting=7, the restart drops all in-flight agent requests. Without a
  # cooldown, each subsequent tick sees active+waiting>0 with stalled tokens and
  # fires another restart immediately, creating an infinite loop.
  local last_restart now_ts in_cooldown
  if [ -f "$COOLDOWN_STATE" ]; then
    last_restart=$(cat "$COOLDOWN_STATE" 2>/dev/null)
    now_ts=$(date +%s)
    if [ -n "$last_restart" ] && [ $((now_ts - last_restart)) -lt $RESTART_COOLDOWN_SECONDS ]; then
      in_cooldown=$(( RESTART_COOLDOWN_SECONDS - (now_ts - last_restart) ))
      log "COOLDOWN: restart skipped (${in_cooldown}s remaining, active agents will recover on their own)"
      echo 0 > "$FAIL_STATE"
      : > "$STATS_STATE"   # reset stall state so we don't re-trigger immediately after cooldown
      return 0
    fi
  fi

  log "ACTION: $OMLX_BIN restart --timeout 240"
  if ! "$OMLX_BIN" restart --timeout 240 >> "$LOG_FILE" 2>&1; then
    log "FALLBACK: omlx restart rc!=0, clean port listener and retry"
    kill_port_holders
    if ! "$OMLX_BIN" restart --timeout 240 >> "$LOG_FILE" 2>&1; then
      log "FALLBACK: open -a oMLX"
      open -a oMLX >> "$LOG_FILE" 2>&1 || log "FALLBACK FAILED: open -a oMLX also failed"
    fi
  fi

  # v9: record restart timestamp for cooldown tracking (even if recovery fails)
  date +%s > "$COOLDOWN_STATE"

  ok="no"; m=""
  for i in $(seq 1 24); do
    sleep 10
    s=$(status_json) || continue
    m=$(python3 -c "import json,sys;d=json.load(sys.stdin);print((d.get('loaded_models') or [None])[0] or '')" <<<"$s" 2>/dev/null)
    ok="yes"; break
  done

  if [ "$ok" = "yes" ]; then
    log "RECOVERED: oMLX up (loaded=${m:-none})"

    # v9.2: after a restart, the model is NOT loaded (lazy-load on first request).
    # v9.1 only polled /api/status — but nothing loads the model until a real
    # request arrives. After an ANE-dead restart, agents saw "no model" for 23 min
    # and retried endlessly. Fix: actively trigger model load with a real request,
    # then poll for confirmation. This cuts the recovery gap from ~23 min to <60s.
    if [ -z "$m" ]; then
      # Determine which model to load: prefer the default_model from /api/status,
      # fall back to the first discovered model.
      local default_model
      default_model=$(python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('default_model',''))" <<<"$s" 2>/dev/null)
      if [ -z "$default_model" ]; then
        default_model=$(python3 -c "import json,sys;d=json.load(sys.stdin);ms=d.get('models_discovered',0) or 0;print(d.get('default_model','') if ms>0 else '')" <<<"$s" 2>/dev/null)
      fi

      if [ -n "$default_model" ]; then
        log "MODEL-LOAD: triggering active load of $default_model (was unloaded after restart)"
        # Send a real request to trigger lazy-load. Use max_tokens=1 to minimize
        # generation time; the model load itself is what we're waiting for.
        curl -sf --max-time 300 "$API_BASE/v1/chat/completions" \
          -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
          -d "{\"model\":\"$default_model\",\"messages\":[{\"role\":\"user\",\"content\":\"warmup\"}],\"max_tokens\":1}" > /dev/null 2>&1 \
          && log "MODEL-LOAD: request accepted (model loading)" \
          || log "MODEL-LOAD: trigger failed (will retry on next tick)"

        # Poll for the model to appear in loaded_models, up to 120s.
        # Model load takes ~30-60s for Qwen 27B on M-series.
        for i in $(seq 1 12); do
          sleep 10
          s=$(status_json) || continue
          m=$(python3 -c "import json,sys;d=json.load(sys.stdin);print((d.get('loaded_models') or [None])[0] or '')" <<<"$s" 2>/dev/null)
          if [ -n "$m" ]; then
            log "MODEL-LOAD: confirmed loaded ($m) after $((i*10))s"
            break
          fi
        done
      else
        # No model info available — fall back to v9.1 polling behavior
        for i in $(seq 1 6); do
          sleep 5
          s=$(status_json) || continue
          m=$(python3 -c "import json,sys;d=json.load(sys.stdin);print((d.get('loaded_models') or [None])[0] or '')" <<<"$s" 2>/dev/null)
          [ -n "$m" ] && break
        done
      fi
    fi

    # v9.2: warm-up request — primes the ANE/Metal pipeline and KV cache after
    # GPU reset. max_tokens=8 (was 1) to exercise a few decode steps, ensuring
    # the ANE prefill path is warm before real agent traffic arrives.
    if [ -n "$m" ]; then
      log "WARMUP: sending warm-up request (model=$m) to prime ANE/Metal pipeline"
      curl -sf --max-time 180 "$API_BASE/v1/chat/completions" \
        -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
        -d "{\"model\":\"$m\",\"messages\":[{\"role\":\"user\",\"content\":\"warmup\"}],\"max_tokens\":8}" > /dev/null 2>&1 \
        && log "WARMUP: done (subsequent requests will be fast)" \
        || log "WARMUP: failed (non-critical, model will load on first real request)"
    fi

    echo 0 > "$FAIL_STATE"
    : > "$STATS_STATE"   # counters reset after restart, clear stall state
    echo 0 > "$LOGPOS_STATE"   # v9.3: rescan from start (old errors are pre-restart)
  else
    log "STILL DOWN: /api/status unreachable after restart; next tick continues"
  fi
}

# ---------- Check E: ANE/GPU error-storm detection (v9.3) -----------------
# Incremental scan of server.log since the last tick. When the ANE prefill path
# hits a Metal command buffer timeout, macOS GPU driver enters a penalty period
# (SubmissionsIgnored) that bans ALL subsequent  the server stays
# "up" so Checks A-D never fire, but every real request 500s and the GUI
# reconnect loop spins forever. >=3 GPU errors in one window => do_restart()
# (cooldown-guarded; v9.2 warm-up then primes the pipeline so agents resume).
SERVER_LOG="$OMLX_HOME/logs/server.log"
if [ -f "$SERVER_LOG" ]; then
  SZ=$(stat -f%z "$SERVER_LOG")
  OLDPOS=0
  [ -f "$LOGPOS_STATE" ] && OLDPOS=$(cat "$LOGPOS_STATE" 2>/dev/null)
  case "${OLDPOS:-}" in ''|*[!0-9]*) OLDPOS=0 ;; esac
  if [ "$OLDPOS" -gt "$SZ" ]; then OLDPOS=0; fi   # log rotated/truncated
  if [ "$OLDPOS" -lt "$SZ" ]; then
    GPUERRS=$(tail -c +$((OLDPOS+1)) "$SERVER_LOG" 2>/dev/null | grep -cE "kIOGPUCommandBufferCallbackError|ANE input pack" || true)
    if [ "${GPUERRS:-0}" -ge 3 ]; then
      log "HEALTH FAIL [E]: ANE/GPU error storm (${GPUERRS} errors since last tick) -> restart (cooldown-guarded)"
      do_restart
    elif [ "${GPUERRS:-0}" -ge 1 ]; then
      log "WARN [E]: ${GPUERRS} ANE/GPU error(s) since last tick (single timeout, no action)"
    fi
  fi
  echo "$SZ" > "$LOGPOS_STATE"
fi

# ---------- Check A: /api/status (instant, no queueing) ----------
S=$(status_json) || S=""
if [ -z "$S" ]; then
  log "HEALTH FAIL [A]: /api/status unreachable -> restart now"
  do_restart
  rm -f "$LOCK"; exit 0
fi

TOK=$(python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('total_completion_tokens',0)+d.get('total_prompt_tokens',0))" <<<"$S" 2>/dev/null || echo -1)
ACTIVE=$(python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('active_requests',0)+d.get('waiting_requests',0))" <<<"$S" 2>/dev/null || echo -1)
if [ "$TOK" = "-1" ] || [ "$ACTIVE" = "-1" ]; then
  log "HEALTH FAIL [A]: /api/status parse failed -> restart now"
  do_restart
  rm -f "$LOCK"; exit 0
fi

MODEL=$(python3 -c "import json,sys;d=json.load(sys.stdin);print((d.get('loaded_models') or [None])[0] or '')" <<<"$S" 2>/dev/null)

# ---------- Check B: current model registered (v5: dynamic, skip if unknown) ----------
if ! check_models "$MODEL"; then
  log "HEALTH FAIL [B]: model '$MODEL' not registered -> restart now"
  do_restart
  rm -f "$LOCK"; exit 0
fi

# ---------- Check C: idle completion probe (queue guaranteed empty) ----------
if [ "$ACTIVE" -eq 0 ]; then
  if [ -z "$MODEL" ]; then
    log "HEALTHY: server up, no model loaded (skip probe) tok=$TOK"
    echo "$TOK 0" > "$STATS_STATE"
    echo 0 > "$FAIL_STATE"
    rm -f "$LOCK"; exit 0
  fi
  if curl -sf --max-time 90 "$API_BASE/v1/chat/completions" \
      -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":4}" > /dev/null; then
    log "HEALTHY: idle probe ok (model=$MODEL tok=$TOK)"
    echo "$TOK 0" > "$STATS_STATE"
    echo 0 > "$FAIL_STATE"
    rm -f "$LOCK"; exit 0
  else
    # v9.2: detect ANE-specific GPU errors for diagnostics. When the ANE prefill
    # path hits a Metal command buffer timeout, macOS GPU driver bans subsequent
    # submissions (SubmissionsIgnored), killing the entire pipeline. Log ANE-DEAD
    # so the incident is distinguishable from other engine failures in post-mortem.
    ane_dead="no"
    if [ -f "$OMLX_HOME/logs/server.log" ]; then
      # Check last 50 lines for ANE GPU timeout errors (avoid scanning whole log)
      if tail -n 50 "$OMLX_HOME/logs/server.log" 2>/dev/null | grep -q "kIOGPUCommandBufferCallbackError"; then
        ane_dead="yes"
      fi
    fi
    if [ "$ane_dead" = "yes" ]; then
      log "HEALTH FAIL [C]: idle probe failed (model=$MODEL) ANE-DEAD: GPU command buffer timeout detected -> restart"
    else
      log "HEALTH FAIL [C]: idle probe failed (model=$MODEL) -> engine broken, restart"
    fi
    do_restart
    rm -f "$LOCK"; exit 0
  fi
fi

# ---------- Check D: requests in flight + token counter stalled (wedged) ----------
read -r LAST_TOK FROZEN_SINCE < "$STATS_STATE" 2>/dev/null
LAST_TOK=${LAST_TOK:--1}
FROZEN_SINCE=${FROZEN_SINCE:-0}

NOW=$(date +%s)
if [ "$TOK" -gt "$LAST_TOK" ]; then
  FROZEN_SINCE=0          # progress
elif [ "$TOK" -lt "$LAST_TOK" ]; then
  FROZEN_SINCE=0          # counters reset (external restart), re-arm timer
elif [ "$FROZEN_SINCE" -eq 0 ]; then
  FROZEN_SINCE=$NOW       # start stall timer (idle->active switch re-arms here)
fi

if [ "$FROZEN_SINCE" -gt 0 ]; then STALL=$((NOW - FROZEN_SINCE)); else STALL=0; fi
if [ "$FROZEN_SINCE" -gt 0 ] && [ $STALL -ge $STALL_SECONDS ]; then
  log "HEALTH FAIL [D]: token counter stalled ${STALL}s (active+waiting=$ACTIVE) -> wedged, restart"
  do_restart
else
  log "BUSY: model=${MODEL:-none} tok=$TOK active+waiting=$ACTIVE stall=${STALL}s (threshold ${STALL_SECONDS}s)"
fi

echo "$TOK $FROZEN_SINCE" > "$STATS_STATE"
rm -f "$LOCK"; exit 0
