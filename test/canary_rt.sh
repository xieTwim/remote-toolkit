#!/usr/bin/env bash
# canary_rt — remote-toolkit's first tests (2026-08-02).
#
# `rt` had none. It is the tool that decides which code a GPU job launches and which results come
# back, and every claim about it was a claim about a live host nobody could re-run.
#
# The trick that makes it testable offline: `rt` is sourced (its `main` is guarded), `_ssh` is
# stubbed to CAPTURE the command string instead of sending it, and the captured string is then
# EXECUTED locally under a scratch HOME. So these are not assertions about a regex — the same
# shell text the remote would run is run here, and its recorded exit code is read back exactly
# the way `rt logs` reads it.
#
#   test/canary_rt.sh          # exit 0 iff every invariant holds
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RT="$(dirname "$HERE")/rt"
PASS=0; FAIL=0

chk() { # chk <name> <condition-result> [detail]
  if [ "$2" = "0" ]; then printf '  ok   %s\n' "$1"; PASS=$((PASS+1))
  else printf '  FAIL %s\n' "$1"; [ -n "${3:-}" ] && printf '         %s\n' "$3"; FAIL=$((FAIL+1)); fi
}

echo "remote-toolkit canary"

# ── harness ───────────────────────────────────────────────────────────────────
# Source rt with a fake profile so _init_profile's globals exist. Nothing here touches ~/.config.
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
export RT_HOME="$SCRATCH/conf"
mkdir -p "$RT_HOME/h"
cat > "$RT_HOME/h/host.conf" <<'EOF'
REMOTE_HOST=example-host
REMOTE_USER=nobody
EOF
cat > "$RT_HOME/h/p.conf" <<'EOF'
LOCAL_DIR=/tmp/nowhere
REMOTE_DIR=/remote/proj
EOF

# shellcheck disable=SC1090
# `rt` sets `-euo pipefail` at its top, and sourcing applies that to THIS shell. `-e` must go
# back off: half these checks call a function expecting a NON-ZERO return, and under `-e` the
# first one would kill the runner silently — which it did, taking blocks 4-6 with it.
set +e
source "$RT" 2>/dev/null
set +e
RT_PROFILE="h/p"; RT_SESSION_PREFIX="rt_h_p_bg_"; REMOTE_DIR="$SCRATCH/proj"
# `rt` keeps `set -u`, and several checks stub load_config away, so the globals it
# would have set have to exist here or an unrelated unbound-variable error kills the run.
REMOTE_HOST="example-host"; REMOTE_USER="nobody"; LOCAL_DIR="$SCRATCH/local"
mkdir -p "$REMOTE_DIR"

CAPTURED=""
# Capture the LAUNCH specifically, not simply the last thing handed to _ssh: `_exec_bg` now
# verifies the session's existence after creating it, so the last call is the probe. The probe
# answers 0 here; the failure it exists to catch is exercised at 1e/1f below.
_ssh() { case "$*" in *'tmux new-session'*) CAPTURED="$*" ;; esac; return 0; }
info() { :; }                                 # quiet

# ── 1. a background job's recorded status is the COMMAND's, not tee's ─────────
#
# `{ cmd; } 2>&1 | tee log; echo "EXIT_CODE=$?"` records TEE's status. tee essentially always
# succeeds, so every background job that ever started was recorded EXIT_CODE=0 and listed by
# `rt logs` as [DONE] — including one that died on its first line. Found 2026-08-02 by a
# de-correlated read of a tool that had never been audited.
#
# The captured tmux argument is extracted and RUN, so this pins behaviour, not wording.
# The tmux argument is recovered by letting a SHELL parse the captured line — a stub `tmux`
# whose last argv element is the payload — rather than by peeling quotes with string surgery.
# That is exactly what the remote shell does with the string ssh hands it, so what runs below is
# what would run there. Surgery on the quotes would be a test of my own peeling.
#
# That shell is a FRESH `sh` with the stub `tmux` on PATH, not an `eval` in this runner: an eval
# expands the payload's variables against the RUNNER's own (`$cmd`, `$r`), which hides exactly
# the early expansion 1g pins. It runs in the scratch HOME because the launch line writes the job
# script under `~` before tmux starts, and that must never be the real ~/.rt_logs.
TMUX_PAYLOAD=""
mkdir -p "$SCRATCH/bgbin"
cat > "$SCRATCH/bgbin/tmux" <<EOF
#!/bin/sh
for a; do last=\$a; done
printf '%s' "\$last" > '$SCRATCH/tmux_payload'
EOF
chmod +x "$SCRATCH/bgbin/tmux"

emit() { # emit <command> -> sets TMUX_PAYLOAD to what the remote shell would run
  CAPTURED=""; TMUX_PAYLOAD=""; rm -f "$SCRATCH/tmux_payload"
  _exec_bg "$1" "probe" >/dev/null 2>&1
  ( cd "$SCRATCH/home" && HOME="$SCRATCH/home" PATH="$SCRATCH/bgbin:$PATH" sh -c "$CAPTURED" ) >/dev/null 2>&1
  TMUX_PAYLOAD="$(cat "$SCRATCH/tmux_payload" 2>/dev/null)"
}

run_captured() { # run_captured <command> -> prints the recorded EXIT_CODE
  local home="$SCRATCH/home"
  rm -rf "$home"; mkdir -p "$home/.rt_logs"
  emit "$1"
  ( cd "$home" && HOME="$home" sh -c "$TMUX_PAYLOAD" ) >/dev/null 2>&1
  sed -n 's/^EXIT_CODE=//p' "$home/.rt_logs/rt_h_p_bg_probe.log" 2>/dev/null | tail -1
}

# Four failure SHAPES, because they fail differently and the construct handles them differently.
# `exit N` is the one that motivated the explicit subshell: a pipeline's group is already a
# subshell, so a bare `exit` terminates it before the marker can be written.
printf '#!/bin/sh\nexit 7\n' > "$SCRATCH/fails7"; chmod +x "$SCRATCH/fails7"
for shape in "false|1" "$SCRATCH/fails7|7" "ls /nonexistent-rt-probe|1" "exit 9|9"; do
  cmd="${shape%|*}"; want="${shape##*|}"
  got="$(run_captured "$cmd")"
  chk "1 [${cmd##*/}] records its OWN exit code, not tee's" \
      "$([ "$got" = "$want" ] && echo 0 || echo 1)" "recorded '$got', want $want"
done

rc_ok="$(run_captured 'echo hello')"
chk "1b a succeeding command still records 0" \
    "$([ "$rc_ok" = "0" ] && echo 0 || echo 1)" "recorded '$rc_ok', want 0"

# The log must still carry the command's OUTPUT — the fix keeps `tee` precisely so the tmux pane
# and the log both stay live. A status-only redirect would pass check 1 and destroy `rt logs`.
rm -rf "$SCRATCH/home"; mkdir -p "$SCRATCH/home/.rt_logs"
emit 'echo MARKER_TEXT'
( cd "$SCRATCH/home" && HOME="$SCRATCH/home" sh -c "$TMUX_PAYLOAD" ) >/dev/null 2>&1
grep -q MARKER_TEXT "$SCRATCH/home/.rt_logs/rt_h_p_bg_probe.log"
chk "1c the command's OUTPUT still reaches the log (tee is not replaced by a redirect)" "$?"

# A failed `cd` must be RECORDED. Note what this does and does not pin: the old construct also
# recorded it (the trailing `echo "EXIT_CODE=$?" >> log` still runs and creates the file), so this
# check passes with the fix reverted and is an invariant, not a regression test. Said plainly
# because the commit that added it claimed otherwise — an adversarial pass corrected that, and a
# check whose stated purpose is wrong is worse than one that is merely redundant.
REMOTE_DIR_SAVE="$REMOTE_DIR"; REMOTE_DIR="$SCRATCH/does-not-exist"
rc_cd="$(run_captured 'echo unreachable')"
REMOTE_DIR="$REMOTE_DIR_SAVE"
chk "1d an unreachable REMOTE_DIR records a FAILURE rather than no log at all" \
    "$([ -n "$rc_cd" ] && [ "$rc_cd" != "0" ] && echo 0 || echo 1)" "recorded '$rc_cd'"

# ── 1g/1h the payload runs AS WRITTEN ─────────────────────────────────────────
#
# The payload used to be spliced into a double-quoted string inside the ssh argument, and double
# quotes do not stop `$`: the login shell parsing the ssh line expanded `$r` one layer before
# tmux started the shell meant to run it, so an unset-there variable became "". Silent — the
# payload still parses, so the start probe (1e) cannot see it. Hit twice live; the second time
# (2026-09-27) a checkpoint-download loop fetched the default revision five times, exit 0.
# Both checks fail with the fix reverted.
run_captured 'for r in a b; do echo "x$r"; done' >/dev/null
loop_out="$(grep '^x' "$SCRATCH/home/.rt_logs/rt_h_p_bg_probe.log" 2>/dev/null | tr '\n' ' ')"
chk "1g a loop variable is expanded by the job's shell, not the ssh one (logs xa xb)" \
    "$([ "$loop_out" = "xa xb " ] && echo 0 || echo 1)" "logged '$loop_out'"

# `$(pwd)` distinguishes WHERE a substitution runs (the ssh shell sits in HOME, the job has
# already cd'd), the quotes are the 2026-08-13 mangling, and the trailing comment would swallow
# a closing `)` written on the payload's own line.
IFS= read -r payload_h <<'EOF'
echo "pwd=$(pwd)"; echo "it's \"nested\" \$HOME" # trailing comment
EOF
run_captured "$payload_h" >/dev/null
bg_logf="$SCRATCH/home/.rt_logs/rt_h_p_bg_probe.log"
grep -qxF "pwd=$REMOTE_DIR" "$bg_logf" 2>/dev/null \
  && grep -qxF "it's \"nested\" \$HOME" "$bg_logf" 2>/dev/null
chk "1h \$(...), nested quotes and a trailing comment run as written, in REMOTE_DIR" "$?" \
    "log: $(tr '\n' '|' 2>/dev/null < "$bg_logf")"

# ── 1e/1f a job that never started is REPORTED, not announced ─────────────────
#
# `tmux new-session` returning 0 says the session was created, not that the payload inside it
# parsed. Measured twice live (2026-08-10 multi-line, 2026-08-13 single-line with nested quotes):
# the remote shell rejected the body, nothing ran, no log was written — and `rt` printed
# ":: Background job started: <session>" and exited 0, while `rt logs <session>` then answered
# "Log not found". Two commands disagreeing about whether a job exists, neither saying it failed.
#
# The stub answers the two calls independently, exactly as the live host did: the launch
# SUCCEEDS and the existence probe FAILS. So what is pinned is that the verdict comes from the
# probe rather than from the launch's own status.
BG_LOG="$SCRATCH/bg.info"
info() { printf '%s\n' "$*" >> "$BG_LOG"; }   # a subshell's announcement still reaches the file
PROBE_OK=1
_ssh() { case "$*" in *has-session*) return "$((1 - PROBE_OK))" ;; *) return 0 ;; esac; }

: > "$BG_LOG"; PROBE_OK=0
( _exec_bg 'echo anything' probe ) >/dev/null 2>&1; rc_bg=$?
chk "1e neither a session nor a log => non-zero, not 'Background job started'" \
    "$([ "$rc_bg" != "0" ] && ! grep -q 'Background job started' "$BG_LOG" && echo 0 || echo 1)" \
    "rc=$rc_bg, announced=$(grep -c 'Background job started' "$BG_LOG")"

# THE FALSE-POSITIVE GUARD: 1e is satisfied by an `_exec_bg` that refuses everything.
: > "$BG_LOG"; PROBE_OK=1
( _exec_bg 'echo anything' probe ) >/dev/null 2>&1; rc_bg_ok=$?
chk "1f a launch the probe CONFIRMS still reports started and returns 0" \
    "$([ "$rc_bg_ok" = "0" ] && grep -q 'Background job started' "$BG_LOG" && echo 0 || echo 1)" \
    "rc=$rc_bg_ok"

CAPTURED=""
_ssh() { case "$*" in *'tmux new-session'*) CAPTURED="$*" ;; esac; return 0; }
info() { :; }

# ── 2. the status the reader is shown ────────────────────────────────────────
# `rt logs`' sed only matches digits, so a missing marker yielded the empty string and rendered
# as `[EXITED: ]` — an empty field that reads as "finished, no detail" rather than "nothing
# recorded a status", which is what a killed job looks like.
grep -q 'NO STATUS' "$RT"
chk "2 a missing exit marker is named, not rendered as an empty [EXITED: ]" "$?"

# ── 3. the source guard ──────────────────────────────────────────────────────
chk "3 sourcing rt does not execute main (this file depends on it)" 0

# ── 4. "flush failed" is two states, and they need opposite handling ─────────
#
# `_sync_flush` used to return 1 for both "the session is paused / mutagen errored" (nothing
# synced, and nothing is going to) and "the 10s bound elapsed" (the daemon is still working).
# Collapsing them forced every caller to pick one policy for both, and the tool picked OPPOSITE
# ones: `exec` warned and ran anyway, `slurm submit` aborted. Codes: 0 flushed, 2 could not, 3
# timed out.
_sync_status() { echo "${FAKE_STATUS:-active}"; }
_sync_identifier() { echo sync_fixture; }
_run_bounded()  { return "${FAKE_BOUNDED_RC:-0}"; }

FAKE_STATUS=paused; _sync_flush >/dev/null 2>&1; rc=$?
chk "4 a PAUSED session -> 2 (nothing synchronised)" "$([ "$rc" = 2 ] && echo 0 || echo 1)" "got $rc"

FAKE_STATUS=active; FAKE_BOUNDED_RC=124; _sync_flush >/dev/null 2>&1; rc=$?
chk "4b the time bound elapsing -> 3, NOT the same as a failure" \
    "$([ "$rc" = 3 ] && echo 0 || echo 1)" "got $rc"

FAKE_BOUNDED_RC=1; _sync_flush >/dev/null 2>&1; rc=$?
chk "4c mutagen itself failing -> 2" "$([ "$rc" = 2 ] && echo 0 || echo 1)" "got $rc"

FAKE_BOUNDED_RC=0; _sync_flush >/dev/null 2>&1; rc=$?
chk "4d a real flush -> 0" "$([ "$rc" = 0 ] && echo 0 || echo 1)" "got $rc"

# ── 5. the callers act on the distinction ────────────────────────────────────
# `rt exec` must REFUSE when nothing synced (its caller is usually a script branching on $?,
# which was being told success while the command ran against unknown code) and must CONTINUE on
# a bound elapsing, or refusal becomes so common that --no-flush turns the protection off.
_has_sync() { return 0; }
_ssh_test()  { return 0; }
_exec_sync() { echo "RAN_THE_COMMAND"; }
_exec_bg()   { echo "RAN_THE_COMMAND"; }
load_config() { :; }

out=$( FAKE_STATUS=paused; cmd_exec "echo hi" 2>&1 ); rc=$?
chk "5 exec REFUSES when nothing was synchronised" \
    "$([ "$rc" != 0 ] && ! grep -q RAN_THE_COMMAND <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 120 <<< "$out")"

out=$( FAKE_STATUS=active; FAKE_BOUNDED_RC=124; cmd_exec "echo hi" 2>&1 ); rc=$?
chk "5b exec CONTINUES when only the time bound elapsed, and says so" \
    "$(grep -q RAN_THE_COMMAND <<< "$out" && grep -qi "did not finish" <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 160 <<< "$out")"

# `slurm submit` is the one caller for which even a timeout is unacceptable: the job outlives
# the shell, so there is no chance to notice and re-run. And NO SESSION AT ALL is stronger than
# a failed flush — it used to warn and submit anyway, i.e. most permissive for the most
# dangerous state.
_slurm_enabled_check() { :; }
_ssh() { echo "Submitted batch job 1"; }
out=$( FAKE_STATUS=active; FAKE_BOUNDED_RC=124; _slurm_submit run.sbatch 2>&1 ); rc=$?
chk "5c slurm submit REFUSES even on a bare timeout (the job outlives this shell)" \
    "$([ "$rc" != 0 ] && ! grep -q "Submitted batch" <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 140 <<< "$out")"

_has_sync() { return 1; }
out=$( _slurm_submit run.sbatch 2>&1 ); rc=$?
chk "5d slurm submit REFUSES with NO sync session (was: warn and submit anyway)" \
    "$([ "$rc" != 0 ] && ! grep -q "Submitted batch" <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 140 <<< "$out")"

out=$( _slurm_submit --assume-staged run.sbatch 2>&1 ); rc=$?
chk "5e ... unless --assume-staged says the script was placed by other means" \
    "$(grep -q "Submitted batch" <<< "$out" && echo 0 || echo 1)" "rc=$rc out=$(head -c 140 <<< "$out")"

# ── 6. disconnect leaves jobs running unless told otherwise ──────────────────
# README and SKILL both said disconnect terminates sync and preserves work; it killed every
# background job, with no flush before or after. Two different intentions under one name.
# This block is about the JOB-killing behaviour, so the sync side is stubbed to "no session".
# `_sync_status` must agree with `_has_sync` here: blocks 4-5 left it returning `active`, and
# `cmd_disconnect` is called WITHOUT a subshell below, so its termination-postcondition `die`
# would take the whole runner down mid-suite rather than failing one check.
_has_sync() { return 1; }
_sync_status() { echo none; }
KILLED=""
_ssh() {
  case "$*" in
    *kill-session*) KILLED=yes; echo "" ;;
    *"grep -c"*)    echo 2 ;;
    *)              echo "" ;;
  esac
}
_sync_terminate() { :; }
clear_state() { :; }
KILLED=""; cmd_disconnect >/dev/null 2>&1
chk "6 disconnect does NOT kill background jobs by default" \
    "$([ -z "$KILLED" ] && echo 0 || echo 1)" "KILLED=$KILLED"
# `info` is stubbed to silence at the top of this file, so restore it just here — this
# check is ABOUT what the operator is told.
info() { printf ':: %s\n' "$*" >&2; }
KILLED=""; out=$(cmd_disconnect 2>&1)
chk "6b ... and SAYS what it is leaving running" \
    "$(grep -qi "RUNNING" <<< "$out" && echo 0 || echo 1)" "$(head -c 140 <<< "$out")"
KILLED=""; cmd_disconnect --kill-jobs >/dev/null 2>&1
chk "6c --kill-jobs still kills them" "$([ -n "$KILLED" ] && echo 0 || echo 1)" "KILLED=$KILLED"

# ── 7. the sync classifier has a negative case ───────────────────────────────
#
# `_sync_status` decided health from the ABSENCE of two strings in `mutagen sync list` text, so
# every state Mutagen has that those strings do not name was reported `active`. The one that
# actually happens is the entry-count circuit breaker: it reports `Connected: Yes` on BOTH
# endpoints and `Status: Waiting 5 seconds for rescan`, and classified as healthy while
# synchronising nothing.
#
# Blocks 4-6 replaced `_sync_status`/`_run_bounded`/`_ssh` with stubs. Re-source to get the real
# implementations back before testing them.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; RT_HOST_GROUP="h"; RT_PROFILE_NAME="p"; RT_SESSION_PREFIX="rt_h_p_bg_"
info() { :; }; warn() { :; }

# Stub the `mutagen` BINARY (a shell function wins over PATH) and feed back the exact template
# records measured against real Mutagen 0.18.1, so the parse is pinned to observed output rather
# than to output I invented.
mutagen() { printf '%s\n' "$FAKE_TEMPLATE_OUT"; return "${FAKE_MUTAGEN_RC:-0}"; }
FAKE_MUTAGEN_RC=0

# <want> <.Paused>|<.Status>|<.Alpha.Connected>|<.Beta.Connected>|<.LastError>
# Deliberately NOT column-aligned: the padding would land in the trailing .LastError field and
# make three of these read as erroring. The record is data, so it gets no cosmetics.
#
# The three Halted* rows are the ones that broke the first version of this fix. Each was
# MEASURED against 0.18.1 by driving the condition on local endpoints, and each reports an
# EMPTY .LastError with BOTH endpoints connected — so a classifier that keys on the error alone
# calls all three healthy. That is the same defect this entry is about, one state over.
# Record layout, exactly as RT_SYNC_TEMPLATE emits it (9 fields):
#   paused|status|alphaConn|betaConn|scanned|dirs|files|bytes|lastError
# The paused/offline rows carry EMPTY size fields on purpose: `.Alpha.EndpointState` is nil
# while an endpoint is disconnected, which is what the template's `{{else}}|||{{end}}` produces.
for case in \
  "active false|Watching|true|true|true|5|134|3174279|412|" \
  "active false|WaitingForRescan|true|true|true|2|20|2048|7|" \
  "active false|StagingBeta|true|true|true|2|20|2048|" \
  "erroring false|WaitingForRescan|true|true|false|0|0|0|0|alpha scan error: exceeded allowed entry count" \
  "halted false|HaltedOnRootEmptied|true|true|true|1|0|0|3|" \
  "halted false|HaltedOnRootDeletion|true|true|true|1|0|0|3|" \
  "halted false|HaltedOnRootTypeChange|true|true|true|1|0|0|3|" \
  "paused true|Disconnected|false|false||||||" \
  "offline false|Watching|false|true|||||" \
  "offline false|Disconnected|true|true||||||" \
  "unknown false|HaltedOnSomethingAddedInAFutureMutagen|true|true|true|1|1|1|9|" \
; do
  want="${case%% *}"; rec="${case#* }"
  FAKE_TEMPLATE_OUT="$rec"
  got="$(_sync_status)"
  chk "7 [$want] Status=$(echo "$rec" | cut -d'|' -f2)$([ -n "$(echo "$rec" | cut -d'|' -f9)" ] && echo ' +error') -> $want" \
      "$([ "$got" = "$want" ] && echo 0 || echo 1)" "classified '$got', want '$want'"
done

# The classification is POSITIVE — `active` requires a RECOGNISED healthy verb. The row above
# pins that an unrecognised one reports `unknown`; this says why it matters. The old classifier
# called everything it did not recognise `active`, so every state Mutagen has that it did not
# name read as healthy, and a future Mutagen adding a brake would silently rejoin that set.
FAKE_TEMPLATE_OUT='false|Watching|true|true|true|1|1|1|11|'
chk "7a1 ... while a verb the tool DOES recognise as healthy still reads active" \
    "$([ "$(_sync_status)" = "active" ] && echo 0 || echo 1)" "got $(_sync_status)"

# One profile is one session. Two records matching this label pair means something outside `rt`
# created one, and answering from the first would report a state over a scope not established.
FAKE_TEMPLATE_OUT='false|Watching|true|true|true|1|1|1|11|
false|HaltedOnRootEmptied|true|true|true|1|0|0|3|'
chk "7a2 two sessions matching one profile's labels -> unknown, not first-one-wins" \
    "$([ "$(_sync_status)" = "unknown" ] && echo 0 || echo 1)" "got $(_sync_status)"

FAKE_TEMPLATE_OUT=""
chk "7b no session -> none" "$([ "$(_sync_status)" = "none" ] && echo 0 || echo 1)" "got $(_sync_status)"

# POSITIVE FIXTURE for the state that did not exist before: a probe that CANNOT RUN (daemon
# down, mutagen gone, or a future Mutagen rejecting the template) reported `none` — "there is no
# sync session", a claim about the remote that nothing established. Without this check the new
# `unknown` branch could be dead code and nothing would say so.
FAKE_MUTAGEN_RC=1; FAKE_TEMPLATE_OUT=""
chk "7c a probe that CANNOT RUN -> unknown, not none" \
    "$([ "$(_sync_status)" = "unknown" ] && echo 0 || echo 1)" "got $(_sync_status)"
# 7d is an INVARIANT, not a regression test: `_has_sync` excludes both `none` and `unknown`, so
# it passes with the `unknown` branch reverted too. It is here to pin that introducing the new
# state did not accidentally make an unaskable daemon look like a live session.
chk "7d ... and _has_sync stays false for it" "$(_has_sync; [ $? -ne 0 ] && echo 0 || echo 1)"
FAKE_MUTAGEN_RC=0

# The error message may itself contain '|'; it is the LAST field, so it must not shift the others.
FAKE_TEMPLATE_OUT='false|WaitingForRescan|true|true|false|0|0|0|0|scan error: a|b|c'
chk "7e a '|' inside the error text does not corrupt the classification" \
    "$([ "$(_sync_status)" = "erroring" ] && echo 0 || echo 1)" "got $(_sync_status)"
chk "7f ... and the full error is recoverable for the message" \
    "$([ "$(_sync_last_error)" = "scan error: a|b|c" ] && echo 0 || echo 1)" "got '$(_sync_last_error)'"
chk "7f2 ... and the cycle count is read from its own field, not shifted by that '|'" \
    "$([ "$(_sync_cycles)" = "0" ] && echo 0 || echo 1)" "got '$(_sync_cycles)'"
FAKE_TEMPLATE_OUT='false|Watching|true|true|true|2|20|2048|31337|'
chk "7f3 a completed-cycle count is reported as itself" \
    "$([ "$(_sync_cycles)" = "31337" ] && echo 0 || echo 1)" "got '$(_sync_cycles)'"
# A Mutagen whose record carries no SessionState leaves the field EMPTY. Returning 0 there would
# say "has never synchronised" about a session nothing was established for — the fail-open this
# file keeps closing. Not-established is a non-zero return, never a zero count.
FAKE_TEMPLATE_OUT='false|Watching|true|true|true|2|20|2048||'
chk "7f4 an unestablished cycle count returns non-zero rather than claiming 0" \
    "$(_sync_cycles >/dev/null 2>&1; [ $? -ne 0 ] && echo 0 || echo 1)" "got '$(_sync_cycles 2>&1)'"

# A limit THIS TOOL set must be named by the failure it causes. Measured 2026-08-12: a 256 MB
# staging cap made two large files re-fetch ~2.1 GB every cycle forever, surfacing as an ENOENT
# on a content-addressed staging path — which reads as a corrupted staging area.
#
# NOT in a subshell, deliberately: `chk` increments PASS/FAIL, and a `( ... )` group loses both,
# so a check written that way runs, prints, and cannot fail the suite. Caught here by the count
# not moving (189 -> 191 for five added checks) — the same false green this file exists to close.
MUTAGEN_MAX_STAGING_FILE_SIZE="256MB"
staging_hint="$(_sync_error_hint 'unable to set staged file permissions: no such file or directory')" || staging_hint=""
chk "7h a staging-cap failure names the cap and the setting that produced it" \
    "$(grep -q 'MUTAGEN_MAX_STAGING_FILE_SIZE=256MB' <<< "$staging_hint" && echo 0 || echo 1)" "got '$staging_hint'"
# The staging path is content-addressed and names no file, so rt cannot have measured one. A hint
# that claimed it had would send the next operator to raise a cap that was not the cause.
chk "7i ... and says it did NOT measure anything, rather than asserting the diagnosis" \
    "$(grep -q 'has NOT measured' <<< "$staging_hint" && echo 0 || echo 1)" "got '$staging_hint'"
# No cap configured -> the shape cannot be attributed to a cap that does not exist.
unset MUTAGEN_MAX_STAGING_FILE_SIZE
_sync_error_hint 'unable to set staged file permissions: no such file or directory' >/dev/null 2>&1; _hrc=$?
chk "7j the same failure with NO cap configured produces no hint" \
    "$([ "$_hrc" -ne 0 ] && echo 0 || echo 1)" "rc=$_hrc"
# NEGATIVE CONTROL: a hint emitted for every error would pass every assertion above.
_sync_error_hint 'connection reset by peer' >/dev/null 2>&1; _hrc=$?
chk "7k an unrelated error gets no hint" \
    "$([ "$_hrc" -ne 0 ] && echo 0 || echo 1)" "rc=$_hrc"
chk "7l the entry-count breaker names MUTAGEN_MAX_ENTRY_COUNT too" \
    "$(_sync_error_hint 'alpha scan error: exceeded allowed entry count' 2>/dev/null | grep -q 'MUTAGEN_MAX_ENTRY_COUNT' && echo 0 || echo 1)"

# A non-converging session does not FAIL a flush, it HANGS (measured: `mutagen sync flush` still
# running after 15s on a breaker-halted session). So without a fail-fast it burns
# RT_FLUSH_TIMEOUT and returns 3 — "the daemon is still syncing" — and `rt exec` continues on 3.
# That is the fail-open: a command running against stale code behind a reassuring warning.
for rec in \
  'false|WaitingForRescan|true|true|false|0|0|0|0|alpha scan error: exceeded allowed entry count' \
  'false|HaltedOnRootEmptied|true|true|true|1|0|0|3|' \
; do
  FAKE_TEMPLATE_OUT="$rec"
  _sync_flush >/dev/null 2>&1; rc=$?
  chk "7g [$(echo "$rec" | cut -d'|' -f2)] flush returns 2 (nothing synced), never 3 (still working)" \
      "$([ "$rc" = 2 ] && echo 0 || echo 1)" "got $rc"
done
# 7h also passes with the `unknown` branch reverted — the stubbed mutagen fails inside
# `_run_bounded` too, so flush reaches 2 by the other road. It pins the OUTCOME (an unaskable
# daemon is never a benign flush), not the branch; 7c is what pins the branch.
FAKE_MUTAGEN_RC=1; FAKE_TEMPLATE_OUT=""
_sync_flush >/dev/null 2>&1; rc=$?
chk "7h an unaskable daemon -> flush returns 2, not a benign 0" \
    "$([ "$rc" = 2 ] && echo 0 || echo 1)" "got $rc"
FAKE_MUTAGEN_RC=0
unset -f mutagen

# ── 8. the same thing, against the REAL engine ───────────────────────────────
#
# Block 7 pins the parse; this pins that the recorded shapes are still what Mutagen emits. It is
# the check that would have caught the original defect, so when it cannot run it must SAY so —
# a silently-skipped block is indistinguishable from a passing one.
if ! command -v mutagen >/dev/null 2>&1; then
  printf '  SKIP 8 live Mutagen classification (mutagen not installed)\n'
else
  LIVE_SEL="rt-host=rtcanary,rt-profile=breaker"
  mutagen sync terminate --label-selector "$LIVE_SEL" >/dev/null 2>&1
  mkdir -p "$SCRATCH/live/a" "$SCRATCH/live/b"
  for i in 1 2 3 4 5 6 7 8; do echo "x$i" > "$SCRATCH/live/a/f$i.txt"; done
  # --max-entry-count=2 counts the root directory too, so 8 files trips the breaker.
  if mutagen sync create --name=rt-canary--breaker \
       --label='rt-host=rtcanary' --label='rt-profile=breaker' \
       --max-entry-count=2 "$SCRATCH/live/a" "$SCRATCH/live/b" >/dev/null 2>&1; then
    RT_HOST_GROUP=rtcanary; RT_PROFILE_NAME=breaker
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      [ "$(_sync_status)" = "erroring" ] && break
      sleep 1
    done
    live="$(_sync_status)"
    chk "8 a REAL entry-count breaker session classifies as erroring, not active" \
        "$([ "$live" = "erroring" ] && echo 0 || echo 1)" "classified '$live'"
    chk "8b ... and the live error text is reported" \
        "$(if [[ "$(_sync_last_error)" == *"entry count"* ]]; then echo 0; else echo 1; fi)" \
        "got '$(_sync_last_error)'"
    # Bounded so a regression cannot hang the suite: flush must REFUSE, not wait.
    t0=$(date +%s); RT_FLUSH_TIMEOUT=3 _sync_flush >/dev/null 2>&1; rc=$?; t1=$(date +%s)
    chk "8c ... and flush REFUSES it (rc 2) instead of waiting out the bound" \
        "$([ "$rc" = 2 ] && [ $((t1-t0)) -lt 3 ] && echo 0 || echo 1)" "rc=$rc after $((t1-t0))s"
    mutagen sync terminate --label-selector "$LIVE_SEL" >/dev/null 2>&1
  else
    printf '  SKIP 8 live entry-count classification (could not create a probe session)\n'
  fi

  # The state that broke the first version of this fix, driven for real: a Mutagen SAFETY BRAKE
  # reports an empty .LastError with both endpoints connected, so an error-only classifier calls
  # it healthy. This is the check that says the measured shape is still the shipped shape.
  mutagen sync terminate --label-selector "$LIVE_SEL" >/dev/null 2>&1
  rm -rf "$SCRATCH/live2"; mkdir -p "$SCRATCH/live2/a" "$SCRATCH/live2/b"
  for i in 1 2 3; do echo "keepme$i" > "$SCRATCH/live2/a/f$i.txt"; done
  if mutagen sync create --name=rt-canary--breaker \
       --label='rt-host=rtcanary' --label='rt-profile=breaker' \
       "$SCRATCH/live2/a" "$SCRATCH/live2/b" >/dev/null 2>&1; then
    RT_HOST_GROUP=rtcanary; RT_PROFILE_NAME=breaker
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      [ "$(_sync_status)" = "active" ] && break
      sleep 1
    done
    RT_FLUSH_TIMEOUT=5 _sync_flush >/dev/null 2>&1; rc=$?
    chk "8b1 a real local session can be flushed by its exact identifier" "$([ "$rc" = 0 ] && echo 0 || echo 1)" "rc=$rc"
    rm -f "$SCRATCH/live2/a"/*.txt      # one-sided root emptying
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      [ "$(_sync_status)" = "halted" ] && break
      sleep 1
    done
    live="$(_sync_status)"
    chk "8d a REAL safety-brake halt classifies as halted, though its .LastError is EMPTY" \
        "$([ "$live" = "halted" ] && echo 0 || echo 1)" "classified '$live'"
    chk "8e ... and it really does carry no error text (the reason 8d cannot key on one)" \
        "$([ -z "$(_sync_last_error)" ] && echo 0 || echo 1)" "got '$(_sync_last_error)'"
    mutagen sync terminate --label-selector "$LIVE_SEL" >/dev/null 2>&1
  else
    printf '  SKIP 8d live safety-brake classification (could not create a probe session)\n'
  fi
  RT_HOST_GROUP=h; RT_PROFILE_NAME=p
fi

# ── 8f. `exec` must not run when the sync state could not be established ──────
#
# Found by an INDEPENDENT REVIEW of this session's own change, not by the suite. `_has_sync` is
# a boolean and cannot carry "I could not find out": it returns false for `unknown`, and
# `cmd_exec` gated its whole flush block on `_has_sync`, so an unaskable daemon skipped the
# flush and ran the command with no warning — the most permissive path taken for the least
# established state. The classification was right and the consumer ignored it.
_sync_status() { echo "${FAKE_STATUS:-active}"; }
_ssh_test() { return 0; }
_exec_sync() { echo "RAN_THE_COMMAND"; }
_exec_bg()   { echo "RAN_THE_COMMAND"; }
load_config() { :; }
out=$( FAKE_STATUS=unknown; cmd_exec "echo hi" 2>&1 ); rc=$?
chk "8f exec REFUSES when the sync state could not be established" \
    "$([ "$rc" != 0 ] && ! grep -q RAN_THE_COMMAND <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 160 <<< "$out")"
out=$( FAKE_STATUS=unknown; cmd_exec --no-flush "echo hi" 2>&1 ); rc=$?
chk "8g ... unless --no-flush says the caller meant the remote as it stands" \
    "$(grep -q RAN_THE_COMMAND <<< "$out" && echo 0 || echo 1)" "rc=$rc out=$(head -c 160 <<< "$out")"

# ── 9. `status --all` enumerates CONFIGURED profiles ─────────────────────────
#
# It walked state directories — the record `connect` writes — so a profile that was configured
# and never connected did not exist as far as this command was concerned. That is the question
# you run it to answer, and the SKILL's first instruction is to run it to enumerate profiles.
# Measured on the author's machine 2026-08-05: 11 configs, 10 state dirs, one invisible.
RT_HOME_SAVE="$RT_HOME"
export RT_HOME="$SCRATCH/conf2"
mkdir -p "$RT_HOME/h1" "$RT_HOME/_archive" "$RT_HOME/.rt/h1/connected" "$RT_HOME/.rt/h1/orphan"
cat > "$RT_HOME/h1/host.conf"  <<'EOF'
REMOTE_HOST=host-one
EOF
cat > "$RT_HOME/h1/connected.conf" <<'EOF'
REMOTE_DIR=/remote/connected
EOF
# NEVER connected: no state dir. This is the row the old enumeration dropped.
cat > "$RT_HOME/h1/neverconnected.conf" <<'EOF'
REMOTE_DIR=/remote/never
EOF
# A retired config outside any host group must not be mistaken for a profile.
cat > "$RT_HOME/_archive/old.conf" <<'EOF'
REMOTE_DIR=/remote/retired
EOF
printf 'host-one' > "$RT_HOME/.rt/h1/connected/host"
printf '/remote/connected' > "$RT_HOME/.rt/h1/connected/remote_dir"
printf '/local/connected' > "$RT_HOME/.rt/h1/connected/local_dir"

_sync_status() { echo none; }
all_out="$(_status_all 2>&1)"

chk "9 a configured-but-never-connected profile is LISTED" \
    "$(grep -q 'h1/neverconnected' <<< "$all_out" && echo 0 || echo 1)" "$(head -c 200 <<< "$all_out")"
chk "9b a connected profile is still listed" \
    "$(grep -q 'h1/connected' <<< "$all_out" && echo 0 || echo 1)"
chk "9c a state dir with NO config is listed and MARKED (it is still syncing)" \
    "$(grep -q 'h1/orphan' <<< "$all_out" && grep -q 'no config file' <<< "$all_out" && echo 0 || echo 1)" \
    "$(grep 'orphan' <<< "$all_out")"
# Asserted on the ROW SHAPE `[_archive/...]`, not on the words in the config. A looser
# "must not contain 'old'" fired on the scratch path — /var/folders contains it — which is the
# same over-broad-negative trap this suite exists to avoid, just pointing the other way.
chk "9d a retired config outside a host group is NOT counted as a profile" \
    "$(grep -q '^  \[_archive/' <<< "$all_out" && echo 1 || echo 0)" "$(grep '_archive' <<< "$all_out")"
chk "9e the enumeration names its own SCOPE (count + where it looked)" \
    "$(grep -q '3 profile(s) known to' <<< "$all_out" && echo 0 || echo 1)" \
    "$(grep 'profile(s)' <<< "$all_out")"
# The identity of a never-connected profile comes from sourcing its config, and configs are
# bash: reading several in one shell would leak each one's vars into the next. `neverconnected`
# and `connected` set DIFFERENT REMOTE_DIRs, so a leak shows up as the wrong path on a row.
chk "9f sourcing one profile's config does not leak into the next" \
    "$(grep -q 'h1/neverconnected.*/remote/never' <<< "$all_out" && echo 0 || echo 1)" \
    "$(grep 'neverconnected' <<< "$all_out")"

# A row that is NOT synchronising must not read like one that is. Measured 2026-08-12: an
# erroring profile — at least two days without a single completed cycle — was listed among the
# healthy ones in the same visual form and counted in the "live sync session" total, so it read
# to an agent as "currently retrying". `erroring` is a statement about NOW; whether the session
# has EVER worked is a different fact, and Mutagen has been publishing it all along.
_sync_status() { echo erroring; }
_sync_cycles() { echo 0; }
stall_out="$(_status_all 2>&1)"
chk "9h a profile synchronising nothing is MARKED, not listed like a healthy one" \
    "$(grep -q 'synchronising nothing' <<< "$stall_out" && echo 0 || echo 1)" \
    "$(grep 'h1/connected' <<< "$stall_out")"
chk "9i ... and zero completed cycles is named as NEVER, which is what erroring cannot say" \
    "$(grep -q 'NEVER completed a cycle' <<< "$stall_out" && echo 0 || echo 1)" \
    "$(grep 'h1/connected' <<< "$stall_out")"
chk "9j the summary counts the stalled profiles separately from the live ones" \
    "$(grep -q 'synchronising NOTHING' <<< "$stall_out" && echo 0 || echo 1)" \
    "$(grep 'profile(s)' <<< "$stall_out")"

# THE DISTINCTION THE ENTRY IS ABOUT: a breaker that will clear on the next rescan and one that
# can never clear print the same state word. A session with completed cycles behind it has
# worked before, so it must be marked stalled and must NOT be called never-synchronised.
_sync_cycles() { echo 44; }
worked_out="$(_status_all 2>&1)"
chk "9k an erroring session that HAS worked before is stalled but not called NEVER" \
    "$(grep -q 'synchronising nothing' <<< "$worked_out" && ! grep -q 'NEVER completed' <<< "$worked_out" && echo 0 || echo 1)" \
    "$(grep 'h1/connected' <<< "$worked_out")"

# UNKNOWN IS NOT ZERO. A count that could not be established must never render as "never
# synchronised" — that is the same fail-open this file keeps closing, pointed the other way.
_sync_cycles() { return 1; }
noc_out="$(_status_all 2>&1)"
chk "9l a cycle count that is NOT ESTABLISHED is never reported as never-synchronised" \
    "$(grep -q 'synchronising nothing' <<< "$noc_out" && ! grep -q 'NEVER completed' <<< "$noc_out" && echo 0 || echo 1)" \
    "$(grep 'h1/connected' <<< "$noc_out")"

# NEGATIVE CONTROL: without it, a mark printed on every row would pass every assertion above
# and distinguish nothing.
_sync_status() { echo active; }
_sync_cycles() { echo 0; }
ok_out="$(_status_all 2>&1)"
chk "9m a healthy profile carries NEITHER mark" \
    "$(! grep -q 'synchronising nothing' <<< "$ok_out" && ! grep -q 'NEVER completed' <<< "$ok_out" && ! grep -q 'synchronising NOTHING' <<< "$ok_out" && echo 0 || echo 1)" \
    "$(grep 'h1/connected' <<< "$ok_out")"
unset -f _sync_cycles
_sync_status() { echo none; }

# A FRESH INSTALL: no configs, no state. This is the empty-array expansion path, and macOS ships
# bash 3.2, where `"${arr[@]}"` on an empty array is an "unbound variable" error under `set -u` —
# so the very first command a new user runs is the one that would abort.
rm -rf "$RT_HOME"; mkdir -p "$RT_HOME"
out="$(_status_all 2>&1)"; rc=$?
chk "9g a completely empty RT_HOME says so instead of erroring (bash 3.2 empty-array path)" \
    "$([ "$rc" -eq 0 ] && grep -q 'No profiles configured' <<< "$out" && ! grep -qi 'unbound' <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 160 <<< "$out")"

rm -rf "$RT_HOME"
export RT_HOME="$RT_HOME_SAVE"

# ── 10. disconnect must not report success it did not achieve ────────────────
#
# `mutagen sync terminate … || true` discarded every failure, `clear_state` then ran
# unconditionally, and `Disconnected` was printed with rc 0. So a termination that failed left
# the session running — still propagating deletions — with the only local record of it deleted,
# and told the caller it was done.
#
# `cmd_disconnect` calls `die`, which exits, so each case runs in a subshell; `clear_state` is
# therefore observed through a MARKER FILE rather than a variable, which would not survive it.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; RT_HOST_GROUP="h"; RT_PROFILE_NAME="p"; RT_SESSION_PREFIX="rt_h_p_bg_"
LOCAL_DIR="$SCRATCH/local"
info() { :; }
# `warn` stays REAL here: 10c is about what the operator is told, and silencing it would make
# the check pass on an implementation that swallowed mutagen's reason — the same swallowing
# this block exists to catch.
warn() { printf '!! %s\n' "$*" >&2; }
load_config() { :; }
_ssh_test() { return 1; }                     # isolate: skip the background-job branch
clear_state() { touch "$SCRATCH/cleared"; }

# _d <initial-status> <terminate-rc> <post-termination-status>
#      -> "<rc>|<cleared>|<output>"
#
# `_sync_status` must answer DIFFERENTLY for the two probes: once before terminating, once to
# establish the session is actually gone. A single-valued stub cannot express the case that
# matters — "gone" vs "I could not tell" at the postcondition — so the call is counted through a
# FILE, since `cmd_disconnect` reads it inside a subshell.
_d() {
  rm -f "$SCRATCH/cleared"
  local st="$1" trc="$2" post="$3" out rc=0
  printf '0' > "$SCRATCH/dcalls"
  out=$(
    eval "_sync_status() {
      local n; n=\$(( \$(cat '$SCRATCH/dcalls') + 1 )); printf '%s' \"\$n\" > '$SCRATCH/dcalls'
      if [ \"\$n\" -eq 1 ]; then echo $st; else echo $post; fi
    }"
    eval "_sync_terminate() { echo 'unable to terminate: connection refused'; return $trc; }"
    cmd_disconnect 2>&1
  ) || rc=$?
  printf '%s|%s|%s' "$rc" "$([ -e "$SCRATCH/cleared" ] && echo yes || echo no)" "$out"
}

r="$(_d active 1 none)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"; out="${rest#*|}"
chk "10 a FAILED terminate exits non-zero (was: rc 0, 'Disconnected')" \
    "$([ "$rc" != 0 ] && echo 0 || echo 1)" "rc=$rc"
chk "10b ... and does NOT delete the local record of a session that may still be running" \
    "$([ "$cleared" = "no" ] && echo 0 || echo 1)" "cleared=$cleared"
chk "10c ... and quotes mutagen's own reason" \
    "$(grep -q 'connection refused' <<< "$out" && echo 0 || echo 1)" "$(head -c 160 <<< "$out")"

r="$(_d active 0 active)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"
chk "10d terminate reporting SUCCESS while the session survives is still a failure" \
    "$([ "$rc" != 0 ] && [ "$cleared" = "no" ] && echo 0 || echo 1)" "rc=$rc cleared=$cleared"

# The case an independent review found, which nothing here covered: the daemon becomes
# UNASKABLE between the terminate and the confirmation. `_has_sync` returned false for that —
# indistinguishable from "no session" — so the local record was deleted and rc 0 returned over a
# session that may still exist.
r="$(_d active 0 unknown)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"
chk "10d2 a daemon that goes unaskable AFTER terminating is not proof the session is gone" \
    "$([ "$rc" != 0 ] && [ "$cleared" = "no" ] && echo 0 || echo 1)" "rc=$rc cleared=$cleared"

r="$(_d active 0 none)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"; out="${rest#*|}"
chk "10e a termination that is ESTABLISHED clears state and succeeds" \
    "$([ "$rc" = 0 ] && [ "$cleared" = "yes" ] && echo 0 || echo 1)" "rc=$rc cleared=$cleared"

r="$(_d unknown 0 none)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"
chk "10f an unaskable daemon does not license deleting the record either" \
    "$([ "$rc" != 0 ] && [ "$cleared" = "no" ] && echo 0 || echo 1)" "rc=$rc cleared=$cleared"

r="$(_d none 0 none)"; rc="${r%%|*}"; rest="${r#*|}"; cleared="${rest%%|*}"
chk "10g no session at all still disconnects cleanly" \
    "$([ "$rc" = 0 ] && [ "$cleared" = "yes" ] && echo 0 || echo 1)" "rc=$rc cleared=$cleared"

# ── 11. the documented sync scope matches the implemented one ────────────────
#
# The docs said files sync to and from the remote and never enumerated the exclusions, while the
# defaults silently drop `outputs/`, `checkpoints/`, `wandb/` and more — so a result written to
# any of them never reached the local replica and nothing said why. And because Mutagen freezes
# ignores at session-CREATE time, the natural fix (edit MUTAGEN_IGNORE) changes nothing about
# the running session, leaving the config file wrong about what is excluded.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; RT_HOST_GROUP="h"; RT_PROFILE_NAME="p"
info() { :; }; warn() { printf '!! %s\n' "$*" >&2; }

# Every default pattern must appear in BOTH user-facing documents. This is what stops the code
# array and the prose lists from drifting; a pattern added to `rt` alone now fails here.
DOCS_DIR="$(dirname "$HERE")"
missing_doc=""
for pat in "${RT_DEFAULT_IGNORES[@]}"; do
  grep -qF -- "$pat" "$DOCS_DIR/SKILL.md"  || missing_doc="$missing_doc SKILL:$pat"
  grep -qF -- "$pat" "$DOCS_DIR/README.md" || missing_doc="$missing_doc README:$pat"
done
chk "11 every default ignore pattern is enumerated in SKILL.md and README.md" \
    "$([ -z "$missing_doc" ] && echo 0 || echo 1)" "undocumented:$missing_doc"
# POSITIVE FIXTURE: the check above is only worth having if it can fail. A pattern that is NOT
# in the docs must make it fire — otherwise it is a structural check matching nothing, which is
# indistinguishable from a clean tree.
grep -qF -- "definitely-not-a-documented-ignore-pattern/" "$DOCS_DIR/SKILL.md"
chk "11a ... and that check can still fire (an undocumented pattern is not found)" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"

# `sync status` must report the LIVE session's ignores, and say so when the config has drifted.
MUTAGEN_IGNORE=("data/")
_has_sync() { return 0; }
_sync_live_vcs() { echo IgnoreVCSModeIgnore; }

_sync_live_ignores() { _ignore_patterns; }        # live == config
out="$(_sync_report_ignores 2>&1)"
chk "11b with no drift, the live ignore set is printed and nothing is claimed about drift" \
    "$(grep -q 'LIVE session' <<< "$out" && ! grep -qi 'DIFFER' <<< "$out" && echo 0 || echo 1)" \
    "$(head -c 200 <<< "$out")"
chk "11c ... and it lists an actual default pattern" \
    "$(grep -q 'checkpoints/' <<< "$out" && echo 0 || echo 1)"

# The case that motivated this: someone added a pattern to MUTAGEN_IGNORE and the running
# session never picked it up. The config now says one thing and the session enforces another.
_sync_live_ignores() { printf '%s\n' "${RT_DEFAULT_IGNORES[@]}"; }   # live lacks `data/`
out="$(_sync_report_ignores 2>&1)"
chk "11d an edited MUTAGEN_IGNORE that the live session never picked up is REPORTED" \
    "$(grep -qi 'DIFFER' <<< "$out" && echo 0 || echo 1)" "$(head -c 240 <<< "$out")"
chk "11e ... and the specific pattern that is only in the config is named" \
    "$(grep -q 'only CONFIG: *data/' <<< "$out" && echo 0 || echo 1)" \
    "$(grep 'only ' <<< "$out" | head -c 200)"

# With no live session there is nothing to report ON — saying "effective ignores" would claim a
# session's state. It must say these are what the NEXT connect would apply.
_has_sync() { return 1; }
out="$(_sync_report_ignores 2>&1)"
chk "11f with no session, the list is labelled as prospective, not as live" \
    "$(grep -q 'next connect' <<< "$out" && ! grep -q 'LIVE session' <<< "$out" && echo 0 || echo 1)" \
    "$(head -c 200 <<< "$out")"

# A profile written as a space-separated STRING (`MUTAGEN_IGNORE="data/ jobs/"`) reached Mutagen as ONE
# pattern containing spaces, which matches nothing — measured 2026-10-18: a 24k-file / 7 GB conda env began
# syncing to a laptop while `sync status` printed the whole string on one line as if it were a pattern. A
# scalar is now split on whitespace; the documented array form is untouched; a glob stays literal.
_has_sync() { return 0; }
unset MUTAGEN_IGNORE; MUTAGEN_IGNORE="envs/ code/ *.pt"
mkdir -p "$SCRATCH/glob11" && : > "$SCRATCH/glob11/weights.pt"
out="$(cd "$SCRATCH/glob11" && _ignore_patterns)"
chk "11g a space-separated SCALAR MUTAGEN_IGNORE yields one pattern per word, globs kept literal" \
    "$(grep -qx 'envs/' <<< "$out" && grep -qx 'code/' <<< "$out" && grep -qx '[*].pt' <<< "$out" \
       && ! grep -q ' ' <<< "$out" && ! grep -q 'weights.pt' <<< "$out" && echo 0 || echo 1)" \
    "$(tail -4 <<< "$out" | tr '\n' '|')"
unset MUTAGEN_IGNORE; MUTAGEN_IGNORE=("data/" "runs/*/raw/")
out="$(_ignore_patterns)"
chk "11h ... and the documented ARRAY form still yields exactly its elements" \
    "$(grep -qx 'data/' <<< "$out" && grep -qx 'runs/[*]/raw/' <<< "$out" \
       && [ "$(wc -l <<< "$out" | tr -d ' ')" -eq $(( ${#RT_DEFAULT_IGNORES[@]} + 2 )) ] && echo 0 || echo 1)" \
    "lines=$(wc -l <<< "$out" | tr -d ' ') expected=$(( ${#RT_DEFAULT_IGNORES[@]} + 2 ))"

out=$(
  MUTAGEN_IGNORE=("data/" "jobs/")
  _sync_live_ignores() { printf '%s\n' "${RT_DEFAULT_IGNORES[@]}" 'data/ jobs/'; }
  _sync_report_ignores 2>&1
)
chk "11h1 sync status names a legacy combined rule that should be two rules" \
    "$(grep -qF "Legacy combined ignore 'data/ jobs/'" <<< "$out" && echo 0 || echo 1)"
out=$(
  MUTAGEN_IGNORE=("data/" "jobs/" "assets with spaces/")
  _sync_live_ignores() { printf '%s\n' "${RT_DEFAULT_IGNORES[@]}" 'assets with spaces/'; }
  _sync_report_ignores 2>&1
)
chk "11h2 a deliberate whitespace-containing array pattern is not identified as legacy" \
    "$(if grep -q 'Legacy combined' <<< "$out"; then echo 1; else echo 0; fi)"
out=$(
  MUTAGEN_IGNORE=("data/" "!data/")
  _sync_live_ignores() { printf '%s\n' "${RT_DEFAULT_IGNORES[@]}" '!data/' 'data/'; }
  _sync_report_ignores 2>&1
)
chk "11h3 reordered ignore rules are reported because precedence can change" \
    "$(grep -q 'ignores DIFFER' <<< "$out" && echo 0 || echo 1)"

out=$(REMOTE_HOST=fixture; REMOTE_DIR=/remote; LOCAL_DIR=/local
  mutagen() { printf '%s\n' "$@"; }
  MUTAGEN_REMOTE_FILE_MODE=0640 MUTAGEN_REMOTE_DIRECTORY_MODE=0750 _sync_create)
chk "11i create applies configured modes to the remote endpoint only" \
    "$(grep -qFx -- '--default-file-mode-beta=0640' <<< "$out" \
       && grep -qFx -- '--default-directory-mode-beta=0750' <<< "$out" \
       && [ "$(grep -c '^--default-.*-mode' <<< "$out")" -eq 2 ] && echo 0 || echo 1)" "$out"
out=$(REMOTE_HOST=fixture; REMOTE_DIR=/remote; LOCAL_DIR=/local
  mutagen() { printf '%s\n' "$@"; }
  MUTAGEN_REMOTE_FILE_MODE= MUTAGEN_REMOTE_DIRECTORY_MODE= _sync_create)
chk "11j unset remote modes leave Mutagen's defaults in effect" \
    "$(grep -q '^--default-.*-mode' <<< "$out" && echo 1 || echo 0)" "$out"
chk "11j1 new sessions preserve conflicting versions by default" \
    "$(grep -qxF -- '--mode=two-way-safe' <<< "$out" && echo 0 || echo 1)"

# ── 12. a bloated sync set is named BEFORE it becomes latency ────────────────
#
# A courier bucket degrades silently as finished handoffs pile up. Measured 2026-08-01: 10,292
# files / 2.6 GB put a flush in `Scanning files` for 20+ minutes — a 9 KB push took ~40 minutes
# — while the same bucket at 232 files / 41 MB flushed in 7 seconds. Nothing reported the size
# until the latency was the symptom.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; RT_HOST_GROUP="h"; RT_PROFILE_NAME="p"
RT_STATE_DIR="$SCRATCH/state12"
info() { :; }; warn() { printf '!! %s\n' "$*" >&2; }
mutagen() { printf '%s\n' "$FAKE_TEMPLATE_OUT"; return 0; }

bloat() {  # bloat <record> -> stderr of one _sync_warn_if_bloated, with the stamp cleared
  rm -rf "$RT_STATE_DIR"
  FAKE_TEMPLATE_OUT="$1"
  _sync_warn_if_bloated 2>&1
}

#                       paused|status|aconn|bconn|scanned|dirs|files|bytes|err
BIG='false|Watching|true|true|true|500|10292|2791728742|88|'
SMALL='false|Watching|true|true|true|20|232|43000000|88|'
UNSCANNED='false|WaitingForRescan|true|true|false|0|0|0|0|alpha scan error: exceeded allowed entry count'

out="$(bloat "$BIG")"
chk "12 a 10,292-file / 2.6 GB sync set is reported at flush time" \
    "$(grep -q 'LARGE' <<< "$out" && echo 0 || echo 1)" "$(head -c 200 <<< "$out")"
chk "12b ... and the message says PRUNE, not 'add another ignore'" \
    "$(grep -q 'PRUNE' <<< "$out" && echo 0 || echo 1)" "$(head -c 200 <<< "$out")"

out="$(bloat "$SMALL")"
chk "12c the same bucket at 232 files / 41 MB says nothing" \
    "$([ -z "$out" ] && echo 0 || echo 1)" "$(head -c 200 <<< "$out")"

# The counts of an UNSCANNED endpoint are zeros that mean "did not look", not "nothing there".
# Reporting them as a measurement — in either direction — is the fail-open this tool keeps
# closing, so `_sync_counts` must refuse rather than answer.
out="$(bloat "$UNSCANNED")"
chk "12d an endpoint that has not been scanned yields no size CLAIM at all" \
    "$([ -z "$out" ] && echo 0 || echo 1)" "$(head -c 200 <<< "$out")"
FAKE_TEMPLATE_OUT="$UNSCANNED"
_sync_counts >/dev/null 2>&1
chk "12e ... and _sync_counts REFUSES rather than returning 0 files" "$([ $? -ne 0 ] && echo 0 || echo 1)"
FAKE_TEMPLATE_OUT="$BIG"
chk "12f ... while a scanned endpoint does return its counts" \
    "$([ "$(_sync_counts)" = "10292 2791728742" ] && echo 0 || echo 1)" "got '$(_sync_counts)'"

# Rate limiting: `rt exec` flushes on every call, and a warning printed hundreds of times is one
# that gets filtered — this workspace already has a caller grepping `^!! Sync flush` out of its
# output. The second call inside the interval must be silent, and it must come back after it.
rm -rf "$RT_STATE_DIR"; FAKE_TEMPLATE_OUT="$BIG"
first="$(_sync_warn_if_bloated 2>&1)"
second="$(_sync_warn_if_bloated 2>&1)"
chk "12g the warning is rate-limited (second flush inside the interval is silent)" \
    "$([ -n "$first" ] && [ -z "$second" ] && echo 0 || echo 1)" "first=${#first} second=${#second}"
third="$(RT_BLOAT_WARN_INTERVAL=0 _sync_warn_if_bloated 2>&1)"
chk "12h ... and it returns once the interval has passed (not silenced permanently)" \
    "$([ -n "$third" ] && echo 0 || echo 1)" "third=${#third}"

out="$(RT_SYNC_WARN_FILES= RT_SYNC_WARN_BYTES= bloat "$BIG")"
chk "12i the thresholds can be disabled" "$([ -z "$out" ] && echo 0 || echo 1)" "$(head -c 120 <<< "$out")"

# EVERY check above calls `_sync_warn_if_bloated` directly, so all of them pass with the call
# REMOVED from `_sync_flush` — measured, and the reason this one exists. The entry asks for the
# warning at FLUSH time; a suite that only tests the function tests the wrong noun.
rm -rf "$RT_STATE_DIR"; FAKE_TEMPLATE_OUT="$BIG"
out="$(_sync_flush 2>&1)"
chk "12j the warning is reached THROUGH _sync_flush, not merely defined" \
    "$(grep -q 'LARGE' <<< "$out" && echo 0 || echo 1)" "$(head -c 160 <<< "$out")"
unset -f mutagen

# ── 13. agent-supplied values are DATA, not remote shell ─────────────────────
#
# `_ssh` hands a STRING to a remote login shell, so anything interpolated into it is shell
# source unless something makes it data. `slurm cancel` built `scancel $*`, so
# `rt slurm cancel '123; some-command'` constructed a remote compound command; log ids reached
# `tail -f ~/.rt_logs/<id>.log` unquoted the same way.
#
# These checks RUN the captured string against stub binaries, so they pin what the remote shell
# would actually do rather than what the source looks like.
set +e; source "$RT" 2>/dev/null; set +e
# `_init_profile` rather than assigning the globals by hand. Sourcing `rt` never runs it (main
# is guarded), so RT_CONF stays EMPTY — and a `load_config` in this block would then die with
# "Config not found" before reaching anything under test. That is a false pass: check 13e was
# passing for exactly that reason until a mutation run exposed it.
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="example-host"; LOCAL_DIR="$SCRATCH/local"; REMOTE_DIR="$SCRATCH/proj"
info() { :; }; warn() { :; }

mkdir -p "$SCRATCH/bin"
cat > "$SCRATCH/bin/scancel" <<'EOF'
#!/bin/sh
for a in "$@"; do printf 'ARG[%s]\n' "$a"; done
EOF
chmod +x "$SCRATCH/bin/scancel"

# _shq must survive every metacharacter, under /bin/sh as well as bash — the remote runs a
# LOGIN shell, which is not necessarily bash.
shq_bad=""
for v in "plain" "it's" "a'b'c" '$(id)' '`id`' '; echo x' 'a b' '*' '\' '"q"'; do
  got=$(/bin/sh -c "printf '%s' $(_shq "$v")" 2>/dev/null)
  [ "$got" = "$v" ] || shq_bad="$shq_bad [$v->$got]"
done
chk "13 _shq round-trips every metacharacter through /bin/sh" \
    "$([ -z "$shq_bad" ] && echo 0 || echo 1)" "$shq_bad"

# A job id reaches scancel as ONE argv element, whatever it contains.
# The capture goes to a FILE as well as a variable: `_slurm_submit` calls `_ssh` inside a
# command substitution, so a variable assignment there dies with the subshell and the check
# would read an empty string as "nothing was sent" — a false pass.
CAPTURED=""; _ssh() { CAPTURED="$*"; printf '%s' "$*" > "$SCRATCH/captured"; }
_ssh_test() { return 0; }
rm -f "$SCRATCH/captured"
_slurm_cancel 123 456_7 >/dev/null 2>&1
argv="$(cd "$SCRATCH" && PATH="$SCRATCH/bin:$PATH" sh -c "$CAPTURED" 2>/dev/null | tr '\n' ' ')"
chk "13b two job ids arrive as exactly two arguments" \
    "$([ "$argv" = "ARG[123] ARG[456_7] " ] && echo 0 || echo 1)" "argv='$argv' cmd='$CAPTURED'"

# The recorded attack: `rt slurm cancel '123; <command>'`. It must be refused BEFORE any ssh.
#
# The "nothing was sent" half is asserted through the capture FILE. Asserting it through the
# `CAPTURED` variable was vacuous: `_slurm_cancel` runs in a subshell here (it calls `die`), so
# the variable could not have changed whatever the code did, and the follow-up then executed the
# parent's untouched placeholder. Both halves passed for no reason.
rm -f "$SCRATCH/PWNED" "$SCRATCH/captured"
( _slurm_cancel "123; touch $SCRATCH/PWNED" ) >/dev/null 2>&1; rc=$?
sent="$(cat "$SCRATCH/captured" 2>/dev/null || true)"
chk "13c an id carrying a command separator is REFUSED, and nothing is sent" \
    "$([ "$rc" != 0 ] && [ -z "$sent" ] && echo 0 || echo 1)" "rc=$rc sent='$sent'"
( cd "$SCRATCH" && PATH="$SCRATCH/bin:$PATH" sh -c "$sent" ) >/dev/null 2>&1
chk "13d ... and no injected command ran" \
    "$([ ! -e "$SCRATCH/PWNED" ] && echo 0 || echo 1)" "PWNED exists"

# Same boundary, other entry points.
rm -f "$SCRATCH/PWNED"
( cmd_logs "x; touch $SCRATCH/PWNED" ) >/dev/null 2>&1; rc=$?
chk "13e a log id carrying a command separator is refused" \
    "$([ "$rc" != 0 ] && [ ! -e "$SCRATCH/PWNED" ] && echo 0 || echo 1)" "rc=$rc"
( _slurm_logs "1; touch $SCRATCH/PWNED" ) >/dev/null 2>&1; rc=$?
chk "13f a slurm log id carrying a command separator is refused" \
    "$([ "$rc" != 0 ] && [ ! -e "$SCRATCH/PWNED" ] && echo 0 || echo 1)" "rc=$rc"
( _require_jobname "x;touch /tmp/x" ) >/dev/null 2>&1
chk "13g an --bg job NAME carrying shell text is refused by the grammar" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"
( _require_jobname "build-2" ) >/dev/null 2>&1
chk "13h ... while an ordinary name is still accepted" "$([ $? -eq 0 ] && echo 0 || echo 1)"

# The submit SCRIPT PATH is user-supplied and is the one value here that ONLY quoting protects
# — it has no grammar and no config-time check. An apostrophe is the payload that matters: the
# old `'${script}'` form is already inert against `$(…)` and backticks, so a check built around
# those would pass with the fix reverted. (That is not hypothetical — the first version of this
# check did exactly that, and a mutation run caught it.)
cat > "$SCRATCH/bin/sbatch" <<'EOF'
#!/bin/sh
for a in "$@"; do printf 'ARG[%s]\n' "$a"; done
echo "Submitted batch job 1"
EOF
chmod +x "$SCRATCH/bin/sbatch"
rm -f "$SCRATCH/PWNED"
RT_STATE_DIR="$SCRATCH/state13"; SLURM_ENABLED=1; SLURM_LOG_DIR="$SCRATCH"; SLURM_SBATCH_ARGS=""
_has_sync() { return 1; }
rm -f "$SCRATCH/captured"
EVIL="don't; touch $SCRATCH/PWNED.sbatch"
_slurm_submit --assume-staged "$EVIL" >/dev/null 2>&1
sent="$(cat "$SCRATCH/captured" 2>/dev/null)"
argv="$(cd "$SCRATCH" && PATH="$SCRATCH/bin:$PATH" sh -c "$sent" 2>/dev/null | grep '^ARG\[')"
chk "13i an apostrophe + separator in a script path stays ONE argument" \
    "$([ "$argv" = "ARG[$EVIL]" ] && echo 0 || echo 1)" "argv='$argv' sent='$sent'"
chk "13j ... and the injected command did not run" \
    "$([ ! -e "$SCRATCH/PWNED.sbatch" ] && echo 0 || echo 1)" "sent='$sent'"

# An apostrophe in REMOTE_DIR used to break the ad-hoc single quoting SILENTLY. It cannot be
# carried through the three quoting levels of the --bg payload, so it is refused with a clear
# message instead of building a malformed remote command.
mkdir -p "$RT_HOME/q"
printf 'REMOTE_HOST=h\n' > "$RT_HOME/q/host.conf"
# A VALID bash assignment whose VALUE contains an apostrophe. Writing `REMOTE_DIR=/tmp/it's`
# instead would be an unterminated quote — the config would fail to source and the check would
# pass for the wrong reason.
printf 'REMOTE_DIR="/tmp/it%ss"\n' "'" > "$RT_HOME/q/r.conf"
( RT_PROFILE="q/r"; _init_profile; load_config ) >/dev/null 2>&1
chk "13l a REMOTE_DIR containing an apostrophe fails loudly, not silently" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"
# ... and the ordinary case still loads, so 13j is not passing because load_config is broken.
printf 'REMOTE_DIR="/tmp/ordinary"\n' > "$RT_HOME/q/r.conf"
( RT_PROFILE="q/r"; _init_profile; load_config ) >/dev/null 2>&1
chk "13m ... while an ordinary REMOTE_DIR still loads" "$([ $? -eq 0 ] && echo 0 || echo 1)"

# ── 14. bounded reads work without a GNU timeout(1) ──────────────────────────
#
# Callers bounded remote reads by writing `timeout 30 rt … exec …` on the Mac, and macOS has NO
# `timeout` — it is `gtimeout`, from coreutils, usually not installed. The command died with
# "command not found: timeout" without running. A sibling report records the nastier form:
# written as `timeout 120 <cmd> | head -3`, the PIPELINE still exits 0 because `head` succeeded,
# so a read that never happened looks like a success that returned nothing.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; SSH_OPTS=(-o BatchMode=yes); REMOTE_DIR="$SCRATCH/proj"
info() { :; }; warn() { :; }

# A real executable, not a shell function: backgrounding a FUNCTION forks a subshell, so `$!`
# would be the subshell and the check would be scoring the wrong process — which is exactly the
# bug this block caught in the implementation.
LATE="$SCRATCH/late-write"
cat > "$SCRATCH/bin/ssh" <<EOF
#!/bin/sh
case "\$*" in
  *SLOW*) sleep 4; echo LATE >> "$LATE"; echo SLOW_DONE ;;
  *)      echo REMOTE_OK ;;
esac
EOF
chmod +x "$SCRATCH/bin/ssh"
PATH_SAVE="$PATH"; export PATH="$SCRATCH/bin:$PATH"

rm -f "$LATE"
# Output goes to a FILE, not through `$( )`. A command substitution waits for every writer to
# close the pipe, and this stub leaves an orphaned `sleep` holding the inherited stdout — so
# capturing would measure the orphan's lifetime, not the bound, and read 5s for a bound of 2.
# (The real path was measured live at 3.3s for a bound of 3: ssh has no such local child.)
t0=$(date +%s); _ssh_bounded 2 "SLOW" >"$SCRATCH/o14" 2>/dev/null; rc=$?; t1=$(date +%s)
chk "14 a bounded read returns 124 at the bound, with no GNU timeout(1) anywhere" \
    "$([ "$rc" = 124 ] && [ $((t1-t0)) -lt 4 ] && echo 0 || echo 1)" "rc=$rc after $((t1-t0))s"
chk "14b ... and it returns nothing rather than the slow command's output" \
    "$([ ! -s "$SCRATCH/o14" ] && echo 0 || echo 1)" "out='$(cat "$SCRATCH/o14")'"
# The killed process must really be dead. With the bound applied to a subshell instead of to
# ssh itself, the ssh survives, keeps the pipe open and writes AFTER the caller gave up —
# measured live before this was fixed: the bound returned at 3s and the output arrived at 30s.
sleep 4
chk "14c ... and the killed remote client does not write after the bound elapsed" \
    "$([ ! -e "$LATE" ] && echo 0 || echo 1)" "late write happened"

_ssh_bounded 10 "quick" >"$SCRATCH/o14b" 2>/dev/null; rc=$?
chk "14d a command that finishes inside the bound returns 0 and its output" \
    "$([ "$rc" = 0 ] && [ "$(cat "$SCRATCH/o14b")" = "REMOTE_OK" ] && echo 0 || echo 1)" \
    "rc=$rc out='$(cat "$SCRATCH/o14b")'"

# The flag is validated at the boundary, like every other agent-supplied value.
_ssh_test() { return 0; }; _has_sync() { return 1; }; load_config() { :; }
( cmd_exec --timeout abc "echo hi" ) >/dev/null 2>&1
chk "14e --timeout rejects a non-numeric bound" "$([ $? -ne 0 ] && echo 0 || echo 1)"
( cmd_exec --timeout 0 "echo hi" ) >/dev/null 2>&1
chk "14f --timeout rejects zero" "$([ $? -ne 0 ] && echo 0 || echo 1)"
( cmd_exec --timeout= "echo hi" ) >/dev/null 2>&1
chk "14f1 an explicit empty timeout cannot silently become an unlimited exec" "$([ $? -ne 0 ] && echo 0 || echo 1)"
( cmd_exec --bg --timeout 5 "echo hi" ) >/dev/null 2>&1
chk "14g --timeout with --bg is refused (a background job outlives this shell)" \
    "$([ $? -ne 0 ] && echo 0 || echo 1)"
export PATH="$PATH_SAVE"

# END-TO-END: `cmd_exec --timeout N` must actually ROUTE through the bounded helper. Checks
# 14e-14g only pin the flag's validation, and all three pass with the whole feature reverted —
# old `cmd_exec` rejects `--timeout` as an unknown flag, which is also non-zero.
export PATH="$SCRATCH/bin:$PATH"
_ssh_test() { return 0; }; _has_sync() { return 1; }; load_config() { :; }
_sync_status() { echo none; }
rm -f "$SCRATCH/late-write2"
#
# The stub sleeps far longer than the bound because the output ACCOUNTING added a second, bounded
# wait after the kill (`_exec_reap`, 2s), so a working bound now costs ~3s here rather than ~1s.
# Against the original `sleep 4` / `-lt 4` that left no margin on either side — a working bound at
# 3s and a broken one at 4s — and it flaked once under load. Widening the gap restores what the
# check is for: ~3s when the bound holds, ~12s when it does not.
slow_source=$(_shq "$(_exec_encoded_source SLOWX false)")
cat > "$SCRATCH/bin/ssh" <<EOF
#!/bin/sh
slow_source=$slow_source
case "\$*" in
  *"\$slow_source"*) sleep 12; echo LATE >> "$SCRATCH/late-write2" ;;
  *)       echo REMOTE_OK ;;
esac
EOF
chmod +x "$SCRATCH/bin/ssh"
t0=$(date +%s); cmd_exec --timeout 1 "SLOWX" >/dev/null 2>&1; rc=$?; t1=$(date +%s)
chk "14i cmd_exec --timeout routes through the bounded helper (rc 124, bound honoured)" \
    "$([ "$rc" = 124 ] && [ $((t1-t0)) -lt 6 ] && echo 0 || echo 1)" "rc=$rc after $((t1-t0))s"

# A stop from THIS side. Measured 2026-08-13: two backgrounded reads were stopped client-side and
# six orphans were still running on the host until a human asked why — rt had said nothing.
# Ruled 2026-09-05: `--bg` is the one stoppable lane by design; plain exec SAYS SO when stopped.
# The subshell gets TERM alone (not the process group), which is the harder case: the handler
# has to find and kill the ssh itself, and must not report on a run that ended on its own.
warn() { printf '!! %s\n' "$*" >&2; }; info() { :; }; RT_PROFILE="h/p"
: > "$SCRATCH/stop14j.err"
t0=$(date +%s)
( cmd_exec "SLOWX" >/dev/null 2>"$SCRATCH/stop14j.err" ) &
sub=$!
sleep 2; kill -TERM "$sub" 2>/dev/null
wait "$sub" 2>/dev/null; rc=$?; t1=$(date +%s)
chk "14j a client-side TERM is reported, naming the REMOTE command as still running" \
    "$(grep -q 'does NOT stop the REMOTE' "$SCRATCH/stop14j.err" && echo 0 || echo 1)" "$(head -c 200 "$SCRATCH/stop14j.err")"
chk "14k ... exits 128+15 and returns within the reap bound" \
    "$([ "$rc" = 143 ] && [ $((t1-t0)) -lt 9 ] && echo 0 || echo 1)" "rc=$rc after $((t1-t0))s"
chk "14l ... and what arrived is reported as a PREFIX cut by the stop, not by the bound" \
    "$(grep -q 'before the stop from this side' "$SCRATCH/stop14j.err" && ! grep -q 'bound ended' "$SCRATCH/stop14j.err" && echo 0 || echo 1)" "$(head -c 200 "$SCRATCH/stop14j.err")"
cmd_exec "quick" >/dev/null 2>"$SCRATCH/stop14m.err"; rc=$?
chk "14m a run that ends on its own says nothing about a stop" \
    "$([ "$rc" != 143 ] && ! grep -q 'Stopped from this side' "$SCRATCH/stop14m.err" && echo 0 || echo 1)" "rc=$rc $(head -c 160 "$SCRATCH/stop14m.err")"
warn() { :; }
export PATH="$PATH_SAVE"

# The entry's fallback clause: say so where the bounded-read path is documented.
DOCS_DIR="$(dirname "$HERE")"
chk "14h the docs name the macOS timeout(1) trap at the bounded-read path" \
    "$(grep -q 'gtimeout' "$DOCS_DIR/SKILL.md" && grep -q 'timeout' "$DOCS_DIR/README.md" && echo 0 || echo 1)"

# ── 15. `rt verify` — the arrival assertion ──────────────────────────────────
#
# Nothing told a caller when a staged file had actually ARRIVED, so callers slept a fixed
# interval and used whatever was there. Measured 2026-08-01: a patched launcher was staged,
# waited on for ten seconds, and the still-stale remote copy was copied into place. `bash -n`
# passed because the OLD file is valid shell, so the run started, died instantly, and held 8
# GPUs idle for ~25 minutes. A returned flush was never the missing signal — it forces a sync
# CYCLE and does not prove the endpoints are equal.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="/remote/proj"
LOCAL_DIR="$SCRATCH/vlocal"; rm -rf "$LOCAL_DIR"; mkdir -p "$LOCAL_DIR/sub"
info() { :; }; warn() { :; }
load_config() { :; }
_sync_status() { echo "${FAKE_STATUS:-active}"; }
_sync_live_ignores() { printf 'outputs/\n*.pyc\nCLAUDE.md\n'; }

printf 'launcher v2\n' > "$LOCAL_DIR/launch.sh"
printf 'config A\n'    > "$LOCAL_DIR/sub/cfg.yaml"

# The stub plays the REMOTE side: it answers with whatever manifest the test dictates.
_ssh() { printf '%s\n' "$FAKE_REMOTE"; return "${FAKE_SSH_RC:-0}"; }
FAKE_SSH_RC=0
_mk_remote() { _local_digests "$@"; }        # remote agrees with local

FAKE_REMOTE="$(_mk_remote launch.sh sub/cfg.yaml)"
( cmd_verify --timeout 0 launch.sh sub/cfg.yaml ) >/dev/null 2>&1
chk "15 identical content on both sides verifies (rc 0)" "$([ $? -eq 0 ] && echo 0 || echo 1)"

# The incident: the remote still holds the OLD file. Valid shell, wrong content.
FAKE_REMOTE="$(printf '%s  launch.sh\n' "$(printf 'launcher v1\n' | shasum -a 256 | awk '{print $1}')")
$(_local_digests sub/cfg.yaml)"
out=$( cmd_verify --timeout 0 launch.sh sub/cfg.yaml 2>&1 ); rc=$?
chk "15b a stale remote copy is NOT arrival (rc 3)" "$([ "$rc" = 3 ] && echo 0 || echo 1)" "rc=$rc"
chk "15c ... and the differing path is named" \
    "$(grep -q 'launch.sh.*differs' <<< "$out" && echo 0 || echo 1)" "$(head -c 200 <<< "$out")"

FAKE_REMOTE="MISSING  launch.sh
$(_local_digests sub/cfg.yaml)"
out=$( cmd_verify --timeout 0 launch.sh sub/cfg.yaml 2>&1 ); rc=$?
chk "15d a path absent on the remote is reported as absent, not as a mismatch" \
    "$([ "$rc" = 3 ] && grep -q 'launch.sh.*absent' <<< "$out" && echo 0 || echo 1)" "rc=$rc"

out=$(
  warn() { printf '%s\n' "$*" >&2; }
  mutagen() {
    case "$*" in *'.TransitionProblems'*)
      printf '%s\0%s\0%s\0' launch.sh 'unable to set staged file permissions: no such file or directory' 1 \
        launch.sh.backup 'unrelated transition problem' 1
      ;;
    esac
  }
  cmd_verify --timeout 0 launch.sh sub/cfg.yaml 2>&1
); rc=$?
chk "15d0 verify identifies a failed apply for the mismatching file, without reporting other paths" \
    "$([ "$rc" = 3 ] && grep -q "transition problem for 'launch.sh'" <<< "$out" \
       && grep -q 'above the live staging limit' <<< "$out" && grep -q 'staged file was missing during apply' <<< "$out" \
       && ! grep -q 'unrelated transition problem' <<< "$out" \
       && echo 0 || echo 1)" "$out"

(
  _run_bounded() { printf '%s\n' "$*" > "$SCRATCH/flush15"; }
  cmd_sync flush --timeout 0 launch.sh
) >/dev/null 2>&1
chk "15d1 a requested flush cycle cannot certify an absent file" \
    "$([ $? -eq 3 ] && grep -q 'sync flush --label-selector rt-host=h,rt-profile=p --skip-wait' "$SCRATCH/flush15" \
        && echo 0 || echo 1)"
(
  _run_bounded() { printf '%s\n' requested; FAKE_REMOTE="$(_mk_remote launch.sh)"; }
  cmd_sync flush --timeout 0 launch.sh
) >"$SCRATCH/flush15-match" 2>/dev/null
chk "15d2 path-scoped flush verifies after requesting the cycle" \
    "$([ $? -eq 0 ] && grep -qx 'requested' "$SCRATCH/flush15-match" && echo 0 || echo 1)"
(
  _run_bounded() { return 124; }
  FAKE_REMOTE="$(_mk_remote launch.sh)"
  cmd_sync flush --timeout 0 launch.sh
) >/dev/null 2>&1
chk "15d3 a failed request to start sync is blocked even if the files match" \
    "$([ $? -eq 2 ] && echo 0 || echo 1)"
(
  _run_bounded() { printf '%s\n' unexpected; }
  cmd_sync flush --timeout 0 missing.sh
) >"$SCRATCH/flush15-invalid" 2>/dev/null
chk "15d4 an invalid file path is rejected before requesting a cycle" \
    "$([ $? -eq 2 ] && [ ! -s "$SCRATCH/flush15-invalid" ] && echo 0 || echo 1)"

# The remote holds the right BYTES under the wrong NAMES. Worth pinning on its own: "both files
# are present and every digest I expected exists somewhere" is the shape a sloppier check would
# accept, and the caller would launch the wrong file.
#
# What actually catches it is not stated as path binding: a mutation run showed this check still
# passes with the path removed from the manifest, because the two manifests then differ in
# format and order anyway. The path in each line earns its place by making the PER-FILE
# diagnosis possible — 15c and 15d are the checks that fail when it is removed.
printf 'launcher v2\n' > "$LOCAL_DIR/a.sh"; printf 'config A\n' > "$LOCAL_DIR/b.sh"
FAKE_REMOTE="$(printf '%s  a.sh\n%s  b.sh\n' \
  "$(printf 'config A\n'   | shasum -a 256 | awk '{print $1}')" \
  "$(printf 'launcher v2\n' | shasum -a 256 | awk '{print $1}')")"
( cmd_verify --timeout 0 a.sh b.sh ) >/dev/null 2>&1
chk "15e the right bytes under the wrong names do not verify" \
    "$([ $? -eq 3 ] && echo 0 || echo 1)"

# Everything that can NEVER be verified is decided before any waiting, and exits 2 — not 1, and
# never 3, because 3 means "not yet" and would invite a caller to retry forever.
FAKE_REMOTE="$(_mk_remote launch.sh)"
mkdir -p "$LOCAL_DIR/outputs"; printf 'x\n' > "$LOCAL_DIR/outputs/res.txt"
ln -sf launch.sh "$LOCAL_DIR/link.sh"
for c in "outputs/res.txt:an ignored path" "/etc/passwd:an absolute path" "../x:a traversal" \
         "sub:a directory" "link.sh:a symlink" "nope.txt:a path absent locally"; do
  path="${c%%:*}"; what="${c#*:}"
  ( cmd_verify --timeout 0 "$path" ) >/dev/null 2>&1
  chk "15f [$what] is refused with rc 2 (blocked), not 1 and not 3" \
      "$([ $? -eq 2 ] && echo 0 || echo 1)"
done

# A directory named like an ignore rule never syncs, whatever it holds, and nothing said so
# (2026-10-27, 11-16). Asked about the directory itself, verify names the rule; a directory no
# rule excludes keeps the plain refusal, and so does any directory while the session cannot be
# asked (the order 15f3 pins).
out=$( cmd_verify --timeout 0 outputs 2>&1 ); rc=$?
chk "15f4 an ignored DIRECTORY is refused naming the rule that excludes it" \
    "$([ "$rc" -eq 2 ] && grep -q "ignore rule 'outputs/'" <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 200 <<< "$out")"
out=$( cmd_verify --timeout 0 sub 2>&1 ); rc=$?
chk "15f5 a directory no rule excludes is not called ignored" \
    "$([ "$rc" -eq 2 ] && ! grep -q 'ignore rule' <<< "$out" && echo 0 || echo 1)" "rc=$rc"
out=$( FAKE_STATUS=unknown; cmd_verify --timeout 0 outputs 2>&1 ); rc=$?
chk "15f6 ... and nothing is claimed about a rule while the session cannot be asked" \
    "$([ "$rc" -eq 2 ] && ! grep -q 'ignore rule' <<< "$out" && echo 0 || echo 1)" "rc=$rc"

# A newline splits one path across two manifest lines on BOTH sides, so the comparison and the
# per-file mismatch report would describe something other than the file being asked about.
( cmd_verify --timeout 0 "$(printf 'a\nb')" ) >/dev/null 2>&1
chk "15f2 a path containing a newline is refused (the manifest is line-oriented)" \
    "$([ $? -eq 2 ] && echo 0 || echo 1)"

# ORDER: the ignore check reads the LIVE session, so it is meaningless when the daemon cannot be
# asked. With both an unaskable daemon AND an ignored path, the SESSION must be what is
# reported — otherwise "not ignored" gets asserted on the strength of an empty answer.
out=$( FAKE_STATUS=unknown; cmd_verify --timeout 0 outputs/res.txt 2>&1 ); rc=$?
chk "15f3 an unaskable daemon is reported as such, not silently treated as 'not ignored'" \
    "$([ "$rc" -eq 2 ] && grep -qi 'could not establish' <<< "$out" && echo 0 || echo 1)" \
    "rc=$rc out=$(head -c 160 <<< "$out")"

# A remote with no hashing tool is UNVERIFIABLE. Reporting it as a mismatch would be a lie in
# the dangerous direction; reporting it as arrival would be worse.
FAKE_REMOTE="RT_NO_SHA_TOOL"
( cmd_verify --timeout 0 launch.sh ) >/dev/null 2>&1
chk "15g a remote with no sha256 tool is unverifiable (rc 2), never a mismatch or an arrival" \
    "$([ $? -eq 2 ] && echo 0 || echo 1)"

# A session that is propagating nothing cannot deliver these files, so waiting is pointless.
FAKE_REMOTE="$(_mk_remote launch.sh)"
for st in none unknown paused halted erroring; do
  ( FAKE_STATUS=$st; cmd_verify --timeout 0 launch.sh ) >/dev/null 2>&1
  chk "15h sync=$st refuses immediately (rc 2) rather than waiting for what cannot come" \
      "$([ $? -eq 2 ] && echo 0 || echo 1)"
done

# A file edited DURING the check cannot be certified: the local side moved, so the remote digest
# describes neither state. The contract is "equality was observed and held", not "these bytes
# are frozen" — nothing here can promise the second.
FAKE_STATUS=active
FAKE_REMOTE="$(_mk_remote launch.sh)"
# The call counter lives in a FILE. `cmd_verify` reads these through `$( )`, so a shell variable
# would be incremented in a subshell and every call would look like the first — which is exactly
# what happened, and made this check pass an implementation that never compared L1 against L2.
printf '0' > "$SCRATCH/ldcalls"
_local_digests() {           # returns a DIFFERENT manifest on the second call of each round
  local n; n=$(( $(cat "$SCRATCH/ldcalls") + 1 )); printf '%s' "$n" > "$SCRATCH/ldcalls"
  if [ $((n % 2)) -eq 0 ]; then printf 'deadbeef  launch.sh\n'
  else printf '%s\n' "$FAKE_REMOTE"; fi
}
out=$( cmd_verify --timeout 0 launch.sh 2>&1 ); rc=$?
chk "15i a file that changes mid-check is not certified" "$([ "$rc" = 3 ] && echo 0 || echo 1)" "rc=$rc"

# Many hosts print a banner or an MOTD on stdout. It must not be mistaken for a digest. The
# comparison is whole-manifest equality, so extra output can only make the sides UNEQUAL — a
# false negative, in the safe direction. Pinned so a future "be tolerant of leading noise"
# change has to argue with a check rather than slip past one.
# Re-source to get the REAL `_local_digests` back. `unset -f` would not do it: the stub above
# replaced rt's own definition rather than shadowing it, so unsetting leaves nothing behind and
# the check fails with "command not found" — fail-safe, but not the path being tested.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="/remote/proj"; LOCAL_DIR="$SCRATCH/vlocal"
info() { :; }; warn() { :; }; load_config() { :; }
_sync_status() { echo active; }
_sync_live_ignores() { printf 'outputs/\n*.pyc\nCLAUDE.md\n'; }
_ssh() { printf '%s\n' "$FAKE_REMOTE"; return 0; }
FAKE_REMOTE="Welcome to the cluster
Last login: never
$(_local_digests launch.sh)"
out=$( cmd_verify --timeout 0 launch.sh 2>&1 ); rc=$?
chk "15j a login banner on the remote's stdout does not read as an arrival" \
    "$([ "$rc" -eq 3 ] && echo 0 || echo 1)" "rc=$rc out=$(head -c 200 <<< "$out")"

# ── 16. findings from the independent review of THIS session's work ──────────
#
# Every check below exists because a de-correlated reader attacked the code I had just written
# and the suite I had just written to score it. None of these were caught by 122 green checks.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="/remote/proj"; LOCAL_DIR="$SCRATCH/vlocal"
info() { :; }; warn() { :; }; load_config() { :; }
_sync_status() { echo active; }
_sync_live_ignores() { printf 'outputs/\n'; }

# (a) A failed evidence-producing command cannot certify, whatever it printed. A forced-command
# wrapper or a dying transport can emit a COMPLETE, MATCHING manifest and still exit non-zero.
_ssh() { printf '%s\n' "$FAKE_REMOTE"; return "${FAKE_SSH_RC:-0}"; }
FAKE_REMOTE="$(_local_digests launch.sh)"; FAKE_SSH_RC=255
( cmd_verify --timeout 0 launch.sh ) >/dev/null 2>&1
chk "16 verify does NOT report ARRIVED when the remote command exited non-zero" \
    "$([ $? -eq 2 ] && echo 0 || echo 1)"
FAKE_SSH_RC=0
( cmd_verify --timeout 0 launch.sh ) >/dev/null 2>&1
chk "16b ... and still reports ARRIVED when it exited 0" "$([ $? -eq 0 ] && echo 0 || echo 1)"

# (b) `--timeout` must be a real bound. Sleeping a full interval AFTER checking the deadline made
# `--timeout 1 --interval 5` take 5 seconds.
FAKE_REMOTE="MISSING  launch.sh"
t0=$(date +%s); ( cmd_verify --timeout 1 --interval 5 launch.sh ) >/dev/null 2>&1; t1=$(date +%s)
chk "16c --timeout bounds the wait even when --interval is larger" \
    "$([ $((t1-t0)) -le 3 ] && echo 0 || echo 1)" "took $((t1-t0))s for a 1s timeout"

# (c) The mismatch REPORT must not itself abort. `grep` exits 1 when the remote said nothing
# about a path, and under `set -euo pipefail` that leaked rc 1 out of a 0/2/3-only contract.
FAKE_REMOTE="unrelated  other.txt"
( cmd_verify --timeout 0 launch.sh ) >/dev/null 2>&1
chk "16d a remote that mentions none of the requested paths still returns 3, not 1" \
    "$([ $? -eq 3 ] && echo 0 || echo 1)"

# (d) `..` is a path COMPONENT, not a substring: `model..yaml` is a legal filename.
printf 'x\n' > "$LOCAL_DIR/model..yaml"
FAKE_REMOTE="$(_local_digests model..yaml)"
( cmd_verify --timeout 0 model..yaml ) >/dev/null 2>&1
chk "16e a filename containing '..' is accepted; only a '..' COMPONENT is a traversal" \
    "$([ $? -eq 0 ] && echo 0 || echo 1)"
( cmd_verify --timeout 0 "sub/../launch.sh" ) >/dev/null 2>&1
chk "16f ... while a real '..' component is still refused" "$([ $? -eq 2 ] && echo 0 || echo 1)"

# (h) A symlink in ANY component, not just the last: `sub/file` where `sub` is a symlink out of
# the profile root would otherwise be certified, and it is a file neither endpoint is syncing.
mkdir -p "$SCRATCH/outside"; printf 'elsewhere\n' > "$SCRATCH/outside/f.txt"
ln -sfn "$SCRATCH/outside" "$LOCAL_DIR/viasym"
FAKE_REMOTE="$(_local_digests viasym/f.txt 2>/dev/null)"
( cmd_verify --timeout 0 viasym/f.txt ) >/dev/null 2>&1
chk "16l a symlinked INTERMEDIATE component is refused, not just a symlinked leaf" \
    "$([ $? -eq 2 ] && echo 0 || echo 1)"

# (i) A trailing slash means DIRECTORY in Mutagen, so `outputs/` must not block a regular file
# that happens to be named `outputs`.
_sync_live_ignores() { printf 'outputs/\n'; }
printf 'not a dir\n' > "$LOCAL_DIR/outputs2"
_ignored_reason "outputs2" >/dev/null 2>&1
chk "16m an unrelated name is not matched by a directory rule" "$([ $? -ne 0 ] && echo 0 || echo 1)"
_ignored_reason "outputs" >/dev/null 2>&1
chk "16n a FILE named like a directory rule is not treated as ignored" "$([ $? -ne 0 ] && echo 0 || echo 1)"
_ignored_reason "outputs/x.txt" >/dev/null 2>&1
chk "16o ... while a path UNDER that directory still is" "$([ $? -eq 0 ] && echo 0 || echo 1)"

# (j) A negation needs Mutagen's real ordering to resolve. The helper stops claiming rather than
# answering wrongly and refusing a path that would in fact sync.
_sync_live_ignores() { printf 'CLAUDE.md\n!CLAUDE.md\n'; }
_ignored_reason "CLAUDE.md" >/dev/null 2>&1
chk "16p a negation rule makes the matcher decline to claim, not guess" "$([ $? -ne 0 ] && echo 0 || echo 1)"
_sync_live_ignores() { printf 'outputs/\n'; }

# (e) The VCS enum. `*Ignore*` matched ALL THREE values, because every one of them contains the
# literal "IgnoreVCSMode" — so this line said ".git/ is ignored" even for Propagate, which means
# the opposite. A failed query said "SYNCED", also a claim.
_has_sync() { return 0; }
_ignore_patterns() { printf 'a/\n'; }
_sync_live_ignores() { printf 'a/\n'; }
for c in "IgnoreVCSModeIgnore:ignored" "IgnoreVCSModePropagate:SYNCED" "IgnoreVCSModeDefault:SYNCED" ":could not be established"; do
  v="${c%%:*}"; want="${c#*:}"
  eval "_sync_live_vcs() { printf '%s' '$v'; }"
  out="$(_sync_report_ignores 2>&1)"
  chk "16g VCS=${v:-<query failed>} reports '$want'" \
      "$(grep -qF "$want" <<< "$out" && echo 0 || echo 1)" "$(grep -i 'VCS' <<< "$out")"
done

# (f) `rt sync status` must SURVIVE printing drift. `diff` exits 1 whenever the inputs differ —
# which is always, here — and under `set -euo pipefail` that aborted the command partway
# through, on exactly the profiles it exists to diagnose. Measured live before the fix: rc 1 and
# no Mutagen dump after the drift lines.
_sync_live_vcs() { printf 'IgnoreVCSModeIgnore'; }
_ignore_patterns() { printf 'a/\nb-only-in-config/\n'; }
_sync_live_ignores() { printf 'a/\n'; }
( set -euo pipefail; _sync_report_ignores >/dev/null 2>&1; echo REACHED_END > "$SCRATCH/dr" )
chk "16h reporting drift does not abort the command that reports it" \
    "$([ -e "$SCRATCH/dr" ] && echo 0 || echo 1)"

# (g) sbatch arguments are agent-supplied and were remote SHELL SOURCE. A `;` in one of them
# built a compound command whose LAST element supplied the exit status, so a submission that
# never happened reported success.
cat > "$SCRATCH/bin/sbatch" <<'EOF'
#!/bin/sh
for a in "$@"; do printf 'SARG[%s]\n' "$a"; done
echo "Submitted batch job 1"
EOF
chmod +x "$SCRATCH/bin/sbatch"
rm -f "$SCRATCH/captured" "$SCRATCH/PWNED.sb"
# REMOTE_DIR must EXIST: the emitted command is `cd <dir> && sbatch …`, so a nonexistent dir
# short-circuits before sbatch and the check would score an empty argv as "nothing injected".
mkdir -p "$SCRATCH/proj"; REMOTE_DIR="$SCRATCH/proj"
RT_STATE_DIR="$SCRATCH/state16"; SLURM_ENABLED=1; SLURM_LOG_DIR="$SCRATCH"; SLURM_SBATCH_ARGS=""
_ssh_test() { return 0; }; _has_sync() { return 1; }
_ssh() { printf '%s' "$*" > "$SCRATCH/captured"; echo "Submitted batch job 1"; }
_slurm_submit --assume-staged run.sbatch -- "--comment=x; touch $SCRATCH/PWNED.sb" >/dev/null 2>&1
sent="$(cat "$SCRATCH/captured" 2>/dev/null)"
argv="$(cd "$SCRATCH" && PATH="$SCRATCH/bin:$PATH" sh -c "$sent" 2>/dev/null | grep '^SARG\[')"
chk "16i an sbatch arg containing ';' stays ONE argument" \
    "$(grep -qF "SARG[--comment=x; touch $SCRATCH/PWNED.sb]" <<< "$argv" && echo 0 || echo 1)" "argv='$argv'"
chk "16j ... and does not run as a second remote command" \
    "$([ ! -e "$SCRATCH/PWNED.sb" ] && echo 0 || echo 1)" "sent='$sent'"
# Ordinary flags must still reach sbatch as separate arguments.
rm -f "$SCRATCH/captured"
_slurm_submit --assume-staged run.sbatch -- --time=04:00:00 --gres=gpu:2 >/dev/null 2>&1
argv="$(cd "$SCRATCH" && PATH="$SCRATCH/bin:$PATH" sh -c "$(cat "$SCRATCH/captured")" 2>/dev/null | grep -c '^SARG\[')"
chk "16k ordinary sbatch flags still arrive as separate arguments" \
    "$([ "$argv" = "3" ] && echo 0 || echo 1)" "got $argv args (want 3: 2 flags + script)"

# ── 17. `exec` says what it delivered ────────────────────────────────────────
#
# A stream carries no statement about its own completeness. Measured 2026-08-06: a multi-file pull
# through one `exec` returned 1 of 7 files and exited 0; the caller only noticed because it
# happened to hold a manifest. The remote command now emits a TRAILER on stderr after it exits,
# and the payload is counted on the way through — so "the stream ended early" stops being
# indistinguishable from "the command had nothing more to say".
#
# `_ssh` is stubbed to RUN the wrapper locally, so what is scored is the real remote text: the
# trailer really is emitted by a shell, and the filter really has to find it.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="$SCRATCH/proj"; mkdir -p "$REMOTE_DIR"
info() { printf ':: %s\n' "$*" >&2; }
warn() { printf '!! %s\n' "$*" >&2; }
_ssh() { sh -c "$1"; }

O="$SCRATCH/o17"; E="$SCRATCH/e17"

# The trailer is emitted AFTER the command, so it is the last thing the remote shell runs — and
# the wrapper has to end with an explicit `exit`, or every exec would report printf's status.
# That is the fail-open this block exists to prevent, one level up from the one it fixes.
_exec_sync 'exit 7' >"$O" 2>"$E"; rc=$?
chk "17 a complete stream still returns the COMMAND's status, not the trailer's" \
    "$([ "$rc" = 7 ] && echo 0 || echo 1)" "rc=$rc"
# ... and the status alone does not score the SUBSHELL that makes it right. Without one, a literal
# `exit 7` terminates the remote shell before the trailer is written, the stream is then reported
# TRUNCATED — and the status is STILL 7, because the transport carried it. Found by a mutation
# run: dropping the subshell left the check above green. What distinguishes the two is silence.
chk "17a ... having said nothing, because a literal 'exit' did not outrun the trailer" \
    "$([ ! -s "$E" ] && echo 0 || echo 1)" "stderr='$(cat "$E")'"
_exec_sync 'echo hi' >"$O" 2>"$E"; rc=$?
chk "17b ... and a succeeding command still returns 0 with its output" \
    "$([ "$rc" = 0 ] && [ "$(cat "$O")" = "hi" ] && echo 0 || echo 1)" "rc=$rc out='$(cat "$O")'"

# BYTE-EXACT, and this is load-bearing rather than tidy: a live caller pipes `tar cf -` through
# `exec` into `tar xf -`, so one added byte — a newline from a line-oriented filter, an accounting
# line on the wrong stream — corrupts an archive. NUL bytes and no trailing newline, because those
# are exactly what a line-oriented implementation would silently change.
printf 'a\000b\nno-trailing-newline' > "$SCRATCH/bin17.dat"
_exec_sync "cat '$SCRATCH/bin17.dat'" >"$O" 2>"$E"
chk "17c the payload passes through byte-exact (NULs, no trailing newline)" \
    "$(cmp -s "$SCRATCH/bin17.dat" "$O" && echo 0 || echo 1)" "got $(wc -c < "$O") bytes, want $(wc -c < "$SCRATCH/bin17.dat")"

# THE REGRESSION. A stream that ends without the trailer is a PREFIX, and this is the case that
# used to exit 0 with no marker anywhere. Reverting `_exec_sync` to the old pass-through makes
# this stub's rc 0 and this check fail.
_ssh() { printf 'one-of-seven'; return 0; }
_exec_sync 'pull the seven files' >"$O" 2>"$E"; rc=$?
chk "17d a stream that ends without the trailer exits non-zero (was: 0)" \
    "$([ "$rc" = 125 ] && echo 0 || echo 1)" "rc=$rc"
chk "17e ... and says TRUNCATED, naming what did arrive" \
    "$(grep -q 'TRUNCATED' "$E" && grep -q '12 bytes' "$E" && echo 0 || echo 1)" "stderr='$(cat "$E")'"
chk "17f ... while still delivering the prefix it did receive" \
    "$([ "$(cat "$O")" = "one-of-seven" ] && echo 0 || echo 1)" "out='$(cat "$O")'"

# A transport that failed on its own already carries a status, and 125 must not replace it —
# 125 means "no outcome was established", which is a different fact from "ssh said 3".
_ssh() { printf 'x'; return 3; }
_exec_sync 'anything' >"$O" 2>"$E"; rc=$?
chk "17g a truncated stream whose transport reported a status keeps THAT status" \
    "$([ "$rc" = 3 ] && grep -q 'TRUNCATED' "$E" && echo 0 || echo 1)" "rc=$rc"

_ssh() { sh -c "$1"; }

# NEGATIVE CASE, the one that makes the check above worth having: a complete small stream must be
# silent. Without this, "always warn" would pass every check above and the warning would be
# filtered out by every caller within a week — which is what happened to a sibling warning here.
_exec_sync 'echo small' >"$O" 2>"$E"
chk "17h a complete SMALL output prints no accounting line at all" \
    "$([ ! -s "$E" ] && echo 0 || echo 1)" "stderr='$(cat "$E")'"

# Above the threshold the size is reported, because that number is the caller's only handle on a
# cut that happens further downstream than rt can see.
yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 70000 > "$SCRATCH/big17.dat"
_exec_sync "cat '$SCRATCH/big17.dat'" >"$O" 2>"$E"
chk "17i a complete LARGE output reports the byte count it delivered" \
    "$(grep -q '70000 bytes' "$E" && echo 0 || echo 1)" "stderr='$(cat "$E")'"
chk "17j ... and that count is the number of bytes that actually arrived" \
    "$([ "$(wc -c < "$O" | tr -d ' ')" = "70000" ] && echo 0 || echo 1)" "delivered $(wc -c < "$O") bytes"

# The trailer proves the COMMAND wrote everything it had. It says nothing about whether rt handed
# all of it on — and a consumer that closes early takes the tail with it while the command may
# still exit 0. Probed against this commit's own first version: `exec 'cat 400KB' | head -c 5`
# reported "81920 bytes of stdout, complete", which is the unsupported benign claim this whole
# block removes, reintroduced one layer out. rc comes through a file because a pipeline reports
# its LAST stage's status, which is the same reason the docs say not to pipe this.
#
# The payload has to be far larger than a pipe buffer, and that is the boundary this check is
# really about: at 70 KB every byte still reaches rt's stdout — the kernel buffers it and `head`
# throws it away — so "delivered, complete" is TRUE there and the loss is the consumer's, not
# rt's. Only once forwarding itself cannot finish does the claim become rt's to get wrong.
# Measured while writing this check: at 70 KB the defect does not reproduce at all.
yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 2000000 > "$SCRATCH/huge17.dat"
{ _exec_sync "cat '$SCRATCH/huge17.dat'" 2>"$E"; echo $? > "$SCRATCH/rc17"; } | head -c 5 > "$O"
rc="$(cat "$SCRATCH/rc17")"
chk "17r a consumer that closes early is reported as a PREFIX, never as complete" \
    "$([ "$rc" != 0 ] && grep -q 'did NOT deliver the whole payload' "$E" && ! grep -q 'complete' "$E" && echo 0 || echo 1)" \
    "rc=$rc stderr='$(cat "$E")'"

# The remote's own stderr must still arrive, and the trailer must not. An implementation that
# passed the trailer through would leak a token into every caller's diagnostics; one that dropped
# too much would eat the remote's last line, which is silent loss of exactly the kind of message
# a failure is announced in.
_exec_sync 'echo out-line; echo err-line >&2' >"$O" 2>"$E"
chk "17k the remote's stderr still reaches the caller" \
    "$(grep -q '^err-line$' "$E" && echo 0 || echo 1)" "stderr='$(cat "$E")'"
chk "17l ... and the trailer token is not in it" \
    "$(grep -q '__rt_exec_end' "$E" && echo 1 || echo 0)" "stderr='$(cat "$E")'"

# The filter's one hard case: a remote whose last stderr write has no newline, so the trailer is
# not a record of its own. That line must survive — losing it is the silent-loss shape above.
_exec_sync 'printf out; printf no-newline-tail >&2' >"$O" 2>"$E"; rc=$?
chk "17m a stderr line with no trailing newline survives the trailer filter" \
    "$([ "$rc" = 0 ] && grep -q '^no-newline-tail$' "$E" && echo 0 || echo 1)" "rc=$rc stderr='$(cat "$E")'"

# `_exec_reap` is why the accounting does not reinstate an unbounded wait: the readers see EOF
# only once EVERY holder of the payload pipe has closed it, and after `--timeout` kills ssh that
# can include something ssh left behind. Check 14i scores the end-to-end bound; these two score
# the reaper's own two outcomes, since a reaper that never kills and one that always kills both
# leave 14i green.
sleep 6 & slow_pid=$!
# Grouped with stderr closed: the shell announces the killed job on `wait`, and that notice is
# not this check's output.
{ t0=$(date +%s); _exec_reap 1 "$slow_pid"; rr=$?; t1=$(date +%s); wait "$slow_pid"; } 2>/dev/null
chk "17n the reaper kills a reader that outlives the grace, and returns non-zero" \
    "$([ "$rr" != 0 ] && [ $((t1-t0)) -lt 4 ] && echo 0 || echo 1)" "rc=$rr after $((t1-t0))s"
sleep 0 & fast_pid=$!
_exec_reap 3 "$fast_pid"; rr=$?
wait "$fast_pid" 2>/dev/null
chk "17o ... and returns 0 without killing one that finishes inside it" \
    "$([ "$rr" = 0 ] && echo 0 || echo 1)" "rc=$rr"

# The count is ABSENT, not 0, when it could not be taken — `wc` writes its total only at EOF, so
# a killed reader leaves no number, and reporting that as zero would be a measurement nobody made.
out17="$(_exec_account "" "" 0 0 2>&1)"; rc=$?
chk "17p an uncounted stream is reported as unestablished, not as 0 bytes" \
    "$([ "$rc" = 125 ] && grep -q 'unestablished' <<< "$out17" && ! grep -q '0 bytes' <<< "$out17" && echo 0 || echo 1)" \
    "rc=$rc out='$out17'"

# The docs have to carry the new status, or a caller branching on `rt exec` has no way to learn it.
DOCS_DIR="$(dirname "$HERE")"
chk "17q the 125 status is documented where exec's exit codes are" \
    "$(grep -q '125' "$DOCS_DIR/SKILL.md" && grep -q '125' "$DOCS_DIR/README.md" && grep -q '125' "$RT" && echo 0 || echo 1)"

# A command is shell text, so the wrapper must close its subshell on a line of its own. Seen
# 2026-10-01 on a live read: `( ${command} )` on one line turned a heredoc's terminator into
# `EOF )`, the heredoc ran to end of input, the remote shell died on a syntax error before the
# trailer, and exec reported a 0-byte TRUNCATED stream. A trailing `# comment` ate the `)` too.
_exec_sync "$(printf 'cat <<"EOT"\nheredoc-body\nEOT')" >"$O" 2>"$E"; rc=$?
chk "17s a command that ENDS in a heredoc runs (was: syntax error, 0 bytes, TRUNCATED)" \
    "$([ "$rc" = 0 ] && [ "$(cat "$O")" = "heredoc-body" ] && [ ! -s "$E" ] && echo 0 || echo 1)" \
    "rc=$rc out='$(cat "$O")' stderr='$(cat "$E")'"
_exec_sync 'echo kept # a trailing comment' >"$O" 2>"$E"; rc=$?
chk "17t ... and so does one that ends in a comment" \
    "$([ "$rc" = 0 ] && [ "$(cat "$O")" = "kept" ] && echo 0 || echo 1)" "rc=$rc out='$(cat "$O")' stderr='$(cat "$E")'"

load_config() { :; }
_sync_preflight_for_exec() { :; }
exec_args=("" "two words" "single'quote" $'line one\nline two' 'literal $var' 'semicolon; text')
printf '<%s>\n' "${exec_args[@]}" > "$SCRATCH/exec-argv-expected"
cmd_exec --argv bash -c 'printf "<%s>\n" "$@"' fixture "${exec_args[@]}" >"$O" 2>"$E"; rc=$?
chk "17u exec --argv preserves command strings and every argument, including an empty one" \
    "$([ "$rc" = 0 ] && cmp -s "$SCRATCH/exec-argv-expected" "$O" && [ ! -s "$E" ] && echo 0 || echo 1)" \
    "rc=$rc out='$(cat "$O")' stderr='$(cat "$E")'"
pattern="rt-argv-process-probe-$$-${RANDOM}"
cmd_exec --argv pgrep -f "$pattern" >"$O" 2>"$E"; rc=$?
chk "17v an exact-argument process lookup excludes the rt wrapper" \
    "$([ "$rc" = 1 ] && [ ! -s "$O" ] && [ ! -s "$E" ] && echo 0 || echo 1)" "rc=$rc out='$(cat "$O")'"
cat "$SCRATCH/bin17.dat" | cmd_exec --argv cat >"$O" 2>"$E"; rc=$?
chk "17w decoding the exact arguments leaves stdin and stdout byte-exact" \
    "$([ "$rc" = 0 ] && cmp -s "$SCRATCH/bin17.dat" "$O" && echo 0 || echo 1)" "rc=$rc"

for decode_with_base64 in true false; do
  (
    _sync_preflight_for_exec() { exec_has_base64=$decode_with_base64; }
    cmd_exec "pgrep -f '$pattern'"
  ) >"$O" 2>"$E"; rc=$?
  chk "17x shell text stays out of the process list (base64=$decode_with_base64)" \
      "$([ "$rc" = 1 ] && [ ! -s "$O" ] && [ ! -s "$E" ] && echo 0 || echo 1)" "rc=$rc out='$(cat "$O")'"
  (
    _sync_preflight_for_exec() { exec_has_base64=$decode_with_base64; }
    cmd_exec $'cat <<\'END\'\n你好\nEND\n\n'
  ) >"$O" 2>"$E"; rc=$?
  chk "17x1 encoded shell text preserves Unicode and heredocs (base64=$decode_with_base64)" \
      "$([ "$rc" = 0 ] && [ "$(cat "$O")" = '你好' ] && [ ! -s "$E" ] && echo 0 || echo 1)" "rc=$rc $(cat "$E")"
done

printf 'waiting\n' > "$REMOTE_DIR/exec-until-marker"
exec_attempts=0
until cmd_exec 'grep -qx ready exec-until-marker' >"$O" 2>"$E"; do
  exec_attempts=$((exec_attempts + 1))
  [ "$exec_attempts" -lt 2 ] || break
  printf 'ready\n' > "$REMOTE_DIR/exec-until-marker"
done
chk "17x2 an until loop waits until the remote grep exits successfully" \
    "$([ "$exec_attempts" = 1 ] && [ ! -s "$O" ] && [ ! -s "$E" ] && echo 0 || echo 1)"

script_fixture="$SCRATCH/source script.sh"
cat > "$script_fixture" <<'EOF'
printf 'file=%s\n' "${0##*/}"
printf '<%s>\n' "$@"
cat
exit 7
EOF
mkdir -p "$SCRATCH/scriptstage"
(
  export TMPDIR="$SCRATCH/scriptstage"
  main -p h/p exec --script "$script_fixture" -- sh 'two words' '' < "$SCRATCH/bin17.dat"
) >"$O" 2>"$E"; rc=$?
{ printf 'file=source script.sh\n<two words>\n<>\n'; cat "$SCRATCH/bin17.dat"; } > "$SCRATCH/script-expected"
chk "17y exec --script stages an exact snapshot and preserves script name, stdin, args and exit status" \
    "$([ "$rc" = 7 ] && cmp -s "$O" "$SCRATCH/script-expected" && grep -q 'push verified' "$E" \
       && [ -z "$(ls -A "$SCRATCH/scriptstage")" ] && echo 0 || echo 1)" "rc=$rc $(cat "$E")"

(
  export TMPDIR="$SCRATCH/scriptstage"
  _exec_bg() { (cd "$REMOTE_DIR" && sh -c "$1"); [ "$?" -eq 7 ]; }
  main -p h/p exec --bg --name stage --script "$script_fixture" -- sh 'two words' '' < "$SCRATCH/bin17.dat"
) >"$O" 2>"$E"; rc=$?
printf 'file=source script.sh\n<two words>\n<>\n' > "$SCRATCH/script-expected"
chk "17y1 a background script uses tmux's own stdin and removes its staged copy after it exits" \
    "$([ "$rc" = 0 ] && cmp -s "$O" "$SCRATCH/script-expected" && [ -z "$(ls -A "$SCRATCH/scriptstage")" ] && echo 0 || echo 1)" "rc=$rc $(cat "$E")"

# ── 18. verified bulk transfer: `fetch` and `push` ───────────────────────────
#
# `exec`'s trailer made truncation VISIBLE and block 17 scores that. This block scores the half
# 17 cannot: of the four real script callers, NOT ONE branches on `rt exec`'s status — every one
# pipes stdout into tar/grep/awk, a pipeline reports its LAST stage, and three of the four discard
# stderr too. So the fix is not a louder signal, it is a destination that is never a partial file.
#
# The invariant every check below is an instance of: **on any path that is not a verified
# success, the destination is not written and no incoming file is left behind.**
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="$SCRATCH/proj"; mkdir -p "$REMOTE_DIR"
info() { printf ':: %s\n' "$*" >&2; }
warn() { printf '!! %s\n' "$*" >&2; }
_sync_preflight_for_exec() { :; }            # offline: reachability/flush are block 4-6's job
_ssh() { sh -c "$1"; }

D="$SCRATCH/fetch"; mkdir -p "$D"; E18="$SCRATCH/e18"
printf 'col,val\n1,2\n' > "$REMOTE_DIR/one.csv"
leftovers() { ls "$D"/*.rt-incoming.* 2>/dev/null | wc -l | tr -d ' '; }

cmd_fetch "$D/got.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18 fetch delivers a verified payload and returns 0" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/got.csv" && echo 0 || echo 1)" "rc=$rc"
chk "18a ... reporting the digest it verified, not just a byte count" \
    "$(grep -q 'sha256' "$E18" && echo 0 || echo 1)" "stderr='$(cat "$E18")'"
chk "18b ... and leaves no incoming file behind" "$([ "$(leftovers)" = 0 ] && echo 0 || echo 1)"

# BYTE-EXACT, for the same reason block 17c is: the real caller fetches a tar.
printf 'a\000b\nno-trailing-newline' > "$REMOTE_DIR/bin.dat"
cmd_fetch "$D/bin.out" "cat $REMOTE_DIR/bin.dat" 2>"$E18"
chk "18c the payload is byte-exact through fetch (NULs, no trailing newline)" \
    "$(cmp -s "$REMOTE_DIR/bin.dat" "$D/bin.out" && echo 0 || echo 1)"

printf 'old\n' > "$D/gated.txt"
: > "$REMOTE_DIR/one.done"
cmd_fetch --require-file one.done --require-file="second's done" "$D/gated.txt" 'touch ran; printf new' 2>"$E18"; rc=$?
chk "18c1 fetch checks every marker before the remote command runs" \
    "$([ "$rc" = 66 ] && grep -qF "second's done" "$E18" && [ ! -e "$REMOTE_DIR/ran" ] \
        && [ "$(cat "$D/gated.txt")" = old ] && echo 0 || echo 1)" "rc=$rc"
: > "$REMOTE_DIR/second's done"
cmd_fetch --require-file one.done --require-file="second's done" "$D/gated.txt" 'touch ran; printf new' 2>"$E18"; rc=$?
chk "18c2 with every marker present, fetch verifies and installs the output" \
    "$([ "$rc" = 0 ] && [ -e "$REMOTE_DIR/ran" ] && [ "$(cat "$D/gated.txt")" = new ] && echo 0 || echo 1)" "rc=$rc"

# THE REGRESSION, and the reason this verb exists. A cut stream reaches no trailer. Under `exec`
# this is a 125 nobody reads; here the destination must simply not appear.
printf 'existing\n' > "$D/keep.csv"
_ssh() { printf 'one-of-seven'; return 0; }
cmd_fetch "$D/keep.csv" "pull the seven files" 2>"$E18"; rc=$?
chk "18d a stream that ends without the trailer does NOT write the destination" \
    "$([ "$rc" = 125 ] && [ "$(cat "$D/keep.csv")" = "existing" ] && echo 0 || echo 1)" "rc=$rc"
chk "18e ... and removes the incoming file rather than leaving a partial for a later glob" \
    "$([ "$(leftovers)" = 0 ] && echo 0 || echo 1)"

# DIGEST MISMATCH — the case a byte count cannot catch: the remote reports what it MEANT to send,
# and something between there and here altered it. Emitted with a correct-length but wrong-content
# payload, so a length check alone would pass this.
_ssh() { sh -c "$1" | tr 'a-z' 'A-Z'; }      # same length, different bytes, real trailer
cmd_fetch "$D/mismatch.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18f a payload altered in transit is a DIGEST MISMATCH, not a short file" \
    "$([ "$rc" = 3 ] && grep -q 'DIGEST MISMATCH' "$E18" && echo 0 || echo 1)" "rc=$rc"
chk "18g ... and the destination is not created" \
    "$([ ! -e "$D/mismatch.csv" ] && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)"

_ssh() { sh -c "$1"; }

# A payload from a command that FAILED is not an artifact, whatever its digest says. `tar cf -`
# exiting non-zero still writes a valid-looking prefix, which is precisely the opt-dyn caller.
cmd_fetch "$D/failed.csv" "echo partial; exit 4" 2>"$E18"; rc=$?
chk "18h a non-zero remote command does not write the destination, and keeps its own status" \
    "$([ "$rc" = 4 ] && [ ! -e "$D/failed.csv" ] && echo 0 || echo 1)" "rc=$rc"

_ssh() { sh -c "$1" | tee "$SCRATCH/failed-payload"; }
cmd_fetch "$D/keep.csv" 'printf partial; printf "tar: file changed as we read it\n" >&2; exit 1' 2>"$E18"; rc=$?
chk "18h1 a failed archive reports remote stderr without transferring its partial payload" \
    "$([ "$rc" = 1 ] && [ ! -s "$SCRATCH/failed-payload" ] && [ "$(cat "$D/keep.csv")" = existing ] \
        && grep -q 'file changed as we read it' "$E18" && grep -q 'the remote command exited 1' "$E18" && echo 0 || echo 1)" "rc=$rc"
_ssh() { sh -c "$1"; }
cmd_fetch --timeout 10 "$D/failed.csv" 'exit 124' 2>"$E18"; rc=$?
chk "18h2 a known remote exit 124 is reported as a command failure" \
    "$([ "$rc" = 124 ] && [ ! -e "$D/failed.csv" ] && grep -q 'the remote command exited 124' "$E18" \
        && ! grep -q 'bound ended' "$E18" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"

# UNVERIFIABLE is not MISMATCH — the distinction `rt verify` already draws, and the one that
# decides whether a human should investigate the file or the host.
_ssh() { PATH="$SCRATCH/nosha" sh -c "$1"; }
mkdir -p "$SCRATCH/nosha"
for b in sh cat awk wc mktemp rm printf dirname tr; do
  p="$(command -v $b)"; [ -n "$p" ] && ln -sf "$p" "$SCRATCH/nosha/$b"
done
cmd_fetch "$D/nosha.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18i a remote with no sha256 tool is UNVERIFIABLE (2), never a mismatch" \
    "$([ "$rc" = 2 ] && grep -q 'UNVERIFIABLE' "$E18" && ! grep -q 'MISMATCH' "$E18" && echo 0 || echo 1)" "rc=$rc"
chk "18j ... and still does not write the destination" \
    "$([ ! -e "$D/nosha.csv" ] && echo 0 || echo 1)"

_ssh() { sh -c "$1"; }

# A destination directory that does not exist is usually the two arguments in the other order, so the
# guard stays — but a caller writing into a genuinely new tree should not have to mkdir by hand first
# (2026-11-24: pulling a run's files back into a repo that never had that directory). `push` already
# spells this --mkdir.
( cmd_fetch "$D/fresh/sub/got.csv" "cat $REMOTE_DIR/one.csv" ) 2>"$E18"; rc=$?
chk "18j1 a missing destination directory still fails, and the message now names --mkdir" \
    "$([ "$rc" = 1 ] && [ ! -d "$D/fresh" ] && grep -q -- '--mkdir' "$E18" && echo 0 || echo 1)" "rc=$rc"
cmd_fetch --mkdir "$D/fresh/sub/got.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18j2 --mkdir creates the tree and delivers the verified payload" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/fresh/sub/got.csv" && echo 0 || echo 1)" "rc=$rc"
( cmd_fetch "$D/flag-after2.csv" "cat $REMOTE_DIR/one.csv" --mkdir ) 2>"$E18"; rc=$?
chk "18j3 --mkdir after the command is refused, like the other flags" \
    "$([ "$rc" = 1 ] && grep -q 'Options go first' "$E18" && [ ! -e "$D/flag-after2.csv" ] && echo 0 || echo 1)" "rc=$rc"

_ssh() { sh -c "$1"; }

# ── push: the INPUT side, and it is a different incident ─────────────────────
# `base64 < local | rt exec 'base64 -d > remote'` delivered an EMPTY stdin stream 2 of 3 times.
# base64 -d succeeded on zero bytes, wrote a 0-byte file, exited 0 — a 0-byte script "deployed"
# cleanly and a GPU evaluation was consumed running `python3 <empty file>`.
P="$SCRATCH/push"; mkdir -p "$P"; REMOTE_DIR="$P"
printf '#!/usr/bin/env python3\nprint("real")\n' > "$SCRATCH/script.py"
cmd_push "$SCRATCH/script.py" "installed.py" 2>"$E18"; rc=$?
chk "18k push installs a verified payload and returns 0" \
    "$([ "$rc" = 0 ] && cmp -s "$SCRATCH/script.py" "$P/installed.py" && echo 0 || echo 1)" "rc=$rc"

# THE INCIDENT: an empty delivery. Under the old pipeline this exited 0 and installed 0 bytes.
_ssh() { sh -c "$1" < /dev/null; }
cmd_push "$SCRATCH/script.py" "empty.py" 2>"$E18"; rc=$?
chk "18l an EMPTY stdin delivery is a digest mismatch, not a successful 0-byte install" \
    "$([ "$rc" = 3 ] && [ ! -e "$P/empty.py" ] && echo 0 || echo 1)" "rc=$rc"

# ... and it must not damage a file that is already there. The recorded harm was a GPU run on a
# clean-looking replacement, so overwriting a good script with nothing is the shape to prevent.
printf 'GOOD\n' > "$P/live.py"
cmd_push "$SCRATCH/script.py" "live.py" 2>"$E18"
chk "18m ... leaving an existing destination untouched" \
    "$([ "$(cat "$P/live.py")" = "GOOD" ] && echo 0 || echo 1)" "got='$(cat "$P/live.py")'"
chk "18n ... and no incoming file beside it" \
    "$([ "$(ls "$P"/*.rt-incoming.* 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && echo 0 || echo 1)"

# Modes follow cp/scp (owner ruling 2026-10-14). The install used the remote default mode, so a
# pushed helper lost +x — and re-pushing an UNCHANGED live helper stripped it too, leaving two PATH
# helpers non-executable for ~16 s under a running job (2026-10-10).
modeof() { python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o7777)[2:])' "$1"; }
_ssh() { sh -c "umask 022; $1"; }
printf '#!/bin/sh\necho tool\n' > "$SCRATCH/tool.sh"; chmod 755 "$SCRATCH/tool.sh"
cmd_push "$SCRATCH/tool.sh" "tool.sh" 2>"$E18"; rc=$?
chk "18x a NEW file takes the local mode under the remote umask (an executable stays one)" \
    "$([ "$rc" = 0 ] && [ "$(modeof "$P/tool.sh")" = 755 ] && echo 0 || echo 1)" "rc=$rc mode=$(modeof "$P/tool.sh")"
cmd_push "$SCRATCH/tool.sh" "tool.sh" 2>"$E18"; rc=$?
chk "18y re-pushing an unchanged executable keeps it executable" \
    "$([ "$rc" = 0 ] && [ "$(modeof "$P/tool.sh")" = 755 ] && echo 0 || echo 1)" "rc=$rc mode=$(modeof "$P/tool.sh")"
printf 'old\n' > "$P/tight.sh"; chmod 750 "$P/tight.sh"
printf 'new\n' > "$SCRATCH/plain.txt"; chmod 644 "$SCRATCH/plain.txt"
cmd_push "$SCRATCH/plain.txt" "tight.sh" 2>"$E18"; rc=$?
chk "18z a REPLACED file keeps its own mode, neither loosened nor stripped" \
    "$([ "$rc" = 0 ] && [ "$(modeof "$P/tight.sh")" = 750 ] && [ "$(cat "$P/tight.sh")" = new ] && echo 0 || echo 1)" "rc=$rc mode=$(modeof "$P/tight.sh")"
chmod 600 "$SCRATCH/plain.txt"
cmd_push "$SCRATCH/plain.txt" "private.txt" 2>"$E18"; rc=$?
chk "18z2 ... and a new file never comes out looser than its local copy" \
    "$([ "$rc" = 0 ] && [ "$(modeof "$P/private.txt")" = 600 ] && echo 0 || echo 1)" "rc=$rc mode=$(modeof "$P/private.txt")"
ln -sf "$SCRATCH/plain.txt" "$SCRATCH/link.txt"     # a 0600 target behind a symlink
cmd_push "$SCRATCH/link.txt" "via-link.txt" 2>"$E18"; rc=$?
chk "18z3 ... including through a symlink, which carries its TARGET's mode" \
    "$([ "$rc" = 0 ] && [ "$(modeof "$P/via-link.txt")" = 600 ] && echo 0 || echo 1)" "rc=$rc mode=$(modeof "$P/via-link.txt")"

# SSH executes the payload in the remote login shell, not necessarily sh. zsh's
# default arithmetic treats 0644 as decimal, producing a write-only destination.
# Run the actual payload across shells and masks, including deliberately unreadable
# modes: cp semantics must be preserved rather than silently adding owner read.
for push_shell in sh bash zsh; do
  if ! command -v "$push_shell" >/dev/null 2>&1; then
    printf '  SKIP 18z4 push modes under %s (not installed)\n' "$push_shell"
    continue
  fi
  _ssh() { "$push_shell" -f -c "set -C; umask $push_mask; $1"; }
  for push_case in 644:022:644 755:027:750 600:000:600 644:222:444 644:077:600 644:777:0; do
    IFS=: read -r push_mode push_mask push_expected <<< "$push_case"
    chmod "$push_mode" "$SCRATCH/plain.txt"
    push_dest="mode-$push_shell-$push_mode-$push_mask"
    cmd_push "$SCRATCH/plain.txt" "$push_dest" 2>"$E18"; rc=$?
    chk "18z4 $push_shell new $push_mode masked by $push_mask -> $push_expected" \
        "$([ "$rc" = 0 ] && [ "$(modeof "$P/$push_dest")" = "$push_expected" ] && echo 0 || echo 1)" \
        "rc=$rc mode=$(modeof "$P/$push_dest")"
  done
  push_mask=777
  push_dest="replace-$push_shell"
  printf 'old\n' > "$P/$push_dest"; chmod 750 "$P/$push_dest"
  cmd_push "$SCRATCH/plain.txt" "$push_dest" 2>"$E18"; rc=$?
  chk "18z5 $push_shell replacement preserves destination mode under umask 0777" \
      "$([ "$rc" = 0 ] && [ "$(modeof "$P/$push_dest")" = 750 ] && cmp -s "$SCRATCH/plain.txt" "$P/$push_dest" && echo 0 || echo 1)" \
      "rc=$rc mode=$(modeof "$P/$push_dest")"
done
_ssh() { sh -c "$1"; }

_ssh() { sh -c "$1"; }

# ── 18x. the invocation mistakes that kept recurring (2026-10-24..11-16) ──────
# push: one local file and a remote destination. `rt push a.py b.py` installed a.py AS b.py on the
# remote, silently; a directory was refused without a next step; a missing parent cost a failed
# push and a round trip every time.
printf 'A\n' > "$SCRATCH/a.py"; printf 'B\n' > "$SCRATCH/b.py"; printf 'REMOTE-B\n' > "$P/b.py"
( cd "$SCRATCH" && cmd_push a.py b.py ) 2>"$E18"; rc=$?
chk "18x1 a second argument that is another local file is refused, not installed over" \
    "$([ "$rc" = 1 ] && grep -q 'ONE local file' "$E18" && [ "$(cat "$P/b.py")" = "REMOTE-B" ] && echo 0 || echo 1)" "rc=$rc"
mkdir -p "$SCRATCH/variant"; printf 'A-variant\n' > "$SCRATCH/variant/a.py"
( cd "$SCRATCH" && cmd_push variant/a.py a.py ) 2>"$E18"; rc=$?
chk "18x2 ... a destination that only shares its NAME with a local file is the ordinary case" \
    "$([ "$rc" = 0 ] && [ "$(cat "$P/a.py" 2>/dev/null)" = "A-variant" ] && echo 0 || echo 1)" "rc=$rc"
( cd "$SCRATCH" && cmd_push a.py "$P/b.py" ) 2>"$E18"; rc=$?
chk "18x3 ... and an absolute remote path says the destination is meant" \
    "$([ "$rc" = 0 ] && [ "$(cat "$P/b.py")" = "A" ] && echo 0 || echo 1)" "rc=$rc"
( cmd_push "$SCRATCH/variant" "variant" ) 2>"$E18"; rc=$?
chk "18x4 a directory source is refused with the way to send it" \
    "$([ "$rc" = 1 ] && grep -q 'is a directory' "$E18" && grep -q 'tar czf' "$E18" && echo 0 || echo 1)" "rc=$rc"
cmd_push "$SCRATCH/a.py" "fresh/deep/a.py" 2>"$E18"; rc=$?
chk "18x5 a missing parent directory still fails, and the message names --mkdir" \
    "$([ "$rc" = 98 ] && grep -q -- '--mkdir' "$E18" && [ ! -e "$P/fresh" ] && echo 0 || echo 1)" "rc=$rc"
cmd_push --mkdir "$SCRATCH/a.py" "fresh/deep/a.py" 2>"$E18"; rc=$?
chk "18x6 --mkdir creates the parent and installs the verified file" \
    "$([ "$rc" = 0 ] && cmp -s "$SCRATCH/a.py" "$P/fresh/deep/a.py" && echo 0 || echo 1)" "rc=$rc"
# fetch: the local path comes first and the second argument is a command; fetch's own flags go
# before both; and fetch never reads its caller's stdin.
REMOTE_DIR="$SCRATCH/proj"
( cmd_fetch "/no-such-remote-dir/one.csv" "$D/swapped.csv" ) 2>"$E18"; rc=$?
chk "18x7 the two arguments in the other order are answered with the form to use" \
    "$([ "$rc" = 1 ] && grep -q 'LOCAL path to write first' "$E18" && grep -q 'cat <remote-path>' "$E18" && [ ! -e "$D/swapped.csv" ] && echo 0 || echo 1)" "rc=$rc"
cmd_fetch "$REMOTE_DIR/one.csv" "$D/swapped.csv" 2>"$E18"; rc=$?
chk "18x7b a swapped fetch with an existing parent shows the form on exit 127" \
    "$([ "$rc" = 127 ] && grep -q 'the remote command exited 127' "$E18" && grep -q 'cat <remote-path>' "$E18" \
        && cmp -s "$REMOTE_DIR/one.csv" "$D/got.csv" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
( cmd_fetch "$D/flag-after.csv" "cat $REMOTE_DIR/one.csv" --no-flush ) 2>"$E18"; rc=$?
chk "18x8 --no-flush after the command is refused, not sent to the remote" \
    "$([ "$rc" = 1 ] && grep -q 'Options go first' "$E18" && [ ! -e "$D/flag-after.csv" ] && echo 0 || echo 1)" "rc=$rc"
( cmd_fetch "$D/flag-after.csv" "cat $REMOTE_DIR/one.csv" --timeout 30 ) 2>"$E18"; rc=$?
chk "18x9 --timeout after a quoted command is refused the same way" \
    "$([ "$rc" = 1 ] && grep -q 'Options go first' "$E18" && [ ! -e "$D/flag-after.csv" ] && echo 0 || echo 1)" "rc=$rc"
cmd_fetch "$D/own-flag.txt" echo --timeout=5 2>"$E18"; rc=$?
chk "18x10 ... while a word-by-word remote command keeps a --timeout of its own" \
    "$([ "$rc" = 0 ] && [ "$(cat "$D/own-flag.txt" 2>/dev/null)" = "--timeout=5" ] && echo 0 || echo 1)" "rc=$rc"
_ssh() { cat > /dev/null; sh -c "$1"; }          # like real ssh: takes all the stdin it is given
left="$(printf 'second\nthird\n' | { cmd_fetch "$D/in-a-loop.csv" "cat $REMOTE_DIR/one.csv" 2>/dev/null; cat; })"
chk "18x11 fetch inside a read loop leaves the rest of the loop's input alone" \
    "$([ "$left" = "$(printf 'second\nthird')" ] && cmp -s "$REMOTE_DIR/one.csv" "$D/in-a-loop.csv" && echo 0 || echo 1)" "left='$left'"
left="$(printf 'second\nthird\n' | { cmd_fetch --timeout 20 "$D/in-a-loop2.csv" "cat $REMOTE_DIR/one.csv" 2>/dev/null; cat; })"
chk "18x12 ... with --timeout too" \
    "$([ "$left" = "$(printf 'second\nthird')" ] && cmp -s "$REMOTE_DIR/one.csv" "$D/in-a-loop2.csv" && echo 0 || echo 1)" "left='$left'"
_ssh() { sh -c "$1"; }
REMOTE_DIR="$P"

# ── 18y. fetch --detached: the command outlives the connection ───────────────
# A foreground fetch is one ssh session; on a host that closes sessions after a minute, or over
# a tree that takes minutes to list, nothing arrived (about twenty reports, 2026-10-19..11-14).
# Detached, the job runs on the remote and its payload is asked for in pieces. The stubs play
# the remote: `_exec_bg` runs the job text as tmux's shell would, `_ssh` runs each short call.
DH="$SCRATCH/dhome"; mkdir -p "$DH/.rt_logs"
REMOTE_DIR="$SCRATCH/proj"
_exec_bg() { ( cd "$REMOTE_DIR" && HOME="$DH" sh -c "$1" ) > "$DH/.rt_logs/${RT_SESSION_PREFIX}$2.log" 2>&1; return 0; }
_ssh() { HOME="$DH" sh -c "$1"; }
staged() { ls "$DH/.rt_logs" 2>/dev/null | grep -c -e '\.out$' -e '\.trailer$' | tr -d ' '; }
head -c 100000 /dev/urandom > "$REMOTE_DIR/big.bin"

RT_FETCH_POLL=0 cmd_fetch --detached "$D/det.bin" "cat $REMOTE_DIR/bin.dat" 2>"$E18"; rc=$?
chk "18y1 a detached fetch delivers a verified, byte-exact payload" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/bin.dat" "$D/det.bin" && grep -q 'sha256' "$E18" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
chk "18y2 ... and leaves nothing staged on the remote or beside the destination" \
    "$([ "$(staged)" = 0 ] && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "staged=$(staged) leftovers=$(leftovers)"

: > "$SCRATCH/pieces"
_ssh() { case "$1" in *'tail -c'*) echo piece >> "$SCRATCH/pieces" ;; esac; HOME="$DH" sh -c "$1"; }
RT_FETCH_POLL=0 RT_FETCH_CHUNK_BYTES=30000 cmd_fetch --detached "$D/det-big.bin" "cat $REMOTE_DIR/big.bin" 2>"$E18"; rc=$?
chk "18y3 a payload larger than one piece is assembled from several, byte-exact" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/big.bin" "$D/det-big.bin" && [ "$(wc -l < "$SCRATCH/pieces" | tr -d ' ')" = 4 ] && echo 0 || echo 1)" \
    "rc=$rc pieces=$(wc -l < "$SCRATCH/pieces" | tr -d ' ')"

# The connection drops mid-piece: the piece is asked for again, and what arrives is still whole.
: > "$SCRATCH/pieces"
_ssh() {
  case "$1" in *'tail -c'*)
    echo piece >> "$SCRATCH/pieces"
    if [ "$(wc -l < "$SCRATCH/pieces" | tr -d ' ')" = 2 ]; then HOME="$DH" sh -c "$1" | head -c 1000; return 255; fi ;;
  esac
  HOME="$DH" sh -c "$1"
}
RT_FETCH_POLL=0 RT_FETCH_RETRY_WAIT=0 RT_FETCH_CHUNK_BYTES=30000 cmd_fetch --detached "$D/det-cut.bin" "cat $REMOTE_DIR/big.bin" 2>"$E18"; rc=$?
chk "18y4 a piece cut in transit is fetched again, and the payload still verifies" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/big.bin" "$D/det-cut.bin" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"

# A piece that arrives short while ssh still reports success is counted, not appended.
: > "$SCRATCH/pieces"
_ssh() {
  case "$1" in *'tail -c'*)
    echo piece >> "$SCRATCH/pieces"
    if [ "$(wc -l < "$SCRATCH/pieces" | tr -d ' ')" = 2 ]; then HOME="$DH" sh -c "$1" | head -c 1000; return 0; fi ;;
  esac
  HOME="$DH" sh -c "$1"
}
RT_FETCH_POLL=0 RT_FETCH_RETRY_WAIT=0 RT_FETCH_CHUNK_BYTES=30000 cmd_fetch --detached "$D/det-short.bin" "cat $REMOTE_DIR/big.bin" 2>"$E18"; rc=$?
chk "18y4b a piece that arrives short under a zero status is fetched again too" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/big.bin" "$D/det-short.bin" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"

# ... and a transfer that is cut every time ends without a destination, keeping the staged file.
_ssh() { case "$1" in *'tail -c'*) HOME="$DH" sh -c "$1" | head -c 10; return 255 ;; esac; HOME="$DH" sh -c "$1"; }
printf 'existing\n' > "$D/det-keep.bin"
RT_FETCH_POLL=0 RT_FETCH_RETRY_WAIT=0 cmd_fetch --detached "$D/det-keep.bin" "cat $REMOTE_DIR/big.bin" 2>"$E18"; rc=$?
chk "18y5 a transfer cut every time writes nothing (125) and says where the payload is kept" \
    "$([ "$rc" = 125 ] && [ "$(cat "$D/det-keep.bin")" = existing ] && [ "$(leftovers)" = 0 ] \
       && grep -q 'is kept on' "$E18" && [ "$(staged)" = 2 ] && echo 0 || echo 1)" "rc=$rc staged=$(staged)"
rm -f "$DH"/.rt_logs/*

# An unreachable host is not "not done": failed checks are waited out, not read as an answer.
: > "$SCRATCH/checks"
_ssh() {
  case "$1" in *'.trailer 2>/dev/null; true')
    echo check >> "$SCRATCH/checks"
    [ "$(wc -l < "$SCRATCH/checks" | tr -d ' ')" -gt 3 ] || return 255 ;;
  esac
  HOME="$DH" sh -c "$1"
}
RT_FETCH_POLL=0 cmd_fetch --detached "$D/det-unreach.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18y6 three unanswered checks are said, waited out, and the payload still arrives" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/det-unreach.csv" && grep -q 'three checks in a row' "$E18" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
_ssh() { HOME="$DH" sh -c "$1"; }

RT_FETCH_POLL=0 cmd_fetch --detached "$D/det-failed.csv" \
  'printf partial; printf "tar: file changed as we read it\n" >&2; exit 1' >"$SCRATCH/det-stdout" 2>"$E18"; rc=$?
chk "18y7 a failed detached fetch surfaces remote stderr and keeps its status" \
    "$([ "$rc" = 1 ] && [ ! -e "$D/det-failed.csv" ] && [ "$(staged)" = 0 ] && [ ! -s "$SCRATCH/det-stdout" ] \
        && grep -q 'file changed as we read it' "$E18" && grep -q 'logs rt_h_p_bg_fetch-' "$E18" && echo 0 || echo 1)" "rc=$rc staged=$(staged) $(cat "$E18")"

# A job still running at the bound: the wait ends, nothing is written, the job is named.
_exec_bg() { return 0; }
t0=$(date +%s); RT_FETCH_POLL=8 cmd_fetch --detached --timeout 1 "$D/det-late.csv" "sleep 600" 2>"$E18"; rc=$?; t1=$(date +%s)
chk "18y8 --timeout ends the wait (124) on a job that has not finished, and names it" \
    "$([ "$rc" = 124 ] && [ ! -e "$D/det-late.csv" ] && [ $((t1 - t0)) -le 5 ] && grep -q 'left running' "$E18" && echo 0 || echo 1)" "rc=$rc after $((t1 - t0))s"

_ssh() { sleep 8; }
t0=$(date +%s); cmd_fetch --detached --timeout 1 "$D/det-stuck-check.csv" true 2>"$E18"; rc=$?; t1=$(date +%s)
chk "18y8a the detached timeout bounds a stalled status probe" \
    "$([ "$rc" = 124 ] && [ ! -e "$D/det-stuck-check.csv" ] && [ $((t1 - t0)) -le 5 ] && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc after $((t1 - t0))s"
_exec_bg() { ( cd "$REMOTE_DIR" && HOME="$DH" sh -c "$1" ) > "$DH/.rt_logs/job.log" 2>&1; return 0; }
_ssh() {
  case "$1" in *'tail -c +'*) printf partial; sleep 8 ;; *) HOME="$DH" sh -c "$1" ;; esac
}
printf 'original\n' > "$D/det-stuck-chunk.csv"
t0=$(date +%s)
cmd_fetch --detached --timeout 2 "$D/det-stuck-chunk.csv" 'cat one.csv' 2>"$E18"; rc=$?; t1=$(date +%s)
chk "18y8b a stalled chunk times out, preserves the original destination and keeps the staged payload" \
    "$([ "$rc" = 124 ] && [ "$(cat "$D/det-stuck-chunk.csv")" = original ] && [ $((t1 - t0)) -le 6 ] \
       && [ "$(leftovers)" = 0 ] && [ "$(staged)" = 2 ] && grep -q 'finished payload remains' "$E18" && echo 0 || echo 1)" "rc=$rc after $((t1 - t0))s $(cat "$E18")"

_ssh() { HOME="$DH" sh -c "$1"; }
cmd_fetch --detached --timeout 5 "$D/det-bounded.csv" 'cat one.csv' 2>"$E18"; rc=$?
chk "18y8c a bounded detached fetch can still verify and deliver normally" \
    "$([ "$rc" = 0 ] && cmp -s "$D/det-bounded.csv" "$REMOTE_DIR/one.csv" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
rm -f "$DH"/.rt_logs/*

(
  stopped=TERM
  _ssh() { printf '%s\n' "$1" > "$SCRATCH/det-stop-command"; return 1; }
  _fetch_detached_wait "$D/det-stopped.csv" "$SCRATCH/det-stop" rt_h_p_bg_fetch-1 /tmp/rt-test-stage 5
) 2>"$E18"; rc=$?
chk "18y8d cancellation targets the exact tmux session and reports an unconfirmed stop" \
    "$([ "$rc" = 143 ] && grep -qF "tmux kill-session -t '=rt_h_p_bg_fetch-1' && rm" "$SCRATCH/det-stop-command" \
       && grep -q 'Could not confirm' "$E18" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"

# Altered in transit: every piece has the right length, and only the digest can tell.
_ssh() { case "$1" in *'tail -c'*) HOME="$DH" sh -c "$1" | tr 'a-z' 'A-Z'; return 0 ;; esac; HOME="$DH" sh -c "$1"; }
RT_FETCH_POLL=0 cmd_fetch --detached "$D/det-mismatch.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18y9 a payload altered in transit is a DIGEST MISMATCH and is not written" \
    "$([ "$rc" = 3 ] && grep -q 'DIGEST MISMATCH' "$E18" && [ ! -e "$D/det-mismatch.csv" ] && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc"
rm -f "$DH"/.rt_logs/*
_ssh() { sh -c "$1"; }
set +e; source "$RT" 2>/dev/null; set +e          # the real _exec_bg back
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"
info() { printf ':: %s\n' "$*" >&2; }
warn() { printf '!! %s\n' "$*" >&2; }
_sync_preflight_for_exec() { :; }
_ssh() { sh -c "$1"; }
REMOTE_DIR="$P"

# THE FALSE-POSITIVE GUARD. Every check above is satisfied by a `fetch` that never writes
# anything and a `push` that always refuses. Without this the whole block scores a broken tool
# as correct — the same guard block 17h exists to be.
REMOTE_DIR="$SCRATCH/proj"                   # the push checks repointed it
cmd_fetch "$D/still-works.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18o the happy path still writes, after every refusal above" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/still-works.csv" && echo 0 || echo 1)" "rc=$rc"

# The verbs and their statuses have to be documented, or a caller cannot adopt them.
chk "18p fetch/push and their exit codes are documented" \
    "$(grep -q 'rt fetch' "$DOCS_DIR/SKILL.md" && grep -q 'rt fetch' "$DOCS_DIR/README.md" \
       && grep -q 'rt push' "$DOCS_DIR/SKILL.md" && echo 0 || echo 1)"

# Restore the REAL preflight, classifiers and transfer path. Only the SSH and Mutagen
# boundaries are fake: the remote command, trailer, digest and final rename all run locally.
# This covers the owner-approved 2026-09-12 override without certifying stale local edits.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="$SCRATCH/proj"
C18="$SCRATCH/calls18"; FAKE_SYNC18=active; FAKE_SSH18=up
mutagen() {
  if [[ "$1 $2" == 'sync list' && "$*" == *'.Identifier'* ]]; then
    printf 'mutagen sync identify\n' >> "$C18"
    printf 'sync_fixture\n'
    return
  fi
  printf 'mutagen %s\n' "$1 $2" >> "$C18"
  case "$1 $2" in
    'sync list')
      case "$FAKE_SYNC18" in
        active|vanished-on-flush) printf 'false|Watching|true|true|true|1|1|10|1|\n' ;;
        lost|removed)
          if [ "$(grep -cx 'mutagen sync list' "$C18")" = 1 ]; then
            printf 'false|Watching|true|true|true|1|1|10|1|\n'
          else
            [ "$FAKE_SYNC18" = removed ]
          fi ;;
        paused) printf 'true|Disconnected|false|false||||||\n' ;;
        unknown) return 1 ;;
      esac ;;
    'sync flush')
      if [[ "$3" == sync_fixture ]]; then
        printf 'mutagen flushed exact ID\n' >> "$C18"
        [[ "$FAKE_SYNC18" != vanished-on-flush ]]
      else
        return 0  # A Mutagen selector flush succeeds even after its session disappears.
      fi ;;
    *) return 1 ;;
  esac
}
_ssh() {
  if [[ "$1" == 'echo ok' ]]; then
    printf 'ssh probe\n' >> "$C18"
    [[ "$FAKE_SSH18" != down ]]
  else
    printf 'ssh payload\n' >> "$C18"
    [[ "$FAKE_SSH18" != notice ]] || printf 'Warning: Permanently added host key\n' >&2
    sh -c "$1"
  fi
}
: > "$C18"
cmd_fetch "$D/default.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18q fetch still flushes by default before delivering a verified payload" \
    "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/default.csv" \
       && awk '/^mutagen flushed exact ID$/{flushed=1} /^ssh payload$/{if(flushed) ok=1} END{exit !ok}' "$C18" \
       && echo 0 || echo 1)" "rc=$rc calls='$(cat "$C18")'"

for FAKE_SYNC18 in lost removed; do
  : > "$C18"
  (cmd_fetch "$D/raced-$FAKE_SYNC18.csv" 'cat one.csv') 2>"$E18"; rc=$?
  chk "18q1 fetch refuses when an observed session becomes $FAKE_SYNC18" \
      "$([ "$rc" != 0 ] && [ ! -e "$D/raced-$FAKE_SYNC18.csv" ] && ! grep -q 'ssh payload' "$C18" \
         && grep -q 'Sync could NOT be flushed' "$E18" && echo 0 || echo 1)" "rc=$rc calls='$(cat "$C18")'"
done

FAKE_SYNC18=vanished-on-flush; : > "$C18"
(cmd_fetch "$D/vanished-on-flush.csv" 'cat one.csv') 2>"$E18"; rc=$?
chk "18q1b the flush refuses a session that disappears after identification" \
    "$([ "$rc" = 1 ] && grep -q 'mutagen flushed exact ID' "$C18" && ! grep -q 'ssh payload' "$C18" && echo 0 || echo 1)" \
    "rc=$rc calls='$(cat "$C18")'"

for timeout_value in '' 0 -1 invalid 99999999999999999999; do
  : > "$C18"
  (cmd_fetch --timeout="$timeout_value" "$D/invalid-timeout.csv" 'cat one.csv') 2>"$E18"; rc=$?
  chk "18q2 fetch rejects timeout '$timeout_value' before SSH or Mutagen" \
      "$([ "$rc" = 1 ] && [ ! -s "$C18" ] && grep -q 'whole seconds' "$E18" && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
done

FAKE_SYNC18=none; FAKE_SSH18=notice; : > "$C18"
(load_config() { :; }; cmd_exec "printf 'x'; exit 7") >"$SCRATCH/notice18.out" 2>"$E18"; rc=$?
printf 'x' > "$SCRATCH/notice18.expected"
chk "18q3 session-less exec keeps the SSH warning on stderr and returns exact bytes and status" \
    "$([ "$rc" = 7 ] && cmp -s "$SCRATCH/notice18.out" "$SCRATCH/notice18.expected" \
       && grep -q '^Warning: Permanently added' "$E18" && [ "$(grep -cx 'mutagen sync list' "$C18")" = 1 ] \
       && echo 0 || echo 1)" "rc=$rc $(cat "$E18")"
FAKE_SSH18=up

for FAKE_SYNC18 in paused unknown; do
  : > "$C18"
  (cmd_fetch "$D/blocked-$FAKE_SYNC18.csv" "cat $REMOTE_DIR/one.csv") 2>"$E18"; rc=$?
  chk "18r fetch still refuses $FAKE_SYNC18 sync without an override" \
      "$([ "$rc" != 0 ] && [ ! -e "$D/blocked-$FAKE_SYNC18.csv" ] \
         && ! grep -q '^ssh payload$' "$C18" && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc"

  : > "$C18"
  cmd_fetch --no-flush "$D/skipped-$FAKE_SYNC18.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
  chk "18s fetch --no-flush delivers under $FAKE_SYNC18 sync without asking Mutagen" \
      "$([ "$rc" = 0 ] && cmp -s "$REMOTE_DIR/one.csv" "$D/skipped-$FAKE_SYNC18.csv" \
         && ! grep -q '^mutagen ' "$C18" && grep -q '^ssh probe$' "$C18" \
         && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc calls='$(cat "$C18")'"
done

printf 'existing\n' > "$D/skip-keep.csv"
FAKE_SSH18=down; : > "$C18"
(cmd_fetch --no-flush "$D/skip-keep.csv" "cat $REMOTE_DIR/one.csv") 2>"$E18"; rc=$?
chk "18t --no-flush still refuses an unreachable SSH host without touching the destination" \
    "$([ "$rc" != 0 ] && [ "$(cat "$D/skip-keep.csv")" = existing ] \
       && ! grep -q '^ssh payload$' "$C18" && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc"

_ssh() {
  [[ "$1" == 'echo ok' ]] && return 0
  sh -c "$1" | tr 'a-z' 'A-Z'       # same byte count; only a digest detects the alteration
}
cmd_fetch --no-flush "$D/skip-keep.csv" "cat $REMOTE_DIR/one.csv" 2>"$E18"; rc=$?
chk "18u --no-flush still rejects altered bytes and preserves the existing destination" \
    "$([ "$rc" = 3 ] && grep -q 'DIGEST MISMATCH' "$E18" \
       && [ "$(cat "$D/skip-keep.csv")" = existing ] && [ "$(leftovers)" = 0 ] \
       && echo 0 || echo 1)" "rc=$rc"

_ssh() { sh -c "$1"; }
cmd_fetch --no-flush "$D/skip-keep.csv" 'printf partial; exit 4' 2>"$E18"; rc=$?
chk "18v --no-flush keeps remote command failures nonzero without installing their payload" \
    "$([ "$rc" = 4 ] && [ "$(cat "$D/skip-keep.csv")" = existing ] \
       && [ "$(leftovers)" = 0 ] && echo 0 || echo 1)" "rc=$rc"

# fetch wraps the command the same way exec does (17s), so it carries the same defect and fix.
cmd_fetch --no-flush "$D/heredoc.csv" "$(printf 'cat <<"EOT"\ncol,val\nEOT')" 2>"$E18"; rc=$?
chk "18w fetch runs a command that ends in a heredoc" \
    "$([ "$rc" = 0 ] && [ "$(cat "$D/heredoc.csv" 2>/dev/null)" = "col,val" ] && echo 0 || echo 1)" \
    "rc=$rc stderr='$(cat "$E18")'"

# ── 19. an absent sync ROOT is reported, not folded into `active` ───────────────────
#
# Measured 2026-08-12: a ~563 GiB remote tree was deleted out-of-band over 12 hours and the
# profile read `active` throughout. REPORT half only (ruled 2026-09-05): one stat per endpoint,
# the remote one only while Mutagen reports that endpoint connected; a host that does not answer
# is "not established", never "absent"; propagation untouched.
set +e; source "$RT" 2>/dev/null; set +e
info() { :; }; warn() { :; }
RT_HOME="$SCRATCH/conf19"; mkdir -p "$RT_HOME/h" "$SCRATCH/bin19" "$SCRATCH/root19"
cat > "$RT_HOME/h/host.conf" <<'EOF'
REMOTE_HOST=example-host
REMOTE_USER=nobody
SSH_PORT=2222
EOF
cat > "$RT_HOME/h/p.conf" <<EOF
LOCAL_DIR=$SCRATCH/root19
REMOTE_DIR=/remote/proj
EOF
cat > "$SCRATCH/bin19/ssh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SCRATCH/ssh19.calls"
case "\${FAKE_ROOT:-present}" in
  present) echo present ;;
  absent)  echo absent ;;
  down)    exit 255 ;;
esac
EOF
chmod +x "$SCRATCH/bin19/ssh"
PATH_SAVE19="$PATH"; export PATH="$SCRATCH/bin19:$PATH"
mutagen() { printf '%s\n' "$FAKE_TEMPLATE_OUT"; return 0; }
LIVE19='false|Watching|true|true|true|5|134|3174279|412|'
OFFLINE19='false|Watching|true|false||||||'
FAKE_TEMPLATE_OUT="$LIVE19"

export FAKE_ROOT=present; out="$(_status_all 2>&1)"
chk "19a both roots present: no ABSENT on the row or in the summary" \
    "$(! grep -q 'ABSENT' <<< "$out" && echo 0 || echo 1)" "$(head -c 240 <<< "$out")"
chk "19b ... and the remote stat used the profile's own ssh identity (port from host.conf)" \
    "$(grep -q -- '-p 2222' "$SCRATCH/ssh19.calls" && grep -q 'test -d /remote/proj' "$SCRATCH/ssh19.calls" && echo 0 || echo 1)" "$(tail -1 "$SCRATCH/ssh19.calls" 2>/dev/null)"
export FAKE_ROOT=absent; out="$(_status_all 2>&1)"
chk "19c the remote root gone: the row says REMOTE sync root ABSENT and the summary counts it" \
    "$(grep -q 'REMOTE sync root ABSENT (/remote/proj)' <<< "$out" && grep -q '1 with an ABSENT sync root' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
export FAKE_ROOT=down; out="$(_status_all 2>&1)"
chk "19d a host that does not answer is NOT ESTABLISHED, never absent" \
    "$(grep -q 'remote root not established' <<< "$out" && ! grep -q 'ABSENT' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
export FAKE_ROOT=present; rmdir "$SCRATCH/root19"; out="$(_status_all 2>&1)"
chk "19e the LOCAL root gone: LOCAL sync root ABSENT, counted" \
    "$(grep -q "LOCAL sync root ABSENT ($SCRATCH/root19)" <<< "$out" && grep -q '1 with an ABSENT sync root' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
mkdir -p "$SCRATCH/root19"
FAKE_TEMPLATE_OUT="$OFFLINE19"; : > "$SCRATCH/ssh19.calls"; out="$(_status_all 2>&1)"
chk "19f a disconnected beta endpoint is not probed: no ssh call, no absent claim" \
    "$(! [ -s "$SCRATCH/ssh19.calls" ] && ! grep -q 'ABSENT' <<< "$out" && echo 0 || echo 1)" "$(head -2 "$SCRATCH/ssh19.calls" 2>/dev/null)"
FAKE_TEMPLATE_OUT=""; rmdir "$SCRATCH/root19"; : > "$SCRATCH/ssh19.calls"; out="$(_status_all 2>&1)"
chk "19k a profile with NO session says nothing about roots (no replica exists yet, nothing can propagate)" \
    "$(! grep -q 'ABSENT' <<< "$out" && ! [ -s "$SCRATCH/ssh19.calls" ] && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
mkdir -p "$SCRATCH/root19"
export PATH="$PATH_SAVE19"; unset FAKE_ROOT
# single-profile `status`: the same fact through the loaded profile's _ssh
load_config() { :; }; RT_PROFILE="h/p"; RT_STATE_DIR="$SCRATCH/state19"; mkdir -p "$RT_STATE_DIR"
REMOTE_HOST=example-host; REMOTE_DIR=/remote/proj; LOCAL_DIR="$SCRATCH/root19"; SLURM_ENABLED=0
RT_SESSION_PREFIX="${RT_SESSION_PREFIX:-rt-h-p-}"
_sync_status() { echo active; }; _sync_counts() { return 1; }; _sync_cycles() { return 1; }
_ssh_test() { return 0; }
_ssh() { case "$*" in *"test -d"*) echo absent ;; *) echo 0 ;; esac; }
out="$(cmd_status 2>&1)"
chk "19g rt status: an absent remote root gets its own line, and it says rt changed nothing" \
    "$(grep -q 'Sync root:   ABSENT on the remote' <<< "$out" && grep -q 'changes nothing' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
_ssh() { case "$*" in *"test -d"*) echo present ;; *) echo 0 ;; esac; }
out="$(cmd_status 2>&1)"
chk "19h ... a present root prints no such line" \
    "$(! grep -q 'Sync root:' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
_ssh_test() { return 1; }
out="$(cmd_status 2>&1)"
chk "19i ... an unreachable host: not established, not absent" \
    "$(grep -q 'remote root not established' <<< "$out" && ! grep -q 'ABSENT' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
chk "19j the docs name the absent-root row and the client-side stop" \
    "$(grep -q 'sync root ABSENT' "$DOCS_DIR/SKILL.md" && grep -q 'does NOT stop the REMOTE\|kills only the local' "$DOCS_DIR/SKILL.md" && grep -q 'sync root ABSENT' "$DOCS_DIR/README.md" && echo 0 || echo 1)"

# ── 20. natural invocation: -p and --help after the subcommand ───────────────
# 2026-09-17..10-18: 129 "Profile required" and ~40 usage errors came from `rt status -p X`,
# `rt fetch --help`, `rt -p X exec --help` and `rt -p X flush`. main() now takes -p/--help from a
# subcommand's leading options; for exec/fetch the scan stops at the first word of the remote
# command, whose own flags are not rt's.
cmd_status() { echo "status profile=$RT_PROFILE args=$*"; }
cmd_exec()   { echo "exec profile=$RT_PROFILE args=$*"; }
cmd_fetch()  { echo "fetch profile=$RT_PROFILE args=$*"; }
cmd_sync()   { echo "sync profile=$RT_PROFILE args=$*"; }
load_config() { :; }
out="$( (RT_PROFILE=""; main status -p h/p --all) 2>&1 )"
chk "20a a profile after the subcommand selects it" "$([ "$out" = "status profile=h/p args=--all" ] && echo 0 || echo 1)" "$out"
out="$( (RT_PROFILE=""; main exec --bg --profile=h/p --name job "ls -p /x" --help) 2>&1 )"
chk "20b exec: rt's leading options are taken, the remote command keeps its own -p/--help" \
    "$([ "$out" = "exec profile=h/p args=--bg --name job ls -p /x --help" ] && echo 0 || echo 1)" "$out"
out="$( (RT_PROFILE=""; main exec -- -p h/p) 2>&1 )"
chk "20c everything after -- belongs to the remote command" "$([ "$out" = "exec profile= args=-- -p h/p" ] && echo 0 || echo 1)" "$out"
out="$( (RT_PROFILE=""; main fetch --help) 2>&1 )"; rc=$?
chk "20d rt fetch --help needs no profile and prints fetch's own lines" \
    "$([ $rc = 0 ] && grep -q '^  fetch \[--no-flush\]' <<< "$out" && ! grep -q '^  push ' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
out="$( (main -p h/p exec --help) 2>&1 )"; rc=$?
chk "20e rt -p X exec --help prints help instead of 'Unknown flag'" \
    "$([ $rc = 0 ] && grep -q '^  exec --timeout SECS' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
out="$( (main -p h/p flush) 2>&1 )"
chk "20f rt flush is sync flush" "$([ "$out" = "sync profile=h/p args=flush" ] && echo 0 || echo 1)" "$out"
out="$( (main help push) 2>&1 )"
chk "20g rt help <command> prints that command's lines" \
    "$(grep -q '^  push \[--mkdir\] <local-path>' <<< "$out" && ! grep -q '^  exec ' <<< "$out" && echo 0 || echo 1)" "$(head -c 300 <<< "$out")"
out="$( (main help no-such-command) 2>&1 )"
chk "20h an unknown name falls back to the whole help" "$(grep -q '^COMMANDS:' <<< "$out" && echo 0 || echo 1)"

# ── 21. a background job's --name is a launch id ─────────────────────────────
# Re-issuing a launch must not start it twice: the session that lost track of a job asks rt.
_ssh() { case "$*" in *'tmux has-session'*'echo running'*) echo running ;; *'tmux new-session'*) CAPTURED="LAUNCHED" ;; esac; return 0; }
CAPTURED=""; out="$( (_exec_bg 'echo x' job1) 2>&1 )"; rc=$?
chk "21a a running job with that name: exit 3, nothing launched" \
    "$([ $rc = 3 ] && grep -q 'already running' <<< "$out" && [ -z "$CAPTURED" ] && echo 0 || echo 1)" "rc=$rc out=$out"
_ssh() { case "$*" in *'tmux has-session'*'echo running'*) echo done ;; *'tmux new-session'*) echo LAUNCHED > "$SCRATCH/launched" ;; esac; return 0; }
rm -f "$SCRATCH/launched"; out="$( (_exec_bg 'echo x' job1) 2>&1 )"; rc=$?
chk "21b a finished job with that name: exit 3, told to pick a new name" \
    "$([ $rc = 3 ] && grep -q 'already ran' <<< "$out" && [ ! -e "$SCRATCH/launched" ] && echo 0 || echo 1)" "rc=$rc out=$out"
_ssh() { case "$*" in *'tmux has-session'*'echo running'*) : ;; *'tmux new-session'*) echo LAUNCHED > "$SCRATCH/launched" ;; esac; return 0; }
rm -f "$SCRATCH/launched"; ( _exec_bg 'echo x' job2 ) >/dev/null 2>&1; rc=$?
chk "21c a new name launches as before" "$([ $rc = 0 ] && [ -e "$SCRATCH/launched" ] && echo 0 || echo 1)" "rc=$rc"
# tmux accepts a unique prefix unless the target starts with '='. An existing fixture-smoke
# must neither block launching fixture nor count as proof that fixture started.
_ssh() {
  case "$*" in
    *"has-session -t '${RT_SESSION_PREFIX}fixture'"*)
      [[ "$*" != *'echo running'* ]] || echo running ;;
    *"has-session -t '=${RT_SESSION_PREFIX}fixture'"*)
      [[ "$*" != *'echo running'* && -e "$SCRATCH/launched" ]] ;;
    *'tmux new-session'*) [[ "$launch_succeeds" == yes ]] && touch "$SCRATCH/launched" ;;
  esac
}
rm -f "$SCRATCH/launched"; launch_succeeds=yes
out="$( _exec_bg 'echo x' fixture 2>&1 )"; rc=$?
chk "21d a longer session with the same prefix does not block a new job" \
    "$([ $rc = 0 ] && [ -e "$SCRATCH/launched" ] && echo 0 || echo 1)" "rc=$rc out=$out"
rm -f "$SCRATCH/launched"; launch_succeeds=no
out="$( _exec_bg 'echo x' fixture 2>&1 )"; rc=$?
chk "21e a longer session cannot verify a failed launch" \
    "$([ $rc != 0 ] && grep -q 'did NOT start' <<< "$out" && echo 0 || echo 1)" "rc=$rc out=$out"
_ssh() { case "$*" in *'tmux new-session'*) CAPTURED="$*" ;; esac; return 0; }

# ── 22. stdin piped into `exec` reaches the command ──────────────────────────
# Real ssh forwards its stdin even when the remote never reads it, so the reachability probe ate
# the piped script and `python3 -` ran on nothing, rc 0 (2026-10-19). The stub reads stdin eagerly.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile
REMOTE_HOST="stub-host"; REMOTE_DIR="$SCRATCH/proj22"; mkdir -p "$REMOTE_DIR"
load_config() { :; }
_ssh() { local in; in="$(cat)"; printf '%s\n' "$in" | sh -c "$1"; }
out="$(echo 'piped-line' | cmd_exec --no-flush cat 2>/dev/null)"; rc=$?
chk "22 piped stdin reaches the exec'd command" \
    "$([ "$rc" = 0 ] && [ "$out" = "piped-line" ] && echo 0 || echo 1)" "rc=$rc out=$out"

# ── 23. reachability is asked twice before it is called a failure ────────────
# A first connection that fails and passes seconds later (2026-10-25..11-10) used to end the
# command with "Run 'rt connect' first", which is about the sync session.
set +e; source "$RT" 2>/dev/null; set +e
RT_PROFILE="h/p"; _init_profile; REMOTE_HOST="stub-host"
: > "$SCRATCH/probes"
_ssh_test() { echo probe >> "$SCRATCH/probes"; [ "$(wc -l < "$SCRATCH/probes" | tr -d ' ')" -ge 2 ]; }
( RT_SSH_RETRY_WAIT=0 _require_ssh ) 2>"$SCRATCH/e23"; rc=$?
chk "23a a link that answers on the second attempt is reachable" \
    "$([ "$rc" = 0 ] && [ "$(wc -l < "$SCRATCH/probes" | tr -d ' ')" = 2 ] && echo 0 || echo 1)" "rc=$rc"
: > "$SCRATCH/probes"
_ssh_test() { echo probe >> "$SCRATCH/probes"; return 1; }
( RT_SSH_RETRY_WAIT=0 _require_ssh ) 2>"$SCRATCH/e23"; rc=$?
chk "23b two failures end the command, after exactly two attempts" \
    "$([ "$rc" = 1 ] && [ "$(wc -l < "$SCRATCH/probes" | tr -d ' ')" = 2 ] && echo 0 || echo 1)" "rc=$rc"
chk "23c ... and the message is about the ssh link, not about connecting sync first" \
    "$(grep -q 'ssh link' "$SCRATCH/e23" && ! grep -q "connect' first" "$SCRATCH/e23" && echo 0 || echo 1)" "$(cat "$SCRATCH/e23")"

# ── 24. rt colab: the lifecycle, and the boundary that a runtime is never created unseen ──
# A Colab runtime bills from the moment it exists, and google-colab-cli's documented ssh bridge
# (`--proxy-mode -s NAME`) creates one whenever NAME is missing locally (2026-11-23), so any
# reconnect after a release would open a new billable runtime. Pinned here: rt creates nothing
# unless the installed CLI's bridge provably cannot create; a runtime whose ssh or watchdog fails
# is released at once; `down` drops its records only after the account no longer lists it; a
# runtime rt did not create is never touched. The colab CLI and ssh are stubs; 24q runs the real
# CLI's canary when one is installed (offline: every proxy variable points at a dead port).
set +e; source "$RT" 2>/dev/null; set +e
C="$SCRATCH/colab"; mkdir -p "$C/bin" "$C/home/.ssh"
export RT_COLAB_SSH_DIR="$C/home/.ssh/rt-colab.d" RT_COLAB_KEY="$C/home/.ssh/key" \
       RT_SSH_CONFIG="$C/home/.ssh/config" RT_COLAB_POLL_WAIT=0 RT_COLAB_FIRST_SSH_WAIT=0 RT_COLAB_ADOPT_WAIT=2 RT_COLAB_ADOPT_POLL=1 CSTUB="$C" RT_COLAB_BIN="$C/bin/colab" \
       RT_COLAB_KEEP=0   # no keeper process from up here; 24r turns it on where it tests it
: > "$C/home/.ssh/key"; : > "$C/home/.ssh/key.pub"
cat > "$C/bin/colab" <<'STUB'
#!/usr/bin/env bash
# Stub google-colab-cli: calls are logged to $CSTUB/calls; the account's runtimes are the lines of $CSTUB/backend.
cfg=""; [ "$1" = --config ] && { cfg="$2"; shift 2; }
private_log=0
if [ "$1" = --logtostderr ]; then private_log=1; shift; fi
echo "$*" >> "$CSTUB/calls"
case "$1" in
  version)  echo "Version: 0.8.0" ;;
  usage)    printf 'Current balance: 100.00 compute units\nUsage rate: 0.08/hr\nActive assignments: %s\n' "$(grep -c . "$CSTUB/backend")" ;;
  ssh)      if [ -n "${CSTUB_UNSAFE:-}" ]; then echo "SSH-2.0-bridged"; exit 0; fi
            echo "[colab] session 'x' not found. Run \`colab sessions\` to list active sessions." >&2; exit 2 ;;
  new)      [ -n "${CSTUB_NEW_FAIL:-}" ] && exit 1
            if [ "$private_log" = 1 ]; then
              echo "2026-11-24 00:00:00,000 - colab_cli.client - DEBUG - Request: GET https://colab.research.google.com/tun/m/assign?nbh=hash-$3&variant=DEFAULT&accelerator=NONE" >&2
            fi
            [ -n "${CSTUB_NEW_TIMEOUT:-}" ] && { echo "ReadTimeout: HTTPSConnectionPool(host='colab.research.google.com', port=443): Read timed out." >&2; exit 1; }
            [ -n "${CSTUB_NEW_REFUSE:-}" ] && { echo "ColabRequestError: Failed to issue request POST: Service Unavailable" >&2; exit 1; }
            [ -n "${CSTUB_NEW_FAIL_FOR:-}" ] && [ "$3" = "$CSTUB_NEW_FAIL_FOR" ] && exit 1
            ep="m-s-test-$3"; echo "$ep" >> "$CSTUB/backend"
            printf '{\n  "%s": {\n    "name": "%s",\n    "endpoint": "%s"\n  }\n}\n' "$3" "$3" "$ep" > "$cfg" ;;
  sessions) # Offline, the real 0.8.0 exits 1 and its traceback quotes the source line below.
            [ -n "${CSTUB_SESSIONS_CRASH:-}" ] && { printf '|   284 |   sessions, assignments = state.sync_sessions()\n|   286 |       typer.echo("[colab] No active sessions found on server.")\nProxyError: Unable to connect to proxy\n' >&2; exit 1; }
            [ -n "${CSTUB_SESSIONS_GARBLED:-}" ] && { echo "Traceback: ConnectionError"; exit 0; }
            [ -n "${CSTUB_SESSIONS_EMPTY_LIE:-}" ] && { echo "[colab] No active sessions found on server."; exit 0; }
            if [ -s "$CSTUB/backend" ]; then
              while read -r ep; do echo "[?] $ep | Hardware: CPU | Shape: Standard | Variant: DEFAULT"; done < "$CSTUB/backend"
            else echo "[colab] No active sessions found on server."; fi ;;
  stop)     [ -n "${CSTUB_STOP_NOOP:-}" ] && exit 1
            [ -n "${CSTUB_STOP_NOOP_FOR:-}" ] && [ "$3" = "$CSTUB_STOP_NOOP_FOR" ] && exit 1
            ep=$(sed -n 's/.*"endpoint": "\(.*\)".*/\1/p' "$cfg")
            grep -vxF "$ep" "$CSTUB/backend" > "$CSTUB/b2"; mv "$CSTUB/b2" "$CSTUB/backend"; : > "$cfg" ;;
  exec)     cat > /dev/null; touch "$CSTUB/slot_freed" ;;   # ending the stale session frees the slot
  drivemount) printf '%s\n' "${BROWSER:-}" > "$CSTUB/browser-$3"   # one file each: the mounts run in parallel
            case " ${CSTUB_DRIVE_PENDING:-} " in
              *" $3 "*) printf 'Please visit:\nhttps://accounts.google.com/o/oauth2/v2/auth?state=st-%s\n' "$3" ;;
              *) touch "$CSTUB/mounted-colab-$3"; echo "Mounted at $4" ;;
            esac ;;
esac
STUB
chmod +x "$C/bin/colab"
# The CLI's own Python, asked by hash whether a request that failed was allocated after all.
cat > "$C/bin/fakepy" <<'FAKEPY'
#!/usr/bin/env bash
shift 3   # -I -c <code>
url=$1 cfg=$2 name=$3
echo "$url" >> "$CSTUB/adopt_urls"
if [ -z "$name" ]; then
  request=${url#*nbh=hash-}; request=${request%%&*}
  ep="m-s-late-$request"
  if grep -qxF "$ep" "$CSTUB/backend"; then echo "RT_ASSIGNED $ep"; else echo RT_NO_ASSIGNMENT; fi
  exit 0
fi
n=$(( $(grep -c . "$CSTUB/adopt_urls") ))
if [ -n "${CSTUB_ADOPT_AFTER:-}" ] && [ "$n" -ge "$CSTUB_ADOPT_AFTER" ]; then
  ep="m-s-late-$name"; echo "$ep" >> "$CSTUB/backend"
  printf '{\n  "%s": {\n    "name": "%s",\n    "endpoint": "%s"\n  }\n}\n' "$name" "$name" "$ep" > "$cfg"
  echo "RT_ADOPTED $ep"
else
  echo RT_NO_ASSIGNMENT
fi
FAKEPY
chmod +x "$C/bin/fakepy"
_colab_cli_python() { printf '%s' "$C/bin/fakepy"; }
# ssh to the runtime: the bootstrap's answer is the digest of the watchdog it carries, recomputed
# from the base64 payload rt actually sent — so 24f fails if rt ships a different file than it hashes.
_colab_ssh() {
  printf 'ssh %s\n' "$*" >> "$CSTUB/ssh_calls"
  [ -n "${SSTUB_FAIL:-}" ] && return 255
  if [ -n "${SSTUB_FAIL_ONCE:-}" ] && [ ! -e "$CSTUB/failed_once" ]; then touch "$CSTUB/failed_once"; return 255; fi
  local a; for a in "$@"; do [ -n "${SSTUB_FAIL_FOR:-}" ] && [ "$a" = "colab-$SSTUB_FAIL_FOR" ] && return 255; done
  if [ -n "${SSTUB_HELD:-}" ] && [ ! -e "$CSTUB/slot_freed" ]; then   # the runtime refuses: say why, as the bridge does
    local h; for h in "$@"; do case "$h" in colab-*) echo "[colab] $SSTUB_HELD" >> "$RT_HOME/$h/proxy.log" ;; esac; done
    return 255
  fi
  local last="${!#}" b64 host=""
  for a in "$@"; do case "$a" in colab-*) host="$a" ;; esac; done
  case "$last" in
    *"type fuse.drive"*) [ -e "$CSTUB/mounted-$host" ]; return ;;
    *'| base64 -d | bash')
      b64=$(sed -n "s/^printf %s '\(.*\)' | base64 -d | bash\$/\1/p" <<<"$last")
      if printf '%s' "$b64" | base64 -d | grep -q RT_DRIVE_OK; then
        echo "flush $host" >> "$CSTUB/calls"
        if [ -n "${SSTUB_FLUSH_FAIL:-}" ]; then echo RT_DRIVE_FAILED; else rm -f "$CSTUB/mounted-$host"; echo RT_DRIVE_OK; fi
        return 0
      fi
      printf '%s' "$b64" | base64 -d > "$CSTUB/boot.sh"
      if [ -n "${SSTUB_BADWD:-}" ]; then echo deadbeef; return 0; fi
      sed -n '/RT_COLAB_WATCHDOG.$/,/^RT_COLAB_WATCHDOG$/p' "$CSTUB/boot.sh" | sed '1d;$d' | _sha256_file /dev/stdin ;;
  esac
  return 0
}
ssh() { printf 'real-ssh %s\n' "$*" >> "$CSTUB/ssh_calls"; return 1; }   # -O check / -O exit
fresh_colab() {
  rm -rf "$RT_HOME"/colab-* "$RT_COLAB_SSH_DIR" "$RT_HOME/.rt/_colab" "$C/boot.sh" "$C/slot_freed" "$C/failed_once" "$C"/mounted-* "$C"/browser-* "$C/opened" "$C/adopt_urls"
  : > "$C/colab.log"
  : > "$C/backend"; : > "$C/calls"; : > "$C/ssh_calls"
  printf 'Include %s/*.conf\nHost other\n  HostName example\n' "$RT_COLAB_SSH_DIR" > "$RT_SSH_CONFIG"
  unset CSTUB_UNSAFE CSTUB_NEW_FAIL CSTUB_NEW_FAIL_FOR CSTUB_STOP_NOOP CSTUB_STOP_NOOP_FOR CSTUB_SESSIONS_GARBLED CSTUB_DRIVE_PENDING CSTUB_NEW_TIMEOUT CSTUB_NEW_REFUSE CSTUB_ADOPT_AFTER SSTUB_FAIL SSTUB_FAIL_FOR SSTUB_FAIL_ONCE SSTUB_FLUSH_FAIL SSTUB_BADWD SSTUB_HELD
}

fresh_colab; _colab_common_paths
_colab_include_present; r1=$?
printf 'Host other\n  HostName example\nInclude %s/*.conf\n' "$RT_COLAB_SSH_DIR" > "$RT_SSH_CONFIG"
_colab_include_present; r2=$?
( HOME="$C/home"; RT_COLAB_SSH_DIR="$C/home/.ssh/rt-colab.d"; _colab_common_paths
  printf 'Include ~/.ssh/rt-colab.d/*.conf\nHost x\n' > "$RT_SSH_CONFIG"; _colab_include_present ); r3=$?
chk "24a an Include above the first Host block counts (also in ~ form); one inside a Host block does not" \
    "$([ $r1 = 0 ] && [ $r2 = 1 ] && [ $r3 = 0 ] && echo 0 || echo 1)" "r1=$r1 r2=$r2 r3=$r3"

fresh_colab; printf 'Host other\n  HostName example\n' > "$RT_SSH_CONFIG"
( _colab_setup ) >/dev/null 2>&1; rc=$?
chk "24b setup puts the Include line first, keeps the rest, and backs the old file up" \
    "$([ $rc = 0 ] && [ "$(head -n 1 "$RT_SSH_CONFIG")" = "Include $RT_COLAB_SSH_DIR/*.conf" ] && grep -q '^Host other' "$RT_SSH_CONFIG" && ls "$RT_SSH_CONFIG".bak-rt-colab-* >/dev/null 2>&1 && echo 0 || echo 1)" "rc=$rc"

fresh_colab; export CSTUB_UNSAFE=1
( _colab_up t1 ) >/dev/null 2>"$C/err"; rc=$?
chk "24c a CLI whose ssh bridge answers instead of refusing: up refuses and never calls 'colab new'" \
    "$([ $rc != 0 ] && ! grep -q '^new' "$C/calls" && grep -q 'Refusing' "$C/err" && [ ! -e "$RT_HOME/colab-t1" ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"

fresh_colab
( _colab_up t1 --high-mem --hours 2 ) >/dev/null 2>"$C/err"; rc=$?
A="$RT_COLAB_SSH_DIR/colab-t1.conf"; M="$RT_HOME/colab-t1/colab.meta"
chk "24d up creates the runtime with the flags given and records it as profile colab-t1/work" \
    "$([ $rc = 0 ] && grep -qx 'new -s t1 --high-mem' "$C/calls" && grep -qx 'REMOTE_HOST="colab-t1"' "$RT_HOME/colab-t1/host.conf" && grep -qx 'REMOTE_DIR="/content/work"' "$RT_HOME/colab-t1/work.conf" && grep -qx 'COLAB_ENDPOINT=m-s-test-t1' "$M" && echo 0 || echo 1)" \
    "rc=$rc $(cat "$C/err")"
chk "24e the alias bridges without the creating form, multiplexes one connection, forwards nothing" \
    "$(grep -qF -- "ssh --proxy-mode --colab-internal-mode cmd -s 't1' " "$A" && grep -qx '  ControlMaster auto' "$A" && grep -qx '  ControlPersist 15m' "$A" && grep -qx '  ForwardAgent no' "$A" && grep -qx '  IdentitiesOnly yes' "$A" && ! grep -qF -- '--rm' "$A" && echo 0 || echo 1)" \
    "$(cat "$A" 2>/dev/null)"
dl=$(sed -n 's/^COLAB_DEADLINE=//p' "$M"); cr=$(sed -n 's/^COLAB_CREATED=//p' "$M")
chk "24f the watchdog went over, the VM's digest matched it, and it carries the deadline and idle limit" \
    "$([ $rc = 0 ] && [ -s "$C/boot.sh" ] && [ $((dl - cr)) = 7200 ] && grep -qF "printf '%s\n' $dl > \"\$d/deadline\"" "$C/boot.sh" && grep -qF "printf '%s\n' 20 > \"\$d/idle_minutes\"" "$C/boot.sh" && echo 0 || echo 1)" \
    "dl=$dl cr=$cr"
sed -n '/RT_COLAB_WATCHDOG.$/,/^RT_COLAB_WATCHDOG$/p' "$C/boot.sh" | sed '1d;$d' > "$C/wd.sh"
bash -n "$C/wd.sh" 2>/dev/null && bash -n "$C/boot.sh" 2>/dev/null; rc=$?
chk "24g the bootstrap and the watchdog it installs are valid shell" "$rc"

# Run the generated transfer commands and watchdog against one scratch VM directory. The clock
# jumps across the idle limit while an upload is blocked, and curl records release requests.
(
  vm="$C/transfer-vm"; mkdir -p "$vm/bin" "$RT_HOME/colab-transfer"; : > "$RT_HOME/colab-transfer/colab.meta"
  export RT_TEST_VM="$vm"
  if ! command -v flock >/dev/null 2>&1; then
    # macOS has the same advisory-lock syscall, without the Linux utility.
    cat > "$vm/bin/flock" <<'PY'
#!/usr/bin/env python3
import fcntl
import sys

args = sys.argv[1:]
try:
    lock = fcntl.LOCK_SH if args[0] == "-s" else fcntl.LOCK_EX | fcntl.LOCK_NB
    fcntl.flock(int(args[-1]), lock)
except BlockingIOError:
    sys.exit(75)
PY
    chmod +x "$vm/bin/flock"
  fi
  export PATH="$vm/bin:$PATH"
  cat > "$vm/clock.sh" <<'EOF'
date() { command cat "$RT_TEST_VM/now"; }
sleep() {
  [ "$1" = 60 ] || return 0
  [ -s "$RT_TEST_VM/ticks" ] || return 1
  head -n 1 "$RT_TEST_VM/ticks" > "$RT_TEST_VM/now"
  sed '1d' "$RT_TEST_VM/ticks" > "$RT_TEST_VM/next"
  mv "$RT_TEST_VM/next" "$RT_TEST_VM/ticks"
}
getconf() { echo 100; }
awk() { echo 0; }
tmux() { return 1; }
pgrep() { return 1; }
mount() { :; }
curl() { date >> "$RT_TEST_VM/releases"; }
stat() { command stat "$@" 2>/dev/null || command stat -f %m "$3"; }
EOF
  sed "s|/root/.rt_colab|$vm|g; s|\$(tbe_addr)|127.0.0.1|g" "$C/wd.sh" > "$vm/watchdog.sh"
  watchdog_at() {
    printf '%s\n' "$base" > "$vm/now"
    printf '%s\n' "$@" > "$vm/ticks"
    : > "$vm/releases"
    BASH_ENV="$vm/clock.sh" bash "$vm/watchdog.sh" > "$vm/watchdog.err" 2>&1
  }
  RT_HOST_GROUP=colab-transfer; RT_PROFILE=colab-transfer/work; REMOTE_DIR="$vm"
  _sync_preflight_for_exec() { :; }
  _ssh() {
    local script=${1//\/root\/.rt_colab/$vm}
    if [[ "$script" == *RT_PUSH_OK* ]]; then
      script='cat() {
        if [ "$#" -eq 0 ]; then
          : > "$RT_TEST_VM/upload-started"
          for _ in {1..160}; do
            [ ! -e "$RT_TEST_VM/finish-upload" ] || break
            sleep 0.05
          done
        fi
        command cat "$@"
      }
'"$script"
    fi
    bash -c "$script"
  }
  base=$(date +%s)
  printf '10\n' > "$vm/idle_minutes"
  printf '%s\n' "$((base + 3600))" > "$vm/deadline"
  printf 'file\0bytes' > "$vm/input"
  cmd_push "$vm/input" uploaded > "$vm/push.out" 2> "$vm/push.err" & upload=$!
  for _ in {1..60}; do
    [ ! -e "$vm/upload-started" ] || break
    sleep 0.05
  done
  touch -t 200001010000 "$vm/transfer_activity" "$vm/stale"
  watchdog_at "$((base + 600))"
  [ -e "$vm/upload-started" ] && [ ! -s "$vm/releases" ] && : > "$vm/held"

  # A fetch can run alongside the upload. The upload still holds the lock when it returns.
  _run_bounded 3 cmd_fetch "$vm/downloaded" 'cat input' > "$vm/fetch.out" 2> "$vm/fetch.err" && \
    cmp -s "$vm/input" "$vm/downloaded" && [[ "$vm/transfer_activity" -nt "$vm/stale" ]] && : > "$vm/concurrent"
  printf '%s\n' "$((base + 600))" > "$vm/deadline"
  watchdog_at "$((base + 600))"
  grep -qxF "$((base + 600))" "$vm/releases" && grep -qF 'releasing: deadline reached' "$vm/watchdog.log" && : > "$vm/hard-deadline"
  : > "$vm/finish-upload"
  wait "$upload" && cmp -s "$vm/input" "$vm/uploaded" && [ -e "$vm/transfer_activity" ] && : > "$vm/delivered"

  # Advance the fake clock from startup across one transfer completed between polls.
  # Its mtime is the latest activity and release follows exactly one idle window later.
  python3 -c 'import os, sys; t = int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$vm/transfer_activity" "$((base + 590))"
  printf '%s\n' "$((base + 3600))" > "$vm/deadline"
  watchdog_at "$((base + 600))" "$((base + 1190))"
  grep -qxF "$((base + 1190))" "$vm/releases" && [ "$(wc -l < "$vm/releases")" -eq 1 ] && : > "$vm/idle-reset"
)
vm="$C/transfer-vm"
chk "24g1 a slow push protects the runtime past the idle limit and other transfers can proceed" \
    "$([ -e "$vm/held" ] && [ -e "$vm/concurrent" ] && [ -e "$vm/delivered" ] && echo 0 || echo 1)" \
    "$(cat "$vm/push.err" "$vm/fetch.err" 2>/dev/null)"
chk "24g2 an active transfer cannot extend the runtime deadline" \
    "$([ -e "$vm/hard-deadline" ] && echo 0 || echo 1)"
chk "24g3 a transfer completed between watchdog checks restarts the idle timer" \
    "$([ -e "$vm/idle-reset" ] && echo 0 || echo 1)" "$(cat "$vm/watchdog.log" "$vm/watchdog.err" 2>/dev/null)"

( _colab_extend t1 --hours 3 ) >/dev/null 2>&1; rc=$?
dl2=$(sed -n 's/^COLAB_DEADLINE=//p' "$M")
chk "24h extend moves the deadline on the VM and in the record" \
    "$([ $rc = 0 ] && [ $((dl2 - $(date +%s))) -ge 10790 ] && grep -qF "printf '%s\n' $dl2 > /root/.rt_colab/deadline" "$C/ssh_calls" && echo 0 || echo 1)" "rc=$rc dl2=$dl2"
echo "m-s-foreign" >> "$C/backend"
out=$( _colab_ls 2>/dev/null ); rc=$?
chk "24i ls shows rt's runtime as assigned and another one as not ours, and stops neither" \
    "$([ $rc = 0 ] && grep -q '^t1 .*m-s-test-t1 .*assigned' <<<"$out" && grep -q '^not ours: m-s-foreign' <<<"$out" && ! grep -q '^stop' "$C/calls" && echo 0 || echo 1)" "$out"
( _colab_down t1 ) >/dev/null 2>"$C/err"; rc=$?
chk "24j down stops it, sees it leave the account, then removes alias and profile — the foreign one stays" \
    "$([ $rc = 0 ] && grep -qx 'stop -s t1' "$C/calls" && [ "$(cat "$C/backend")" = m-s-foreign ] && [ ! -e "$RT_HOME/colab-t1" ] && [ ! -e "$A" ] && echo 0 || echo 1)" "rc=$rc $(cat "$C/err")"

fresh_colab; export SSTUB_FAIL=1
( _colab_up t2 ) >/dev/null 2>"$C/err"; rc=$?
chk "24k ssh to the new runtime fails: up releases it, sees it gone, and leaves no trace" \
    "$([ $rc != 0 ] && grep -qx 'stop -s t2' "$C/calls" && [ ! -s "$C/backend" ] && [ ! -e "$RT_HOME/colab-t2" ] && [ ! -e "$RT_COLAB_SSH_DIR/colab-t2.conf" ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"

fresh_colab; export SSTUB_BADWD=1
( _colab_up t3 ) >/dev/null 2>"$C/err"; rc=$?
chk "24l a watchdog the VM does not confirm byte for byte: the runtime is released" \
    "$([ $rc != 0 ] && grep -qx 'stop -s t3' "$C/calls" && [ ! -s "$C/backend" ] && [ ! -e "$RT_HOME/colab-t3" ] && echo 0 || echo 1)" "rc=$rc"

fresh_colab; ( _colab_up t4 ) >/dev/null 2>&1; export CSTUB_STOP_NOOP=1
( _colab_down t4 ) >/dev/null 2>"$C/err"; rc=$?
chk "24m a runtime still on the account after stop: down fails and keeps its records for a retry" \
    "$([ $rc != 0 ] && [ -e "$RT_HOME/colab-t4/colab.meta" ] && [ -e "$RT_COLAB_SSH_DIR/colab-t4.conf" ] && echo 0 || echo 1)" "rc=$rc"

fresh_colab; _colab_common_paths
printf 'm-s-a\nm-hm-b\n' > "$C/backend"
out=$(_colab_account_list "$RT_COLAB_BIN"); r1=$?
: > "$C/backend"; out2=$(_colab_account_list "$RT_COLAB_BIN"); r2=$?
export CSTUB_SESSIONS_GARBLED=1; _colab_account_list "$RT_COLAB_BIN" >/dev/null; r3=$?
chk "24n the account list: one line per runtime; an empty account is an empty success; anything else fails" \
    "$([ $r1 = 0 ] && [ "$out" = "$(printf 'm-s-a CPU Standard\nm-hm-b CPU Standard')" ] && [ $r2 = 0 ] && [ -z "$out2" ] && [ $r3 = 1 ] && echo 0 || echo 1)" \
    "r1=$r1 out=$out r2=$r2 out2=$out2 r3=$r3"
unset CSTUB_SESSIONS_GARBLED
export CSTUB_SESSIONS_EMPTY_LIE=1; printf 'm-s-a\n' > "$C/backend"
_colab_account_list "$RT_COLAB_BIN" >/dev/null; r4=$?
chk "24n2 'No active sessions' while colab usage still counts a runtime is a failure, not an empty account" \
    "$([ $r4 = 1 ] && echo 0 || echo 1)" "r4=$r4"
unset CSTUB_SESSIONS_EMPTY_LIE; : > "$C/backend"
# The real failure, 2026-11-23: with no network `colab sessions` exits 1, and the traceback quotes the
# source line that prints "No active sessions found on server." — even with `colab usage` at 0.
export CSTUB_SESSIONS_CRASH=1
_colab_account_list "$RT_COLAB_BIN" >/dev/null; r5=$?
chk "24n3 a failed 'colab sessions' whose traceback quotes 'No active sessions' is a failure, not an empty account" \
    "$([ $r5 = 1 ] && echo 0 || echo 1)" "r5=$r5"
unset CSTUB_SESSIONS_CRASH

bad=0
for n in a_b -x x- a--b "$(printf 'a%.0s' $(seq 27))"; do ( _colab_name "$n" ) 2>/dev/null && bad=1; done
( _colab_name w-1 ) 2>/dev/null || bad=1
chk "24o a runtime name follows the host-group grammar, 26 characters at most" "$bad"

fresh_colab; export CSTUB_NEW_FAIL=1
( _colab_up t5 ) >/dev/null 2>&1; rc=$?
chk "24p a failed 'colab new' leaves no half-made profile behind" \
    "$([ $rc != 0 ] && [ ! -e "$RT_HOME/colab-t5" ] && [ ! -e "$RT_COLAB_SSH_DIR/colab-t5.conf" ] && echo 0 || echo 1)" "rc=$rc"
fresh_colab; ( _colab_up t6 ) >/dev/null 2>&1
export SSTUB_HELD="Already-active SSH session (HTTP 429): another colab ssh is connected to this runtime." RT_COLAB_SLOT_WAIT=0
( _colab_heal_slot t6 ) >/dev/null 2>&1; rc=$?
chk "24r a slot held by a vanished session: heal ends it through the kernel, then connects" \
    "$([ $rc = 0 ] && grep -qx 'exec -s t6' "$C/calls" && echo 0 || echo 1)" "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
rm -f "$C/slot_freed"; : > "$C/calls"; export SSTUB_HELD="Endpoint not found (HTTP 404): this runtime does not expose the /colab/ssh endpoint."
( _colab_heal_slot t6 ) >/dev/null 2>&1; rc=$?
chk "24s a refusal that is not a held slot (404: the runtime is gone): no kernel call, and a failure" \
    "$([ $rc = 1 ] && ! grep -q '^exec' "$C/calls" && echo 0 || echo 1)" "rc=$rc"
rm -f "$C/slot_freed"; : > "$C/calls"; export SSTUB_HELD="Already-active SSH session (HTTP 429): another colab ssh is connected to this runtime."
( RT_PROFILE="colab-t6/work"; _init_profile; REMOTE_HOST=colab-t6
  _ssh_test() { [ -e "$CSTUB/slot_freed" ]; }; RT_SSH_RETRY_WAIT=0 _require_ssh ) >/dev/null 2>&1; rc=$?
chk "24t on a Colab profile, rt's reachability check heals a held slot instead of failing" \
    "$([ $rc = 0 ] && grep -qx 'exec -s t6' "$C/calls" && echo 0 || echo 1)" "rc=$rc"
unset SSTUB_HELD RT_COLAB_SLOT_WAIT

fresh_colab; ( _colab_up t7 ) >/dev/null 2>&1; : > "$C/backend"; : > "$C/calls"
( _colab_down t7 ) >/dev/null 2>&1; rc=$?
chk "24u a runtime that already released itself: down sends no stop, and clears the record" \
    "$([ $rc = 0 ] && ! grep -q '^stop' "$C/calls" && [ ! -e "$RT_HOME/colab-t7" ] && echo 0 || echo 1)" "rc=$rc"
fresh_colab
( set -e; _colab_write_alias() { return 1; }; _colab_up t8 ) >/dev/null 2>&1; rc=$?
chk "24v under set -e, a failure after the runtime exists but before its watchdog runs still releases it" \
    "$([ $rc != 0 ] && grep -qx 'stop -s t8' "$C/calls" && [ ! -s "$C/backend" ] && [ ! -e "$RT_HOME/colab-t8" ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
fresh_colab; export SSTUB_FAIL_ONCE=1
( _colab_up t10 ) >/dev/null 2>"$C/err"; rc=$?
chk "24k2 a new runtime that refuses its first connection once is kept: up tries again and succeeds" \
    "$([ $rc = 0 ] && [ -e "$C/failed_once" ] && ! grep -q '^stop' "$C/calls" && [ -e "$RT_HOME/colab-t10/colab.meta" ] && [ "$(grep -c . "$C/backend")" = 1 ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls") $(tail -n 2 "$C/err")"
unset SSTUB_FAIL_ONCE
# Sets: several runtimes made, used and released as one (2026-11-24). A set is all or nothing, so a
# failure part-way never leaves some members billing; members are found by record, not by name.
fresh_colab
( _colab_up s --count 3 --hours 2 ) >/dev/null 2>"$C/err"; rc=$?
idx=$(for k in 1 2 3; do sed -n 's/^COLAB_SET_INDEX=//p' "$RT_HOME/colab-s-$k/colab.meta" 2>/dev/null; done | tr -d '\n')
chk "24w up --count 3 makes set s: s-1, s-2, s-3 created in order, each recorded with its set, number and size" \
    "$([ $rc = 0 ] && [ "$(grep '^new' "$C/calls" | tr '\n' ';')" = 'new -s s-1;new -s s-2;new -s s-3;' ] && [ "$idx" = 123 ] && grep -qx 'COLAB_SET=s' "$RT_HOME/colab-s-2/colab.meta" && grep -qx 'COLAB_SET_SIZE=3' "$RT_HOME/colab-s-3/colab.meta" && [ "$(grep -c . "$C/backend")" = 3 ] && echo 0 || echo 1)" \
    "rc=$rc idx=$idx calls=$(tr '\n' ';' < "$C/calls") $(tail -n 2 "$C/err")"
fresh_colab; export CSTUB_NEW_FAIL_FOR=s-3
( _colab_up s --count 3 ) >/dev/null 2>"$C/err"; rc=$?
chk "24x a set is all or nothing: when s-3 cannot be created, s-1 and s-2 are released and no record is left" \
    "$([ $rc != 0 ] && [ ! -s "$C/backend" ] && ! ls -d "$RT_HOME"/colab-s-* >/dev/null 2>&1 && grep -qx 'stop -s s-1' "$C/calls" && grep -qx 'stop -s s-2' "$C/calls" && echo 0 || echo 1)" \
    "rc=$rc backend=$(tr '\n' ' ' < "$C/backend") $(tail -n 2 "$C/err")"
unset CSTUB_NEW_FAIL_FOR
fresh_colab; export SSTUB_FAIL_FOR=s-2
( _colab_up s --count 3 ) >/dev/null 2>"$C/err"; rc=$?
chk "24x2 a member that exists but cannot be reached is released by its own trap, then the ones before it" \
    "$([ $rc != 0 ] && [ ! -s "$C/backend" ] && ! ls -d "$RT_HOME"/colab-s-* >/dev/null 2>&1 && grep -qx 'stop -s s-2' "$C/calls" && ! grep -q 'new -s s-3' "$C/calls" && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
unset SSTUB_FAIL_FOR
fresh_colab
( _colab_write_alias() { return 1; }; _colab_up s --count 2 ) >/dev/null 2>&1; rc=$?
chk "24x3 errexit holds inside each member even when the caller has it off: an alias that cannot be written releases it" \
    "$([ $rc != 0 ] && [ ! -s "$C/backend" ] && ! ls -d "$RT_HOME"/colab-s-* >/dev/null 2>&1 && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
fresh_colab
( _colab_up abcdefghijklmnopqrstuvwx --count 10 ) >/dev/null 2>&1; r1=$?
( _colab_up s --count 11 ) >/dev/null 2>&1; r2=$?
mkdir -p "$RT_HOME/colab-s-2"; ( _colab_up s --count 3 ) >/dev/null 2>&1; r3=$?; rmdir "$RT_HOME/colab-s-2"
chk "24y every member is checked before anything bills: a name too long, too many members, or one already recorded" \
    "$([ $r1 != 0 ] && [ $r2 != 0 ] && [ $r3 != 0 ] && ! grep -q '^new' "$C/calls" && echo 0 || echo 1)" \
    "r1=$r1 r2=$r2 r3=$r3 calls=$(tr '\n' ';' < "$C/calls")"
fresh_colab; ( _colab_up s --count 3 ) >/dev/null 2>&1; ( _colab_up t9 ) >/dev/null 2>&1
( _colab_down --set s ) >/dev/null 2>"$C/err"; rc=$?
chk "24z down --set releases every member of the set, and nothing else" \
    "$([ $rc = 0 ] && [ "$(tr -d '\n' < "$C/backend")" = m-s-test-t9 ] && ! ls -d "$RT_HOME"/colab-s-* >/dev/null 2>&1 && [ -e "$RT_HOME/colab-t9/colab.meta" ] && echo 0 || echo 1)" \
    "rc=$rc backend=$(tr '\n' ' ' < "$C/backend") $(tail -n 2 "$C/err")"
fresh_colab; ( _colab_up s --count 3 ) >/dev/null 2>&1; export CSTUB_STOP_NOOP_FOR=s-2
( _colab_down --set s ) >/dev/null 2>"$C/err"; rc=$?
chk "24z2 a member that will not leave the account keeps its records and fails the command; the others are released" \
    "$([ $rc != 0 ] && [ -e "$RT_HOME/colab-s-2/colab.meta" ] && [ ! -e "$RT_HOME/colab-s-1" ] && [ ! -e "$RT_HOME/colab-s-3" ] && [ "$(tr -d '\n' < "$C/backend")" = m-s-test-s-2 ] && grep -q 'Not released: s-2' "$C/err" && echo 0 || echo 1)" \
    "rc=$rc backend=$(tr '\n' ' ' < "$C/backend") $(tail -n 2 "$C/err")"
unset CSTUB_STOP_NOOP_FOR
fresh_colab; ( _colab_up s --count 3 ) >/dev/null 2>&1
# The stand-in reads its stdin as rt exec does, so a member list left on stdin would end the loop early.
_colab_member_exec() { cat > /dev/null; printf '%s\n' "$*" >> "$C/member_exec"; [ -z "${MSTUB_FAIL_FOR:-}" ] || [ "$1" != "colab-$MSTUB_FAIL_FOR/work" ]; }
: > "$C/member_exec"
( _colab_exec_set s --bg --name prep 'python3 job.py' ) > "$C/out" 2>"$C/err"; rc=$?
chk "24z3 exec SET runs the command on each member in number order, with its shard number and the set size exported" \
    "$([ $rc = 0 ] && [ "$(grep -c . "$C/member_exec")" = 3 ] && [ "$(sed -n 2p "$C/member_exec")" = 'colab-s-2/work --bg --name prep export RT_SHARD=2 RT_SHARDS=3; python3 job.py' ] && grep -qx '== s-3 (shard 3 of 3)' "$C/out" && echo 0 || echo 1)" \
    "rc=$rc $(tr '\n' ';' < "$C/member_exec")"
: > "$C/member_exec"; export MSTUB_FAIL_FOR=s-1
( _colab_exec_set s 'true' ) >/dev/null 2>"$C/err"; rc=$?
chk "24z4 a member where the command fails does not stop the others, and the whole command fails naming it" \
    "$([ $rc != 0 ] && [ "$(grep -c . "$C/member_exec")" = 3 ] && grep -q 'failed on: s-1' "$C/err" && echo 0 || echo 1)" "rc=$rc $(tail -n 1 "$C/err")"
unset MSTUB_FAIL_FOR
rm -rf "$RT_HOME/colab-s-2"; : > "$C/member_exec"
( _colab_exec_set s 'true' ) >/dev/null 2>"$C/err"; rc=$?
chk "24z5 a set with a member missing here refuses before running anything, since one shard would not run" \
    "$([ $rc != 0 ] && [ ! -s "$C/member_exec" ] && grep -q 's-2' "$C/err" && echo 0 || echo 1)" "rc=$rc $(tail -n 1 "$C/err")"
# Google Drive (2026-11-24): mounted through the official `colab drivemount`, which exits 0 also when
# the mount failed, and wants one browser approval per runtime. Its queued writes are pushed before
# rt releases a runtime, by `down` and by the watchdog.
_colab_open_url() { echo "$1" >> "$C/opened"; }
fresh_colab; ( _colab_up t11 ) >/dev/null 2>&1; ( _colab_up t12 ) >/dev/null 2>&1
( _colab_drive t11 t12 ) >/dev/null 2>"$C/err"; rc=$?
chk "24d2 drive mounts on every runtime named, keeps the CLI from opening a browser, and records the mount" \
    "$([ $rc = 0 ] && grep -qx 'drivemount -s t11 /content/drive' "$C/calls" && grep -qx 'drivemount -s t12 /content/drive' "$C/calls" && [ "$(cat "$C/browser-t11" "$C/browser-t12" 2>/dev/null | tr '\n' ' ')" = 'true true ' ] && grep -qx 'COLAB_DRIVE=1' "$RT_HOME/colab-t11/colab.meta" && grep -qx 'COLAB_DRIVE=1' "$RT_HOME/colab-t12/colab.meta" && [ ! -e "$C/opened" ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls") $(tail -n 2 "$C/err")"
fresh_colab; ( _colab_up t11 ) >/dev/null 2>&1; ( _colab_up t12 ) >/dev/null 2>&1; export CSTUB_DRIVE_PENDING=t12
( _colab_drive t11 t12 ) >/dev/null 2>"$C/err"; rc=$?
chk "24d3 a runtime still waiting for approval is not taken as mounted: only its page is opened, and the command fails naming it" \
    "$([ $rc != 0 ] && grep -qx 'COLAB_DRIVE=1' "$RT_HOME/colab-t11/colab.meta" && ! grep -q 'COLAB_DRIVE' "$RT_HOME/colab-t12/colab.meta" && [ "$(cat "$C/opened" 2>/dev/null)" = 'https://accounts.google.com/o/oauth2/v2/auth?state=st-t12' ] && grep -q 'rt colab drive t12' "$C/err" && echo 0 || echo 1)" \
    "rc=$rc opened=$(cat "$C/opened" 2>/dev/null) $(tail -n 1 "$C/err")"
unset CSTUB_DRIVE_PENDING
fresh_colab
( _colab_up s --count 2 --drive ) >/dev/null 2>"$C/err"; rc=$?
chk "24d4 up --count 2 --drive mounts Drive on both members" \
    "$([ $rc = 0 ] && grep -qx 'COLAB_DRIVE=1' "$RT_HOME/colab-s-1/colab.meta" && grep -qx 'COLAB_DRIVE=1' "$RT_HOME/colab-s-2/colab.meta" && echo 0 || echo 1)" "rc=$rc $(tail -n 2 "$C/err")"
fresh_colab; ( _colab_up t11 ) >/dev/null 2>&1; ( _colab_drive t11 ) >/dev/null 2>&1; : > "$C/calls"
( _colab_down t11 ) >/dev/null 2>"$C/err"; rc=$?
chk "24d5 down pushes Drive's pending writes before it stops the runtime" \
    "$([ $rc = 0 ] && [ "$(grep -E '^(flush|stop)' "$C/calls" | tr '\n' ';')" = 'flush colab-t11;stop -s t11;' ] && [ ! -e "$RT_HOME/colab-t11" ] && echo 0 || echo 1)" \
    "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
fresh_colab; ( _colab_up t11 ) >/dev/null 2>&1; ( _colab_drive t11 ) >/dev/null 2>&1; : > "$C/calls"; export SSTUB_FLUSH_FAIL=1
( _colab_down t11 ) >/dev/null 2>"$C/err"; r1=$?; c1=$(tr '\n' ';' < "$C/calls")
( _colab_down t11 --no-flush ) >/dev/null 2>&1; r2=$?
chk "24d6 a flush that does not confirm keeps the runtime and its records; --no-flush releases it without one" \
    "$([ $r1 != 0 ] && [[ "$c1" != *stop* ]] && grep -q -- '--no-flush' "$C/err" && [ $r2 = 0 ] && [ ! -e "$RT_HOME/colab-t11" ] && [ "$(grep -c '^flush' "$C/calls")" = 1 ] && echo 0 || echo 1)" \
    "r1=$r1 r2=$r2 calls=$(tr '\n' ';' < "$C/calls")"
unset SSTUB_FLUSH_FAIL
fresh_colab; ( _colab_up t11 ) >/dev/null 2>&1; ( _colab_drive t11 ) >/dev/null 2>&1; : > "$C/backend"; : > "$C/calls"
( _colab_down t11 ) >/dev/null 2>&1; rc=$?
chk "24d7 a Drive runtime already off the account is cleared without a flush it could not do" \
    "$([ $rc = 0 ] && ! grep -q '^flush' "$C/calls" && [ ! -e "$RT_HOME/colab-t11" ] && echo 0 || echo 1)" "rc=$rc calls=$(tr '\n' ';' < "$C/calls")"
_colab_watchdog_script > "$C/wd2.sh"
fl=$(sed -n '/^release() {/,/^}/{/drive_flush >>/=;}' "$C/wd2.sh"); un=$(sed -n '/^release() {/,/^}/{/unassign/=;}' "$C/wd2.sh")
chk "24d8 the watchdog pushes Drive's pending writes before it calls unassign, and still releases if that fails" \
    "$(bash -n "$C/wd2.sh" && grep -q '^drive_flush() {' "$C/wd2.sh" && [ -n "$fl" ] && [ -n "$un" ] && [ "$fl" -lt "$un" ] && grep -q 'releasing anyway' "$C/wd2.sh" && echo 0 || echo 1)" "flush@$fl unassign@$un"
# A request the CLI gave up on (2026-11-24): Colab can still allocate it (google-colab-cli#263), so rt
# asks by that request's own hash, never by what else is on the account, and takes such a runtime over.
fresh_colab; export CSTUB_NEW_TIMEOUT=1 CSTUB_ADOPT_AFTER=2
echo "2026-11-23 00:00:00,000 - colab_cli.client - DEBUG - Request: GET https://colab.research.google.com/tun/m/assign?nbh=hash-old&variant=DEFAULT&accelerator=NONE" >> "$C/colab.log"
( _colab_up t13 ) >/dev/null 2>"$C/err"; rc=$?
chk "24p2 a timed-out request that Colab allocated later is taken over: recorded, watched, asked about by its own hash" \
    "$([ $rc = 0 ] && grep -qx 'COLAB_ENDPOINT=m-s-late-t13' "$RT_HOME/colab-t13/colab.meta" && [ -s "$C/boot.sh" ] && [ "$(grep -c . "$C/adopt_urls")" = 2 ] && ! grep -q 'hash-old' "$C/adopt_urls" && grep -q 'nbh=hash-t13&' "$C/adopt_urls" && echo 0 || echo 1)" \
    "rc=$rc urls=$(tr '\n' ' ' < "$C/adopt_urls" 2>/dev/null) $(tail -n 2 "$C/err")"
unset CSTUB_ADOPT_AFTER
fresh_colab; export CSTUB_NEW_TIMEOUT=1
( _colab_up t14 ) >/dev/null 2>"$C/err"; rc=$?
chk "24p3 failed up keeps only the timed-out request, and points to ls" \
    "$([ $rc != 0 ] && [ ! -e "$RT_HOME/colab-t14" ] && [ "$(grep -c . "$C/adopt_urls")" = 3 ] \
        && grep -q 'checks for a late allocation' "$C/err" && ! grep -q 'nbh=hash-t14' "$C/err" && echo 0 || echo 1)" \
    "rc=$rc asks=$(grep -c . "$C/adopt_urls" 2>/dev/null) $(tail -n 1 "$C/err")"
printf '%s\n' m-s-late-t14 m-s-foreign > "$C/backend"
printf '%s\n' untrusted 'https://example.invalid/tun/m/assign?nbh=hash-foreign' \
  > "$RT_HOME/.rt/_colab/pending/$(date +%s).untrusted"
out=$(_colab_ls 2>"$C/err"); rc=$?
chk "24p5 ls identifies the late allocation by request and leaves unrelated runtimes alone" \
    "$([ "$rc" = 0 ] && grep -q '^late allocation: m-s-late-t14 .*request t14' <<<"$out" \
       && grep -q '^not ours: m-s-foreign' <<<"$out" && [ ! -e "$RT_HOME/colab-t14" ] \
       && [ "$(grep -c . "$C/adopt_urls")" = 4 ] && ! grep -q '^stop' "$C/calls" && echo 0 || echo 1)" "$out"
unset CSTUB_NEW_TIMEOUT
fresh_colab; export CSTUB_NEW_REFUSE=1
( _colab_up t15 ) >/dev/null 2>&1; rc=$?
chk "24p4 a refused request (503) is asked about once, not for the whole window" \
    "$([ $rc != 0 ] && [ "$(grep -c . "$C/adopt_urls")" = 1 ] && [ ! -e "$RT_HOME/colab-t15" ] && echo 0 || echo 1)" "rc=$rc asks=$(grep -c . "$C/adopt_urls" 2>/dev/null)"
unset CSTUB_NEW_REFUSE
_colab_bootstrap_script 1 20 > "$C/boot2.sh"
tpu=$(grep -n "TPU_ACCELERATOR_TYPE=" "$C/boot2.sh" | head -n 1 | cut -d: -f1); start=$(grep -n 'setsid nohup bash' "$C/boot2.sh" | cut -d: -f1)
chk "24f2 the bootstrap gives every rt command a TPU runtime's environment: env.sh from a Colab process, read first by root's .bashrc" \
    "$(bash -n "$C/boot2.sh" && [ -n "$tpu" ] && [ "$tpu" -lt "$start" ] && grep -qF "/proc/\$p/environ" "$C/boot2.sh" && grep -qF "printf '[ -f /root/.rt_colab/env.sh ] && . /root/.rt_colab/env.sh\n'; cat /root/.bashrc" "$C/boot2.sh" && echo 0 || echo 1)" "tpu@$tpu start@$start"
fresh_colab

# The keeper (2026-11-24). Colab took back four CPU runtimes about 3 h after their last connection,
# while two that this Mac connected to every 30 min were still there at 4.5 h (google-colab-cli#160:
# Colab "mostly depends on checking for live connections to the VM"). Its loop runs here in a
# background subshell with ssh stubbed, bounded, so that a keeper that never stops fails its check
# (124) instead of hanging the suite.
( _detach "$C/det.log" bash -c 'printf "%s %s\n" "$$" "$(ps -o pgid= -p $$ | tr -d " ")" > "$1"' _ "$C/det.out" )
for i in $(seq 1 50); do [ -s "$C/det.out" ] && break; sleep 0.1; done
dp=""; dg=""; read -r dp dg < "$C/det.out" 2>/dev/null
chk "24K1 a detached process has a session of its own (it leads its own process group), so no terminal or caller takes it down" \
    "$([ -n "$dp" ] && [ "$dp" = "$dg" ] && [ "$dg" != "$(ps -o pgid= -p $$ | tr -d ' ')" ] && echo 0 || echo 1)" "pid=$dp pgid=$dg"
_detach() { printf '%s\n' "$*" >> "$C/detached"; }   # from here on, record what would be detached
fresh_colab; rm -f "$C/detached"
( RT_COLAB_KEEP=1; _colab_up k1 ) >/dev/null 2>&1; r1=$?
( _colab_up k2 ) >/dev/null 2>&1; r2=$?
chk "24K2 up leaves a keeper for the runtime, as rt colab _keep NAME logging beside its record; none with RT_COLAB_KEEP=0" \
    "$([ $r1 = 0 ] && [ $r2 = 0 ] && grep -qxF "$RT_HOME/colab-k1/keeper.log $RT_SCRIPT_DIR/rt colab _keep k1" "$C/detached" && ! grep -q k2 "$C/detached" && echo 0 || echo 1)" \
    "r1=$r1 r2=$r2 $(cat "$C/detached" 2>/dev/null)"
K="$RT_HOME/colab-k1"; rm -f "$C/pings"
keep_until_third() { _colab_ssh() { echo "$*" >> "$C/pings"; [ "$(grep -c . "$C/pings")" -lt 3 ] || rm -f "$K/colab.meta"; return 0; }
                     RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0; _colab_keep k1; }
_run_bounded 10 keep_until_third; rc=$?
chk "24K3 the keeper connects through the runtime's alias whenever a connection is due, and stops once the record is gone" \
    "$([ $rc = 0 ] && [ "$(grep -c . "$C/pings")" = 3 ] && [ "$(sort -u "$C/pings")" = "-o ConnectTimeout=30 colab-k1 true" ] && grep -q 'stopped: its record is gone' "$K/keeper.log" && [ ! -e "$K/keeper.pid" ] && echo 0 || echo 1)" \
    "rc=$rc pings=$(grep -c . "$C/pings" 2>/dev/null) $(tail -n 2 "$K/keeper.log" 2>/dev/null)"
fresh_colab; ( _colab_up k4 ) >/dev/null 2>&1; K="$RT_HOME/colab-k4"; rm -f "$C/pings"
keep_replaced() { _colab_ssh() { echo x >> "$C/pings"; sed -i.bak 's/^COLAB_ENDPOINT=.*/COLAB_ENDPOINT=m-s-test-other/' "$K/colab.meta"; return 0; }
                  RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0; _colab_keep k4; }
_run_bounded 10 keep_replaced; rc=$?
chk "24K4 ... and once the record names another runtime (down, then up again under the same name)" \
    "$([ $rc = 0 ] && [ "$(grep -c . "$C/pings")" = 1 ] && grep -q 'stopped: its record is gone or names another runtime' "$K/keeper.log" && echo 0 || echo 1)" \
    "rc=$rc $(tail -n 1 "$K/keeper.log" 2>/dev/null)"
fresh_colab; ( _colab_up k5 ) >/dev/null 2>&1; K="$RT_HOME/colab-k5"; : > "$C/ssh_calls"
sed -i.bak 's/^COLAB_DEADLINE=.*/COLAB_DEADLINE=1/' "$K/colab.meta"
keep_late() { RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0; _colab_keep k5; }
_run_bounded 10 keep_late; rc=$?
chk "24K5 ... and at the deadline, where the watchdog releases the runtime, without connecting again" \
    "$([ $rc = 0 ] && ! grep -q 'colab-k5 true' "$C/ssh_calls" && grep -q 'stopped: its deadline has passed' "$K/keeper.log" && echo 0 || echo 1)" \
    "rc=$rc $(tail -n 1 "$K/keeper.log" 2>/dev/null)"
fresh_colab; ( _colab_up k6 ) >/dev/null 2>&1; K="$RT_HOME/colab-k6"; : > "$C/backend"   # Colab took it back
keep_gone() { SSTUB_FAIL=1 RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0 RT_COLAB_KEEP_RETRY=0; _colab_keep k6; }
_run_bounded 10 keep_gone; r1=$?
gone=$(tail -n 1 "$K/keeper.log" 2>/dev/null)
fresh_colab; ( _colab_up k7 ) >/dev/null 2>&1; K="$RT_HOME/colab-k7"; rm -f "$C/fails"
keep_offline() { _colab_ssh() { echo f >> "$C/fails"; [ "$(grep -c . "$C/fails")" -lt 6 ] || rm -f "$K/colab.meta"; return 255; }
                 export CSTUB_SESSIONS_CRASH=1; RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0 RT_COLAB_KEEP_RETRY=0; _colab_keep k7; }
_run_bounded 10 keep_offline; r2=$?
chk "24K6 when it cannot connect, a runtime gone from the account stops the keeper; an account it cannot list (offline) does not" \
    "$([ $r1 = 0 ] && [[ "$gone" == *'stopped: it is no longer on the account' ]] && [ $r2 = 0 ] && grep -q 'could not connect (3 in a row)' "$K/keeper.log" && grep -q 'stopped: its record is gone' "$K/keeper.log" && ! grep -q 'no longer on the account' "$K/keeper.log" && echo 0 || echo 1)" \
    "r1=$r1 r2=$r2 | $gone | $(tail -n 2 "$K/keeper.log" 2>/dev/null | tr '\n' ' ')"
mkdir -p "$C/kbin"; printf '#!/bin/sh\necho "$*" >> "%s/caf"\n' "$C" > "$C/kbin/caffeinate"; chmod +x "$C/kbin/caffeinate"
fresh_colab; ( _colab_up k8 ) >/dev/null 2>&1; K="$RT_HOME/colab-k8"; rm -f "$C/caf"
keep_awake() { PATH="$C/kbin:$PATH"; _colab_ssh() { rm -f "$K/colab.meta"; return 0; }; RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0; _colab_keep k8; }
_run_bounded 10 keep_awake; r1=$?
for i in $(seq 1 30); do [ -s "$C/caf" ] && break; sleep 0.1; done
caf1=$(cat "$C/caf" 2>/dev/null)
fresh_colab; ( _colab_up k8 ) >/dev/null 2>&1; rm -f "$C/caf"
keep_asleep() { PATH="$C/kbin:$PATH"; _colab_ssh() { rm -f "$K/colab.meta"; return 0; }; RT_COLAB_KEEP_EVERY=0 RT_COLAB_KEEP_TICK=0 RT_COLAB_KEEP_AWAKE=0; _colab_keep k8; }
_run_bounded 10 keep_asleep; r2=$?; sleep 0.3
chk "24K7 the keeper holds off this Mac's idle sleep for as long as it runs (caffeinate -i -w its pid); RT_COLAB_KEEP_AWAKE=0 lets it sleep" \
    "$([ $r1 = 0 ] && [ $r2 = 0 ] && [ "$caf1" = "-i -w $$" ] && [ ! -e "$C/caf" ] && echo 0 || echo 1)" "r1=$r1 r2=$r2 caf1=$caf1"
fresh_colab; ( _colab_up k9 ) >/dev/null 2>&1; K="$RT_HOME/colab-k9"
echo $$ > "$K/keeper.pid"   # a live process, but not this runtime's keeper
o1=$( _colab_ls 2>/dev/null )
bash -c 'sleep 5; :' colab _keep k9 & fk=$!
echo "$fk" > "$K/keeper.pid"
o2=$( _colab_ls 2>/dev/null )
kill "$fk" 2>/dev/null; wait "$fk" 2>/dev/null
chk "24K8 ls reads a keeper as on only when its pid file names that runtime's keeper, and names the runtimes left without one" \
    "$(grep -q '^k9 .* assigned  *down  *off ' <<<"$o1" && grep -q '^keeper off: k9 ' <<<"$o1" && grep -q '^k9 .* assigned  *down  *on ' <<<"$o2" && ! grep -q '^keeper off' <<<"$o2" && echo 0 || echo 1)" \
    "$o1 /// $o2"
fresh_colab; ( _colab_up k10 ) >/dev/null 2>&1; rm -f "$C/detached"
( RT_COLAB_KEEP=1; _colab_reconnect k10 ) >/dev/null 2>&1; r1=$?
n1=$(grep -c 'colab _keep k10$' "$C/detached" 2>/dev/null)
( RT_COLAB_KEEP=1; RT_HOST_GROUP=colab-k10; _ssh_test() { return 0; }; _require_ssh ) >/dev/null 2>&1
( RT_COLAB_KEEP=1; RT_HOST_GROUP=h; _ssh_test() { return 0; }; _require_ssh ) >/dev/null 2>&1
n2=$(grep -c 'colab _keep' "$C/detached" 2>/dev/null)
chk "24K9 reconnect, and any rt command that reaches the runtime, start its keeper again when none runs (Colab profiles only)" \
    "$([ $r1 = 0 ] && [ "$n1" = 1 ] && [ "$n2" = 2 ] && echo 0 || echo 1)" "r1=$r1 n1=$n1 n2=$n2"
fresh_colab

if real=$(command -v colab 2>/dev/null) && [ -n "$real" ]; then
  ( _colab_common_paths; _colab_canary "$real" ) >/dev/null 2>&1; rc=$?
  chk "24q the installed colab CLI ($("$real" version 2>/dev/null | head -n 1)) still refuses to create a runtime from the ssh bridge" "$rc"
  py=$( unset -f _colab_cli_python; source "$RT" 2>/dev/null; set +e; _colab_cli_python "$real" ) || py=""
  if [ -n "$py" ]; then
    "$py" -I -c 'from colab_cli.common import state; from colab_cli.client import Client, Assignment, GetAssignmentResponse; from colab_cli.state import SessionState; assert hasattr(Client, "_issue_request") and hasattr(state, "config_path"); assert {"name", "token", "url", "endpoint", "token_expires_at", "variant", "accelerator", "machine_shape"} <= set(SessionState.model_fields)' >/dev/null 2>&1; rc=$?
  else rc=1; fi
  chk "24q2 the installed colab CLI still has what taking over a late allocation uses (its Python, Client._issue_request, SessionState)" "$rc"
  if [ -n "$py" ]; then
    "$py" -I - <<'PY'
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from unittest.mock import patch

import typer
from colab_cli.commands import ssh
from colab_cli.common import state

fixture = object()
banner = "SSH-2.0-fixture\r\n"

def bridge(session, identity, remove, mode):
    assert session is fixture and mode == "cmd" and not remove
    print(banner, end="")
    return 0

output, diagnostics = StringIO(), StringIO()
with patch.object(state, "get_session", return_value=fixture), \
     patch.object(state, "sync_sessions", side_effect=AssertionError("account queried")), \
     patch.object(ssh, "_auto_create_session", side_effect=AssertionError("runtime allocated")), \
     patch.object(ssh, "_run_proxy_bridge", side_effect=bridge), \
     redirect_stdout(output), redirect_stderr(diagnostics):
    try:
        ssh.ssh(session="fixture", proxy_mode=True, identity="fixture.pub", ssh_mode="cmd")
    except typer.Exit as error:
        assert error.exit_code == 0
    else:
        raise AssertionError("no bridge exit status")
assert output.getvalue() == banner
PY
    rc=$?
  else rc=1; fi
  chk "24q3 the installed named proxy sends only the SSH stream without listing or assigning runtimes" "$rc"
else
  echo "  skip 24q (no colab CLI installed)"
fi
unset RT_COLAB_SSH_DIR RT_COLAB_KEY RT_SSH_CONFIG RT_COLAB_POLL_WAIT CSTUB RT_COLAB_BIN RT_COLAB_KEEP

# ── 25. an rt edited while one runs ──
# Bash reads a script as it runs it. Back from main, an rt that ended with `fi` read on from where the
# file had ended when it started, so a line added to rt meanwhile ran (shown 2026-11-24). A Colab keeper
# runs for hours, while rt is edited.
D25="$SCRATCH/edited"; mkdir -p "$D25"
sed 's/^main() {$/main() { sleep 2/' "$RT" > "$D25/rt"
bash "$D25/rt" help >/dev/null 2>&1 & p25=$!
sleep 0.7; printf 'touch %s/injected\n' "$D25" >> "$D25/rt"; wait "$p25"
chk "25a a line added to rt while it runs is never run by it" \
    "$(grep -q '^main() { sleep 2$' "$D25/rt" && [ ! -e "$D25/injected" ] && echo 0 || echo 1)"

# ── 26. ssh inside a Codex sandbox whose network proxy is on ──
# That sandbox refuses every direct connection and ssh ignores ALL_PROXY, so every rt command failed
# "Cannot reach ... over ssh" there (2026-11-26). ssh goes through the proxy's SOCKS5 listener instead.
RT_PROFILE="h/p"; _init_profile
o26a=$(CODEX_NETWORK_PROXY_ACTIVE=1 ALL_PROXY=socks5h://127.0.0.1:4321; export CODEX_NETWORK_PROXY_ACTIVE ALL_PROXY
       load_config >/dev/null 2>&1; printf '%s\n' "${SSH_OPTS[@]}")
chk "26a inside the proxy, ssh goes through its SOCKS5 port" \
    "$(grep -qx 'ProxyCommand=/usr/bin/nc -X 5 -x 127.0.0.1:4321 %h %p' <<<"$o26a" && echo 0 || echo 1)" "$o26a"
o26b=$(unset CODEX_NETWORK_PROXY_ACTIVE; ALL_PROXY=socks5h://127.0.0.1:4321; export ALL_PROXY
       load_config >/dev/null 2>&1; printf '%s\n' "${SSH_OPTS[@]}")
chk "26b outside it, an ALL_PROXY alone changes nothing" "$(grep -q ProxyCommand <<<"$o26b" && echo 1 || echo 0)" "$o26b"

echo "────────────────────────────────────────────"
if [ "$FAIL" = 0 ]; then echo "rt canaries: ${PASS}/${PASS} pass"; exit 0; fi
echo "rt canaries: ${PASS} pass, ${FAIL} FAIL"; exit 1
