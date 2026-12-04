#!/usr/bin/env bash
# Stop hook: a `claude -p` call that can't authenticate (#201) is recorded
# instead of being treated as an empty extraction, and cleared again after
# the next call that works.
#
# A stub `claude` on PATH stands in for the CLI (no LLM, no network):
#   auth  → prints "Invalid API key · Fix external API key" on stdout, exit 1
#   exit  → prints nothing on stdout, an error naming a key on stderr, exit 2
#   ok    → prints one `<path>\t<fact>` line, exit 0
#   ok-mentions-key → a good fact whose text mentions "Invalid API key"
#
# Usage: bash plugins/claude-code/tests/test_stop_capture_failure.sh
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
export CLAUDE_PLUGIN_ROOT="$(cd "$TEST_DIR/.." && pwd)"

PROJ=$(mktemp -d -t memoir-cc-proj.XXXXXX)
STORE=$(mktemp -d -t memoir-cc-store.XXXXXX)
STUB_BIN=$(mktemp -d -t memoir-cc-stub.XXXXXX)
TMP_HOME=$(mktemp -d -t memoir-cc-home.XXXXXX)
TRANSCRIPT=$(mktemp -t memoir-cc-transcript.XXXXXX)
rm -rf "$STORE"

cleanup() { rm -rf "$PROJ" "$STORE" "$STUB_BIN" "$TMP_HOME" "$TRANSCRIPT"; }
trap cleanup EXIT

git init -q "$PROJ"
git -C "$PROJ" commit --allow-empty -q -m init
memoir new "$STORE" --taxonomy-builtin >/dev/null

cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
case "${STUB_MODE:-ok}" in
  auth) echo "Invalid API key · Fix external API key"; echo "key sk-ant-api03-SECRETSECRET rejected" >&2; exit 1 ;;
  exit) echo "network error using sk-ant-api03-SECRETSECRET" >&2; exit 2 ;;
  ok)   printf 'preferences.tools.git\tAlways rebase feature branches, never merge them\n' ;;
  ok-mentions-key) printf 'knowledge.technical.errors\tAn Invalid API key error means ANTHROPIC_API_KEY overrides /login\n' ;;
esac
STUB
chmod +x "$STUB_BIN/claude"

# common.sh puts $HOME/.local/bin first on PATH; an empty HOME keeps a real
# `claude` there from shadowing the stub.
export HOME="$TMP_HOME"
export PATH="$STUB_BIN:$PATH"
export MEMOIR_STORE="$STORE"
export MEMOIR_NO_METRICS=1
export MEMOIR_NO_CODE_SUMMARY=1
unset MEMOIR_NO_CAPTURE ANTHROPIC_API_KEY
cd "$PROJ"

python3 - "$TRANSCRIPT" <<'PY'
import json, sys
turns = [
  {"type": "user", "isMeta": False, "message": {"content": "From now on always use rebase, never merge."},
   "timestamp": "2026-05-02T08:00:00Z"},
  {"type": "assistant", "message": {"content": [{"type": "text", "text": "Got it: rebase, never merge."}]},
   "timestamp": "2026-05-02T08:00:01Z"},
  {"type": "assistant", "message": {"content": [{"type": "text", "text": "I'll use rebase from now on."}]},
   "timestamp": "2026-05-02T08:00:02Z"},
]
with open(sys.argv[1], "w") as f:
  for t in turns:
    f.write(json.dumps(t) + "\n")
PY

MARKER="$STORE/.git/plugin-capture-error"
LOG="$STORE/.git/plugin-capture-errors.log"

PASS=0
FAIL=0
declare -a FAILURES=()

assert() {
  local description="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf '  ✓ %s\n' "$description"
    PASS=$((PASS + 1))
  else
    printf '  ✗ %s\n    expected: %s\n    got:      %s\n' "$description" "$expected" "$actual"
    FAIL=$((FAIL + 1))
    FAILURES+=("$description")
  fi
}

run_stop() {
  printf '{"transcript_path":"%s","stop_hook_active":false}' "$TRANSCRIPT" \
    | STUB_MODE="$1" bash "$CLAUDE_PLUGIN_ROOT/hooks/stop.sh" >/dev/null 2>&1 || true
}

has_key() {
  memoir --json -s "$STORE" get "$1" 2>/dev/null \
    | python3 -c 'import json,sys; d=json.loads(sys.stdin.read() or "{}"); print("yes" if any(i.get("found") for i in d.get("items") or []) else "no")'
}

field() { cut -f"$1" "$MARKER" 2>/dev/null || true; }
exists() { [ -e "$1" ] && echo yes || echo no; }

echo "Case 1: claude -p auth failure is recorded, not captured"
run_stop auth
assert "marker set"                     "yes"          "$(exists "$MARKER")"
assert "marker names the call"          "stop_capture" "$(field 2)"
assert "marker reason"                  "auth error"   "$(field 3)"
assert "marker keeps the CLI's message" "Invalid API key · Fix external API key" "$(field 4)"
assert "one log line"                   "1"            "$(wc -l < "$LOG" | tr -d ' ')"
assert "no fact stored"                 "no"           "$(has_key preferences.tools.git)"
# The status line derives the store from the cwd ($HOME/.memoir/<slug>),
# not MEMOIR_STORE: point that path at the test store.
DERIVED=$(bash "$CLAUDE_PLUGIN_ROOT/scripts/derive-store-path.sh" "$PROJ")
mkdir -p "$(dirname "$DERIVED")" && ln -s "$STORE" "$DERIVED"
statusline() { printf '{"cwd":"%s"}' "$PROJ" | bash "$CLAUDE_PLUGIN_ROOT/scripts/statusline.sh" 2>/dev/null; }
assert "statusline says capture failing" "yes" "$(statusline | grep -q 'capture failing' && echo yes || echo no)"

echo "Case 2: SessionStart warning names ANTHROPIC_API_KEY, never its value"
WARN=$(ANTHROPIC_API_KEY=sk-ant-api03-SECRETSECRET bash -c \
  'source "$CLAUDE_PLUGIN_ROOT/hooks/common.sh" </dev/null; render_capture_failure_warning' 2>/dev/null || true)
assert "warning shown"             "yes" "$(printf '%s' "$WARN" | grep -q 'auto-capture is failing: claude -p auth error' && echo yes || echo no)"
assert "warning names the env var" "yes" "$(printf '%s' "$WARN" | grep -q 'ANTHROPIC_API_KEY is set' && echo yes || echo no)"
assert "warning hides the key"     "no"  "$(printf '%s' "$WARN" | grep -q 'SECRET' && echo yes || echo no)"
WARN=$(bash -c 'source "$CLAUDE_PLUGIN_ROOT/hooks/common.sh" </dev/null; render_capture_failure_warning' 2>/dev/null || true)
assert "without the env var: /login" "yes" "$(printf '%s' "$WARN" | grep -q 'Run /login' && echo yes || echo no)"

echo "Case 3: a non-zero exit is recorded, with key-shaped text masked"
run_stop exit
assert "marker reason"            "exit 2" "$(field 3)"
assert "stderr line kept"         "yes"    "$(field 4 | grep -q 'network error' && echo yes || echo no)"
assert "key masked in the marker" "no"     "$(grep -q SECRET "$MARKER" && echo yes || echo no)"
assert "key masked in the log"    "no"     "$(grep -q SECRET "$LOG" && echo yes || echo no)"
assert "two log lines"            "2"      "$(wc -l < "$LOG" | tr -d ' ')"

echo "Case 4: the next call that works clears the marker and captures"
run_stop ok
assert "marker cleared"  "no"  "$(exists "$MARKER")"
assert "statusline clear" "no" "$(statusline | grep -q 'capture failing' && echo yes || echo no)"
assert "fact stored"     "yes" "$(has_key preferences.tools.git)"
assert "log kept"        "2"   "$(wc -l < "$LOG" | tr -d ' ')"

echo "Case 5: a fact that mentions 'Invalid API key' is not an auth failure"
run_stop ok-mentions-key
assert "no marker"   "no"  "$(exists "$MARKER")"
assert "fact stored" "yes" "$(has_key knowledge.technical.errors)"

echo
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
