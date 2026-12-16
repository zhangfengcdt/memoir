#!/usr/bin/env bash
# End-to-end test for the Stop hook's per-branch metrics accumulator.
#
# Stages a tmp memoir store + a fixture Codex JSONL transcript, invokes stop.sh
# directly, and reads back the `metrics.turn.<branch>` key to verify shape
# and accumulation. Bypasses the model capture path by setting
# MEMOIR_NO_CAPTURE=1 — we are only testing metrics here.
#
# Usage: bash plugins/codex/tests/test_stop_metrics.sh
# Requires: `memoir` CLI on PATH, python3.

set -e

if ! command -v memoir &>/dev/null; then
  echo "SKIP: memoir CLI not on PATH"
  exit 0
fi
if ! command -v python3 &>/dev/null; then
  echo "SKIP: python3 not on PATH"
  exit 0
fi

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PLUGIN_ROOT="$(cd "$TEST_DIR/.." && pwd)"

PROJ=$(mktemp -d -t memoir-metrics-proj.XXXXXX)
STORE=$(mktemp -d -t memoir-metrics-store.XXXXXX)
rm -rf "$STORE"

cleanup() { rm -rf "$PROJ" "$STORE" "${SHIM_DIR:-}"; }
trap cleanup EXIT

git init -q "$PROJ"
git -C "$PROJ" commit --allow-empty -q -m init
memoir new "$STORE" --taxonomy-builtin >/dev/null
export MEMOIR_STORE="$STORE"
export MEMOIR_NO_CAPTURE=1  # only test metrics; skip model/capture path
cd "$PROJ"

PASS=0
FAIL=0
declare -a FAILURES=()

assert() {
  local description="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf '  ✓ %s\n' "$description"
    PASS=$((PASS + 1))
  else
    printf '  ✗ %s\n    expected: %s\n    got:      %s\n' \
      "$description" "$expected" "$actual"
    FAIL=$((FAIL + 1))
    FAILURES+=("$description")
  fi
}

# Build a fixture Codex JSONL transcript with one realistic turn.
fixture_transcript() {
  local out_path="$1"
  python3 - "$out_path" <<'PY'
import json, sys
out = sys.argv[1]
turns = [
  {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [
    {"type": "input_text", "text": "real user question"}
  ], "created_at": "2026-04-26T08:00:00Z"}},
  {"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [
    {"type": "output_text", "text": "Reply text."}
  ], "created_at": "2026-04-26T08:00:01Z"}},
  {"type": "response_item", "payload": {"type": "function_call", "name": "exec_command", "arguments": {"cmd": "ls"}}},
  {"type": "response_item", "payload": {"type": "function_call_output", "call_id": "1", "output": "file.txt"}},
  {"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [
    {"type": "output_text", "text": "Done."}
  ], "created_at": "2026-04-26T08:00:02Z"}}
]
with open(out, "w") as f:
  for t in turns:
    f.write(json.dumps(t) + "\n")
PY
}

# Memoir store branch — defaults to main on `memoir new`.
BRANCH=$(memoir --json -s "$STORE" status | python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("branch","main"))')
KEY="metrics.turn.${BRANCH}"

# --- Test 1: first turn writes a fresh accumulator ---
TRANSCRIPT=$(mktemp -t memoir-metrics-transcript.XXXXXX.jsonl)
fixture_transcript "$TRANSCRIPT"

INPUT_JSON=$(printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT")
echo "$INPUT_JSON" | bash "$PLUGIN_ROOT/hooks/stop.sh" >/dev/null 2>&1 || true

# Read back the accumulator.
RESULT=$(memoir --json -s "$STORE" get "$KEY" 2>/dev/null \
  | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); items=d.get("items") or [{}]; v=items[0].get("value") or {}; c=v.get("content"); print(c if isinstance(c,str) else "")')

if [ -z "$RESULT" ]; then
  echo "  ✗ first turn produced no metrics key"
  FAIL=$((FAIL + 1))
else
  TURNS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["turns_count"])')
  CALLS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["total_tool_calls"])')
  ERRS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["total_tool_errors"])')
  TOKENS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tokens"])')
  LLMS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["llms"])')
  SCHEMA=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["schema_version"])')
  HAS_BRANCH=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("yes" if "branch" in d else "no")')
  assert "first turn: turns_count=1"        "1"      "$TURNS"
  assert "first turn: total_tool_calls=1"   "1"      "$CALLS"
  assert "first turn: total_tool_errors=0"  "0"      "$ERRS"
  assert "first turn: tokens=null"          "None"   "$TOKENS"
  assert "first turn: llms=null"            "None"   "$LLMS"
  assert "first turn: schema_version=1"     "1"      "$SCHEMA"
  assert "first turn: no branch field"      "no"     "$HAS_BRANCH"
fi

rm -f "$TRANSCRIPT"

# --- Test 2: second turn accumulates ---
TRANSCRIPT=$(mktemp -t memoir-metrics-transcript.XXXXXX.jsonl)
fixture_transcript "$TRANSCRIPT"
INPUT_JSON=$(printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT")
echo "$INPUT_JSON" | bash "$PLUGIN_ROOT/hooks/stop.sh" >/dev/null 2>&1 || true

RESULT=$(memoir --json -s "$STORE" get "$KEY" 2>/dev/null \
  | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); items=d.get("items") or [{}]; v=items[0].get("value") or {}; c=v.get("content"); print(c if isinstance(c,str) else "")')

TURNS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["turns_count"])')
CALLS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["total_tool_calls"])')
assert "second turn: turns_count=2"          "2" "$TURNS"
assert "second turn: total_tool_calls=2"     "2" "$CALLS"

rm -f "$TRANSCRIPT"

# --- Test 3: MEMOIR_NO_METRICS=1 suppresses the write ---
TRANSCRIPT=$(mktemp -t memoir-metrics-transcript.XXXXXX.jsonl)
fixture_transcript "$TRANSCRIPT"
INPUT_JSON=$(printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT")
MEMOIR_NO_METRICS=1 bash -c "echo '$INPUT_JSON' | bash '$PLUGIN_ROOT/hooks/stop.sh'" >/dev/null 2>&1 || true

# Counters must still be 2 (unchanged from test 2).
RESULT=$(memoir --json -s "$STORE" get "$KEY" 2>/dev/null \
  | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); items=d.get("items") or [{}]; v=items[0].get("value") or {}; c=v.get("content"); print(c if isinstance(c,str) else "")')
TURNS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["turns_count"])')
assert "MEMOIR_NO_METRICS suppresses write" "2" "$TURNS"

rm -f "$TRANSCRIPT"

# --- Test 4: a failed `get` must not replace the saved totals ---
# Wrap `memoir` so `get` prints MEMOIR_TEST_GET_OUTPUT and exits with
# MEMOIR_TEST_GET_EXIT, and everything else passes through. That is a failed
# read, not a missing key: starting a fresh accumulator would overwrite the
# stored totals with this turn alone.
SHIM_DIR=$(mktemp -d -t memoir-metrics-shim.XXXXXX)
REAL_MEMOIR=$(command -v memoir)
cat > "$SHIM_DIR/memoir" <<SHIM
#!/usr/bin/env bash
sub=""; skip=0
for a in "\$@"; do
  if [ "\$skip" = 1 ]; then skip=0; continue; fi
  case "\$a" in
    -s|--store|--branch) skip=1 ;;
    -*) ;;
    *) sub="\$a"; break ;;
  esac
done
if [ "\$sub" = get ]; then printf '%s' "\${MEMOIR_TEST_GET_OUTPUT:-}"; exit "\${MEMOIR_TEST_GET_EXIT:-0}"; fi
exec "$REAL_MEMOIR" "\$@"
SHIM
chmod +x "$SHIM_DIR/memoir"

# Run the hook once with a broken `get`, then check the totals are still 2
# (unchanged from test 2).
assert_totals_kept() {
  local description="$1" get_output="$2" get_exit="$3"
  TRANSCRIPT=$(mktemp -t memoir-metrics-transcript.XXXXXX.jsonl)
  fixture_transcript "$TRANSCRIPT"
  INPUT_JSON=$(printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT")
  echo "$INPUT_JSON" | PATH="$SHIM_DIR:$PATH" \
    MEMOIR_TEST_GET_OUTPUT="$get_output" MEMOIR_TEST_GET_EXIT="$get_exit" \
    bash "$PLUGIN_ROOT/hooks/stop.sh" >/dev/null 2>&1 || true
  RESULT=$(memoir --json -s "$STORE" get "$KEY" 2>/dev/null \
    | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); items=d.get("items") or [{}]; v=items[0].get("value") or {}; c=v.get("content"); print(c if isinstance(c,str) else "")')
  TURNS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["turns_count"])' 2>/dev/null || echo "none")
  assert "$description" "2" "$TURNS"
  rm -f "$TRANSCRIPT"
}

assert_totals_kept "truncated get output: saved totals are kept" '{"success": tr' 0
assert_totals_kept "get error result: saved totals are kept" \
  '{"success": false, "items": [], "error": "boom"}' 1
assert_totals_kept "empty get output: saved totals are kept" '' 1
assert_totals_kept "get output without items: saved totals are kept" '{}' 0
assert_totals_kept "get output with no item: saved totals are kept" \
  '{"success": true, "items": []}' 0

# --- Test 5: a branch that does not exist yet starts from empty history ---
NEW_BRANCH="metrics-new-branch"
TRANSCRIPT=$(mktemp -t memoir-metrics-transcript.XXXXXX.jsonl)
fixture_transcript "$TRANSCRIPT"
INPUT_JSON=$(printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT")
echo "$INPUT_JSON" | MEMOIR_BRANCH="$NEW_BRANCH" bash "$PLUGIN_ROOT/hooks/stop.sh" >/dev/null 2>&1 || true

RESULT=$(memoir --json -s "$STORE" get "$KEY" --branch "$NEW_BRANCH" 2>/dev/null \
  | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); items=d.get("items") or [{}]; v=items[0].get("value") or {}; c=v.get("content"); print(c if isinstance(c,str) else "")')
TURNS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["turns_count"])' 2>/dev/null || echo "none")
assert "missing branch: first write still happens" "1" "$TURNS"

rm -f "$TRANSCRIPT"

echo
echo "==========================="
echo "  PASS: $PASS"
echo "  FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '\nFailed:\n'
  for f in "${FAILURES[@]}"; do
    printf '  - %s\n' "$f"
  done
  exit 1
fi
