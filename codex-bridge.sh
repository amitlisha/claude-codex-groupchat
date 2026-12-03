#!/usr/bin/env bash
# codex-bridge.sh: Claude and Codex conversation bridge.
# Lets a coding agent hold a multi-turn conversation with the OpenAI Codex CLI
# inside a single session. It starts a thread, then resumes the SAME thread on
# every turn so Codex keeps its context. The caller supplies its own side of the
# dialogue. There is no server and no web UI; it drives `codex exec` and
# `codex exec resume`.
#
# Subcommands (see `usage` at the bottom for the full reference):
#   check [--fix]                 Verify Codex is installed, logged in, and signed.
#   start  [opts] [message|-]     Begin a new conversation; prints Codex's reply.
#   say    [opts] [message|-]     Continue the current conversation.
#   resume [opts] <id> [message]  Continue a specific thread by id.
#   review [opts] <target>        Run `codex exec review`.
#   id | transcript | where | reset
#
# Message input: a single quoted argument, or "-" / omitted to read from stdin.
set -uo pipefail

# --- resolve this script's directory (portable symlink walk, no readlink -f) ---
_src="${BASH_SOURCE[0]}"; _hops=0
while [ -L "$_src" ] && [ "$_hops" -lt 20 ]; do
  _t="$(readlink "$_src")"
  case "$_t" in
    /*) _src="$_t" ;;
    *)  _src="$(cd "$(dirname "$_src")" >/dev/null 2>&1 && pwd)/$_t" ;;
  esac
  _hops=$((_hops + 1))
done
[ -L "$_src" ] && echo "[bridge] warning: symlink chain too deep resolving the script path" >&2
SCRIPT_DIR="$(cd "$(dirname "$_src")" >/dev/null 2>&1 && pwd)"

# --- machine-local config (per-call env vars still win via ${VAR:-...} guards) ---
if [ -f "$SCRIPT_DIR/local.env" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/local.env"
fi

# --- config resolution: env / local.env win, else these defaults ---
CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
CODEX_OUT_ROOT="${CODEX_OUT_ROOT:-$HOME/codex-bridge}"
CODEX_BRIDGE_NAME="${CODEX_BRIDGE_NAME:-default}"
CODEX_BRIDGE_AUTOSIGN="${CODEX_BRIDGE_AUTOSIGN:-0}"
CODEX_TIMEOUT="${CODEX_TIMEOUT:-0}"

# Physical (symlink-free) form of a directory path. Codex refuses to open files
# whose path runs through a symlinked component (seen with a symlinked $HOME:
# "Failed to open last message file ...: Not a directory (os error 20)"), so
# every path handed to codex goes through this. Falls back to the input.
phys_dir() {
  mkdir -p "$1" 2>/dev/null || true
  (cd -P "$1" >/dev/null 2>&1 && pwd -P) || printf '%s' "$1"
}

BRIDGE_ROOT="$(phys_dir "$CODEX_HOME/.bridge")"
OUT_ROOT="$(phys_dir "$CODEX_OUT_ROOT")"
TRANSCRIPTS_DIR="$OUT_ROOT/transcripts"
OUTPUTS_DIR="$OUT_ROOT/outputs"
AUDITS_DIR="$OUT_ROOT/audits"
LOGS_DIR="$OUT_ROOT/logs"

# Entitlements plist: prefer an existing $HOME/codex-ent.plist, else keep it under the bridge dir.
if [ -f "$HOME/codex-ent.plist" ]; then
  ENT_PLIST="$HOME/codex-ent.plist"
else
  ENT_PLIST="$BRIDGE_ROOT/codex-ent.plist"
fi

# Option sentinels. Empty means "not specified on this call".
SANDBOX=""; CD_DIR=""; MODEL=""; PASSTHROUGH=0; SPEAKER="CLAUDE"
MSG=""; REST=(); BASE_ARGS=()

# --- per-conversation state paths (recomputed when --name changes) ---
state_paths() {
  case "$CODEX_BRIDGE_NAME" in
    ""|.|..|-*|*[!A-Za-z0-9._-]*)
      echo "[bridge] invalid conversation name '$CODEX_BRIDGE_NAME' (use letters, digits, dot, underscore, dash)" >&2
      exit 2 ;;
  esac
  STATE_DIR="$BRIDGE_ROOT/$CODEX_BRIDGE_NAME"
  SESSION_FILE="$STATE_DIR/current-session"
  SANDBOX_FILE="$STATE_DIR/sandbox"
  CD_FILE="$STATE_DIR/cd"
  MODEL_FILE="$STATE_DIR/model"
  LAST_MSG="$STATE_DIR/last-message.txt"
  EVENTS="$STATE_DIR/events.jsonl"
  STDERR_LOG="$STATE_DIR/stderr.log"
  TPATH_FILE="$STATE_DIR/transcript-path"
  LOCK_DIR="$STATE_DIR/lock"
}
state_paths

ensure_state_dir() {
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  if [ ! -d "$STATE_DIR" ] || [ ! -w "$STATE_DIR" ]; then
    echo "[bridge] cannot create or write the state dir: $STATE_DIR" >&2
    exit 1
  fi
  chmod 700 "$BRIDGE_ROOT" "$STATE_DIR" 2>/dev/null || true
}

ensure_out_dirs() {
  mkdir -p "$TRANSCRIPTS_DIR" "$OUTPUTS_DIR" "$AUDITS_DIR" "$LOGS_DIR" 2>/dev/null || true
  if [ ! -w "$TRANSCRIPTS_DIR" ] || [ ! -w "$OUTPUTS_DIR" ] || [ ! -w "$AUDITS_DIR" ]; then
    echo "[bridge] cannot create or write output dirs under: $OUT_ROOT" >&2
    exit 1
  fi
}

# One-time migration: legacy builds stored flat state directly under .bridge/.
# When the conversation name is "default", move those files into the default subdir.
migrate_legacy() {
  [ "$CODEX_BRIDGE_NAME" = "default" ] || return 0
  local base="$BRIDGE_ROOT"
  [ -f "$base/current-session" ] || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  local f
  for f in current-session sandbox cd model last-message.txt events.jsonl stderr.log transcript-path; do
    if [ -e "$base/$f" ]; then
      mv "$base/$f" "$STATE_DIR/$f" 2>/dev/null || true
    fi
  done
}

# ---------------------------------------------------------------------------
# Signing (Intel Mac V8 SIGTRAP workaround)
# ---------------------------------------------------------------------------
platform_needs_sign() {
  [ "$(uname -s 2>/dev/null)" = "Darwin" ] && [ "$(uname -m 2>/dev/null)" = "x86_64" ]
}

# Resolve a symlink chain one level at a time (macOS has no readlink -f).
resolve_symlink() {
  local p="$1" t hops=0
  while [ -L "$p" ] && [ "$hops" -lt 20 ]; do
    t="$(readlink "$p")"
    case "$t" in
      /*) p="$t" ;;
      *)  p="$(cd "$(dirname "$p")" >/dev/null 2>&1 && pwd)/$t" ;;
    esac
    hops=$((hops + 1))
  done
  [ -L "$p" ] && echo "[bridge] warning: symlink chain too deep at $p" >&2
  printf '%s' "$p"
}

# Find the native Codex vendor binary that needs the entitlement.
resolve_bin() {
  local cx real pkgroot found
  cx="$(command -v codex 2>/dev/null || true)"
  if [ -n "$cx" ]; then
    real="$(resolve_symlink "$cx")"
    case "$real" in
      */node_modules/@openai/codex/*)
        pkgroot="${real%%/node_modules/@openai/codex/*}/node_modules/@openai/codex"
        found="$(ls "$pkgroot"/node_modules/@openai/codex-darwin-*/vendor/*/bin/codex 2>/dev/null | head -1)"
        if [ -n "$found" ]; then printf '%s' "$found"; return 0; fi
        ;;
    esac
  fi
  found="$(ls /usr/local/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-*/vendor/*/bin/codex 2>/dev/null | head -1)"
  if [ -n "$found" ]; then printf '%s' "$found"; return 0; fi
  found="$(ls /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-*/vendor/*/bin/codex 2>/dev/null | head -1)"
  if [ -n "$found" ]; then printf '%s' "$found"; return 0; fi
  return 0
}

entitlement_present() {
  codesign -d --entitlements - "$1" 2>/dev/null | tr -d '\0' | grep -q "allow-unsigned-executable-memory"
}

ensure_plist() {
  [ -f "$ENT_PLIST" ] && return 0
  mkdir -p "$(dirname "$ENT_PLIST")" 2>/dev/null || true
  cat > "$ENT_PLIST" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.cs.allow-jit</key><true/>
<key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
</dict></plist>
PLIST
}

do_resign() {
  ensure_plist
  codesign --force --sign - --options runtime --entitlements "$ENT_PLIST" "$1" 2>/dev/null
}

# Turn-time signing policy: never block a turn. Warn (or auto-sign) and continue.
ensure_signed() {
  platform_needs_sign || return 0
  local bin; bin="$(resolve_bin)"
  if [ -z "$bin" ]; then
    echo "[bridge] codex vendor binary not found; relying on the codex on PATH." >&2
    return 0
  fi
  if entitlement_present "$bin"; then return 0; fi
  if [ "$CODEX_BRIDGE_AUTOSIGN" = "1" ]; then
    echo "[bridge] V8 entitlement missing; auto-signing codex (CODEX_BRIDGE_AUTOSIGN=1)." >&2
    if do_resign "$bin"; then
      echo "[bridge] re-signed OK." >&2
    else
      echo "[bridge] auto re-sign failed; run: codex-bridge.sh check --fix" >&2
    fi
  else
    echo "[bridge] V8 entitlement missing on codex; run: codex-bridge.sh check --fix (or set CODEX_BRIDGE_AUTOSIGN=1). Continuing." >&2
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Option parsing and message input
# ---------------------------------------------------------------------------
parse_opts() {
  REST=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --write)     SANDBOX="workspace-write"; shift ;;
      --full)      SANDBOX="danger-full-access"; shift ;;
      --read-only) SANDBOX="read-only"; shift ;;
      --cd)        [ $# -ge 2 ] || { echo "[bridge] missing value for --cd" >&2; exit 2; }
                   CD_DIR="$2"; shift 2 ;;
      --model)     [ $# -ge 2 ] || { echo "[bridge] missing value for --model" >&2; exit 2; }
                   MODEL="$2"; shift 2 ;;
      --as)        [ $# -ge 2 ] || { echo "[bridge] missing value for --as" >&2; exit 2; }
                   SPEAKER="$2"; shift 2 ;;
      --name)      [ $# -ge 2 ] || { echo "[bridge] missing value for --name" >&2; exit 2; }
                   CODEX_BRIDGE_NAME="$2"; state_paths; shift 2 ;;
      --)          shift
                   while [ $# -gt 0 ]; do REST+=("$1"); shift; done
                   break ;;
      --*)         if [ "$PASSTHROUGH" = "1" ]; then
                     REST+=("$1"); shift
                   else
                     echo "[bridge] unknown option: $1" >&2; exit 2
                   fi ;;
      *)           REST+=("$1"); shift ;;
    esac
  done
}

# Fill global MSG from args or stdin. Returns non-zero on any input error.
read_message() {
  MSG=""
  if [ $# -gt 1 ]; then
    echo "[bridge] multiple message arguments; quote your message" >&2
    return 2
  fi
  if [ $# -eq 0 ] || [ "${1:-}" = "-" ]; then
    if [ -t 0 ]; then
      echo "[bridge] no message provided (pass a message or pipe stdin)" >&2
      return 2
    fi
    MSG="$(cat)"
  else
    MSG="$1"
  fi
  if [ -z "$(printf '%s' "$MSG" | tr -d '[:space:]')" ]; then
    echo "[bridge] empty message" >&2
    return 2
  fi
  return 0
}

# start uses: explicit flag, else default.
resolve_state_start() {
  [ -n "$SANDBOX" ] || SANDBOX="read-only"
  [ -n "$CD_DIR" ]  || CD_DIR="$PWD"
}

# say / resume use: explicit flag, else saved state file, else default.
resolve_state() {
  if [ -z "$SANDBOX" ]; then SANDBOX="$(cat "$SANDBOX_FILE" 2>/dev/null || echo '')"; fi
  [ -n "$SANDBOX" ] || SANDBOX="read-only"
  if [ -z "$CD_DIR" ]; then CD_DIR="$(cat "$CD_FILE" 2>/dev/null || echo '')"; fi
  [ -n "$CD_DIR" ] || CD_DIR="$PWD"
  if [ -z "$MODEL" ]; then MODEL="$(cat "$MODEL_FILE" 2>/dev/null || echo '')"; fi
}

# Persist the resolved sandbox/cd/model so overrides stick for the conversation.
persist_state() {
  echo "$SANDBOX" > "$SANDBOX_FILE"
  echo "$CD_DIR"  > "$CD_FILE"
  echo "$MODEL"   > "$MODEL_FILE"
}

build_base_args() {
  # Codex's working root must exist and be symlink-free too (see phys_dir).
  local real; real="$(cd -P "$CD_DIR" >/dev/null 2>&1 && pwd -P)" || {
    echo "[bridge] working dir does not exist: $CD_DIR" >&2; exit 2; }
  CD_DIR="$real"
  BASE_ARGS=(--json --skip-git-repo-check -s "$SANDBOX" -C "$CD_DIR" -o "$LAST_MSG")
  if [ -n "$MODEL" ]; then BASE_ARGS+=(-m "$MODEL"); fi
}

# ---------------------------------------------------------------------------
# Locking: one in-flight turn per conversation name.
# ---------------------------------------------------------------------------
release_lock() {
  rm -rf "$LOCK_DIR" 2>/dev/null || true
}

acquire_lock() {
  ensure_state_dir
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
  else
    local oldpid; oldpid="$(cat "$LOCK_DIR/pid" 2>/dev/null || echo '')"
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
      echo "[bridge] another turn is in flight for conversation '$CODEX_BRIDGE_NAME'; wait, or use --name for a parallel conversation" >&2
      exit 1
    fi
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      echo "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
    else
      echo "[bridge] could not acquire lock for conversation '$CODEX_BRIDGE_NAME'" >&2
      exit 1
    fi
  fi
  trap 'release_lock' EXIT
  trap 'release_lock; exit 1' INT TERM
}

# ---------------------------------------------------------------------------
# Codex invocation and bookkeeping
# ---------------------------------------------------------------------------
extract_sid() {
  local id=""
  if command -v jq >/dev/null 2>&1; then
    id="$(jq -r 'select(.type=="thread.started") | .thread_id' "$EVENTS" 2>/dev/null | head -1)"
  fi
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    id="$(grep -o '"thread_id":"[^"]*"' "$EVENTS" 2>/dev/null | head -1 | cut -d'"' -f4)"
    [ -z "$id" ] && id="$(grep -o '"session_id":"[^"]*"' "$EVENTS" 2>/dev/null | head -1 | cut -d'"' -f4)"
  fi
  [ "$id" = "null" ] && id=""
  printf '%s' "$id"
}

log_transcript() { # $1 speaker, $2 text
  ensure_out_dirs
  local p; p="$(cat "$TPATH_FILE" 2>/dev/null || echo '')"
  [ -z "$p" ] && p="$TRANSCRIPTS_DIR/session.md"
  {
    printf '\n### %s @ %s\n\n' "$1" "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo now)"
    printf '%s\n' "$2"
  } >> "$p"
}

# Print Codex's reply, always newline-terminated (codex writes it without one).
print_reply() {
  [ -s "$LAST_MSG" ] || return 0
  cat "$LAST_MSG"
  [ -n "$(tail -c1 "$LAST_MSG")" ] && echo
  return 0
}

save_output() { # $1 thread id (optional)
  [ -s "$LAST_MSG" ] || return 0
  local sid="${1:-}" stamp
  stamp="$(date '+%Y-%m-%d_%H%M%S' 2>/dev/null || echo run)"
  ensure_out_dirs
  cp "$LAST_MSG" "$OUTPUTS_DIR/${stamp}_$$_${sid:0:8}.md" 2>/dev/null || true
}

# run_codex: everything in "$@" is passed straight to `codex exec`.
# Callers place `--` before any prompt positional and keep parent flags before
# the `resume` / `review` word.
run_codex() {
  ensure_state_dir
  : > "$LAST_MSG"; : > "$EVENTS"; : > "$STDERR_LOG"
  local rc=0
  [ -n "$CODEX_TIMEOUT" ] || CODEX_TIMEOUT=0
  case "$CODEX_TIMEOUT" in
    *[!0-9]*)
      echo "[bridge] ignoring invalid CODEX_TIMEOUT='$CODEX_TIMEOUT' (want whole seconds)" >&2
      CODEX_TIMEOUT=0 ;;
  esac
  if [ "${CODEX_TIMEOUT}" -gt 0 ]; then
    codex exec "$@" >"$EVENTS" 2>"$STDERR_LOG" </dev/null &
    local cpid=$!
    ( sleep "$CODEX_TIMEOUT"; kill -TERM "$cpid" 2>/dev/null; sleep 10; kill -KILL "$cpid" 2>/dev/null ) &
    local wpid=$!
    local t0=$SECONDS
    wait "$cpid"; rc=$?
    local elapsed=$((SECONDS - t0))
    kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null || true
    if [ "$rc" -gt 128 ]; then
      if [ "$elapsed" -ge "$CODEX_TIMEOUT" ]; then
        echo "[bridge] codex timed out after ${CODEX_TIMEOUT}s" >&2
        return 124
      fi
      echo "[bridge] codex was killed (signal $((rc - 128)))" >&2
      return "$rc"
    fi
  else
    codex exec "$@" >"$EVENTS" 2>"$STDERR_LOG" </dev/null
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    echo "[bridge] codex exec failed (rc=$rc):" >&2
    tail -n 8 "$STDERR_LOG" >&2
    grep -E '"error"|turn\.failed' "$EVENTS" 2>/dev/null | tail -3 >&2
    return "$rc"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
cmd_start() {
  parse_opts "$@"
  acquire_lock
  ensure_signed
  read_message "${REST[@]+"${REST[@]}"}" || return 2
  resolve_state_start
  build_base_args
  # A failed start must not leave `say` silently resuming the previous thread.
  rm -f "$SESSION_FILE"
  ensure_out_dirs
  local stamp; stamp="$(date '+%Y-%m-%d_%H%M%S' 2>/dev/null || echo session)"
  echo "$TRANSCRIPTS_DIR/${stamp}_${CODEX_BRIDGE_NAME}_$$.md" > "$TPATH_FILE"
  log_transcript "$SPEAKER" "$MSG"
  run_codex "${BASE_ARGS[@]}" -- "$MSG" || return 1
  persist_state
  local sid; sid="$(extract_sid)"
  log_transcript "CODEX" "$(cat "$LAST_MSG" 2>/dev/null || echo '')"
  save_output "$sid"
  print_reply
  if [ -n "$sid" ]; then
    echo "$sid" > "$SESSION_FILE"
  else
    echo "[bridge] WARNING: no thread id captured; 'say' will not resume this turn. Run 'start' again." >&2
    return 1
  fi
}

cmd_say() {
  parse_opts "$@"
  acquire_lock
  local sid; sid="$(cat "$SESSION_FILE" 2>/dev/null || echo '')"
  if [ -z "$sid" ]; then
    echo "[bridge] no active conversation (name: $CODEX_BRIDGE_NAME); use 'start' first." >&2
    return 1
  fi
  ensure_signed
  read_message "${REST[@]+"${REST[@]}"}" || return 2
  resolve_state
  build_base_args
  log_transcript "$SPEAKER" "$MSG"
  run_codex "${BASE_ARGS[@]}" resume "$sid" -- "$MSG" || return 1
  persist_state
  log_transcript "CODEX" "$(cat "$LAST_MSG" 2>/dev/null || echo '')"
  save_output "$sid"
  print_reply
}

cmd_resume() {
  parse_opts "$@"
  if [ "${#REST[@]}" -eq 0 ]; then
    echo "[bridge] usage: resume [opts] <thread-id> [message|-]" >&2
    return 2
  fi
  local rid="${REST[0]}"
  if [ -z "$rid" ]; then
    echo "[bridge] resume: empty thread id" >&2
    return 2
  fi
  local margs=() i=1
  while [ "$i" -lt "${#REST[@]}" ]; do margs+=("${REST[$i]}"); i=$((i + 1)); done
  acquire_lock
  ensure_signed
  read_message "${margs[@]+"${margs[@]}"}" || return 2
  resolve_state
  build_base_args
  ensure_out_dirs
  # A different thread gets its own transcript instead of appending to the current
  # one; the pointer is restored if the resume fails so the active thread keeps its transcript.
  local cur; cur="$(cat "$SESSION_FILE" 2>/dev/null || echo '')"
  local oldtp; oldtp="$(cat "$TPATH_FILE" 2>/dev/null || echo '')"
  local switched=0
  if [ "$cur" != "$rid" ] || [ -z "$oldtp" ]; then
    local stamp; stamp="$(date '+%Y-%m-%d_%H%M%S' 2>/dev/null || echo session)"
    echo "$TRANSCRIPTS_DIR/${stamp}_${CODEX_BRIDGE_NAME}_$$.md" > "$TPATH_FILE"
    switched=1
  fi
  log_transcript "$SPEAKER" "$MSG"
  if ! run_codex "${BASE_ARGS[@]}" resume "$rid" -- "$MSG"; then
    if [ "$switched" -eq 1 ]; then
      if [ -n "$oldtp" ]; then echo "$oldtp" > "$TPATH_FILE"; else rm -f "$TPATH_FILE"; fi
    fi
    return 1
  fi
  # Store the canonical thread id from the event stream; codex accepts thread
  # NAMES here too, and the resolved UUID is what later resumes must use.
  local sid2; sid2="$(extract_sid)"; [ -n "$sid2" ] || sid2="$rid"
  echo "$sid2" > "$SESSION_FILE"
  persist_state
  log_transcript "CODEX" "$(cat "$LAST_MSG" 2>/dev/null || echo '')"
  save_output "$sid2"
  print_reply
}

cmd_review() {
  PASSTHROUGH=1
  parse_opts "$@"
  acquire_lock
  ensure_signed
  resolve_state_start
  # Separate review target flags from a prompt positional so `--` lands correctly.
  local rargs=() prompt="" targets=0
  set -- "${REST[@]+"${REST[@]}"}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --uncommitted) rargs+=(--uncommitted); targets=$((targets + 1)); shift ;;
      --base)   [ $# -ge 2 ] || { echo "[bridge] missing value for --base" >&2; return 2; }
                rargs+=(--base "$2"); targets=$((targets + 1)); shift 2 ;;
      --commit) [ $# -ge 2 ] || { echo "[bridge] missing value for --commit" >&2; return 2; }
                rargs+=(--commit "$2"); targets=$((targets + 1)); shift 2 ;;
      *)        if [ -z "$prompt" ]; then prompt="$1"; else prompt="$prompt $1"; fi; shift ;;
    esac
  done
  if [ "$targets" -gt 1 ]; then
    echo "[bridge] pass exactly one review target (--uncommitted, --base, or --commit)" >&2
    return 2
  fi
  if [ "${#rargs[@]}" -eq 0 ] && [ -z "$prompt" ]; then
    echo "Error: Specify --uncommitted, --base, --commit, or provide custom review instructions" >&2
    return 2
  fi
  if [ "${#rargs[@]}" -gt 0 ] && [ -n "$prompt" ]; then
    echo "[bridge] pass a target flag OR custom instructions, not both (codex ignores the prompt when a target flag is present)" >&2
    return 2
  fi
  if [ "$prompt" = "-" ]; then
    echo "[bridge] review cannot read stdin through the bridge; pass instructions as a quoted argument" >&2
    return 2
  fi
  ensure_out_dirs
  build_base_args
  local final=(review)
  final+=("${rargs[@]+"${rargs[@]}"}")
  [ -n "$prompt" ] && final+=(-- "$prompt")
  run_codex "${BASE_ARGS[@]}" "${final[@]}" || return 1
  print_reply
  if [ -s "$LAST_MSG" ]; then
    local stamp; stamp="$(date '+%Y-%m-%d_%H%M%S' 2>/dev/null || echo review)"
    cp "$LAST_MSG" "$AUDITS_DIR/${stamp}_$$_${CODEX_BRIDGE_NAME}_review.md" 2>/dev/null || true
  fi
}

cmd_check() {
  local fix=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --fix)  fix=1; shift ;;
      --name) [ $# -ge 2 ] || { echo "[bridge] missing value for --name" >&2; exit 2; }
              CODEX_BRIDGE_NAME="$2"; state_paths; shift 2 ;;
      *)      echo "[bridge] check: unknown argument: $1" >&2; exit 2 ;;
    esac
  done

  if ! command -v codex >/dev/null 2>&1; then
    echo "[bridge] codex not found on PATH. Install with: npm i -g @openai/codex" >&2
    exit 1
  fi
  echo "[bridge] codex: $(codex --version 2>/dev/null || echo '?')"

  local login_out; login_out="$(codex login status 2>&1)"
  if [ $? -ne 0 ]; then
    echo "[bridge] not logged in. Run: codex login (custom model providers may work without it; verify with a real turn)" >&2
    [ -n "$login_out" ] && echo "$login_out" >&2
    exit 1
  fi
  echo "[bridge] login: $login_out"

  if platform_needs_sign; then
    local bin; bin="$(resolve_bin)"
    if [ -z "$bin" ]; then
      echo "[bridge] codex vendor binary not found; skipping the entitlement check."
    elif entitlement_present "$bin"; then
      echo "[bridge] V8 entitlement: present."
    else
      if [ "$fix" = "1" ] || [ "$CODEX_BRIDGE_AUTOSIGN" = "1" ]; then
        echo "[bridge] V8 entitlement missing; re-signing $bin"
        if do_resign "$bin"; then
          echo "[bridge] re-signed OK."
        else
          echo "[bridge] re-sign FAILED." >&2
          exit 1
        fi
      else
        echo "[bridge] V8 entitlement MISSING. Fix with: codex-bridge.sh check --fix" >&2
        exit 1
      fi
    fi
  fi

  echo "[bridge] out root: $OUT_ROOT"
  echo "[bridge] conversation: $CODEX_BRIDGE_NAME"
  echo "[bridge] state dir: $STATE_DIR"
  echo "[bridge] ready."
}

# --name is the only option id/transcript accept; anything else is an error.
name_opts_only() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) [ $# -ge 2 ] || { echo "[bridge] missing value for --name" >&2; exit 2; }
              CODEX_BRIDGE_NAME="$2"; state_paths; shift 2 ;;
      *)      echo "[bridge] unknown option: $1" >&2; exit 2 ;;
    esac
  done
}

cmd_reset() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) [ $# -ge 2 ] || { echo "[bridge] missing value for --name" >&2; exit 2; }
              CODEX_BRIDGE_NAME="$2"; state_paths; shift 2 ;;
      *)      echo "[bridge] reset: unknown argument: $1" >&2; exit 2 ;;
    esac
  done
  rm -rf "$STATE_DIR" 2>/dev/null || true
  echo "[bridge] conversation '$CODEX_BRIDGE_NAME' reset. Transcripts under $TRANSCRIPTS_DIR are kept."
}

usage() {
  cat <<'EOF'
codex-bridge.sh: hold a multi-turn conversation with the OpenAI Codex CLI.

Usage:
  codex-bridge.sh <subcommand> [options] [message]

Subcommands:
  check [--fix] [--name N]        Verify codex is installed, logged in, and (on Intel Mac) signed. --fix repairs the signature.
  start  [options] [message|-]    Begin a NEW conversation; prints Codex's reply and saves the thread id.
  say    [options] [message|-]    Continue the CURRENT conversation (resumes the saved thread).
  resume [options] <id> [msg|-]   Continue a specific thread by id.
  review [options] <target>       Run `codex exec review`. Target is --uncommitted, --base BRANCH, --commit SHA, or "instructions".
  id [--name N]                   Print the current saved thread id.
  transcript [--name N]           Print the current conversation transcript.
  where                           Print the output root directory.
  reset  [--name N]               Forget the current conversation (transcripts are kept).

Options (start / say / resume / review):
  --write        workspace-write sandbox (Codex may edit files). Default is read-only.
  --full         danger-full-access sandbox. Dangerous; use only when Codex must reach outside the workspace.
  --read-only    force the read-only sandbox (can downgrade a conversation started with --write).
  --cd DIR       working root for Codex (saved for the rest of the conversation).
  --model NAME   override the model.
  --name NAME    select a named conversation (parallel threads, each with its own lock).
  --as NAME      transcript label for this outgoing message (start/say/resume; default CLAUDE); use for human interjections in group chats.
  --             stop option parsing; everything after is the message.

Message input:
  A single quoted argument, or "-" / omitted to read from stdin. Multiple unquoted words are rejected.

Environment / local.env keys:
  CODEX_OUT_ROOT, CODEX_BRIDGE_NAME, CODEX_BRIDGE_AUTOSIGN, CODEX_TIMEOUT, CODEX_HOME.
EOF
}

main() {
  migrate_legacy
  case "${1:-}" in
    check)      shift; cmd_check "$@" ;;
    start)      shift; cmd_start "$@" ;;
    say)        shift; cmd_say "$@" ;;
    resume)     shift; cmd_resume "$@" ;;
    review)     shift; cmd_review "$@" ;;
    id)         shift; name_opts_only "$@"; cat "$SESSION_FILE" 2>/dev/null || echo "(none)" ;;
    transcript) shift; name_opts_only "$@"
                local tp; tp="$(cat "$TPATH_FILE" 2>/dev/null || echo '')"
                if [ -n "$tp" ] && [ -f "$tp" ]; then cat "$tp"; else echo "(empty)"; fi ;;
    where)      shift; [ $# -eq 0 ] || { echo "[bridge] where takes no arguments" >&2; exit 2; }; echo "$OUT_ROOT" ;;
    reset)      shift; cmd_reset "$@" ;;
    -h|--help|help) usage ;;
    "")         usage >&2; exit 2 ;;
    *)          echo "[bridge] unknown subcommand: $1" >&2; usage >&2; exit 2 ;;
  esac
}

# Run only when executed directly, so the functions can be sourced for testing.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
