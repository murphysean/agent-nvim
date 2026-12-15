#!/usr/bin/env bash
# Conformance harness for the dual-era MCP server.
#
# Every suite boots its own throwaway `nvim --headless` from the working tree
# (port 0, so the kernel assigns one) and talks plain HTTP to it. Nothing here
# touches your running Neovim.
#
# usage: run.sh [--keep] [suite ...]
#   suites: eras subscriptions shutdown mrtr tools_buffers tools_condensed acp_queue chat_ui review_flow
#   --keep  leave the per-suite logs and ready files behind
set -uo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$REPO/tests/conformance

KEEP=0
if [ "${1:-}" = "--keep" ]; then
  KEEP=1
  shift
fi
if [ $# -gt 0 ]; then
  SUITES=("$@")
else
  SUITES=(eras subscriptions shutdown mrtr tools_buffers tools_condensed acp_queue chat_ui review_flow)
fi

RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agent-nvim-conformance.XXXXXX")
NVIM_PID=""
LOGDIR=""

cleanup() {
  if [ -n "$NVIM_PID" ]; then
    kill "$NVIM_PID" 2>/dev/null
    wait "$NVIM_PID" 2>/dev/null
    NVIM_PID=""
  fi
  if [ "$KEEP" -eq 1 ]; then
    echo "run dir kept: $RUN_DIR"
  else
    rm -rf "$RUN_DIR"
  fi
}
trap cleanup EXIT

# boot <name> <setup-opts> [stop-ms]
# The server runs with its cwd set to a per-suite scratch directory, so files
# the suites create (and the swap files Neovim makes for them) land there and
# not in the repository.
boot() {
  local name=$1 opts=$2 stop_ms=${3:-0}
  local dir=$RUN_DIR/$name
  mkdir -p "$dir/ws"
  LOGDIR=$dir
  # Exported, not just passed to Neovim: the suite runs in this shell and must
  # agree with the server about where relative paths point.
  export AGENT_NVIM_CONFORMANCE_WORKSPACE="$dir/ws"
  # Launched without a wrapping subshell: NVIM_PID must be the editor's own pid,
  # or killing it would leave an orphan holding locks on the scratch files.
  ( cd "$dir/ws" && exec env \
    AGENT_NVIM_CONFORMANCE_DIR="$dir" \
    AGENT_NVIM_CONFORMANCE_STOP_MS="$stop_ms" \
    nvim --headless -u NONE \
      --cmd "set rtp^=$REPO" \
      -c "lua require('agent-nvim').setup($opts)" \
      -c "luafile $HERE/lib/probes.lua" \
      -c "lua vim.wait(180000)" ) >"$dir/nvim.log" 2>&1 &
  NVIM_PID=$!

  for _ in $(seq 1 300); do
    if [ -e "$dir/ready.json" ]; then
      URL=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["url"])' "$dir/ready.json")
      AGENT_NVIM_CONFORMANCE_TOKEN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("token") or "")' "$dir/ready.json")
      export AGENT_NVIM_CONFORMANCE_TOKEN
      return 0
    fi
    sleep 0.1
  done
  echo "FAIL  server never became ready ($name)"
  sed -n '1,40p' "$dir/nvim.log"
  return 1
}

stop_nvim() {
  if [ -n "$NVIM_PID" ]; then
    kill "$NVIM_PID" 2>/dev/null
    for _ in $(seq 1 50); do
      kill -0 "$NVIM_PID" 2>/dev/null || break
      sleep 0.1
    done
    kill -9 "$NVIM_PID" 2>/dev/null
    wait "$NVIM_PID" 2>/dev/null
    NVIM_PID=""
  fi
}

# run_suite <suite-name> <python-args...>
# The suite's output is teed, so a failure can be read back even when the run
# directory is deleted at the end.
run_suite() {
  local suite=$1
  shift
  python3 -u "$HERE/suites/$suite.py" "$@" 2>&1 | tee "$LOGDIR/suite.log"
  return "${PIPESTATUS[0]}"
}

MODERN="{ port = 0, acp = { command = 'true' }, protocol_2026 = true }"
LEGACY="{ port = 0, acp = { command = 'true' }, protocol_2026 = false }"

STATUS=0
declare -a SUMMARY=()

record() { # record <name> <rc>
  if [ "$2" -eq 0 ]; then
    SUMMARY+=("ok    $1")
  else
    SUMMARY+=("FAIL  $1")
    STATUS=1
    # The suite's own output has already scrolled past; the editor's log has
    # the other half of the story (start-up errors, crashes).
    if [ -f "$LOGDIR/nvim.log" ]; then
      echo "--- $LOGDIR/nvim.log (tail) ---"
      tail -n 20 "$LOGDIR/nvim.log"
    fi
  fi
}

suite_eras() {
  boot eras-modern "$MODERN" || return 1
  run_suite eras "$URL" 1
  record "eras (modern enabled)" $?
  stop_nvim

  boot eras-legacy "$LEGACY" || return 1
  run_suite eras "$URL" 0
  record "eras (modern disabled)" $?
  stop_nvim
}

suite_subscriptions() {
  boot subscriptions "$MODERN" || return 1
  run_suite subscriptions "$URL"
  record "subscriptions" $?
  stop_nvim
}

suite_shutdown() {
  # The server stops itself 2.5s after the probes register, so the open
  # subscription must be completed rather than dropped.
  boot shutdown "$MODERN" 2500 || return 1
  run_suite subscriptions "$URL" --shutdown
  record "subscriptions (shutdown)" $?
  stop_nvim
}

suite_mrtr() {
  boot mrtr "$MODERN" || return 1
  run_suite mrtr "$URL"
  record "mrtr" $?
  stop_nvim
}

suite_tools_buffers() {
  boot tools-buffers "$MODERN" || return 1
  run_suite tools_buffers "$URL"
  record "tools_buffers" $?
  stop_nvim
}

suite_tools_condensed() {
  boot tools-condensed "$MODERN" || return 1
  run_suite tools_condensed "$URL"
  record "tools_condensed" $?
  stop_nvim
}

suite_acp_queue() {
  boot acp-queue "$MODERN" || return 1
  run_suite acp_queue "$URL"
  record "acp_queue" $?
  stop_nvim
}

suite_chat_ui() {
  boot chat-ui "$MODERN" || return 1
  run_suite chat_ui "$URL"
  record "chat_ui" $?
  stop_nvim
}

suite_review_flow() {
  # Prepare the merge-base fixture before Neovim starts in this workspace.
  local dir=$RUN_DIR/review-flow
  mkdir -p "$dir/ws"
  git -C "$dir/ws" init -q -b main
  git -C "$dir/ws" config user.email "conformance@example.com"
  git -C "$dir/ws" config user.name "agent-nvim conformance"
  git -C "$dir/ws" config commit.gpgsign false
  printf 'base\n' >"$dir/ws/base.txt"
  git -C "$dir/ws" add base.txt
  git -C "$dir/ws" commit -q -m "base commit"
  git -C "$dir/ws" checkout -q -b feature
  printf 'one\ntwo\nthree\n' >"$dir/ws/feature.txt"
  git -C "$dir/ws" add feature.txt
  git -C "$dir/ws" commit -q -m "feature work"
  git -C "$dir/ws" checkout -q main
  printf 'main only\n' >"$dir/ws/main_only.txt"
  git -C "$dir/ws" add main_only.txt
  git -C "$dir/ws" commit -q -m "main advances"
  git -C "$dir/ws" checkout -q feature
  printf 'one\ntwo\nthree\ndirty\n' >"$dir/ws/feature.txt"

  boot review-flow "$MODERN" || return 1
  run_suite review_flow "$URL"
  record "review_flow" $?
  stop_nvim
}

for suite in "${SUITES[@]}"; do
  case $suite in
    eras) suite_eras ;;
    subscriptions) suite_subscriptions ;;
    shutdown) suite_shutdown ;;
    mrtr) suite_mrtr ;;
    tools_buffers) suite_tools_buffers ;;
    tools_condensed) suite_tools_condensed ;;
    acp_queue) suite_acp_queue ;;
    chat_ui) suite_chat_ui ;;
    review_flow) suite_review_flow ;;
    *)
      echo "unknown suite: $suite (eras|subscriptions|shutdown|mrtr|tools_buffers|tools_condensed|acp_queue|chat_ui|review_flow)"
      STATUS=1
      ;;
  esac
  if [ -n "$NVIM_PID" ]; then
    stop_nvim
  fi
  echo
done

echo "================ summary ================"
printf '%s\n' "${SUMMARY[@]}"
if [ "$KEEP" -eq 0 ] && [ "$STATUS" -ne 0 ]; then
  echo "(rerun with --keep to keep the server logs and per-suite output)"
fi
exit $STATUS
