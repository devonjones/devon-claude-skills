#!/usr/bin/env bash
# pi-review.sh, run for real against a fake `gh` and a fake `docker`.
#
# The fake docker plays Pi in --mode json: for each model it prints the events
# stored in $T/pi/<model with / as _> and plays the review tools by writing
# $T/pi/<model>.report into the mounted /out (see `says` / `fails` below), so
# each case checks what the wrapper does with a given run - which model it ends
# on, what it reports, and which exit code the orchestrator sees.
#
# Usage: tests/test-pi-review.sh

set -euo pipefail
sedi() { sed -i.bak "$@" && rm -f "${@: -1}.bak"; }   # GNU and BSD sed differ on bare -i
export PR_REVIEW_LOOP_MODELS=/nonexistent   # no real ~/.config/pr-review-loop/models.json
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PI_REVIEW="$SCRIPT_DIR/../scripts/pi-review.sh"
export TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"   # the fakes see real paths, also where TMPDIR is a link
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
PASSED=0; FAILED=0
ok(){ PASSED=$((PASSED+1)); echo "  PASS: $1"; }
bad(){ FAILED=$((FAILED+1)); echo "  FAIL: $1"; }

# A repo with a base commit and one PR commit. The root config routes pi-agent
# down a chain, keeps claude-agent on Claude, and gives fallback-agent a chain
# that ends in claude.
REPO="$T/repo"; mkdir -p "$REPO/src"
G(){ git -C "$REPO" -c user.name=t -c user.email=t@t -c core.hooksPath=/dev/null "$@"; }
printf 'x = 0\n' > "$REPO/src/a.py"
G init -q; G add -A; G commit -q -m base
printf 'x = 1\n' > "$REPO/src/a.py"; printf 'y = 2\n' > "$REPO/src/b.py"
cat > "$REPO/AGENT-REVIEWERS.md" <<'MD'
# Configuration

```json
{"defaults_version_checked": "99.0.0",
 "disabled": ["code-reviewer", "silent-failure-hunter", "pr-test-analyzer",
              "comment-analyzer", "type-design-analyzer", "code-simplifier"],
 "pi": {"model": "deepseek/deepseek-chat",
        "agents": {"pi-agent": ["zai/glm-5.1", "google/gemini-2.5-flash"],
                   "fallback-agent": ["zai/glm-5.1", "claude"]}}}
```

# Agents

## pi-agent
Look for bugs.

## claude-agent
Look for bugs too.

## fallback-agent
Also bugs.
MD
G add -A; G commit -q -m pr
SHA="$(G rev-parse HEAD)"

mkdir -p "$T/bin" "$T/pi"
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\0' "$@" >> "$GH_LOG"; printf '\n' >> "$GH_LOG"
case "$*" in
  "repo view"*)                 echo "o/r" ;;
  "pr view"*headRefOid*)        # FAKE_HEAD_AFTER: the head moves after the first read (a push mid-run)
      if [[ -n "${FAKE_HEAD_AFTER:-}" && -e "$GH_LOG.headread" ]]; then echo "$FAKE_HEAD_AFTER"
      else : > "$GH_LOG.headread"; echo "$FAKE_HEAD"; fi ;;
  "pr view"*commits*)           echo "$FAKE_FIRST" ;;
  "pr diff"*)                   [[ -n "${FAKE_DIFF_FAIL:-}" ]] && exit 4; echo "diff --git a/src/a.py b/src/a.py" ;;
  "api graphql"*)               echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}' ;;
  *)                            echo '{}' ;;
esac
GH
cat > "$T/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
[[ "$1" == rm && -n "${FAKE_DOCKER_RM_FAIL:-}" ]] && exit 1
[[ "$1 $2" == "image inspect" && -n "${FAKE_NO_IMAGE:-}" ]] && exit 1
[[ "$1" == build ]] && echo build >> "$DOCKER_LOG.args"
[[ "$1" == run ]] || exit 0
printf '%s\n' "$*" >> "$DOCKER_LOG.args"
if [[ -n "${FAKE_LOCK_SCRATCH:-}" ]]; then   # leave the wrapper an unremovable scratch dir
    w="$(tr ' ' '\n' <<<"$*" | sed -n 's|:/work$||p')"; mkdir -p "$w/locked/x"; chmod 500 "$w/locked"; fi
while [[ $# -gt 0 && "$1" != --model ]]; do shift; done
m="${2//\//_}"; echo "$2" >> "$DOCKER_LOG"
# Hung (silent) or slow-but-working (trickling) runs, before anything is reported.
if [[ -n "${FAKE_PI_SILENT:-}" ]]; then sleep "$FAKE_PI_SILENT"; fi
if [[ -n "${FAKE_PI_TRICKLE:-}" ]]; then for i in $(seq "$FAKE_PI_TRICKLE"); do echo '{"type":"turn_start"}'; sleep 1; done; fi
out="$(tr ' ' '\n' < <(tail -n 1 "$DOCKER_LOG.args") | sed -n 's|:/out$||p')"
if [[ -f "$PI_DIR/$m.report" ]]; then   # the model called the tools
    jq -c '.findings[]' "$PI_DIR/$m.report" > "$out/findings.jsonl"
    jq -c '.reopens[]?' "$PI_DIR/$m.report" > "$out/reopens.jsonl"
    jq -e '.closed != false' "$PI_DIR/$m.report" >/dev/null && echo "x" > "$out/done"
fi
cat "$PI_DIR/$m" 2>/dev/null || { echo "no fake for $2" >&2; exit 1; }
DOCKER
# Z.ai quota API: answers $FAKE_ZAI_QUOTA, or fails like an unreachable API.
cat > "$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
cat > "$CURL_LOG.stdin"; printf '%s\n' "$*" > "$CURL_LOG"
[[ -n "${FAKE_ZAI_QUOTA:-}" ]] || exit 7
printf '%s' "$FAKE_ZAI_QUOTA"
CURL
# Qwen Token Plan CLI: answers $FAKE_BL, or a lapsed console login.
cat > "$T/bin/bl" <<'BL'
#!/usr/bin/env bash
[[ -n "${FAKE_BL:-}" ]] || { printf '{"error": {"code": 3, "message": "Console session is not logged in or has expired."}}'; exit 1; }
printf '%s' "$FAKE_BL"
BL
chmod +x "$T/bin/gh" "$T/bin/docker" "$T/bin/curl" "$T/bin/bl"

# says <model> <report json>: Pi ran and reported that through the tools.
# A non-JSON second argument means it answered in prose and never reported.
says(){ rm -f "$T/pi/${1//\//_}.report"
  jq -e . <<<"$2" >/dev/null 2>&1 && printf '%s\n' "$2" > "$T/pi/${1//\//_}.report"
  jq -nc --arg t "$2" '{type: "agent_end", messages: [
    {role: "assistant", stopReason: "toolUse", usage: {input: 100, output: 10, cacheRead: 900, cacheWrite: 0}, content: []},
    {role: "assistant", stopReason: "stop", usage: {input: 50, output: 20, cacheRead: 1000, cacheWrite: 0},
     content: [{type: "text", text: $t}]}]}' > "$T/pi/${1//\//_}"; }
# fails <model> <error>: the provider refused (Pi still exits 0).
fails(){ rm -f "$T/pi/${1//\//_}.report"; jq -nc --arg e "$2" '{type: "agent_end", messages: [
    {role: "assistant", stopReason: "error", errorMessage: $e, usage: {input: 0, output: 0}, content: []}]}' \
    > "$T/pi/${1//\//_}"; }
fence='```'
report(){ printf '%s' "$1"; }
EMPTY='{"findings": [], "reopens": []}'

# run <agent> [extra args...] -> OUT, RC; logs: $T/gh.log, $T/docker.log
run(){ : > "$T/gh.log"; rm -f "$T/gh.log.headread"; : > "$T/docker.log"; : > "$T/docker.log.args"; set +e
  OUT=$(cd "$REPO" && PATH="$T/bin:$PATH" GH_LOG="$T/gh.log" DOCKER_LOG="$T/docker.log" PI_DIR="$T/pi" \
        FAKE_HEAD="${FAKE_HEAD:-$SHA}" FAKE_FIRST="$SHA" \
        PR_REVIEW_LOOP_TEST_CHANGED_FILES=$'src/a.py\nsrc/b.py' \
        PI_REVIEW_CACHE_DIR="$T/cache" DREAM_HOME="$T/dream" PI_CODING_AGENT_DIR="${PI_CODING_AGENT_DIR:-$T/no-pi}" \
        FAKE_HEAD_AFTER="${FAKE_HEAD_AFTER:-}" FAKE_DIFF_FAIL="${FAKE_DIFF_FAIL:-}" \
        FAKE_LOCK_SCRATCH="${FAKE_LOCK_SCRATCH:-}" FAKE_DOCKER_RM_FAIL="${FAKE_DOCKER_RM_FAIL:-}" \
        FAKE_PI_SILENT="${FAKE_PI_SILENT:-}" FAKE_PI_TRICKLE="${FAKE_PI_TRICKLE:-}" \
        PI_REVIEW_IDLE_TIMEOUT="${PI_REVIEW_IDLE_TIMEOUT:-600}" PI_REVIEW_SANDBOX="${PI_REVIEW_SANDBOX:-docker}" \
        PRIOR_SEEN="${PRIOR_SEEN:-/dev/null}" CLAUDE_LOG="${CLAUDE_LOG:-/dev/null}" FAKE_CLAUDE_NOREPORT="${FAKE_CLAUDE_NOREPORT:-}" FAKE_CLAUDE_LIMIT="${FAKE_CLAUDE_LIMIT:-}" FAKE_CLAUDE_ERR="${FAKE_CLAUDE_ERR:-}" \
        PR_REVIEW_LOOP_MODELS="${PR_REVIEW_LOOP_MODELS:-$T/no-models}" \
        CURL_LOG="$T/curl.log" FAKE_ZAI_QUOTA="${FAKE_ZAI_QUOTA:-}" FAKE_BL="${FAKE_BL:-}" QWEN_TOKEN_PLAN_API_KEY=k \
        ZAI_API_KEY="${TEST_ZAI_KEY-k}" GEMINI_API_KEY="${TEST_GEMINI_KEY-k}" DEEPSEEK_API_KEY=k \
        bash "$PI_REVIEW" 42 "$1" "$SHA" "${@:2}" 2>"$T/err"); RC=$?; set -e; }
ran(){ paste -sd' ' "$T/docker.log"; }
posts(){ tr '\0' ' ' < "$T/gh.log" | grep -c -- '--method POST' || true; }

echo "=== a valid report comes back as JSON; out-of-scope findings are split off ==="
rm -rf "$T/cache"
says zai/glm-5.1 "$(report '{"findings": [
  {"severity": "P2", "file": "src/a.py", "line": 1, "title": "x is wrong", "body": "judgement: rename"},
  {"severity": "P1", "file": "elsewhere.py", "line": 3, "title": "not mine", "body": "b"}], "reopens": []}')"
run pi-agent
[[ "$RC" -eq 0 ]] && ok "exit 0" || bad "rc=$RC: $(cat "$T/err")"
jq -e '.model == "zai/glm-5.1" and .tried == ["zai/glm-5.1"]' <<<"$OUT" >/dev/null && ok "names the model that ran" || bad "model: $OUT"
jq -e '.report.findings == [{"severity":"P2","file":"src/a.py","line":1,"title":"x is wrong","body":"judgement: rename"}]' <<<"$OUT" >/dev/null \
    && ok "in-scope finding in report" || bad "report: $OUT"
jq -e '.dropped | length == 1 and .[0].file == "elsewhere.py"' <<<"$OUT" >/dev/null && ok "out-of-scope finding dropped" || bad "dropped: $OUT"
jq -e '.usage == {"input":150,"output":30,"cacheRead":1900,"cacheWrite":0,"usd":0}' <<<"$OUT" >/dev/null \
    && ok "usage summed over every turn" || bad "usage: $(jq -c .usage <<<"$OUT")"
[[ "$(posts)" -eq 0 ]] && ok "posts nothing (the Haiku recorder records)" || bad "posts=$(posts)"
jq -e 'select(.kind == "reviewer-fired" and .reviewer == "pi-agent" and .status == "reported" and .model == "zai/glm-5.1")' \
    "$T/dream/markers/pr-review-loop.jsonl" >/dev/null && ok "firing marker names the model" || bad "no firing marker"

echo "=== an empty report is still a report ==="
says zai/glm-5.1 "$(report "$EMPTY")"
run pi-agent
[[ "$RC" -eq 0 ]] && jq -e '.report.findings == []' <<<"$OUT" >/dev/null && ok "exit 0, no findings" || bad "rc=$RC"

echo "=== a model that never closed its report is a strike, not a fallback ==="
says zai/glm-5.1 "Looks good to me!"; says google/gemini-2.5-flash "$(report "$EMPTY")"
run pi-agent
[[ "$RC" -eq 3 ]] && ok "no tool report -> exit 3" || bad "rc=$RC"
[[ "$(ran)" == "zai/glm-5.1" ]] && ok "did not move on to the next model" || bad "ran: $(ran)"
says zai/glm-5.1 '{"closed": false, "findings": [{"severity": "P2", "file": "src/a.py", "line": 1, "title": "t", "body": "b"}]}'
run pi-agent
[[ "$RC" -eq 3 ]] && ok "findings recorded but finish_review never called -> exit 3" || bad "rc=$RC out=$OUT"
grep -q 'review-tools.ts' "$T/docker.log.args" && grep -q -- '--no-extensions -e /opt/pi-ext/review-tools.ts' "$T/docker.log.args" \
    && ok "only the review tools extension is loaded" || bad "args: $(cat "$T/docker.log.args")"

echo "=== a provider failure moves down the chain ==="
fails zai/glm-5.1 "401 token expired or incorrect"; says google/gemini-2.5-flash "$(report "$EMPTY")"
run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "zai/glm-5.1 google/gemini-2.5-flash" ]] && ok "fell through to gemini" || bad "rc=$RC ran=$(ran)"
jq -e '.model == "google/gemini-2.5-flash" and .tried == ["zai/glm-5.1:provider-error", "google/gemini-2.5-flash"]' <<<"$OUT" >/dev/null \
    && ok "tried records both" || bad "tried: $(jq -c .tried <<<"$OUT")"
[[ ! -e "$T/cache/exhausted/zai" ]] && ok "an auth error does not mark the provider exhausted" || bad "zai marked exhausted"
fails zai/glm-5.1 "context length exceeded: 210000 > 200000 tokens"
run pi-agent
[[ ! -e "$T/cache/exhausted/zai" ]] && ok "a context-length error does not mark the provider exhausted" || bad "zai marked exhausted"

echo "=== exhausted quota is remembered across runs ==="
fails zai/glm-5.1 "429 You have exceeded your monthly quota"
run pi-agent
[[ "$RC" -eq 0 && -e "$T/cache/exhausted/zai" ]] && ok "quota error marks zai exhausted" || bad "rc=$RC"
says zai/glm-5.1 "$(report "$EMPTY")"
run pi-agent
[[ "$(ran)" == "google/gemini-2.5-flash" ]] && ok "next run skips zai without calling it" || bad "ran: $(ran)"
perl -e 'utime(time - 7200, time - 7200, $ARGV[0])' "$T/cache/exhausted/zai"   # touch -d is GNU-only
run pi-agent
[[ "$(ran)" == "zai/glm-5.1" ]] && ok "after the TTL zai is tried again" || bad "ran: $(ran)"
rm -rf "$T/cache"

echo "=== plan pacing ==="
week(){ jq -nc --argjson p "$1" --argjson d "$2" '{data: {limits: [
    {unit: 3, number: 5, percentage: 0},
    {unit: 6, number: 1, percentage: $p, nextResetTime: ((now + $d * 86400) * 1000 | floor)}]}}'; }
# chain <json list>: pi-agent's chain, edited in place so later seds still match.
chain(){ local c; c="$(jq -c . <<<"$1" | sed 's/,/, /g')"; (cd "$REPO" && sedi "s|\"pi-agent\": \[[^]]*\]|\"pi-agent\": ${c}|" AGENT-REVIEWERS.md); rm -rf "$T/cache/quota"; }
says zai/glm-5.1 "$(report "$EMPTY")"; says google/gemini-2.5-flash "$(report "$EMPTY")"
FAKE_ZAI_QUOTA="$(week 95 3)" run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "google/gemini-2.5-flash" ]] && ok "95% used with 3 days left: zai goes behind gemini" || bad "rc=$RC ran=$(ran) out=$OUT"
grep -q 'Bearer k' "$T/curl.log.stdin" && ! grep -q 'Bearer' "$T/curl.log" \
    && ok "the key reaches curl on stdin, not argv" || bad "curl argv: $(cat "$T/curl.log")"
FAKE_ZAI_QUOTA="$(week 0 3)" run pi-agent
[[ "$(ran)" == "google/gemini-2.5-flash" ]] && ok "the reading is cached, not re-fetched each run" || bad "ran: $(ran)"
fails google/gemini-2.5-flash "429 rate limit"; rm -rf "$T/cache/quota"
FAKE_ZAI_QUOTA="$(week 120 3)" run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "google/gemini-2.5-flash zai/glm-5.1" ]] \
    && ok "a plan past its limit is not skipped: it runs (as overage) when the models ahead fail" || bad "rc=$RC ran=$(ran)"
says google/gemini-2.5-flash "$(report "$EMPTY")"; rm -rf "$T/cache"
chain '["google/gemini-2.5-flash", "zai/glm-5.1"]'
FAKE_ZAI_QUOTA="$(week 20 1)" run pi-agent
[[ "$(ran)" == "zai/glm-5.1" ]] && ok "80% left with 1 day to reset: zai goes first" || bad "ran: $(ran)"
grep -q 'Plan pacing reordered the chain: zai/glm-5.1 google/gemini-2.5-flash' "$T/err" && ok "a reorder is logged" || bad "err: $(cat "$T/err")"
chain '["google/gemini-2.5-flash", "zai/glm-5.1"]'
FAKE_ZAI_QUOTA="$(week 0 0.01)" run pi-agent
[[ "$(ran)" == "zai/glm-5.1" ]] && ok "unused quota resetting within the hour goes first" || bad "ran: $(ran)"
chain '["google/gemini-2.5-flash", "zai/glm-5.1"]'
run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "google/gemini-2.5-flash" ]] && ok "no quota reading: configured order" || bad "rc=$RC ran=$(ran)"
grep -q 'no zai quota reading' "$T/err" && ok "no quota reading: says so" || bad "no warning: $(cat "$T/err")"
chain '["zai/glm-5.1", "google/gemini-2.5-flash"]'
run pi-agent
[[ "$(ran)" == "zai/glm-5.1" ]] && ok "equal slack keeps the configured order, not alphabetical" || bad "ran: $(ran)"
chain '["zai/glm-5.1", "claude", "google/gemini-2.5-flash"]'
FAKE_ZAI_QUOTA="$(week 95 3)" run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "zai/glm-5.1" ]] && ok "the chain is paced only up to claude: gemini after it never moves ahead" || bad "rc=$RC ran=$(ran)"
echo "=== Qwen Token Plan pacing ==="
says qwen-token-plan/qwen3.8-max "$(report "$EMPTY")"
month(){ jq -nc --argjson u "$1" --argjson d "$2" '{data: {per1MonthPercentage: $u, per1MonthResetTime: ((now + $d * 86400) * 1000 | floor)}}'; }
chain '["google/gemini-2.5-flash", "qwen-token-plan/qwen3.8-max"]'
FAKE_BL="$(month 0.2 5)" run pi-agent
[[ "$(ran)" == "qwen-token-plan/qwen3.8-max" ]] && ok "qwen 20% used with 5 of 30 days left: qwen goes first" || bad "ran: $(ran) err: $(cat "$T/err")"
chain '["qwen-token-plan/qwen3.8-max", "google/gemini-2.5-flash"]'
FAKE_BL="$(month 0.9 25)" run pi-agent
[[ "$(ran)" == "google/gemini-2.5-flash" ]] && ok "qwen 90% used with 25 days left: qwen goes back" || bad "ran: $(ran)"
chain '["google/gemini-2.5-flash", "qwen-token-plan/qwen3.8-max"]'
FAKE_BL="$(jq -nc '{data: {per1MonthPercentage: 0.1, per1MonthResetTime: (now + 5 * 86400 | floor)}}')" run pi-agent
[[ "$(ran)" == "google/gemini-2.5-flash" ]] && grep -q 'implausible qwen-token-plan quota reading' "$T/err" \
    && ok "a reset time in seconds, not ms, is ignored with a warning" || bad "ran: $(ran) err: $(cat "$T/err")"
chain '["qwen-token-plan/qwen3.8-max", "google/gemini-2.5-flash"]'
FAKE_BL="$(month 50 25)" run pi-agent
[[ "$(ran)" == "qwen-token-plan/qwen3.8-max" ]] && grep -q 'implausible qwen-token-plan quota reading' "$T/err" \
    && ok "a percent where a ratio belongs is ignored with a warning" || bad "ran: $(ran) err: $(cat "$T/err")"
chain '["google/gemini-2.5-flash", "qwen-token-plan/qwen3.8-max"]'
NOBL="$(tr ':' '\n' <<<"$PATH" | while read -r d; do [[ -x "$d/bl" ]] || echo "$d"; done | paste -sd: -)"
mv -f "$T/bin/bl" "$T/bin/bl.off"
PATH="$NOBL" run pi-agent
mv -f "$T/bin/bl.off" "$T/bin/bl"
[[ "$(ran)" == "google/gemini-2.5-flash" ]] && grep -q 'npm install -g bailian-cli' "$T/err" \
    && ok "bl missing: configured order, and says how to install it" || bad "ran: $(ran) err: $(cat "$T/err")"
chain '["google/gemini-2.5-flash", "qwen-token-plan/qwen3.8-max"]'
run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "google/gemini-2.5-flash" ]] && grep -q 'bl auth login --console' "$T/err" \
    && ok "lapsed bl login: configured order, and says how to log in" || bad "rc=$RC ran=$(ran) err: $(cat "$T/err")"
chain '["zai/glm-5.1", "google/gemini-2.5-flash"]'
rm -rf "$T/cache"

echo "=== chain endings ==="
fails zai/glm-5.1 "503 unavailable"
run fallback-agent
[[ "$RC" -eq 5 ]] && jq -e '. == {"fallback": "claude", "model": ""}' <<<"$OUT" >/dev/null \
    && ok "chain reaching claude -> exit 5, agent's own model" || bad "rc=$RC out=$OUT"
fails google/gemini-2.5-flash "401 bad key"
run pi-agent
[[ "$RC" -eq 6 ]] && ok "every provider failed -> exit 6" || bad "rc=$RC"
says google/gemini-2.5-flash "$(report "$EMPTY")"
TEST_ZAI_KEY= run pi-agent
[[ "$RC" -eq 0 && "$(ran)" == "google/gemini-2.5-flash" ]] && jq -e '.tried[0] == "zai/glm-5.1:no-key"' <<<"$OUT" >/dev/null \
    && ok "a missing key skips that model" || bad "rc=$RC ran=$(ran)"

echo "=== the host Pi config is the one source of models ==="
says zai/glm-5.1 "$(report "$EMPTY")"
run pi-agent
grep -q 'models.json' "$T/docker.log.args" && bad "mounted a models.json with no host config" || ok "no host config -> the image's own models.json"
mkdir -p "$T/pi-home" && echo '{"providers": {}}' > "$T/pi-home/models.json" && echo '{}' > "$T/pi-home/auth.json"
PI_CODING_AGENT_DIR="$T/pi-home" run pi-agent
grep -q -- "-v $T/pi-home/models.json:/opt/pi-agent/models.json:ro" "$T/docker.log.args" \
    && ok "host models.json mounted read-only" || bad "args: $(cat "$T/docker.log.args")"
grep -q 'auth.json' "$T/docker.log.args" && bad "auth.json mounted" || ok "auth.json never mounted"
echo '{"providers": {"zai-payg": {"apiKey": "ZAI_API_KEY", "models": [{"id": "glm-5.1"}]}}}' > "$T/pi-home/models.json"
says zai-payg/glm-5.1 "$(report "$EMPTY")"
PI_CODING_AGENT_DIR="$T/pi-home" run pi-agent --model zai-payg/glm-5.1
[[ "$RC" -eq 0 ]] && grep -q -- '-e ZAI_API_KEY ' "$T/docker.log.args" \
    && ok "custom provider's key variable comes from models.json" || bad "rc=$RC args: $(cat "$T/docker.log.args")"

echo "=== the watchdog stops a hung run, not a slow one ==="
says zai/glm-5.1 "$(report "$EMPTY")"
PI_REVIEW_IDLE_TIMEOUT=2 FAKE_PI_SILENT=8 run pi-agent --model zai/glm-5.1
[[ "$RC" -eq 3 ]] && grep -q 'no output for' "$T/err" && ok "silent past the idle limit -> stopped, exit 3" || bad "rc=$RC err=$(grep -i stop "$T/err")"
PI_REVIEW_IDLE_TIMEOUT=2 FAKE_PI_TRICKLE=5 run pi-agent --model zai/glm-5.1
[[ "$RC" -eq 0 ]] && ! grep -q 'Stopping' "$T/err" && ok "still writing after 5s with a 2s idle limit -> left alone" || bad "rc=$RC err=$(grep -i stop "$T/err")"
ls "$T/cache/runs/"*-pi-agent-*-zai_glm-5.1.jsonl >/dev/null 2>&1 && ok "run log kept in cache/runs" || bad "no run log"

echo "=== host mode: no container, a stripped environment ==="
cat > "$T/bin/pi" <<'PI'
#!/usr/bin/env bash
compgen -e | sort > "$HOST_ENV_SEEN.tmp"; mv -f "$HOST_ENV_SEEN.tmp" "$HOST_ENV_SEEN"; printf '%s\n' "$*" > "$HOST_ARGS_SEEN"
mkdir -p "$PI_REVIEW_OUT"; : > "$PI_REVIEW_OUT/findings.jsonl"; echo x > "$PI_REVIEW_OUT/done"
echo '{"type":"agent_end","messages":[{"role":"assistant","stopReason":"stop","usage":{},"content":[{"type":"text","text":"done"}]}]}'
PI
chmod +x "$T/bin/pi"
# The env-scrubbing subshell drops HOST_ENV_SEEN too, so bake the paths into the fake.
sedi "s|\$HOST_ENV_SEEN|$T/host-env|g; s|\$HOST_ARGS_SEEN|$T/host-args|g" "$T/bin/pi"
SECRET_SHOULD_NOT_PASS=x PI_REVIEW_SANDBOX=host run pi-agent --model zai/glm-5.1
[[ "$RC" -eq 0 && ! -s "$T/docker.log" ]] && ok "host mode runs pi directly, no docker" || bad "rc=$RC err=$(tail -2 "$T/err")"
grep -qx 'ZAI_API_KEY' "$T/host-env" && grep -qx 'PI_REVIEW_OUT' "$T/host-env" && ! grep -q -e SECRET_SHOULD_NOT_PASS -e GEMINI_API_KEY -e GH_LOG "$T/host-env" \
    && ok "only the model key and pi's own variables reach pi" || bad "env: $(paste -sd' ' "$T/host-env")"
grep -q -- '--no-extensions -e .*review-tools.ts' "$T/host-args" && ok "review tools extension loaded" || bad "args: $(cat "$T/host-args")"

echo "=== a moved head stops before Pi runs ==="
FAKE_HEAD=0000000000000000000000000000000000000000 run pi-agent
[[ "$RC" -eq 2 && ! -s "$T/docker.log" ]] && ok "exit 2 before docker run" || bad "rc=$RC ran=$(ran)"

echo "=== the head moves while Pi runs: exit 2 ==="
says zai/glm-5.1 "$(report "$EMPTY")"
FAKE_HEAD_AFTER=1111111111111111111111111111111111111111 run pi-agent
[[ "$RC" -eq 2 ]] && grep -q 'moved' "$T/err" && ok "post-run head check: exit 2" || bad "rc=$RC err=$(tail -1 "$T/err")"

echo "=== a failed setup step is exit 1, not its own code ==="
FAKE_DIFF_FAIL=1 run pi-agent
[[ "$RC" -eq 1 ]] && ok "gh pr diff exiting 4 -> exit 1" || bad "rc=$RC"

echo "=== cleanup cannot change the outcome ==="
: > "$T/dream/markers/pr-review-loop.jsonl"
FAKE_LOCK_SCRATCH=1 run pi-agent
[[ "$RC" -eq 0 ]] && grep -q 'could not remove' "$T/err" \
    && ok "unremovable scratch dir: still exit 0, with a warning" || bad "rc=$RC err=$(tail -2 "$T/err")"
jq -e 'select(.status == "reported")' "$T/dream/markers/pr-review-loop.jsonl" >/dev/null \
    && ok "firing marker still written" || bad "marker: $(cat "$T/dream/markers/pr-review-loop.jsonl")"
find "$T" -type d -name locked -exec chmod 700 {} + 2>/dev/null || true
: > "$T/dream/markers/pr-review-loop.jsonl"
FAKE_DOCKER_RM_FAIL=1 run pi-agent
[[ "$RC" -eq 0 ]] && jq -e 'select(.status == "reported")' "$T/dream/markers/pr-review-loop.jsonl" >/dev/null \
    && ok "a failing docker rm in cleanup: still exit 0, marker written" || bad "rc=$RC marker=$(cat "$T/dream/markers/pr-review-loop.jsonl")"

echo "=== a truncated last event is not a setup failure ==="
rm -rf "$T/cache/exhausted" "$T/cache/quota"
says zai/glm-5.1 "$(report "$EMPTY")"; printf '{"type":"message_upd' >> "$T/pi/zai_glm-5.1"
run pi-agent --model zai/glm-5.1
[[ "$RC" -eq 0 ]] && ok "a closed report is still read past a truncated last line" || bad "rc=$RC err=$(tail -2 "$T/err")"
says zai/glm-5.1 "no report, just prose"; printf '{"type":"message_upd' >> "$T/pi/zai_glm-5.1"
run pi-agent --model zai/glm-5.1
[[ "$RC" -eq 3 ]] && ok "no report plus a truncated line -> exit 3, not 1" || bad "rc=$RC err=$(tail -2 "$T/err")"

echo "=== which provider errors mark quota exhausted ==="
for e in "429 Too Many Requests" "rate limit reached for requests" "Insufficient balance" "billing hard limit reached" "out of credits"; do
    rm -rf "$T/cache/exhausted"; fails zai/glm-5.1 "$e"; run pi-agent --model zai/glm-5.1
    [[ -e "$T/cache/exhausted/zai" ]] && ok "marks exhausted: $e" || bad "not marked: $e"
done
rm -rf "$T/cache/exhausted"; fails zai/glm-5.1 "400 bad request: invalid tool schema"; run pi-agent --model zai/glm-5.1
[[ ! -e "$T/cache/exhausted/zai" ]] && ok "a bad request does not" || bad "bad request marked exhausted"
rm -rf "$T/cache/exhausted"

echo "=== --replay reviews a historical commit with the given model ==="
says zai/glm-5.1 "$(report "$EMPTY")"
: > "$T/dream/markers/pr-review-loop.jsonl"
FAKE_HEAD=0000000000000000000000000000000000000000 run claude-agent --replay --model zai/glm-5.1
[[ "$RC" -eq 0 ]] && ok "replay ignores the PR head and the agent's engine" || bad "rc=$RC: $(cat "$T/err")"
tr '\0' ' ' < "$T/gh.log" | grep -q 'graphql' && bad "replay fetched prior comments" || ok "replay skips prior comments"
[[ ! -s "$T/dream/markers/pr-review-loop.jsonl" ]] && ok "replay writes no firing marker" || bad "replay wrote a marker"
run claude-agent --replay
[[ "$RC" -eq 1 ]] && ok "--replay without --model -> exit 1" || bad "rc=$RC"
printf '=== Thread (ID: 7) ===\nearlier finding\n' > "$T/prior.txt"
cat > "$T/bin/docker-spy" <<'SPY'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in *:/review:ro) cp -f "${a%%:*}/prior-comments.txt" "$PRIOR_SEEN" ;; esac; done
exec "$(dirname "$0")/docker-real" "$@"
SPY
mv -f "$T/bin/docker" "$T/bin/docker-real"; mv -f "$T/bin/docker-spy" "$T/bin/docker"; chmod +x "$T/bin/docker"
PRIOR_SEEN="$T/prior-seen" run claude-agent --replay --model zai/glm-5.1 --prior "$T/prior.txt"
export -n PRIOR_SEEN 2>/dev/null || true
[[ "$RC" -eq 0 ]] && grep -q 'earlier finding' "$T/prior-seen" 2>/dev/null \
    && ok "--prior reaches the reviewer as its prior comments" || bad "rc=$RC seen=$(cat "$T/prior-seen" 2>/dev/null)"
mv -f "$T/bin/docker-real" "$T/bin/docker"
run claude-agent --prior "$T/prior.txt"
[[ "$RC" -eq 1 ]] && ok "--prior without --replay -> exit 1" || bad "rc=$RC"

echo "=== --replay with a claude entry runs headless Claude Code on the subscription ==="
cat > "$T/bin/claude" <<'CL'
#!/usr/bin/env bash
{ echo "key=${ANTHROPIC_API_KEY-unset}"; printf '%s\n' "$*"; } > "$CLAUDE_LOG"
[[ -n "${FAKE_CLAUDE_NOREPORT:-}" ]] && { echo '{"result": "looks fine", "usage": {}}'; exit 0; }
[[ -n "${FAKE_CLAUDE_LIMIT:-}" ]] && { echo '{"is_error": true, "api_error_status": 429, "result": "Claude usage limit reached"}'; exit 1; }
[[ -n "${FAKE_CLAUDE_ERR:-}" ]] && { printf '%s\n' "$FAKE_CLAUDE_ERR"; exit 1; }
echo '{"structured_output": {"findings": [{"severity": "P2", "file": "src/a.py", "line": 1, "title": "t", "body": "b"}], "reopens": []},
       "usage": {"input_tokens": 10, "output_tokens": 5, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 0},
       "total_cost_usd": 0.03}'
CL
chmod +x "$T/bin/claude"
ANTHROPIC_API_KEY=sk-should-not-be-used CLAUDE_LOG="$T/claude.log" run claude-agent --replay --model claude:haiku
[[ "$RC" -eq 0 ]] && jq -e '.model == "claude:haiku" and .usage.billing == "subscription" and (.report.findings | length) == 1' <<<"$OUT" >/dev/null \
    && ok "claude:haiku replay reports through structured output" || bad "rc=$RC out=$OUT err=$(tail -3 "$T/err")"
grep -q '^key=unset$' "$T/claude.log" && ok "ANTHROPIC_API_KEY unset: billed to the subscription" || bad "claude saw: $(head -1 "$T/claude.log")"
grep -q -- '--model haiku' "$T/claude.log" && grep -q 'Bash(gh \*)' "$T/claude.log" \
    && ok "right model, gh blocked" || bad "args: $(tail -1 "$T/claude.log")"
[[ ! -s "$T/docker.log" ]] && ok "no docker for a claude replay" || bad "docker ran: $(ran)"
CLAUDE_LOG="$T/claude.log" FAKE_CLAUDE_NOREPORT=1 run claude-agent --replay --model claude
[[ "$RC" -eq 3 ]] && ok "no structured report -> exit 3" || bad "rc=$RC"
grep -q -- '--model sonnet' "$T/claude.log" && ok "bare claude falls back to sonnet for an agent with no model" || bad "args: $(tail -1 "$T/claude.log")"
CLAUDE_LOG="$T/claude.log" FAKE_CLAUDE_LIMIT=1 run claude-agent --replay --model claude:sonnet
[[ "$RC" -eq 6 ]] && grep -q 'usage limit' "$T/err" && ok "a usage limit is a provider failure (exit 6), not a strike" || bad "rc=$RC"
# expected exit | error envelope: 6 = provider failure, 3 = a strike against the reviewer
while IFS='|' read -r want env; do
    CLAUDE_LOG="$T/claude.log" FAKE_CLAUDE_ERR="$env" run claude-agent --replay --model claude:sonnet
    [[ "$RC" -eq "$want" ]] && ok "exit $want: $env" || bad "rc=$RC, want $want: $env"
done <<'ENVS'
6|{"is_error": true, "result": "You have hit your limit - resets 5pm"}
6|{"is_error": true, "result": "Weekly limit reached"}
6|{"is_error": true, "result": "Invalid API key - please run /login"}
6|{"is_error": true, "api_error_status": 503, "result": "x"}
6|{"is_error": true, "api_error_status": 429, "result": "x"}
6|{"is_error": true, "api_error_status": 401, "result": "x"}
6|{"is_error": true, "api_error_status": 403, "result": "x"}
6|{"is_error": true, "result": "5-hour limit reached - resets 3pm"}
3|{"is_error": true, "result": "context limit exceeded"}
3|{"is_error": true, "result": "max turns limit reached; no credit given for partial output"}
3|{"is_error": true, "result": "schema error at line 523; tokens: 500"}
ENVS

echo "=== setup refusals ==="
run claude-agent
[[ "$RC" -eq 1 ]] && ok "agent not on the pi engine -> exit 1" || bad "rc=$RC"

echo "=== # Configuration .pi parsing and routing ==="
PARSE="$SCRIPT_DIR/../scripts/_parse_configuration.sh"
cfg(){ printf '# Configuration\n\n```json\n%s\n```\n' "$1" > "$T/cfg.md"; bash "$PARSE" "$T/cfg.md" >/dev/null 2>&1; }
cfg '{"pi": {"all": true}}' && bad "all:true with no model accepted" || ok "all:true with no model rejected"
cfg '{"pi": {"agents": {"x": 5}}}' && bad "numeric agent value accepted" || ok "numeric agent value rejected"
cfg '{"pi": {"agents": {"x": []}}}' && bad "empty chain accepted" || ok "empty chain rejected"
cfg '{"pi": {"agents": {"x": ["zai/glm-5.1", ""]}}}' && bad "empty chain entry accepted" || ok "empty chain entry rejected"
cfg '{"pi": {"agents": {"x": ["zai/glm-5.1", "claude"]}}}' && ok "chain accepted" || bad "chain rejected"
cfg '{"pi": {"all": true, "model": ["zai/glm-5.1", "claude"]}}' && ok "default model may be a chain" || bad "default chain rejected"
cfg '{"pi": {"agents": {"x": ["zai/glm-5.1", "claude:haiku"]}}}' && ok "claude:haiku accepted" || bad "claude:haiku rejected"
cfg '{"pi": {"agents": {"x": "claude:gpt"}}}' && bad "claude:gpt accepted" || ok "claude:<unknown> rejected"
cfg '{"pi": {"agents": {"x": "qwen3.8-max"}}}' && bad "model with no provider accepted" || ok "model with no provider rejected"
cfg '{"pi": {"agents": {"x": ["zai/glm-5.1", "qwen3.8-max"]}}}' && bad "chain entry with no provider accepted" || ok "chain entry with no provider rejected"
cfg '{"pi": {"agents": {"x": "/x/"}}}' && bad "/x/ accepted" || ok "/x/ rejected"
cfg '{"pi": {"model": "nope"}}' && bad ".model with no provider accepted" || ok ".model with no provider rejected"
# Each guard must reject with its own message, not by tripping a later jq error.
cfgerr(){ printf '# Configuration\n\n```json\n%s\n```\n' "$1" > "$T/cfg.md"; bash "$PARSE" "$T/cfg.md" 2>&1 >/dev/null; }
[[ "$(cfgerr '{"pi": 5}')" == *"must be an object (got number)"* ]] && ok "non-object pi rejected by its guard" || bad "msg: $(cfgerr '{"pi": 5}')"
[[ "$(cfgerr '{"pi": {"all": "yes", "model": "a/b"}}')" == *".all must be a boolean"* ]] && ok "non-boolean .all rejected by its guard" || bad "msg: $(cfgerr '{"pi": {"all": "yes"}}')"
[[ "$(cfgerr '{"pi": {"agents": ["a/b"]}}')" == *".agents must be an object"* ]] && ok "non-object .agents rejected by its guard" || bad "msg: $(cfgerr '{"pi": {"agents": ["a/b"]}}')"
ROUTE="$(cd "$REPO" && sedi 's/"agents": {"pi-agent"/"all": true, "agents": {"claude-agent": false, "pi-agent"/' AGENT-REVIEWERS.md \
    && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -c '[.agents[] | {name, engine, pi_models}] | sort_by(.name)')"
[[ "$ROUTE" == '[{"name":"claude-agent","engine":"claude","pi_models":null},{"name":"fallback-agent","engine":"pi","pi_models":["zai/glm-5.1","claude"]},{"name":"pi-agent","engine":"pi","pi_models":["zai/glm-5.1","google/gemini-2.5-flash"]}]' ]] \
    && ok "chains pass through; an explicit false keeps an agent on claude" || bad "routing: $ROUTE"
ROUTE="$(cd "$REPO" && sedi 's/"fallback-agent": \["zai\/glm-5.1", "claude"\]/"fallback-agent": ["claude", "zai\/glm-5.1"]/' AGENT-REVIEWERS.md \
    && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -r '.agents[] | select(.name == "fallback-agent") | .engine')"
[[ "$ROUTE" == claude ]] && ok "a chain starting with claude is a Claude agent" || bad "engine: $ROUTE"
ROUTE="$(cd "$REPO" && sedi 's/"fallback-agent": \["claude",/"fallback-agent": ["claude:haiku",/' AGENT-REVIEWERS.md \
    && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -c '.agents[] | select(.name == "fallback-agent") | {engine, model}')"
[[ "$ROUTE" == '{"engine":"claude","model":"haiku"}' ]] && ok "claude:haiku first -> a Claude agent on haiku" || bad "got: $ROUTE"
says zai/glm-5.1 "$(report "$EMPTY")"
(cd "$REPO" && sedi 's/"fallback-agent": \["claude:haiku", "zai\/glm-5.1"\]/"fallback-agent": ["zai\/glm-5.1", "claude:sonnet"]/' AGENT-REVIEWERS.md)
fails zai/glm-5.1 "503 unavailable"
run fallback-agent
[[ "$RC" -eq 5 ]] && jq -e '.model == "sonnet"' <<<"$OUT" >/dev/null && ok "falling to claude:sonnet names sonnet" || bad "rc=$RC out=$OUT"

# .reviewers/config.json replaces the # Configuration block, .pi included.
ROUTE="$(cd "$REPO" && mkdir -p .reviewers \
    && printf '%s\n' '{"disabled": ["code-reviewer", "silent-failure-hunter", "pr-test-analyzer", "comment-analyzer", "type-design-analyzer", "code-simplifier"], "pi": {"agents": {"claude-agent": ["qwen-token-plan/qwen3.8-max", "claude"]}}}' > .reviewers/config.json \
    && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -c '[.agents[] | {name, engine, pi_models}] | sort_by(.name)')"
rm -rf "$REPO/.reviewers"
[[ "$ROUTE" == '[{"name":"claude-agent","engine":"pi","pi_models":["qwen-token-plan/qwen3.8-max","claude"]},{"name":"fallback-agent","engine":"claude","pi_models":null},{"name":"pi-agent","engine":"claude","pi_models":null}]' ]] \
    && ok ".pi read from .reviewers/config.json" || bad "routing: $ROUTE"
ROUTE="$(cd "$REPO" && mkdir -p .reviewers && printf '%s\n' '{"disabled": ["code-reviewer", "silent-failure-hunter", "pr-test-analyzer", "comment-analyzer", "type-design-analyzer", "code-simplifier"], "pi": {"agents": {"claude-agent": "claude-proxy/opus"}}}' > .reviewers/config.json \
    && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -c '.agents[] | select(.name == "claude-agent") | {engine, pi_models}')"
[[ "$ROUTE" == '{"engine":"pi","pi_models":["claude-proxy/opus"]}' ]] && ok "a provider named claude-* is Pi, not Claude" || bad "routing: $ROUTE"
rm -rf "$REPO/.reviewers"

echo "=== agy/<model> runs Antigravity, only where the repo allows it ==="
cat > "$T/bin/agy" <<'AGY'
#!/usr/bin/env bash
# The run's environment is stripped, so the log and the answers are found next to this script.
D="$(dirname "$0")/.."
[[ "$1" == usage ]] && { pwd > "$D/agy.usage.pwd"; env | cut -d= -f1 > "$D/agy.usage.env"; cat "$D/agy.usage" 2>/dev/null; exit 0; }
printf '%s\n' "$*" > "$D/agy.log"; env | cut -d= -f1 > "$D/agy.env"; pwd > "$D/agy.pwd"
cp "$(sed -n 's/.*Read \([^ ]*\) and do.*/\1/p' <<<"$*" | head -1)" "$D/agy.prompt"
cat "$D/agy.err" >&2 2>/dev/null; cat "$D/agy.says"; exit "$(cat "$D/agy.rc")"
AGY
chmod +x "$T/bin/agy"
agy_says(){ printf '%s\n' "$1" > "$T/agy.says"; echo "${2:-0}" > "$T/agy.rc"; printf '%b\n' "${3:-}" > "$T/agy.err"; rm -f "$T/agy.log" "$T/cache/exhausted/"agy-*; }
finding(){ jq -nc --arg s "$1" --arg f "$2" '{status: "SUCCESS", structured_output: {findings: [{severity: $s, file: $f, line: 1, title: "t", body: "b"}]},
    usage: {input_tokens: 10, output_tokens: 5, cache_read_tokens: 100}}'; }
conf(){ mkdir -p "$REPO/.reviewers"; printf '{"disabled": ["code-reviewer", "silent-failure-hunter", "pr-test-analyzer", "comment-analyzer", "type-design-analyzer", "code-simplifier"], "pi": %s}\n' "$1" > "$REPO/.reviewers/config.json"; }
roster(){ (cd "$REPO" && PR_REVIEW_LOOP_TEST_CHANGED_FILES=src/a.py PR_REVIEW_LOOP_MODELS="${1:-$T/no-models}" bash "$SCRIPT_DIR/../scripts/discover-agents.sh" 0 2>/dev/null \
    | jq -c '.agents[] | select(.name == "claude-agent") | [.engine, .pi_models]'); }
NEON=agy/gemini-4-neon-high
conf "{\"antigravity\": true, \"agents\": {\"claude-agent\": [\"$NEON\", \"zai/glm-5.1\", \"claude\"]}}"
agy_says "$(finding P2 src/a.py)"
MY_SECRET=x SSH_CONNECTION="1 2 3 4" DBUS_SESSION_BUS_ADDRESS=x run claude-agent
[[ "$RC" -eq 0 ]] && jq -e --arg m "$NEON" '.model == $m and (.report.findings | length) == 1 and .report.reopens == []
    and .usage == {input: 10, output: 5, cacheRead: 100, cacheWrite: 0, usd: 0, billing: "subscription"}' <<<"$OUT" >/dev/null \
    && ok "agy reports through structured output" || bad "rc=$RC out=$OUT err=$(tail -3 "$T/err")"
[[ ! -s "$T/docker.log" ]] && ok "no docker for agy" || bad "docker ran: $(ran)"
grep -q -- '--model gemini-4-neon-high --mode auto --sandbox' "$T/agy.log" && ! grep -q skip-permissions "$T/agy.log" \
    && ok "agy keeps its own sandbox and permission checks" || bad "args: $(cat "$T/agy.log")"
! grep -qE '^(MY_SECRET|[A-Z_]*API_KEY)$' "$T/agy.env" && grep -q '^HOME$' "$T/agy.env" && grep -q '^SSH_CONNECTION$' "$T/agy.env" && grep -q '^DBUS_SESSION_BUS_ADDRESS$' "$T/agy.env" \
    && ok "no keys in agy's environment, but what it finds its login by" || bad "env: $(paste -sd' ' "$T/agy.env")"
W="$(cat "$T/agy.pwd")"   # above the PR's tree: agy runs a workspace's own hooks
[[ "$W" != "$REPO"* && "$W" != */work ]] && grep -qF "$W/work (cd there first)" "$T/agy.prompt" && ! grep -qE -- '--add-dir [^ ]*/work' "$T/agy.log" \
    && ok "the PR's tree is not agy's workspace" || bad "pwd $W args: $(cat "$T/agy.log")"
[[ "$W" != "$REPO"* ]] && grep -q 'structured output' "$T/agy.prompt" && ! grep -qE 'report_finding|(^|[^a-zA-Z0-9.])/review/' "$T/agy.prompt" \
    && ok "agy works in the scratch copy, on a prompt with host paths and no Pi tools" || bad "pwd $W"
jq -e 'select(.engine == "agy")' "$T/dream/markers/pr-review-loop.jsonl" >/dev/null 2>&1 && ok "the firing marker names agy" || bad "marker: $(tail -1 "$T/dream/markers/pr-review-loop.jsonl")"
agy_says "$(finding P2 other.py)"; run claude-agent
jq -e '(.report.findings | length) == 0 and (.dropped | length) == 1' <<<"$OUT" >/dev/null && ok "a finding out of scope is dropped, and said" || bad "out=$OUT"
# expected exit | agy's exit | its answer: 3 = a strike, 0 with model zai = the chain went on
says zai/glm-5.1 "$EMPTY"
while IFS='|' read -r want rc say err; do
    agy_says "$say" "$rc" "$err"; run claude-agent
    got="$RC $(jq -r '.model // empty' <<<"$OUT" 2>/dev/null)"
    [[ "$got" == "$want" ]] && ok "$want: $say $err" || bad "got '$got', want '$want': $say $err"
done <<SAYS
3 |0|{"status": "SUCCESS", "response": "", "denied_actions": [{"action": "command"}]}
3 |0|$(finding P9 src/a.py)
3 |0|not json
3 |0|$(finding P2 src/a.py | jq -c 'del(.structured_output.findings[0].line)')
3 |0|{"status": "SUCCESS", "structured_output": {"findings": [], "reopens": [{"comment_id": "5", "reason": "r"}]}}
3 |0|{"status": "SUCCESS", "denied_actions": [{"action": "command"}], "structured_output": {"findings": []}}
0 $NEON|0|$(finding P2 src/a.py | jq -c '.denied_actions = [{action: "command"}]')
3 |1|{"status": "ERROR", "error": "stream interrupted", "structured_output": {"findings": []}}
3 |0|{"status": "CANCELED", "structured_output": {"findings": []}}
3 |124|$(finding P2 src/a.py)
3 |124||service unavailable
3 |124|{"status": "ERROR", "error": "service unavailable"}
3 |137||service unavailable
3 |1||selected model x\nview_file: a.py not found\npanic
3 |1|{"status": "ERROR", "error": "FileNotFoundError: src/x.py"}
3 |1|{"status": "ERROR", "error": "could not reconnect to the tool"}
0 $NEON|0|{"status": "SUCCESS", "denied_actions": [{"action": "command"}], "structured_output": {"findings": [], "reopens": [{"comment_id": 5, "reason": "r"}]}}
0 zai/glm-5.1|1||not authenticated
0 zai/glm-5.1|1|{"status": "ERROR", "error": "You are not logged in"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "dial tcp: lookup example.invalid: no such host"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "HTTP 429 Too Many Requests"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "RATE_LIMIT_EXCEEDED"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "Sign in required"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "No capacity available"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "This feature is not available in your location."}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "connect ECONNREFUSED 127.0.0.1:1"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "connection reset by peer"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "getaddrinfo ENOTFOUND example.invalid"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "connect ETIMEDOUT"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "RESOURCE_EXHAUSTED: weekly limit reached", "structured_output": {"findings": []}}
3 |1|{"status": "ERROR", "error": "context window exceeded at line 429"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "authentication failed or timed out"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "invalid model selection (--model x): model x is not recognized as a known model"}
0 zai/glm-5.1|1|{"status": "ERROR", "error": "RESOURCE_EXHAUSTED: weekly limit reached"}
SAYS
[[ -e "$T/cache/exhausted/agy-gemini" ]] && ok "a used-up quota marks Gemini's share of agy" || bad "no marker"
rm -f "$T/agy.log"; run claude-agent
[[ "$(jq -r .model <<<"$OUT")" == zai/glm-5.1 && ! -e "$T/agy.log" ]] && ok "and the next run skips it" || bad "ran agy: $(cat "$T/err")"
[[ "$(tail -1 "$T/dream/markers/pr-review-loop.jsonl" | jq -r .engine)" == pi ]] && ok "after agy, a Pi report's marker names pi" || bad "$(tail -1 "$T/dream/markers/pr-review-loop.jsonl")"
for e in "HTTP 429" "Too many requests" "Out of AI credits"; do
    agy_says "{\"status\": \"ERROR\", \"error\": \"$e\"}" 1; run claude-agent
    [[ "$RC" -eq 0 && -e "$T/cache/exhausted/agy-gemini" ]] && ok "'$e' rests the plan" || bad "rc=$RC after '$e'"
done
agy_says '{"status": "ERROR", "error": "authentication failed"}' 1; run claude-agent
[[ -z "$(ls "$T/cache/exhausted/" | grep '^agy-')" ]] && ok "a failed login marks no plan as used up" || bad "$(ls "$T/cache/exhausted/")"
conf '{"antigravity": true, "agents": {"claude-agent": ["agy/claude-x", "claude"]}}'
agy_says '{"status": "ERROR", "error": "quota exceeded"}' 1; FAKE_NO_IMAGE=1 run claude-agent
[[ "$RC" -eq 5 && -e "$T/cache/exhausted/agy-3p" && ! -e "$T/cache/exhausted/agy-gemini" ]] && ok "another maker's quota marks only its own share" || bad "rc=$RC $(ls "$T/cache/exhausted/")"
! grep -q '^build' "$T/docker.log.args" && ok "no image is built for agy and claude" || bad "built"
conf "{\"antigravity\": true, \"agents\": {\"claude-agent\": [\"$NEON\", \"zai/glm-5.1\", \"claude\"]}}"
agy_says "$(finding P2 src/a.py)"; FAKE_NO_IMAGE=1 run claude-agent
grep -q '^build' "$T/docker.log.args" && ok "a chain that may reach Pi builds its image" || bad "rc=$RC not built"
agy_says '{"status": "SUCCESS", "denied_actions": [{"action": "command"}]}'; run claude-agent
grep -q 'refused to agy: command' "$T/err" && ok "a refused permission is named" || bad "err: $(cat "$T/err")"
agy_says '{"status": "SUCCESS", "response": "I could not open the diff"}'; run claude-agent
grep -q 'could not open the diff' "$T/err" && ok "a strike shows agy's answer" || bad "err: $(cat "$T/err")"
agy_says 'plain text answer'; run claude-agent
grep -q 'plain text answer' "$T/err" && ok "also when it isn't JSON" || bad "err: $(cat "$T/err")"

conf "{\"antigravity\": true, \"agents\": {\"claude-agent\": [\"zai/glm-5.1\", \"$NEON\"]}}"
agy_says "$(finding P2 src/a.py)"
jq -nc '{command: {data: {groups: [{buckets: [{id: "gemini-weekly", remaining_fraction: 0.9, reset_time: (now + 86400 | floor | todate)}]}]}}}' > "$T/agy.usage"
rm -rf "$T/cache/quota"; run claude-agent
[[ "$(jq -r .model <<<"$OUT")" == "$NEON" ]] && ok "agy behind pace goes first" || bad "model $(jq -r .model <<<"$OUT"): $(cat "$T/err")"
[[ "$(cat "$T/agy.usage.pwd")" != "$REPO"* ]] && ! grep -q API_KEY "$T/agy.usage.env" && ok "the quota is read outside the repo and without keys" || bad "$(cat "$T/agy.usage.pwd" "$T/agy.usage.env")"
rm -f "$T/agy.usage"; rm -rf "$T/cache/quota"

printf '{"agents": {"*": ["%s", "zai/glm-5.1"]}}' "$NEON" > "$T/user.json"; printf '{"agents": {"*": "%s"}}' "$NEON" > "$T/user-only.json"
conf '{}'
[[ "$(roster "$T/user.json")" == '["pi",["zai/glm-5.1"]]' && "$(roster "$T/user-only.json")" == '["claude",null]' ]] \
    && ok "a per-user chain can't send a repo to Google" || bad "$(roster "$T/user.json") $(roster "$T/user-only.json")"
agy_says "$(finding P2 src/a.py)"; run claude-agent --replay --model "$NEON"
[[ "$RC" -eq 1 && ! -e "$T/agy.log" ]] && grep -q 'does not allow it' "$T/err" && ok "nor can --model" || bad "rc=$RC err=$(cat "$T/err")"
conf '{"antigravity": true}'
[[ "$(roster "$T/user.json")" == "[\"pi\",[\"$NEON\",\"zai/glm-5.1\"]]" ]] && ok "where the repo allows it, the per-user chain holds" || bad "$(roster "$T/user.json")"
rm -rf "$REPO/.reviewers"
[[ "$(cfgerr "{\"pi\": {\"agents\": {\"x\": [\"zai/a\", \"$NEON\"]}}}")" == *"set .antigravity to true"* ]] && ok "agy in a chain needs .antigravity" || bad "accepted"
[[ "$(cfgerr "{\"pi\": {\"all\": true, \"model\": \"$NEON\"}}")" == *"set .antigravity to true"* ]] && ok "so does agy as the default model" || bad "accepted"
[[ "$(cfgerr '{"pi": {"antigravity": "yes"}}')" == *".antigravity must be a boolean"* ]] && ok "non-boolean .antigravity rejected" || bad "accepted"
cfg "{\"pi\": {\"antigravity\": true, \"all\": true, \"model\": \"$NEON\"}}" && ok "allowed agy chain accepted" || bad "rejected"

echo ""; echo "Passed: $PASSED  Failed: $FAILED"; [[ "$FAILED" -eq 0 ]]
