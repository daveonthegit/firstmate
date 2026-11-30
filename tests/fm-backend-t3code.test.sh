#!/usr/bin/env bash
# tests/fm-backend-t3code.test.sh - fake-T3-server unit tests for the T3 Code
# adapter primitives in bin/backends/t3code.sh and their dispatcher routing.
# The fake is tests/t3-fake-server.mjs, an Orchestrator V2 `/mcp` server on
# 127.0.0.1:0 answering from a per-case world.json and logging every request;
# each case's config/t3code-token is a credential for it, so no test ever
# reads ~/.t3 or reaches a live server.
# shellcheck disable=SC2016  # $1/$2 inside single quotes belong to the bash -c snippet t3_run forwards.
set -u

# A fleet pane already carries GIT_CONFIG core.hooksPath and FM_GH_ACCOUNT.
# Drop those inherited worker variables so each case controls its own Git config
# and GitHub account selection.
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS FM_GH_ACCOUNT

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/t3-fake-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/t3-fake-lib.sh"
. "$ROOT/bin/fm-watch-key-lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node absent"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-backend-t3code-tests)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
# Lifecycle cases install their own recording stub before this dependency stub.
fm_fake_exit0 "$FAKEBIN" treehouse
export PATH="$FAKEBIN:$PATH"
t3_fake_start "$TMP_ROOT/server"
WATCH_PID=
PROVIDER_PID=
# fm-spawn.sh creates each task's /tmp/fm-<id> outside TMP_ROOT, so every id a
# case spawns is recorded (t3_task_id) and its directory removed on exit.
T3_TASK_IDS="$TMP_ROOT/task-ids"
cleanup() {
  local pid id
  for pid in "$WATCH_PID" "$PROVIDER_PID"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [ -f "$T3_TASK_IDS" ]; then
    while IFS= read -r id; do
      [ -z "$id" ] || rm -rf "/tmp/fm-$id"
    done < "$T3_TASK_IDS"
  fi
  t3_fake_stop
  fm_test_cleanup
}
trap cleanup EXIT
t3_task_id() {  # <id>
  printf '%s\n' "$1" >> "$T3_TASK_IDS"
}
# Concurrent runs of this suite share /tmp, so every case id carries this
# run's tag; the EXIT cleanup then removes only directories this run created.
T3_RUN=$(printf '%05x%04x' "$(( $$ % 1048576 ))" "$RANDOM")
t3_uid() {  # <base> -> <base><run-tag>, recorded for cleanup
  t3_task_id "$1$T3_RUN"
  printf '%s' "$1$T3_RUN"
}
# A claude spawn writes workspace trust into the launching user's own store
# (${CLAUDE_CONFIG_DIR:-$HOME}), so both are pinned to a throwaway home.
SPAWN_HOME="$TMP_ROOT/user-home"
mkdir -p "$SPAWN_HOME"

# t3_case <name> [thread-status] -> sets CASE_DIR, CONFIG, LOG, REPO
# The default world has one project rooted at $REPO with a Claude default
# model, one thread `thread-live` in the given V2 status, and a credential.
t3_case() {
  local name=$1 status=${2:-completed}
  CASE_DIR="$TMP_ROOT/$name"
  CONFIG="$CASE_DIR/config"
  REPO="$CASE_DIR/repo"
  mkdir -p "$CONFIG" "$REPO"
  t3_fake_case "$CASE_DIR"
  LOG=$T3_FAKE_LOG
  t3_world "$(t3_thread_json thread-live "$status" false)"
  t3_fake_credential "$CONFIG/t3code-token"
}

t3_thread_json() {  # <id> <status> <archived true|false>
  local id=$1 status=$2 archived=$3 run=null
  case "$status" in
    idle) ;;
    preparing|queued|starting|running|waiting) run='"run-1"' ;;
  esac
  printf '{"threadId":"%s","projectId":"proj-1","status":"%s","activeRunId":%s,"archived":%s,"worktreePath":null,"pendingRequestCount":0,"providerInstanceId":"claudeAgent","runtimeMode":"full-access","parentThreadId":null,"items":[{"type":"user_message","status":"completed","text":"do the thing"},{"type":"assistant_message","status":"completed","text":"done"}],"runs":[{"runId":"run-1","status":"%s","requestedAt":"2026-09-14T00:00:00.000Z","startedAt":"2026-09-14T00:00:00.000Z","completedAt":null}]}' \
    "$id" "$status" "$run" "$archived" "$status"
}

# t3_world <thread-json...>: a fresh world (each thread keyed by its id) that
# keeps the case's accepted credentials.
t3_world() {
  FM_T3_THREADS="[$(IFS=,; printf '%s' "$*")]" FM_T3_REPO="$REPO" t3_fake_set '
w = { tokens: w.tokens || [],
  projects: [{ id: "proj-1", title: "repo", workspaceRoot: process.env.FM_T3_REPO, deletedAt: null,
    defaultModelSelection: { instanceId: "claudeAgent", model: "claude-sonnet-5" } }],
  threads: Object.fromEntries(JSON.parse(process.env.FM_T3_THREADS).map((t) => [t.threadId, t])) };'
}

t3_world_set() {  # <js-mutation over `w`>
  t3_fake_set "$1"
}

# t3_down_config: a config dir whose credential names an unreachable server.
t3_down_config() {
  local dir="$CASE_DIR/config-down"
  t3_fake_credential "$dir/t3code-token" env-fake-1 "" 600 http://127.0.0.1:9
  printf '%s' "$dir"
}

# t3_unknown <status>: leave the busy state unknown for a thread in <status>:
# a failed run reads unknown on its own; any other thread's read fails.
t3_unknown() {
  if [ "$1" = failed ]; then
    t3_world_set 'w.failTools = {}'
  else
    t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  fi
}

make_treehouse_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
printf '{"tool":"treehouse","args":"%s","cwd":"%s"}\n' "$*" "$PWD" >> "${FM_T3_TREEHOUSE_LOG:?}"
case "${1:-}" in
  get)
    # FM_T3_TREEHOUSE_GET_WORLD changes the fake T3 world while the slot is
    # leased, the moment a real T3 could restart.
    if [ -n "${FM_T3_TREEHOUSE_GET_WORLD:-}" ]; then
      node -e 'const fs = require("fs"); let w = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); eval(process.argv[2]); fs.writeFileSync(process.argv[1], JSON.stringify(w))' \
        "${T3_FAKE_WORLD:?}" "$FM_T3_TREEHOUSE_GET_WORLD"
    fi
    printf '%s\n' "${FM_T3_TREEHOUSE_WT:?}"
    ;;
esac
exit 0
SH
  chmod +x "$fb/treehouse"
  printf '%s\n' "$fb"
}

neutral_fm_root() {  # <dir> -> echoes a minimal root with a quiet guard
  local root="$1/root"
  mkdir -p "$root/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/fm-guard.sh"
  chmod +x "$root/bin/fm-guard.sh"
  printf '%s\n' "$root"
}

write_spawn_brief() {  # <data-dir> <id>
  cat > "$1/$2/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise T3 dispatch.

## Firstmate spec
Verify the T3 lifecycle behavior under test.
EOF
}

t3_log_line_of() {  # <js predicate over r> -> 1-based line number of the first match
  node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const i = lines.findIndex((r) => eval(process.argv[2]));
process.stdout.write(String(i + 1));
' "$LOG" "$1"
}


t3_run() {  # <bash snippet run after sourcing fm-backend.sh with t3code loaded> [positional args...]
  local snippet=$1
  shift
  FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$CASE_DIR/state}" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code || exit 1; '"$snippet" "$ROOT" "$@"
}

t3_request() {  # <line-number> <js expression over `r`>
  sed -n "${1}p" "$LOG" | node -e '
const r = JSON.parse(require("fs").readFileSync(0, "utf8"));
const v = eval(process.argv[1]);
process.stdout.write(typeof v === "string" ? v : String(JSON.stringify(v)));
' "$2"
}

# t3_dispatch_types: the mutating T3 tool calls in order (a dropped call ends
# in `!`).
t3_dispatch_types() {
  t3_fake_mutations
}

# t3_excluded <dir> <relative path>: the path is in <dir>'s git info/exclude.
t3_excluded() {
  local excl
  excl=$(git -C "$1" rev-parse --git-path info/exclude)
  case "$excl" in /*) ;; *) excl="$1/$excl" ;; esac
  grep -qxF "$2" "$excl"
}

t3_json_field() {  # <file> <js expression over the parsed document d>
  node -e '
const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const v = eval(process.argv[2]);
process.stdout.write(v === undefined ? "undefined" : typeof v === "string" ? v : JSON.stringify(v));
' "$1" "$2"
}

# The TOML cases need a Python with tomllib (3.11+), chosen the way
# bin/fm-t3code-codex-env.sh chooses it; a case that needs one and finds none
# reports itself skipped instead of passing vacuously.
T3_PYTHON=
for t3_python_candidate in python3 python3.14 python3.13 python3.12 python3.11; do
  if command -v "$t3_python_candidate" >/dev/null 2>&1 && "$t3_python_candidate" -c 'import tomllib' >/dev/null 2>&1; then
    T3_PYTHON=$t3_python_candidate
    break
  fi
done
t3_require_tomllib() {  # <case-name>
  [ -z "$T3_PYTHON" ] || return 0
  printf 'note: %s skipped: no Python 3.11+ (tomllib) interpreter on PATH\n' "$1"
  return 1
}

# Parse the emitted configuration as TOML, as Codex does.
t3_toml_env() {  # <file> <NAME>
  "$T3_PYTHON" - "$1" "$2" <<'PYTHON'
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    env = tomllib.load(stream)["shell_environment_policy"]["set"]
print(env.get(sys.argv[2], "undefined"), end="")
PYTHON
}

# A token-free guard against changes in Codex's real project config loader and
# shell environment. The subshell confines fm_live_gate's capability skip.
t3_verify_live_codex_env() (  # <worktree> <task-id> <isolated-codex-home>
  fm_live_gate default-on FM_T3_CODEX_CONFIG_LIVE codex "$T3_PYTHON"
  "$T3_PYTHON" - "$1" "$2" "$3" <<'PYTHON'
import json, os, pathlib, selectors, shutil, subprocess, sys
worktree, task, home = sys.argv[1:]
home = pathlib.Path(home)
home.mkdir()
(home / "config.toml").write_text(f"[projects.{json.dumps(worktree)}]\ntrust_level = \"trusted\"\n")
codex = shutil.which("codex")
node = shutil.which("node")
version = subprocess.check_output([codex, "--version"], text=True).strip()
# The npm Codex launcher needs node to boot, but this private link must not
# satisfy the worker's expectation of the spawning session's node path.
bootstrap = home / "bootstrap"
bootstrap.mkdir()
(bootstrap / "node").symlink_to(node)
server_path = f"/usr/bin:/bin:{bootstrap}"
with (home / "stderr.log").open("w") as errors:
    server = subprocess.Popen([codex, "app-server", "--stdio"], cwd=worktree,
        env=dict(os.environ, CODEX_HOME=str(home), PATH=server_path), stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=errors, text=True)
    try:
        def request(number, method, params):
            server.stdin.write(json.dumps(dict(id=number, method=method, params=params)) + "\n")
            server.stdin.flush()
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                while selector.select(20):
                    response = json.loads(server.stdout.readline())
                    if response.get("id") == number:
                        assert "error" not in response, (version, response)
                        return response["result"]
            raise TimeoutError(f"{version}: {method}")
        request(1, "initialize", {"clientInfo": {"name": "fm-config-test", "version": "1"}})
        result = request(2, "config/read", {"cwd": worktree, "includeLayers": True})
        assert result["config"]["model"] == "gpt-5.6-sol", (version, result)
        assert result["config"]["shell_environment_policy"]["set"]["FM_TASK_ID"] == task, version
        result = request(3, "command/exec", {"cwd": worktree,
            "command": ["/usr/bin/printenv", "FM_TASK_ID"], "timeoutMs": 10000,
            "sandboxPolicy": {"type": "dangerFullAccess"}})
        assert result == {"exitCode": 0, "stdout": task + "\n", "stderr": ""}, (version, result)
        result = request(4, "command/exec", {"cwd": worktree,
            "command": ["/bin/sh", "-c", "command -v node"], "timeoutMs": 10000,
            "sandboxPolicy": {"type": "dangerFullAccess"}})
        assert result == {"exitCode": 0, "stdout": node + "\n", "stderr": ""}, (version, result)
        print(f"Codex command/exec /bin/sh -c 'command -v node' (server PATH={server_path}): {json.dumps(result)}")
        print(f"ok - {version}: project config retained; shell FM_TASK_ID={task}; node resolved via generated PATH despite stripped server toolchain PATH")
    finally:
        server.terminate()
        server.wait(timeout=10)
PYTHON
)


test_missing_credential_names_signin() {
  local out status
  t3_case missing-token
  rm -f "$CONFIG/t3code-token"
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "runtime_check must fail without a credential"
  assert_contains "$out" "fm-t3-mcp.mjs login --access full-access" "a missing credential must name the captain's sign-in"
  assert_contains "$out" "$CONFIG/t3code-token" "a missing credential must name the token file"
  [ ! -s "$LOG" ] || fail "a missing credential must not reach the server"
  pass "fm_backend_t3code_runtime_check: a missing credential names the sign-in"
}

test_revoked_credential_names_signin() {
  local out status
  t3_case revoked-token
  t3_world_set 'w.revoked = true'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "runtime_check must fail on 401"
  assert_contains "$out" "rejected the credential (HTTP 401)" "a revoked credential must surface the 401"
  assert_contains "$out" "signs in again" "a revoked credential must name the fresh sign-in"
  pass "fm_backend_t3code_runtime_check: a 401 names the fresh sign-in"
}

test_capability_gate_refuses_control() {
  local out
  t3_case gate running
  t3_run 'fm_backend_t3code_runtime_check' || fail "runtime_check must pass the full V2 tool set"
  assert_grep '"method":"tools/list"' "$LOG" "runtime_check must list the server's tools"
  assert_grep '"tool":"t3_environment_read"' "$LOG" "runtime_check must read the environment identity"
  t3_world_set 'w.tools = ["t3_thread_send","t3_thread_read","t3_thread_wait","t3_thread_interrupt","t3_thread_organize","t3_project_list","t3_project_create","t3_environment_read"]'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1) && fail "a server without t3_thread_launch must be refused"
  assert_contains "$out" "lacks t3_thread_launch" "the gate refusal must name the missing tool"
  out=$(t3_run 'fm_backend_t3code_kill thread-live' 2>&1) && fail "teardown must refuse a server the gate refuses"
  t3_world_set 'delete w.tools; w.environmentId = "env-other"'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1) && fail "another environment behind the origin must be refused"
  assert_contains "$out" "not the env-fake-1 this credential was issued by" "the identity refusal must name both environments"
  out=$(t3_run 'fm_backend_t3code_kill thread-live' 2>&1) && fail "teardown must refuse another environment"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused gate must not mutate anything, got '$(t3_dispatch_types)'"
  pass "fm_backend_t3code_runtime_check: the tools/list gate and environment pin refuse control and teardown without a mutation"
}

test_project_ensure_matches_realpath_or_creates() {
  local out id create
  t3_case project-ensure
  mkdir -p "$CASE_DIR/link-parent"
  ln -s "$REPO" "$CASE_DIR/link-parent/repo-link"
  out=$(t3_run 'fm_backend_t3code_project_ensure "$1"' "$CASE_DIR/link-parent/repo-link") || fail "project_ensure failed: $out"
  [ "$out" = proj-1 ] || fail "project_ensure should match the existing project through the symlink, got '$out'"
  [ -z "$(t3_dispatch_types)" ] || fail "a matched project must not call t3_project_create"
  mkdir -p "$CASE_DIR/other"
  id=$(t3_run 'fm_backend_t3code_project_ensure "$1"' "$CASE_DIR/other") || fail "project_ensure create failed"
  case "$id" in mcp:proj-*) ;; *) fail "project_ensure should print T3's id for a new project, got '$id'" ;; esac
  [ "$(t3_dispatch_types)" = t3_project_create ] || fail "an unmatched project must call t3_project_create"
  create=$(t3_log_line_of 'r.tool === "t3_project_create"')
  [ "$(t3_request "$create" 'r.arguments.workspaceRoot')" = "$(cd "$CASE_DIR/other" && pwd -P)" ] || fail "t3_project_create must carry the realpath workspaceRoot"
  [ "$(t3_request "$create" 'r.arguments.title')" = fm-other ] || fail "the project title should be the fm- prefixed directory name, got '$(t3_request "$create" 'r.arguments.title')'"
  pass "fm_backend_t3code_project_ensure: matches by realpath, otherwise creates with the fm- title"
}

test_model_selection_table() {
  local out
  t3_case model-selection
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-fable-5-1 high proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-fable-5-1","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "claude effort should ride options id effort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection codex gpt-5.6-sol xhigh proj-1')
  [ "$out" = '{"instanceId":"codex","model":"gpt-5.6-sol","options":[{"id":"reasoningEffort","value":"xhigh"}]}' ] \
    || fail "codex effort should ride options id reasoningEffort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-sonnet-5 default proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5"}' ] || fail "effort default must omit options, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection claude default max proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5","options":[{"id":"effort","value":"max"}]}' ] \
    || fail "model default should take the project default and still apply effort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection codex gpt-5.6-sol max proj-1' 2>&1) && fail "codex max must be refused"
  assert_contains "$out" "cannot pass effort 'max' to harness 'codex'" "the codex max refusal must name the harness and value"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "codex", model: "gpt-5.6-sol", options: [{ id: "reasoningEffort", value: "low" }, { id: "serviceTier", value: "priority" }] }'
  printf 'codex=codex\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection codex default high proj-1')
  [ "$out" = '{"instanceId":"codex","model":"gpt-5.6-sol","options":[{"id":"reasoningEffort","value":"high"},{"id":"serviceTier","value":"priority"}]}' ] \
    || fail "an effort override must keep the project's other default options, got '$out'"
  printf 'claude=codex\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection claude gpt-5.6-sol high proj-1' 2>&1) && fail "a claude harness mapped onto a codex instance must be refused"
  assert_contains "$out" "runs the codex driver, not claudeAgent" "the refusal names the driver T3's catalog reports"
  rm -f "$CONFIG/t3code-instances"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-sonnet-5" }'
  out=$(t3_run 'fm_backend_t3code_model_selection cursor x high proj-1' 2>&1) && fail "a non-T3 harness must be refused"
  assert_contains "$out" "only the claude, codex, pi, and agy harnesses" "the harness refusal must name the supported set"
  t3_world_set 'w.projects[0].defaultModelSelection = null'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1' 2>&1) && fail "model default with no project default must be refused"
  assert_contains "$out" "has no default model; pass --model" "the default-model refusal must name the fix"
  printf 'claude=claude-pool\n' > "$CONFIG/t3code-instances"
  t3_world_set 'w.providers = [{ providerInstanceId: "claude-pool", driverKind: "claudeAgent", constraints: [], models: ["claude-sonnet-5", "claude-fable-5-1"].map((id) => ({ id, options: [{ id: "effort", type: "select", options: ["low", "high", "max"].map((v) => ({ id: v })) }] })) }]'
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-sonnet-5" }'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1' 2>&1) && fail "default model on another instance must refuse"
  assert_contains "$out" "pass --model explicitly" "mismatched default must name the remedy"
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-fable-5-1 default proj-1')
  [ "$out" = '{"instanceId":"claude-pool","model":"claude-fable-5-1"}' ] || fail "config/t3code-instances must override the instance id, got '$out'"
  t3_world_set 'w.projects[0].defaultModelSelection.instanceId = "claude-pool"'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1')
  [ "$out" = '{"instanceId":"claude-pool","model":"claude-sonnet-5"}' ] || fail "matching default must use the configured instance, got '$out'"
  pass "fm_backend_t3code_model_selection: T3's catalog decides driver, model, and effort; overrides keep other options; default handling, instances file"
}

# A pi worker's task environment can only ride the launch's per-thread
# environment, so its selection refuses a T3 that does not offer one, and
# otherwise resolves against the Pi driver's catalog like any other harness.
test_pi_selection_needs_launch_environment() {
  local out
  t3_case pi-selection
  out=$(t3_run 'fm_backend_t3code_model_selection pi anthropic/claude-sonnet-5 high proj-1' 2>&1) && fail "pi must refuse a T3 without per-thread environment"
  assert_contains "$out" "does not offer a per-thread environment on t3_thread_launch" "the refusal must name the missing launch environment"
  assert_contains "$out" "a pi thread needs" "the refusal must name the harness"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must not mutate T3, got '$(t3_dispatch_types)'"
  t3_world_set 'w.launchEnvironment = true'
  [ "$(t3_run 'fm_backend_t3code_mcp status | fm_backend_t3code_json_get launchEnvironment')" = true ] || fail "status must report the offered launch environment"
  out=$(t3_run 'fm_backend_t3code_model_selection pi anthropic/claude-sonnet-5 high proj-1')
  [ "$out" = '{"instanceId":"pi","model":"anthropic/claude-sonnet-5","options":[{"id":"thinking","value":"high"}]}' ] \
    || fail "pi effort should ride options id thinking on instance pi, got '$out'"
  t3_world_set 'w.launchEnvironment = "ref"'
  out=$(t3_run 'fm_backend_t3code_model_selection pi anthropic/claude-sonnet-5 default proj-1')
  [ "$out" = '{"instanceId":"pi","model":"anthropic/claude-sonnet-5"}' ] || fail "a launch schema behind a top-level \$ref still offers the environment, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection pi local/no-reasoning high proj-1' 2>&1) && fail "effort on a model without thinking must be refused"
  assert_contains "$out" "cannot pass effort 'high' to harness 'pi'" "the effort refusal must name the harness"
  printf 'pi=claudeAgent\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection pi claude-sonnet-5 default proj-1' 2>&1) && fail "pi mapped onto a Claude instance must be refused"
  assert_contains "$out" "runs the claudeAgent driver, not pi" "the refusal names the driver T3's catalog reports"
  rm -f "$CONFIG/t3code-instances"
  t3_world_set 'w.providers = [{ providerInstanceId: "pi", driverKind: "pi", constraints: ["Provider instance is disabled."], models: [] }]'
  out=$(t3_run 'fm_backend_t3code_model_selection pi anthropic/claude-sonnet-5 default proj-1' 2>&1) && fail "a disabled Pi instance must be refused"
  assert_contains "$out" "cannot run threads: Provider instance is disabled." "the refusal must carry T3's own constraint"
  pass "fm_backend_t3code_model_selection pi: refuses without T3's per-thread launch environment, else resolves on the Pi driver with thinking as its effort"
}

# An agy worker runs on T3's Antigravity driver: its task environment rides the
# launch like Pi's, its effort is the model's catalog reasoning option
# (thought_level on current T3), and an
# agy CLI id that appends a thinking level to a listed model resolves to that
# model and level.
test_agy_selection_maps_cli_ids_to_the_reasoning_option() {
  local out
  t3_case agy-selection
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-4-neon high proj-1' 2>&1) && fail "agy must refuse a T3 without per-thread environment"
  assert_contains "$out" "an agy thread needs" "the refusal must name the harness"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must not mutate T3, got '$(t3_dispatch_types)'"
  t3_world_set 'w.launchEnvironment = true'
  [ "$(t3_run 'fm_backend_t3code_instance_id agy')" = antigravity ] || fail "agy must default to the antigravity instance"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-4-neon xhigh proj-1')
  [ "$out" = '{"instanceId":"antigravity","model":"gemini-4-neon","options":[{"id":"thought_level","value":"xhigh"}]}' ] \
    || fail "agy effort should ride the catalog's thought_level option on instance antigravity, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-4-neon-high default proj-1')
  [ "$out" = '{"instanceId":"antigravity","model":"gemini-4-neon","options":[{"id":"thought_level","value":"high"}]}' ] \
    || fail "an agy CLI id must resolve to the catalog model plus its thinking level, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-4-neon-low low proj-1')
  [ "$out" = '{"instanceId":"antigravity","model":"gemini-4-neon","options":[{"id":"thought_level","value":"low"}]}' ] \
    || fail "a matching --effort must agree with the CLI id's level, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-4-neon-high low proj-1' 2>&1) && fail "a CLI id level that contradicts --effort must be refused"
  assert_contains "$out" "names thinking level 'high' but --effort is 'low'" "the conflict refusal must name both levels"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gpt-oss-120b-medium default proj-1')
  [ "$out" = '{"instanceId":"antigravity","model":"gpt-oss-120b-medium"}' ] \
    || fail "a listed id that ends in a level word must resolve as itself, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-3.8-flash-xhigh default proj-1' 2>&1) && fail "a level the model does not list must not split the id"
  assert_contains "$out" "does not list model 'gemini-3.8-flash-xhigh'" "an unsplittable id is an unknown model"
  out=$(t3_run 'fm_backend_t3code_model_selection agy gemini-3.8-flash max proj-1' 2>&1) || fail "an agy effort the catalog does not list must be omitted, not refused: $out"
  assert_contains "$out" "cannot take effort 'max' for harness 'agy'" "the omission notice must name the effort and harness"
  assert_contains "$out" '{"instanceId":"antigravity","model":"gemini-3.8-flash"}' "the omitted effort must not be bound"
  printf 'agy=claudeAgent\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection agy claude-sonnet-5 default proj-1' 2>&1) && fail "agy mapped onto a Claude instance must be refused"
  assert_contains "$out" "runs the claudeAgent driver, not antigravity" "the refusal names the driver T3's catalog reports"
  rm -f "$CONFIG/t3code-instances"
  pass "fm_backend_t3code_model_selection agy: needs T3's launch environment, rides the catalog's reasoning option, omits an unlisted level, and maps agy CLI ids onto catalog model plus level"
}

test_thread_create_carries_environment() {
  local id out rc launch selection='{"instanceId":"pi","model":"anthropic/claude-sonnet-5"}'
  t3_case thread-environment
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-pi "" "$1" "$2" FM_TASK_ID=task-1' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 4 "$rc" "an environment launch on a T3 without per-thread environment is refused"$'\n'"$out"
  assert_contains "$out" "no thread was launched" "the refusal must say nothing was launched"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before t3_thread_launch, got '$(t3_dispatch_types)'"
  t3_world_set 'w.launchEnvironment = true'
  id=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-pi "" "$1" "$2" FM_TASK_ID=task-1 "PATH=/a:/b" GIT_CONFIG_VALUE_0=x=y EMPTY=' "$REPO" "$selection") \
    || fail "an environment launch failed"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.arguments.environment')" = '{"FM_TASK_ID":"task-1","PATH":"/a:/b","GIT_CONFIG_VALUE_0":"x=y","EMPTY":""}' ] \
    || fail "each NAME=VALUE must split at its first = into the launch environment, got '$(t3_request "$launch" 'r.arguments.environment')'"
  [ "$(t3_run 'fm_backend_t3code_mcp read --thread "$1" | node -e "process.stdout.write(String(JSON.parse(require(\"fs\").readFileSync(0,\"utf8\")).thread.environmentCount))"' "$id")" = 4 ] \
    || fail "the fake must record the launched environment's count"
  : > "$LOG"
  t3_world_set 'w.bindEnvironmentCount = 1'
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-pi-short "" "$1" "$2" A=1 B=2' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 4 "$rc" "a thread whose environment count reads back short is archived and refused"$'\n'"$out"
  assert_contains "$out" "environmentCount 1" "the binding refusal must name the environment count T3 reports"
  [ "$(t3_dispatch_types)" = 't3_thread_launch t3_thread_organize' ] || fail "the short-environment thread must be archived, got '$(t3_dispatch_types)'"
  : > "$LOG"
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-pi-bad "" "$1" "$2" "BAD NAME=1"' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 2 "$rc" "an environment name T3 cannot take is refused as invalid use"
  [ -z "$(t3_dispatch_types)" ] || fail "an invalid environment must never reach t3_thread_launch, got '$(t3_dispatch_types)'"
  pass "fm_backend_t3code_thread_create: NAME=VALUE pairs ride t3_thread_launch's environment, refused before launch where T3 does not offer it"
}

test_thread_create_and_turn_start_payloads() {
  local id selection launch send
  t3_case thread-lifecycle
  selection='{"instanceId":"claudeAgent","model":"claude-sonnet-5"}'
  id=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-task1 fm/task1 "$1" "$2"' "$REPO" "$selection") || fail "thread_create failed"
  case "$id" in mcp:*) ;; *) fail "thread_create must print the thread id T3 assigned, got '$id'" ;; esac
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.arguments.projectId')" = proj-1 ] || fail "the launch must target the project"
  [ "$(t3_request "$launch" 'r.arguments.title')" = fm-task1 ] || fail "the launch must carry the title"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = "{\"type\":\"existing_worktree\",\"worktreePath\":\"$REPO\",\"branch\":\"fm/task1\"}" ] \
    || fail "the launch must bind the existing worktree and branch, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$launch" 'r.arguments.runtimeMode')" = full-access ] || fail "the launch must run full-access"
  [ "$(t3_request "$launch" 'r.arguments.interactionMode')" = default ] || fail "the launch must use the default interaction mode"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = "$selection" ] || fail "the launch must carry the model selection verbatim"
  [ "$(t3_request "$launch" 'r.arguments.message')" = undefined ] || fail "the launch creates an idle thread"
  [ -n "$(t3_request "$launch" 'r.auth')" ] || fail "the launch must carry the credential"
  t3_run 'fm_backend_t3code_turn_start "$1" "$(printf "line one\nline two")" "$2"' "$id" "$selection" || fail "turn_start failed"
  send=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$send" 'r.arguments.threadId')" = "$id" ] || fail "turn_start must target the thread"
  [ "$(t3_request "$send" 'r.arguments.message')" = $'line one\nline two' ] || fail "turn_start must carry the text verbatim"
  [ "$(t3_request "$send" 'r.arguments.mode')" = auto ] || fail "turn_start must start or steer (mode auto)"
  case "$(t3_request "$send" 'r.arguments.clientRequestId')" in fm-*) ;; *) fail "turn_start must send an idempotency key" ;; esac
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "unexpected mutations '$(t3_dispatch_types)'"
  id=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-home "" "" "$1"' "$selection") || fail "thread_create without a worktree failed"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch" && r.arguments.title === "fm-home"')
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = '{"type":"root"}' ] || fail "an empty worktree must launch at the project root, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  pass "fm_backend_t3code_thread_create/turn_start: verified t3_thread_launch and t3_thread_send payloads"
}

test_thread_create_uncertain_and_refused_outcomes() {
  local out rc selection='{"instanceId":"claudeAgent","model":"claude-sonnet-5"}'
  t3_case create-outcomes
  t3_world_set 'w.dropTools = { t3_thread_launch: 1 }'
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-lost "" "$1" "$2"' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 1 "$rc" "a launch whose reply was lost is uncertain (exit 1)"
  [ "$(t3_dispatch_types)" = 't3_thread_launch!' ] || fail "a lost launch must not be retried without an idempotency key, got '$(t3_dispatch_types)'"
  : > "$LOG"
  t3_world_set 'w.bindWorktree = "/somewhere/else"'
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-bound "" "$1" "$2"' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 4 "$rc" "a thread T3 bound elsewhere is archived and refused (exit 4)"
  assert_contains "$out" "archived it" "the binding refusal must say the thread was archived"
  [ "$(t3_dispatch_types)" = 't3_thread_launch t3_thread_organize' ] || fail "the mis-bound thread must be archived, got '$(t3_dispatch_types)'"
  pass "fm_backend_t3code_thread_create: a lost reply is uncertain and never retried; a mis-bound thread is archived and refused"
}

test_thread_for_home_zero_one_and_ambiguous() {
  local out status home down
  t3_case thread-for-home
  home="$CASE_DIR/link-parent/home-link"
  mkdir -p "$CASE_DIR/link-parent"
  ln -s "$REPO" "$home"
  FM_T3_REPO="$REPO" t3_world_set '
const base = w.threads["thread-live"];
const mk = (id, extra) => ({ ...base, threadId: id, ...extra });
w.projects.push({ id: "proj-2", title: "fm-elsewhere", workspaceRoot: "/nowhere", deletedAt: null, defaultModelSelection: null });
w.threads = {
  "t-worker": mk("t-worker", { status: "running", activeRunId: "r", worktreePath: process.env.FM_T3_REPO + "/wt" }),
  "t-archived": mk("t-archived", { status: "running", activeRunId: "r", archived: true }),
  "t-ready": mk("t-ready", { status: "completed" }),
  "t-other": mk("t-other", { status: "running", activeRunId: "r", projectId: "proj-2" }),
};'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1)
  status=$?
  [ "$status" -eq 1 ] && [ -z "$out" ] || fail "no live thread on the home must print nothing and return 1 (worktree threads, archived, finished, and other projects excluded), got status $status '$out'"
  t3_world_set 'w.threads["t-captain"] = { ...w.threads["t-ready"], threadId: "t-captain", status: "running", activeRunId: "r" }'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1) || fail "one live thread must resolve: $out"
  [ "$out" = t-captain ] || fail "the one live worktree-less thread on the home should resolve through the symlinked path, got '$out'"
  t3_world_set 'w.threads["t-second"] = { ...w.threads["t-captain"], threadId: "t-second", status: "starting" }'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1)
  status=$?
  [ "$status" -eq 2 ] || fail "two live threads must return 2, got $status"
  assert_contains "$out" "t-captain, t-second" "the ambiguity error must name the thread ids"
  assert_contains "$out" "FM_SUPERVISOR_TARGET" "the ambiguity error must tell the operator how to pin the target"
  down=$(t3_down_config)
  out=$(FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_thread_for_home "$1"' "$ROOT" "$home" 2>&1)
  status=$?
  [ "$status" -eq 1 ] && [ -z "$out" ] || fail "an unreachable server must be silent and return 1, got status $status '$out'"
  pass "fm_backend_t3code_thread_for_home: zero, one, ambiguous, and unreachable"
}

# Session start's deferred bootstrap stage pins the thread this firstmate runs
# in, and only that thread, against T3's 30-minute idle release.
test_bootstrap_pins_only_the_supervisor_thread() {
  local out rc fb captured
  t3_case keep-alive running
  fb="$CASE_DIR/bin"
  mkdir -p "$fb" "$CASE_DIR/state" "$CASE_DIR/data"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/gh"
  chmod +x "$fb/gh"
  printf 't3code\n' > "$CONFIG/backend"
  FM_T3_REPO="$REPO" t3_world_set '
w.keepAlive = true;
const base = w.threads["thread-live"];
w.threads = {
  "t-captain": { ...base, threadId: "t-captain" },
  "t-worker": { ...base, threadId: "t-worker", worktreePath: process.env.FM_T3_REPO + "/wt" },
  "t-mate": { ...base, threadId: "t-mate", projectId: "proj-2", status: "completed", activeRunId: null },
};'
  boot() {  # [VAR=value...] -> OUT, RC
    OUT=$(env -u TMUX -u TMUX_PANE -u HERDR_ENV -u HERDR_PANE_ID -u TERM_PROGRAM -u FM_BACKEND \
      -u FM_SUPERVISOR_BACKEND -u FM_SUPERVISOR_TARGET PATH="$fb:$PATH" FM_HOME="$REPO" \
      FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="$CASE_DIR/state" FM_DATA_OVERRIDE="$CASE_DIR/data" \
      FM_PROJECTS_OVERRIDE="$CASE_DIR/projects" FM_BOOTSTRAP_NETWORK=only "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1)
    RC=$?
  }
  boot
  expect_code 0 "$RC" "bootstrap must finish: $OUT"
  assert_contains "$OUT" "BOOTSTRAP_INFO: pinned T3 supervisor thread t-captain against idle release" "the supervisor thread must be pinned"
  assert_equals '{"threadId":"t-captain","action":"keep_alive","keepAlive":true}' "$(t3_fake_calls t3_thread_update)" \
    "only the supervisor thread may be pinned, never the worker running beside it"
  : > "$LOG"
  boot
  assert_contains "$OUT" "pinned T3 supervisor thread t-captain" "a later session start pins again, harmlessly: $OUT"
  assert_not_contains "$OUT" "T3_KEEP_ALIVE" "a repeated pin is not a warning: $OUT"

  : > "$LOG"
  boot FM_BOOTSTRAP_DETECT_ONLY=1
  [ -z "$(t3_fake_calls t3_thread_update)" ] || fail "a read-only session must not pin"
  boot TMUX_PANE=%1
  [ -z "$(t3_fake_calls t3_thread_update)" ] || fail "a supervisor in a tmux pane must not pin a T3 thread"
  assert_not_contains "$OUT" "T3" "a tmux supervisor must stay silent: $OUT"

  # A secondmate carries its own thread in its launch environment.
  boot FM_SUPERVISOR_BACKEND=t3code FM_SUPERVISOR_TARGET=t-mate
  assert_contains "$OUT" "pinned T3 supervisor thread t-mate" "a T3 secondmate must pin its own thread"
  boot FM_SUPERVISOR_BACKEND=t3code FM_SUPERVISOR_TARGET=t-worker
  assert_contains "$OUT" "T3_KEEP_ALIVE: supervisor thread t-worker is not pinned" "a worker thread named as the supervisor must be refused"
  [ "$(t3_fake_calls t3_thread_update | grep -c t-worker)" = 0 ] || fail "a worker thread must never be pinned"

  : > "$LOG"
  captured=$(env -u TMUX_PANE -u HERDR_ENV -u HERDR_PANE_ID -u TERM_PROGRAM \
    -u FM_SUPERVISOR_BACKEND -u FM_SUPERVISOR_TARGET -u FM_BACKEND \
    FM_HOME="$REPO" FM_CONFIG_OVERRIDE="$CONFIG" bash -c '
      . "$1/bin/fm-backend.sh"
      . "$1/bin/fm-supervisor-target-lib.sh"
      fm_capture_t3_supervisor_thread
      bash -c '\''printf "%s" "$FM_T3_SUPERVISOR_THREAD"'\''
    ' _ "$ROOT")
  assert_equals t-captain "$captured" "active startup must export the captured primary identity"
  t3_world_set 'w.threads["t-captain"].status = "completed"; w.threads["t-captain"].activeRunId = null;'
  : > "$LOG"
  boot FM_T3_SUPERVISOR_THREAD="$captured"
  assert_contains "$OUT" "pinned T3 supervisor thread t-captain" "the deferred pin must survive the first turn ending"
  assert_equals '{"threadId":"t-captain","action":"keep_alive","keepAlive":true}' "$(t3_fake_calls t3_thread_update)" \
    "the deferred stage must pin the captured thread after its turn ends"
  : > "$LOG"
  boot
  assert_contains "$OUT" "T3_KEEP_ALIVE: could not resolve the T3 supervisor thread" "failed discovery must warn"
  [ -z "$(t3_fake_calls t3_thread_update)" ] || fail "failed discovery must not pin another thread"
  t3_world_set 'w.threads["t-captain"].status = "running"; w.threads["t-captain"].activeRunId = "run-1";'

  # Upstream T3: t3_thread_update without keepAlive.
  t3_world_set 'w.keepAlive = false; w.threadUpdate = true; for (const t of Object.values(w.threads)) delete t.keepAlive;'
  : > "$LOG"
  boot
  expect_code 0 "$RC" "a T3 without the pin must not fail startup: $OUT"
  assert_contains "$OUT" "T3_KEEP_ALIVE: supervisor thread t-captain is not pinned (" "the missing pin must be reported"
  assert_contains "$OUT" "after 30 idle minutes" "the warning must name the consequence"
  [ -z "$(t3_fake_calls t3_thread_update)" ] || fail "a T3 without the pin must be sent nothing"
  pass "bootstrap: pins only the T3 supervisor thread, when locked, and warns without failing on a T3 without the pin"
}

test_explicit_t3_selection_and_precedence() {
  local out
  t3_case autodetect running
  # Disable host cmux ancestry while retaining all explicit marker precedence.
  detect() {
    t3_run 'FM_HOME="$1"; unset TMUX HERDR_ENV CMUX_WORKSPACE_ID FM_BACKEND; fm_backend_detect_cmux_fallback() { return 1; }; eval "$2"; fm_backend_name' "$REPO" "$1"
  }
  out=$(detect '' 2>"$CASE_DIR/notice")
  [ "$out" = tmux ] || fail "T3 must require explicit selection, got $out"
  [ ! -s "$LOG" ] || fail "implicit backend detection must make no T3 request"
  for pair in 'TMUX=socket:tmux' 'HERDR_ENV=1:herdr' 'CMUX_WORKSPACE_ID=workspace:cmux' 'FM_BACKEND=tmux:tmux'; do
    out=$(detect "${pair%:*}" 2>/dev/null)
    [ "$out" = "${pair##*:}" ] || fail "${pair%:*} must select ${pair##*:} over T3 discovery, got '$out'"
  done
  printf 'zellij\n' > "$CONFIG/backend"
  [ "$(detect '' 2>/dev/null)" = zellij ] || fail 'explicit config/backend must win'
  rm "$CONFIG/backend"
  rm "$CONFIG/t3code-token"
  : > "$LOG"
  [ "$(detect '')" = tmux ] || fail 'a missing credential must not auto-detect T3'
  [ ! -s "$LOG" ] || fail 'unconfigured T3 discovery must make no request'
  pass 'T3 requires explicit selection and does not query the server during runtime detection'
}

test_capture_renders_activity_and_status() {
  local out read
  t3_case capture running
  out=$(t3_run 'fm_backend_t3code_capture thread-live 40')
  [ "$out" = $'[user_message/completed] do the thing\n[assistant_message/completed] done\nt3code: status=running run=run-1' ] \
    || fail "capture should render [type/status] text then the status line, got '$out'"
  out=$(t3_run 'fm_backend_t3code_capture thread-live 1')
  [ "$out" = 't3code: status=running run=run-1' ] || fail "capture must honour the line bound, got '$out'"
  read=$(t3_log_line_of 'r.tool === "t3_thread_read" && r.arguments.view === "activity"')
  [ -n "$read" ] || fail "capture must read the activity view"
  # T3 pages oldest-first, so a thread longer than one page must still show its newest items.
  t3_fake_set 'w.threads["thread-live"].items = Array.from({ length: 250 }, (_, i) => ({ type: "assistant_message", status: "completed", text: `item ${i}` }));'
  out=$(t3_run 'fm_backend_t3code_capture thread-live 3')
  [ "$out" = $'[assistant_message/completed] item 248\n[assistant_message/completed] item 249\nt3code: status=running run=run-1' ] \
    || fail "capture must show the newest items of a long thread, got '$out'"
  t3_run 'fm_backend_t3code_capture thread-gone 40' >/dev/null 2>&1 && fail "capture of a missing thread must fail"
  pass "fm_backend_t3code_capture: renders the activity tail and the thread's status line"
}

test_send_key_mapping() {
  local out interrupt
  t3_case send-key running
  t3_run 'fm_backend_t3code_send_key thread-live Escape; fm_backend_t3code_send_key thread-live C-c' || fail "Escape and C-c should succeed"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_interrupt" ] || fail "Escape and C-c must each call t3_thread_interrupt, got '$(t3_dispatch_types)'"
  interrupt=$(t3_log_line_of 'r.tool === "t3_thread_interrupt"')
  [ "$(t3_request "$interrupt" 'r.arguments.threadId')" = thread-live ] || fail "interrupt must name the thread"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_wait"')" -gt "$interrupt" ] || fail "interrupt must be confirmed by T3's run wait"
  t3_run 'fm_backend_t3code_send_key thread-live Enter' || fail "Enter must be a no-op success"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_interrupt" ] || fail "Enter must call nothing"
  out=$(t3_run 'fm_backend_t3code_send_key thread-live C-u' 2>&1) && fail "C-u must be refused"
  assert_contains "$out" "unsupported T3 key 'C-u'" "the refusal must name the key"
  pass "fm_backend_t3code_send_key: Escape and C-c interrupt, Enter no-ops, others refuse"
}

test_send_text_submit_verdicts() {
  local out
  t3_case send-text
  out=$(t3_run 'fm_backend_t3code_send_text_submit thread-live "hello" 3 0.01 0.01')
  [ "$out" = empty ] || fail "an accepted message must report empty, got '$out'"
  t3_world_set 'w.failTools = { t3_thread_send: { code: "thread_busy", message: "turn already queued" } }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit thread-live "hello" 3 0.01 0.01' 2>/dev/null)
  [ "$out" = send-failed ] || fail "a rejected message must report send-failed, got '$out'"
  pass "fm_backend_t3code_send_text_submit: empty on accept, send-failed on rejection"
}

test_status_table() {
  local status expect got down
  t3_case status-table
  for status in preparing:busy:alive queued:busy:alive starting:busy:alive running:busy:alive waiting:busy:alive \
      idle:idle:alive completed:idle:alive interrupted:idle:alive cancelled:idle:alive rolled_back:idle:alive \
      failed:unknown:dead; do
    t3_world "$(t3_thread_json thread-live "${status%%:*}" false)"
    expect=${status#*:}
    got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
    [ "$got" = "$expect" ] || fail "thread status ${status%%:*} should classify $expect, got $got"
  done
  t3_world "$(t3_thread_json thread-live running false)"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-q", kind: "user_input", status: "pending", questions: [] }]'
  [ "$(t3_run 'fm_backend_t3code_probe thread-live')" = blocked ] || fail "a running thread with a pending request must probe blocked"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = idle:alive ] || fail "a thread waiting on a pending request is not busy progress, got $got"
  t3_world "$(t3_thread_json thread-live completed true)"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:missing ] || fail "an archived thread should classify unknown:missing, got $got"
  t3_run 'fm_backend_t3code_target_exists thread-live' && fail "an archived thread must not exist"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = unknown ] || fail "an archived thread's composer is unknown"
  t3_world "$(t3_thread_json thread-live running true)"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:unreadable ] || fail "an archived thread whose run still drains is not proven closed and must classify unknown:unreadable, got $got"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = unknown ] || fail "an archived thread whose run still drains has an unknown composer"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-gone'):$(t3_run 'fm_backend_t3code_agent_state thread-gone')"
  [ "$got" = unknown:missing ] || fail "a thread the verified server lacks should classify unknown:missing, got $got"
  down=$(t3_down_config)
  got="$(FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; printf "%s:%s" "$(fm_backend_t3code_busy_state thread-live)" "$(fm_backend_t3code_agent_state thread-live)"' "$ROOT")"
  [ "$got" = unknown:unreadable ] || fail "an unreachable server should classify unknown:unreadable, got $got"
  t3_world "$(t3_thread_json thread-live completed false)"
  t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:unreadable ] || fail "a failed thread read should classify unknown:unreadable, got $got"
  t3_world_set 'w.failTools = {}'
  t3_run 'fm_backend_t3code_target_exists thread-live' || fail "a live thread must exist"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = empty ] || fail "a live thread's composer is always empty"
  pass "t3code status table: every V2 thread status, a pending request, archived, archived-but-draining, missing, unreachable, and unreadable rows"
}

test_unreadable_thread_defers_like_busy() {
  local got state harness
  t3_case read-failure completed
  t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  [ "$(t3_run 'fm_backend_t3code_busy_state thread-live')" = unknown ] || fail "a failed thread read must leave busy state unknown"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  # A previously idle hook record must not override native uncertainty.
  "$ROOT/bin/fm-busy-event.sh" arm "$state" worker --state idle --source claude-hook --event stop >/dev/null
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  for harness in claude codex; do
    got=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live "$1" worker "$2"' "$harness" "$state")
    [ "$got" = 'unknown t3code-native' ] || fail "$harness must preserve native uncertainty, got $got"
    got=$(t3_run '. "$0/bin/fm-pending-reply-lib.sh"; fm_pending_reply_backend_observation t3code thread-live fm-worker "$1"' "$harness")
    [ "$got" = unknown ] || fail "$harness reply tracking must preserve native uncertainty, got $got"
  done
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    afk_enter "$1"
    inject_msg "worker needs attention" "$1"; rc=$?
    printf "%s:%s:%s" "$rc" "$INJECT_SUBMIT_ATTEMPTED" "$INJECT_LAST_FAILURE"
  ' "$state")
  case "$got" in 1:0:*) ;; *) fail "an unreadable thread must refuse away-mode injection before submitting, got $got" ;; esac
  got=$(t3_run '. "$0/bin/fm-supervise-daemon.sh"; stale_window_is_busy thread-live "$1"; printf "%s" "$?"' "$state")
  [ "$got" = 3 ] || fail "the stale recheck must preserve uncertainty, got $got"
  [ -z "$(t3_dispatch_types)" ] || fail "an unreadable thread must not be sent a message"
  pass "t3code: a failed thread read reports unknown busy state, submits no away-mode injection, and keeps stale rechecks uncertain"
}

# A digest whose T3 reply was lost may already be delivered. Its generation is
# frozen and retried verbatim under its own request id, even after an outage
# longer than an hour, and an event arriving meanwhile goes out in the next
# digest, so every event lands exactly once.
test_daemon_unconfirmed_digest_is_frozen_and_retried_verbatim() {
  local state got
  t3_case daemon-digest-freeze completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_touch_epoch "$(( $(date +%s) - 7200 ))" "$CASE_DIR/two-hours-ago"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=codex
    afk_enter "$1"
    escalate_add "$1" "event-one"
    escalate_add "$1" "event-two"
    escalate_flush "$1"; printf "first=%s\n" "$?"
    find "$1" -type f -exec touch -r "$3" {} +
    escalate_add "$1" "event-three"
    node -e "
const fs = require(\"fs\"), f = process.argv[1], w = JSON.parse(fs.readFileSync(f, \"utf8\"));
const t = w.threads[\"thread-live\"]; t.status = \"completed\"; t.activeRunId = null;
fs.writeFileSync(f, JSON.stringify(w));
" "$2"
    escalate_flush "$1"; printf "second=%s\n" "$?"
  ' "$state" "$T3_FAKE_WORLD" "$CASE_DIR/two-hours-ago" 2>&1)
  assert_contains "$got" "first=1" "an unconfirmed digest is not reported delivered: $got"
  assert_contains "$got" "second=0" "the frozen digest and the next generation are delivered: $got"
  [ ! -s "$state/.subsuper-escalations" ] || fail "every event was delivered, buffer still holds '$(cat "$state/.subsuper-escalations")'"
  [ ! -e "$state/.subsuper-escalations.frozen" ] || fail "a confirmed frozen generation must be cleared"
  [ "$(t3_fake_calls t3_thread_send | node -e '
const ids = require("fs").readFileSync(0, "utf8").trim().split("\n").map((l) => JSON.parse(l).clientRequestId);
process.stdout.write(ids.length === 3 && ids[0] === ids[1] && ids[1] !== ids[2] ? "ok" : ids.join(","));
')" = ok ] || fail "the frozen digest must be retried with its request id, then the new event sent once, got '$(t3_fake_calls t3_thread_send)'"
  node -e '
const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const texts = w.threads["thread-live"].items.filter((i) => i.type === "user_message").map((i) => i.text);
const count = (s) => texts.filter((t) => t.includes(s)).length;
if (count("event-one") !== 1 || count("event-two") !== 1 || count("event-three") !== 1) {
  console.error(JSON.stringify(texts)); process.exit(1);
}
' "$T3_FAKE_WORLD" || fail "each event must reach the supervisor thread exactly once"
  pass "away daemon on T3: an unconfirmed digest is frozen and retried verbatim; a later event goes in the next digest, each event once"
}

# Items buffered behind a frozen digest keep their own undelivered age once
# the frozen digest is delivered after a long outage: the age of the first of
# them, not the outage's age, and not a fresh window that would hide how long
# they have already waited.
test_frozen_flush_keeps_the_next_generation_arrival() {
  local state got age
  t3_case daemon-digest-restamp completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  t3_world_set 'w.dropTools = { t3_thread_send: 1 }'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=codex
    afk_enter "$1"
    escalate_add "$1" "event-one"
    escalate_flush "$1"; printf "first=%s\n" "$?"
    old=$(( $(_now) - 7200 ))
    printf "%s\n" "$old" > "$1/.subsuper-escalations.since"
    { printf "since=%s\n" "$old"; tail -n +2 "$1/.subsuper-escalations.frozen"; } > "$1/frozen.tmp"
    mv "$1/frozen.tmp" "$1/.subsuper-escalations.frozen"
    real_now=$(declare -f _now)
    _now() { echo $(( $(date +%s) - 1740 )); }
    escalate_add "$1" "event-two"
    eval "$real_now"
    escalate_add "$1" "event-three"
    escalate_flush "$1"; printf "second=%s\n" "$?"
    printf "age=%s\n" "$(_oldest_line_age "$1/.subsuper-escalations")"
  ' "$state" 2>&1)
  assert_contains "$got" "first=1" "the lost digest is frozen, not delivered: $got"
  assert_contains "$got" "second=1" "the next generation defers on the supervisor turn the frozen digest started: $got"
  [ "$(cat "$state/.subsuper-escalations")" = "event-two
event-three" ] || fail "only the next generation stays buffered, got '$(cat "$state/.subsuper-escalations")'"
  age=$(printf '%s\n' "$got" | sed -n 's/^age=//p')
  [ "$age" -ge 1740 ] && [ "$age" -lt 1800 ] \
    || fail "items left behind a delivered frozen digest must keep the first one's arrival, not the outage's or a fresh window: $got"
  assert_absent "$state/.subsuper-escalations.next-since" "the next generation's arrival moves into its since-stamp"
  pass "away daemon on T3: a delivered frozen digest leaves the items behind it with the first one's undelivered age"
}

# A supervisor thread waiting on a pending request is not free to take a
# digest: the message would steer the turn that waits on the human, so the
# digest stays buffered until the request is answered.
test_daemon_defers_digest_while_supervisor_waits_on_request() {
  local state got
  t3_case daemon-supervisor-blocked completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-1", kind: "user_input", status: "pending", questions: [] }]'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    afk_enter "$1"
    inject_msg "worker needs attention" "$1"; rc=$?
    printf "%s:%s:%s" "$rc" "$INJECT_SUBMIT_ATTEMPTED" "$INJECT_LAST_FAILURE"
  ' "$state")
  case "$got" in 1:0:deferred*) ;; *) fail "a supervisor thread waiting on a pending request must defer the digest, got $got" ;; esac
  [ -z "$(t3_dispatch_types)" ] || fail "no digest may be sent while the supervisor waits on a request, got '$(t3_dispatch_types)'"
  t3_world_set 'w.threads["thread-live"].runtimeRequests[0].status = "resolved"'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    inject_msg "worker needs attention" "$1"; printf "%s" "$?"
  ' "$state")
  [ "$got" = 0 ] || fail "once the request is answered the digest is delivered, got $got"
  [ "$(t3_dispatch_types)" = t3_thread_send ] || fail "the answered supervisor receives the digest once, got '$(t3_dispatch_types)'"
  pass "away daemon on T3: a supervisor thread waiting on a pending request defers digests until it is answered"
}

# The helper's own entry check resolves symlinks, so a Firstmate root reached
# through a symlinked path still drives T3; a kill that cannot read the
# thread's state fails closed instead of reporting it gone.
test_helper_through_symlinked_root_reaches_t3_and_kill_fails_closed() {
  local link out
  t3_case symlinked-root
  t3_world "$(t3_thread_json thread-live running false)"
  link="$CASE_DIR/root-link"
  ln -s "$ROOT" "$link"
  FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="$CASE_DIR/state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code || exit 1; fm_backend_t3code_kill thread-live' "$link" \
    || fail "a kill through a symlinked Firstmate root must close the thread"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] \
    || fail "a kill through a symlinked root must interrupt, then archive, got '$(t3_dispatch_types)'"
  out=$(t3_run 'fm_backend_t3code_thread_state() { printf "not json"; }; fm_backend_t3code_kill thread-live && echo closed || echo refused')
  [ "$out" = refused ] || fail "a kill whose state read is unparseable must fail closed, got '$out'"
  pass "t3code helper: runs through a symlinked Firstmate root, and a kill that cannot read the thread fails closed"
}

# A stall reported while T3's verdict was unknown is the same stall once T3
# reads idle, so it is settled without a second possible-wedge report.
test_reported_unknown_stall_is_not_escalated_again_when_idle() {
  local state marker
  t3_case housekeeping-unknown-then-idle completed
  t3_unknown completed
  state="$CASE_DIR/state"; mkdir -p "$state"
  marker="$state/.subsuper-stale-worker"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
    "t3_thread_id=thread-live" "harness=claude"
  printf 'working: waiting for results\n' > "$state/worker.status"
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    afk_enter "$1"
    handle_wake "stale: thread-live" "$1"
    printf 1 > "$1/.subsuper-stale-worker"
    housekeeping "$1"
  ' "$state" || fail "unknown housekeeping failed"
  assert_contains "$(cat "$state/.subsuper-escalations")" 'stale persisted 999s (possible wedge): thread-live' \
    "the stall is reported once while T3's verdict is unknown"
  : > "$state/.subsuper-escalations"
  t3_world_set 'w.failTools = {}'
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    housekeeping "$1"
  ' "$state" || fail "idle housekeeping failed"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a stall already reported while unknown must not be reported again once T3 reads idle, got '$(cat "$state/.subsuper-escalations")'"
  assert_absent "$marker" "the idle read settles the already-reported stall"
  pass "away daemon on T3: a stall reported while unknown is not reported again once T3 reads idle"
}

test_kill_interrupts_then_archives_and_tolerates_gone() {
  local archive down
  t3_case kill
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of an idle thread should succeed"
  [ "$(t3_dispatch_types)" = t3_thread_organize ] || fail "kill of an idle thread must only archive, got '$(t3_dispatch_types)'"
  archive=$(t3_log_line_of 'r.tool === "t3_thread_organize"')
  [ "$(t3_request "$archive" 'r.arguments.action')" = archive ] || fail "kill must archive, never delete"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_read" && r.arguments.threadId === "thread-live"')" -gt 0 ] || fail "kill must read the close back"
  t3_world "$(t3_thread_json thread-live running false)"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of a running thread should succeed"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] || fail "kill must interrupt a running turn, then archive, got '$(t3_dispatch_types)'"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-gone' || fail "kill of a thread the server lacks is success"
  [ -z "$(t3_dispatch_types)" ] || fail "a missing thread must call nothing"
  t3_world "$(t3_thread_json thread-live completed true)"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of an archived thread is success"
  [ -z "$(t3_dispatch_types)" ] || fail "an archived thread must call nothing"
  t3_world "$(t3_thread_json thread-live running false)"
  t3_world_set 'w.archiveKeepsRun = true; w.waitTimesOut = true'
  FM_T3CODE_ARCHIVE_TIMEOUT_MS=300 t3_run 'fm_backend_t3code_kill thread-live' >/dev/null 2>&1 && fail "an archive that leaves a run active must fail the kill"
  t3_world "$(t3_thread_json thread-live completed false)"
  t3_world_set 'w.failTools = { t3_thread_organize: { code: "boom", message: "archive failed" } }'
  t3_run 'fm_backend_t3code_kill thread-live' 2>/dev/null && fail "a failed archive must fail the kill"
  down=$(t3_down_config)
  FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_kill thread-live' "$ROOT" 2>/dev/null \
    && fail "an unreachable server must fail the kill"
  pass "fm_backend_t3code_kill: interrupt then archive with a proven close, idempotent on archived and missing, loud on failure"
}

test_dispatcher_routes_and_validates_t3code_meta() {
  local state id out thread=mcp:1b6d0a1e-1e5a-4c2a-9c3b-0123456789ab
  t3_case dispatcher
  t3_world "$(t3_thread_json "$thread" completed false)"
  id=$(t3_uid t3taskz1)
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "harness=claude" "kind=scout" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1"
  out=$(t3_run 'fm_backend_capture t3code "$1" 1' "$thread") || fail "dispatcher capture failed"
  [ "$out" = 't3code: status=completed run=none' ] || fail "dispatcher must route capture to the adapter, got '$out'"
  t3_run 'fm_backend_target_exists t3code "$1"' "$thread" || fail "dispatcher target_exists must route to the adapter"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = idle ] || fail "dispatcher busy_state must route to the adapter"
  [ "$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = alive ] || fail "dispatcher agent_state must route to the adapter"
  [ "$(t3_run 'fm_backend_composer_state t3code "$1" fm-x' "$thread")" = empty ] || fail "dispatcher composer_state must route to the adapter"
  [ "$(t3_run 'fm_backend_send_text_submit t3code "$1" hi 1 0 0 fm-x' "$thread")" = empty ] || fail "dispatcher send_text_submit must route to the adapter"
  out=$(t3_run 'fm_backend_validate_task_endpoint "$1" "$2" && printf "%s %s" "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"' "$state/$id.meta" "$id") \
    || fail "a well-formed t3code record must validate: $out"
  [ "$out" = "t3code $thread" ] || fail "validation must bind the thread id as the target, got '$out'"
  [ "$(t3_run 'fm_backend_resolve_selector "$1" "$2"' "fm-$id" "$state")" = "$thread" ] || fail "fm-<id> must resolve to t3_thread_id"
  [ "$(t3_run 'fm_backend_of_selector "$1" "$1" "$2"' "$thread" "$state")" = t3code ] || fail "a raw thread id selector must inherit backend=t3code"
  fm_write_meta "$state/$id.meta" "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "backend=t3code"
  out=$(t3_run 'fm_backend_validate_task_endpoint "$1" "$2"' "$state/$id.meta" "$id" 2>&1) && fail "a record without t3_thread_id must refuse"
  assert_contains "$out" "missing t3_thread_id" "the refusal must name the missing field"
  fm_write_meta "$state/$id.meta" "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "backend=t3code" "t3_thread_id=thread;rm"
  t3_run 'fm_backend_validate_task_endpoint "$1" "$2"' "$state/$id.meta" "$id" 2>/dev/null && fail "a thread id outside the id charset must refuse"
  [ "$(t3_run 'fm_backend_required_tools t3code')" = 'node treehouse' ] || fail "t3code requires node and treehouse"
  t3_run 'fm_backend_has_push t3code' || fail "t3code pushes through its bounded t3_thread_wait event wait"
  [ "$(t3_run 'fm_backend_event_session t3code "$1"' "$thread")" = t3code ] || fail "every T3 thread shares the home's one event session"
  [ "$(t3_run 'fm_backend_transition_target t3code t3code "$1"' "$thread")" = "$thread" ] || fail "a T3 transition names the thread id itself"
  pass "fm-backend dispatcher: routes every t3code primitive, validates and resolves t3_thread_id records, and joins the push wait"
}

test_harness_admission_and_typing_refusals() {
  local op out
  t3_case shared-spawn
  : > "$LOG"
  if out=$(t3_run 'fm_backend_t3code_send_literal thread-live text' 2>&1); then
    fail 'launch-time typing must refuse on T3'
  fi
  [ "$out" = 'error: backend=t3code has no pane to type into' ] || fail "the typing refusal changed: $out"
  [ ! -s "$LOG" ] || fail 'refused typing must not dispatch or read a thread'
  t3_run 'fm_backend_send_key t3code thread-live Enter' || fail 'runtime Enter remains a no-op'
  t3_run 'fm_backend_validate_harness t3code claude; fm_backend_validate_harness t3code codex; fm_backend_validate_harness t3code pi; fm_backend_validate_harness t3code agy' || fail 'T3 supported harnesses changed'
  for op in opencode pi-signed grok kimi cursor gemini muse rovo omp devin; do
    if out=$(t3_run 'fm_backend_validate_harness t3code "$1"' "$op" 2>&1); then fail "T3 must refuse harness $op"; fi
    assert_contains "$out" "not '$op'" 'harness refusal must name the unsupported adapter'
  done
  pass 'T3 harness admission refuses every non-T3 adapter and launch-time typing refuses without a thread read'
}

test_busy_classify_trusts_native_idle_and_busy() {
  local state id out
  t3_case busy-classify running
  id=$(t3_uid t3busyz1)
  state="$CASE_DIR/state"; mkdir -p "$state"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "busy t3code-native" ] || fail "a running t3code thread with no record must classify busy t3code-native, got '$out'"
  t3_world "$(t3_thread_json thread-live completed false)"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "idle t3code-native" ] || fail "a finished t3code thread with no record must classify idle t3code-native, got '$out'"
  t3_world "$(t3_thread_json thread-live failed false)"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "unknown t3code-native" ] || fail "a failed run must preserve native uncertainty, got '$out'"
  pass "fm_busy_classify: t3code native busy, idle, and unknown are trusted without a record"
}

test_stale_classifier_resolves_t3_thread() {
  local state out declaration
  t3_case stale-task-mapping
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live"
  for declaration in 'paused: waiting for upstream release' 'captain-held: awaiting captain review'; do
    printf '%s\n' "$declaration" > "$state/worker.status"
    out=$(t3_run '. "$0/bin/fm-supervise-daemon.sh"; classify_stale thread-live "$1"' "$state")
    assert_contains "$out" "pause|" "a T3 thread must resolve its task's declared wait"
    assert_contains "$out" "$declaration" "stale classification must read the task status"
  done
  pass "T3 stale lookup honors paused and captain-held declarations"
}

test_native_restart_rearms_undelivered_stale_warning() {
  local session state home marker first out
  for session in completed failed; do
    t3_case "restart-unknown-$session" "$session"
    t3_unknown "$session"
    home="$CASE_DIR/home"; state="$home/state"
    mkdir -p "$state"
    marker="$state/.subsuper-stale-worker"
    fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
      "t3_thread_id=thread-live" "harness=claude"
    printf 'working: waiting for results\n' > "$state/worker.status"
    (
      export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG"
      export FM_TEST_HARNESS=grok
      export FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5 FM_MAX_DEFER_SECS=0
      "$ROOT/bin/fm-afk-launch.sh" enter --words 'supervise pending work' >/dev/null \
        && "$ROOT/bin/fm-afk-launch.sh" start-native || exit 1
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1000; }
        LOG="$1/daemon.log"
        handle_wake "stale: thread-live" "$1"
        printf 1 > "$1/.subsuper-stale-worker"
        housekeeping "$1"
      ' "$state" || exit 1
      [ -s "$state/.subsuper-escalations" ] || exit 1
      # The native daemon has stopped without delivering its buffer. Stop keeps
      # the delivery buffer for the return/catch-up path but ends the session's
      # per-task episode state: the stale clock and its report marker are gone.
      "$ROOT/bin/fm-afk-launch.sh" stop || exit 1
      [ -s "$state/.subsuper-escalations" ] || exit 1
      [ ! -e "$state/.subsuper-reported-stale-worker" ] || exit 1
      [ ! -e "$marker" ] || exit 1
      # A warning already delivered for another condition is the same
      # session-scoped episode state; the next entry clears it too.
      printf 900 > "$state/.subsuper-reported-stale-delivered"
      "$ROOT/bin/fm-afk-launch.sh" enter --words 'supervise pending work' >/dev/null || exit 1
      first=$(cat "$state/.subsuper-escalations")
      # Failed startup must restore both the queue and the markers it captured.
      bash -c '
        . "$0/bin/fm-afk-launch.sh"
        fm_afk_launch_record_write() { return 1; }
        ! fm_afk_launch_main start-native
      ' "$ROOT" || exit 1
      [ "$(cat "$state/.subsuper-escalations")" = "$first" ] || exit 1
      [ -f "$state/.subsuper-reported-stale-delivered" ] || exit 1
      "$ROOT/bin/fm-afk-launch.sh" start-native || exit 1
      assert_absent "$state/.subsuper-escalations" "fresh startup must discard the old queue"
      assert_absent "$state/.subsuper-reported-stale-worker" "discarding an undelivered warning must re-arm reporting"
      assert_absent "$state/.subsuper-reported-stale-delivered" "startup must drop the prior session's suppression markers"
      [ ! -e "$marker" ] || fail "restart must drop the prior session's stale clock"
      out=$(t3_run 'fm_backend_t3code_busy_state thread-live')
      [ "$out" = unknown ] || fail "the restarted thread must remain unknown"
      # The still-unknown thread is re-derived on THIS session's fresh clock: a
      # new stale wake opens a new episode at 1000, so the recheck reports its
      # own 100s, never the prior session's 999s.
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1000; }
        LOG="$1/daemon.log"
        handle_wake "stale: thread-live" "$1"
        housekeeping "$1"
        _now() { printf 1100; }
        housekeeping "$1"
        housekeeping "$1"
      ' "$state" || exit 1
      [ "$(cat "$marker")" = 1000 ] || fail "the new session must restart the stale clock"
      [ "$(wc -l < "$state/.subsuper-escalations" | tr -d "[:space:]")" = 1 ] \
        || fail "persistent uncertainty must queue exactly one replacement warning"
      assert_contains "$(cat "$state/.subsuper-escalations")" \
        'stale persisted 100s (possible wedge): thread-live' "restart must re-derive the stale condition on a fresh clock"
      # Once that replacement is delivered, uncertainty must not report again.
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1200; }
        LOG="$1/daemon.log"
        inject_msg() { printf "%s\n" "$1" >> "$2/delivered.log"; }
        escalate_flush "$1" || exit 1
        housekeeping "$1"
        housekeeping "$1"
      ' "$state" || exit 1
      [ ! -s "$state/.subsuper-escalations" ] || fail "a delivered warning must stay suppressed"
      [ "$(wc -l < "$state/delivered.log" | tr -d "[:space:]")" = 1 ] || exit 1
    ) || fail "$session restart lost or duplicated the stale warning"
  done
  pass "native restart clears session episode state and re-derives T3 stale warnings once on a fresh clock"
}

test_housekeeping_preserves_unknown_stale_recheck() {
  local session state marker out first
  for session in completed failed; do
    t3_case "housekeeping-unknown-$session" "$session"
    t3_unknown "$session"
    state="$CASE_DIR/state"; mkdir -p "$state"
    marker="$state/.subsuper-stale-worker"
    fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
      "t3_thread_id=thread-live" "harness=claude"
    printf 'working: waiting for results\n' > "$state/worker.status"
    out=$(t3_run 'fm_backend_t3code_busy_state thread-live')
    [ "$out" = unknown ] || fail "$session fixture must have unknown busy state, got $out"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      afk_enter "$1"
      handle_wake "stale: thread-live" "$1"
      printf 1 > "$1/.subsuper-stale-worker"
      housekeeping "$1"
    ' "$state" || fail "$session housekeeping failed"
    assert_present "$marker" "$session uncertainty must preserve the pending stale recheck"
    [ "$(cat "$marker")" = 1 ] || fail "$session uncertainty must not reset stale aging"
    assert_contains "$(cat "$state/.subsuper-escalations")" \
      'stale persisted 999s (possible wedge): thread-live' \
      "$session uncertainty must report the overdue possible wedge"
    first=$(cat "$state/.subsuper-escalations")
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
      housekeeping "$1"
    ' "$state" || fail "repeated $session housekeeping failed"
    [ "$(cat "$state/.subsuper-escalations")" = "$first" ] \
      || fail "$session uncertainty must not grow the escalation buffer on repeated passes"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "post-delivery $session housekeeping failed"
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "$session uncertainty must not repeat the alert after the buffer is delivered"
    assert_present "$marker" "$session recheck must remain pending after reporting"

    # A transient read failure is uncertainty, not thread removal.
    t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
      handle_wake "stale: thread-live" "$1"
    ' "$state" || fail "read-failure $session housekeeping failed"
    t3_unknown "$session"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "post-read-failure $session housekeeping failed"
    assert_present "$marker" "a transient $session read failure must keep the stale recheck pending"
    assert_present "$state/.subsuper-reported-stale-worker" "a transient $session read failure must keep the report marker"
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "a transient $session read failure must not report the same wedge again"

    # Only positive resumed-work proof can clear the retained marker.
    t3_world_set 'w.failTools = {}; w.threads["thread-live"].status = "running"; w.threads["thread-live"].activeRunId = "run-1"'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "resumed $session housekeeping failed"
    assert_absent "$marker" "a confirmed running thread must clear stale tracking"
    # A subsequent unknown condition must report again after resumed work.
    FM_T3_STATUS="$session" t3_world_set 'w.threads["thread-live"].status = process.env.FM_T3_STATUS; w.threads["thread-live"].activeRunId = null'
    t3_unknown "$session"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "rearmed $session housekeeping failed"
    assert_contains "$(cat "$state/.subsuper-escalations")" 'possible wedge' \
      "$session uncertainty after resumed work must re-arm reporting"
    t3_world_set 'w.failTools = {}; delete w.threads["thread-live"]'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "gone $session housekeeping failed"
    assert_absent "$marker" "a gone thread must clear stale tracking"
    assert_absent "$state/.subsuper-reported-stale-worker" "a gone thread must re-arm reporting"
    t3_world "$(t3_thread_json thread-live "$session" true)"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "archived $session housekeeping failed"
    assert_absent "$marker" "an archived thread must clear stale tracking"
    [ ! -s "$state/.subsuper-escalations" ] || fail "an archived $session thread must not report a possible wedge"
    t3_world "$(t3_thread_json thread-live "$session" false)"
    t3_unknown "$session"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "recreated $session housekeeping failed"
    assert_contains "$(cat "$state/.subsuper-escalations")" 'possible wedge' \
      "$session uncertainty after a dead thread must re-arm reporting"
  done
  pass "away housekeeping preserves unknown stale rechecks and reports possible wedges until work resumes"
}

# Drive the real watcher with an unchanged transcript and an expired wedge
# timer. The pipeline fixture binds to a real repository's branch and HEAD,
# so fm-crew-state.sh performs its ordinary run attribution.
# [turn] is `hung` to age the latest turn boundary past the busy-turn bound.
test_t3_stale_watcher() {  # <thread-status> <absorb|surface|dead> [harness] [fresh] [turn]
  local session=$1 expected=$2 harness=${3:-codex} state fb hash out _
  local fresh=${4:-} turn=${5:-} busy_bound=3600 turn_at
  local thread=mcp:6a0e1f2b-3c4d-4a5b-8c6d-0123456789ab key
  key=$(window_key "$thread")
  t3_case "watch-$session-$harness-$fresh-$turn" "$session"
  t3_world "$(t3_thread_json "$thread" "$session" false)"
  # The spawn record below is aged past the bound, so only T3's own run
  # boundary can keep a running thread under it.
  turn_at=$(node -e 'process.stdout.write(new Date().toISOString())')
  [ "$turn" != hung ] || turn_at=2000-01-01T00:00:00.000Z
  FM_T3_TURN_AT="$turn_at" t3_world_set 'const run = Object.values(w.threads)[0].runs[0]; run.startedAt = process.env.FM_T3_TURN_AT; run.completedAt = Object.values(w.threads)[0].activeRunId ? null : process.env.FM_T3_TURN_AT'

  state="$CASE_DIR/state"; fb="$CASE_DIR/fakebin"; out="$CASE_DIR/watch.out"
  mkdir -p "$state" "$fb" "$CASE_DIR/data"
  fm_git_init_commit "$REPO"
  git -C "$REPO" checkout -qb fm/worker
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
    "t3_thread_id=$thread" "worktree=$REPO" "project=$REPO" "harness=$harness" "kind=ship"
  if [ "$fresh" = fresh ]; then
    busy_bound=999999
  else
    touch -t 200001010000 "$state/worker.meta"
  fi
  # No validation run is attributed: the deferral reads the T3 thread alone.
  : > "$CASE_DIR/run.toon"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'axi status'*) cat "$FM_T3_TEST_RUN" ;;
  'daemon status') printf 'daemon running (pid 4242)\n' ;;
esac
SH
  chmod +x "$fb/no-mistakes"
  hash=$(t3_run 'fm_backend_capture t3code "$1" 40' "$thread")
  hash=$(printf '%s' "$hash" | { if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi; })
  printf '%s' "$hash" > "$state/.hash-$key"
  printf '%s' "$hash" > "$state/.stale-$key"
  printf '3\n' > "$state/.count-$key"
  printf '1\n' > "$state/.stale-since-$key"
  printf '3\n' > "$state/.wedge-escalations-$key"
  PATH="$fb:$PATH" FM_T3_TEST_RUN="$CASE_DIR/run.toon" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$CASE_DIR/data" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_BUSY_TURN_MAX_SECS="$busy_bound" \
    FM_STALE_ESCALATE_SECS=1 FM_WEDGE_DEMAND_INSPECT_COUNT=3 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  WATCH_PID=$!
  for _ in $(seq 1 600); do
    kill -0 "$WATCH_PID" 2>/dev/null || break
    if [ "$fresh" = fresh ] && [ ! -e "$state/.stale-since-$key" ]; then
      fail "an unknown busy verdict erased the errored thread's pending recheck"
    fi
    if [ "$expected" = absorb ] && [ "$(cat "$state/.stale-since-$key" 2>/dev/null)" != 1 ] \
        && [ -s "$state/.stale-since-$key" ]; then break; fi
    sleep 0.1
  done
  if [ "$expected" = absorb ]; then
    kill -0 "$WATCH_PID" 2>/dev/null || fail "a running T3 session woke firstmate: $(cat "$out")"
    [ "$(cat "$state/.stale-since-$key" 2>/dev/null)" != 1 ] || fail "watcher never reset the expired timer"
    # Like the other deferrals, the consult resets the idle timer and leaves
    # the escalation count to the next transcript change.
    assert_absent "$state/.wake-queue" "a running T3 session must not queue a wake"
    kill "$WATCH_PID" 2>/dev/null || true
  elif [ "$expected" = dead ]; then
    # A stopped or failed session is a dead agent: the shared dead-record probe
    # reports it once instead of aging it on the wedge ladder.
    assert_contains "$(cat "$out")" 'agent dead' "a stopped or failed T3 session must be reported as a dead agent"
  else
    assert_contains "$(cat "$out")" 'demand-deep-inspection' "a T3 thread that is not running must still escalate"
  fi
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
  pass "T3 stale watcher: harness=$harness status=$session turn=${turn:-fresh} -> $expected"
}

test_control_lib_tables() {
  bash -c '. "$0/bin/fm-control-lib.sh"; fm_control_backend_supports_key t3code Escape && fm_control_backend_supports_key t3code Enter && fm_control_backend_supports_key t3code C-c && ! fm_control_backend_supports_key t3code C-u && fm_control_backend_state_verified t3code' "$ROOT" \
    || fail "control-lib must accept Enter/Escape/C-c, refuse C-u, and treat t3code as state-verified"
  bash -c '. "$0/bin/fm-control-lib.sh"; fm_control_backend_relaunch_supported tmux && fm_control_backend_relaunch_supported herdr && ! fm_control_backend_relaunch_supported t3code' "$ROOT" \
    || fail "control-lib must keep replacement launches on tmux and herdr and refuse them on t3code"
  pass "fm-control-lib: t3code key set, state-verified, and no-replacement membership"
}

# A recorded t3code scout for the control plane: the fake thread in the given
# V2 status, the ordinary meta lines, and a brief so relaunch's own checks are
# the ones that decide.
make_t3_control_task() {  # <case-name> <id> <thread-id> <thread-status> [harness]
  t3_case "$1" "$4"
  t3_world "$(t3_thread_json "$3" "$4" false)"
  CTRL_PROJ="$CASE_DIR/project"; CTRL_WT="$CASE_DIR/wt"; CTRL_DATA="$CASE_DIR/data"; CTRL_STATE="$CASE_DIR/state"
  fm_git_worktree "$CTRL_PROJ" "$CTRL_WT" "fm/$2"
  mkdir -p "$CTRL_DATA/$2" "$CTRL_STATE" "$CASE_DIR/home/state"
  write_spawn_brief "$CTRL_DATA" "$2"
  touch "$CTRL_STATE/.last-watcher-beat"
  fm_write_meta "$CTRL_STATE/$2.meta" \
    "window=fm-$2" "endpoint_task_id=$2" "worktree=$CTRL_WT" "project=$CTRL_PROJ" \
    "harness=${5:-claude}" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=t3code" "t3_thread_id=$3" "t3_project_id=proj-1" \
    "decisions_reviewed=1" "decision_keys="
}

run_t3_control() {  # <id> <verb> [args...]
  FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=3 FM_CONTROL_LAUNCH_WAIT=1 \
    "$ROOT/bin/fm-control.sh" "$@" 2>&1
}

test_control_exit_refused_before_any_call() {
  local id out rc thread=mcp:7a1b2c3d-4e5f-4a6b-8c7d-0123456789ab
  id=$(t3_uid t3exitz1)
  make_t3_control_task control-exit "$id" "$thread" running
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 1 "$rc" "exit on a t3code task must refuse"$'\n'"$out"
  assert_contains "$out" "offers no session stop (t3_thread_session)" "the refusal must name the missing session stop"
  assert_contains "$out" "'interrupt' ends the running turn" "the refusal must name the verb that works"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused exit must send nothing to T3, not even an interrupt, got '$(t3_dispatch_types)'"
  assert_present "$CTRL_STATE/$id.meta" "a refused exit preserves the task record"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = busy ] || fail "the running turn must be untouched"
  out=$(run_t3_control "$id" interrupt); rc=$?
  expect_code 0 "$rc" "interrupt on a t3code task should succeed"$'\n'"$out"
  case "$(t3_dispatch_types)" in t3_thread_interrupt*) ;; *) fail "interrupt must call t3_thread_interrupt, got '$(t3_dispatch_types)'" ;; esac
  assert_contains "$out" "cancel=confirmed" "T3's own confirmation of the run's end must reach the interrupt verdict"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread"):$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = idle:alive ] \
    || fail "an interrupted thread is idle and alive"
  pass "fm-control.sh backend=t3code: exit refuses before any call on a T3 without a session stop; interrupt ends the turn natively"
}

t3_stop_records() {  # -> the number of retained session-stop request ids
  find "$CTRL_STATE/t3code-stops" -type f 2>/dev/null | wc -l | tr -d ' '
}

# On a T3 that offers t3_thread_session (the captain's fork), exit stops the
# running turn and the agent session in one call, keeps the thread, and needs
# no interrupt or typed exit command. A second exit is a new request that
# finds nothing live.
test_control_exit_stops_the_session() {
  local id out rc thread=mcp:9c3d4e5f-6a7b-4c8d-9e0f-23456789abcd first second
  id=$(t3_uid t3exitstop1)
  make_t3_control_task control-exit-stop "$id" "$thread" running
  FM_T3_THREAD="$thread" t3_world_set 'w.sessionStop = true; w.threads[process.env.FM_T3_THREAD].providerSessions = ["psess:1"]'
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "exit on a T3 with a session stop should succeed"$'\n'"$out"
  assert_contains "$out" "stopped $id harness=claude backend=t3code endpoint=$thread" "exit must report the stopped agent and its kept endpoint"
  [ "$(t3_dispatch_types)" = t3_thread_session ] || fail "exit must be one session stop, with no interrupt or typed command, got '$(t3_dispatch_types)'"
  first=$(t3_fake_calls t3_thread_session)
  [ "$(printf '%s' "$first" | node -e 'const a = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write(a.threadId + "|" + a.action)')" = "$thread|stop" ] \
    || fail "the stop must name the task's thread and action stop, got '$first'"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread"):$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = idle:alive ] \
    || fail "a stopped thread is idle and kept, ready for its next message"
  assert_equals 0 "$(t3_stop_records)" "a proven stop retains no request id"
  assert_present "$CTRL_STATE/$id.meta" "exit preserves the task record"
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "a second exit should succeed"$'\n'"$out"
  assert_contains "$out" "already-stopped $id" "a second exit finds no live session"
  second=$(t3_fake_calls t3_thread_session | tail -n 1)
  [ "$(printf '%s\n%s' "$first" "$second" | node -e 'const [a, b] = require("fs").readFileSync(0, "utf8").split("\n").map((l) => JSON.parse(l).clientRequestId); process.stdout.write(String(a !== b && a.startsWith("fm-stop-")))')" = true ] \
    || fail "a new exit after a proven stop must send a new request id, got '$first' then '$second'"
  pass "fm-control.sh exit backend=t3code: the fork's session stop ends the turn and session, keeps the thread, and a repeat is already-stopped"
}

test_control_exit_failed_run_stops_the_session() {
  local id out rc thread=mcp:1e5f6a7b-8c9d-4e0f-9a1b-456789abcdef
  id=$(t3_uid t3exitfailed1)
  make_t3_control_task control-exit-failed "$id" "$thread" failed
  FM_T3_THREAD="$thread" t3_world_set 'w.sessionStop = true; w.threads[process.env.FM_T3_THREAD].providerSessions = ["psess:failed"]'
  assert_equals dead "$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" "a failed run reads dead even with an attached session"
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "exit must stop a failed thread's attached session"$'\n'"$out"
  assert_contains "$out" "stopped $id harness=claude" "exit must report actual session detachment"
  assert_equals t3_thread_session "$(t3_dispatch_types)" "a failed run must reach the native session stop"
  FM_T3_THREAD="$thread" node -e 'const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); if (w.threads[process.env.FM_T3_THREAD].providerSessions.length !== 0) process.exit(1)' "$T3_FAKE_WORLD" \
    || fail "exit left the failed thread's provider session attached"
  assert_present "$CTRL_STATE/$id.meta" "exit preserves the failed task record"
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "a repeat exit on the failed thread should succeed"$'\n'"$out"
  assert_contains "$out" "already-stopped $id" "the repeat must prove no session remains"
  assert_equals 0 "$(t3_stop_records)" "proven failed-thread stops retain no request id"
  pass "fm-control.sh exit backend=t3code: a failed run still detaches its session and keeps its thread"
}

# A stop whose reply is lost may have landed: exit reports it unconfirmed and
# keeps the request id, so the retry replays T3's original result rather than
# stopping anything new.
test_control_exit_lost_stop_reply_retries_the_same_request() {
  local id out rc thread=mcp:0d4e5f6a-7b8c-4d9e-8f0a-3456789abcde ids
  id=$(t3_uid t3exitlost1)
  make_t3_control_task control-exit-lost "$id" "$thread" running
  FM_T3_THREAD="$thread" t3_world_set 'w.sessionStop = true; w.threads[process.env.FM_T3_THREAD].providerSessions = ["psess:1"]; w.dropReplyTools = { t3_thread_session: 1 }'
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 1 "$rc" "a lost stop reply must not report success"$'\n'"$out"
  assert_contains "$out" "exit=unconfirmed" "the lost reply must be reported unconfirmed"
  assert_equals 1 "$(t3_stop_records)" "an unproven stop keeps its request id"
  touch -t 202001010000 "$CTRL_STATE"/t3code-stops/*
  FM_T3_THREAD="$thread" t3_world_set 'w.threads[process.env.FM_T3_THREAD].providerSessions = ["psess:new"]'
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "the retry should succeed"$'\n'"$out"
  assert_contains "$out" "stopped $id" "the replayed result reports the session the first request stopped"
  ids=$(t3_fake_calls t3_thread_session | node -e 'process.stdout.write(String(new Set(require("fs").readFileSync(0, "utf8").trim().split("\n").map((l) => JSON.parse(l).clientRequestId)).size))')
  assert_equals 1 "$ids" "the delayed retry must reuse the first request id"
  FM_T3_THREAD="$thread" node -e 'const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const sessions = w.threads[process.env.FM_T3_THREAD].providerSessions; if (sessions.length !== 1 || sessions[0] !== "psess:new") process.exit(1)' "$T3_FAKE_WORLD" \
    || fail "the delayed retry stopped the newly opened session"
  assert_equals 0 "$(t3_stop_records)" "the proven retry clears the retained id"
  pass "fm-control.sh exit backend=t3code: a lost stop reply is unconfirmed, and the retry replays the same request"
}

test_control_relaunch_refused_before_any_dispatch() {
  local id out rc thread=mcp:8b2c3d4e-5f6a-4b7c-9d8e-123456789abc fb
  id=$(t3_uid t3relaunchz1)
  make_t3_control_task control-relaunch "$id" "$thread" running
  out=$(run_t3_control "$id" relaunch --note "why"); rc=$?
  expect_code 1 "$rc" "relaunch on a t3code task must refuse"$'\n'"$out"
  assert_contains "$out" "keeps its conversation" "the refusal must name why no fresh agent can replace it"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused relaunch must send nothing to T3, got '$(t3_dispatch_types)'"
  assert_present "$CTRL_STATE/$id.meta" "a refused relaunch preserves the task record"
  assert_absent "$CTRL_STATE/$id.control-relaunch" "a refused relaunch opens no transaction journal"
  [ "$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = alive ] || fail "the running agent must be untouched"
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$CTRL_WT" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" --relaunch 2>&1 ); rc=$?
  expect_code 1 "$rc" "fm-spawn --relaunch on a t3code task must refuse on its own"$'\n'"$out"
  assert_contains "$out" "cannot launch a replacement agent" "the launch owner's refusal must name the missing replacement"
  [ -z "$(t3_dispatch_types)" ] || fail "the launch owner's refusal must send nothing to T3, got '$(t3_dispatch_types)'"
  pass "fm-control.sh relaunch backend=t3code: refused before anything is stopped, by the control plane and by the launch owner"
}

# An agy worker's thread is an ordinary T3 thread, so interrupt, exit, and the
# relaunch refusal behave exactly as for the other T3 harnesses.
test_control_agy_thread_interrupt_exit_and_relaunch() {
  local id out rc thread=mcp:5a6b7c8d-9e0f-4a1b-8c2d-6789abcdef01
  id=$(t3_uid t3agyctlz1)
  make_t3_control_task control-agy "$id" "$thread" running agy
  FM_T3_THREAD="$thread" t3_world_set 'w.sessionStop = true; w.threads[process.env.FM_T3_THREAD].providerSessions = ["psess:agy"]'
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = busy ] || fail "a running agy thread reads busy from T3's status"
  out=$(run_t3_control "$id" interrupt); rc=$?
  expect_code 0 "$rc" "interrupt on an agy t3code task should succeed"$'\n'"$out"
  case "$(t3_dispatch_types)" in t3_thread_interrupt*) ;; *) fail "interrupt must call t3_thread_interrupt, got '$(t3_dispatch_types)'" ;; esac
  assert_contains "$out" "cancel=confirmed" "T3's confirmation of the run's end must reach the interrupt verdict"
  : > "$LOG"
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 0 "$rc" "exit on an agy t3code task should succeed"$'\n'"$out"
  assert_contains "$out" "stopped $id harness=agy backend=t3code endpoint=$thread" "exit must report the stopped agy agent and its kept endpoint"
  [ "$(t3_dispatch_types)" = t3_thread_session ] || fail "exit must be one session stop with no typed /quit, got '$(t3_dispatch_types)'"
  : > "$LOG"
  out=$(run_t3_control "$id" relaunch --note "why"); rc=$?
  expect_code 1 "$rc" "relaunch on an agy t3code task must refuse"$'\n'"$out"
  assert_contains "$out" "keeps its conversation" "the refusal must name why no fresh agent can replace it"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused relaunch must send nothing to T3, got '$(t3_dispatch_types)'"
  assert_present "$CTRL_STATE/$id.meta" "control verbs preserve the agy task record"
  pass "fm-control.sh backend=t3code agy: interrupt and exit act natively on the thread and relaunch is refused, as for every T3 harness"
}

test_spawn_codex_refuses_tracked_codex_config() {
  local proj wt data state id out rc fb
  id=$(t3_uid t3codextrk1)
  t3_case spawn-codex-tracked
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$proj/.codex" "$data/$id" "$state" "$CASE_DIR/home/state"
  printf '[shell_environment_policy]\ninherit = "all"\n' > "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track codex config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a codex t3code spawn must refuse a project that tracks .codex/config.toml"$'\n'"$out"
  assert_contains "$out" ".codex/config.toml" "the refusal must name the tracked file"
  assert_contains "$out" "[shell_environment_policy]" "the refusal must name the policy table"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code codex: refuses to overwrite a project's tracked .codex/config.toml before any mutation"
}

test_spawn_codex_preserves_tracked_codex_config() {
  local proj wt data state id out rc fb neutral original
  t3_require_tomllib test_spawn_codex_preserves_tracked_codex_config || return 0
  id=$(t3_uid t3codextrk2)
  t3_task_id "$id"
  t3_case spawn-codex-tracked-compatible
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$proj/.codex" "$data/$id" "$state" "$CASE_DIR/home/state"
  original="$CASE_DIR/original.toml"
  printf '# Project settings, preserved verbatim\r\nmodel = "gpt-5.6-sol"\r\n[features]\r\n# shell_environment_policy in a comment is harmless\r\nweb_search_request = true' > "$original"
  cp "$original" "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track codex config"
  git -C "$proj" push -q origin main
  git -C "$wt" merge --ff-only -q main
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
  expect_code 0 "$rc" "a codex t3code spawn must accept compatible tracked configuration"$'\n'"$out"
  [ "$(t3_toml_env "$wt/.codex/config.toml" FM_TASK_ID)" = "$id" ] || fail "tracked config must deliver FM_TASK_ID"
  "$T3_PYTHON" - "$original" "$wt/.codex/config.toml" <<'CHECK'
import pathlib, sys, tomllib
original, installed = (pathlib.Path(p).read_bytes() for p in sys.argv[1:])
assert installed.startswith(original), "project bytes must remain an unchanged prefix"
assert tomllib.loads(installed.decode())["model"] == "gpt-5.6-sol"
CHECK
  expect_code 0 $? "merged config must be valid TOML and retain the project settings"
  t3_verify_live_codex_env "$wt" "$id" "$CASE_DIR/codex-home" || fail "installed Codex failed the tracked configuration guard"
  [ -z "$(git -C "$proj" status --porcelain -- .codex/config.toml)" ] || fail "the primary checkout must not inherit the overlay"
  [ "$(git -C "$proj" ls-files -v -- .codex/config.toml)" = "H .codex/config.toml" ] || fail "skip-worktree must stay private to the leased worktree"
  [ -z "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "the environment overlay must not appear as a tracked edit"
  printf 'worker change\n' > "$wt/worker.txt"
  git -C "$wt" add -A
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -qam "worker change"
  git -C "$wt" show HEAD:.codex/config.toml > "$CASE_DIR/committed.toml"
  cmp -s "$original" "$CASE_DIR/committed.toml" || fail "git add -A and commit -a must not commit the environment overlay"
  printf 'report\n' > "$data/$id/report.md"
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$state/$id.meta"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 ); rc=$?
  expect_code 0 "$rc" "teardown must restore the tracked config"$'\n'"$out"
  cmp -s "$original" "$wt/.codex/config.toml" || fail "cleanup must restore the exact tracked bytes"
  [ -z "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "cleanup must leave the tracked config clean"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$wt" || fail "repeated cleanup must succeed"
  cmp -s "$original" "$wt/.codex/config.toml" || fail "repeated cleanup changed tracked bytes"
  printf '\n# visible after cleanup\n' >> "$wt/.codex/config.toml"
  [ -n "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "cleanup must restore ordinary Git tracking"
  pass "fm-spawn.sh backend=t3code: compatible tracked Codex config launches, stays out of commits, and survives cleanup"
}

test_tracked_codex_overlay_recovery() {
  local proj out rc original unicode_value
  t3_require_tomllib test_tracked_codex_overlay_recovery || return 0
  t3_case codex-overlay-recovery
  proj="$CASE_DIR/project"
  fm_git_init_commit "$proj"
  mkdir "$proj/.codex"
  original="$CASE_DIR/original.toml"
  printf 'model = "gpt-5.6-sol"\n' > "$original"
  cp "$original" "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm config
  unicode_value=$'space "quote" \\ path-🧭\nnext line'
  "$ROOT/bin/fm-t3code-codex-env.sh" install "$proj" FM_TASK_ID=recovery "FM_HOME=$unicode_value" || fail "install recovery overlay"
  [ "$(t3_toml_env "$proj/.codex/config.toml" FM_HOME)" = "$unicode_value" ] || fail "TOML encoding must preserve Unicode, quotes, backslashes, and newlines"
  printf '\n# worker edit\n' >> "$proj/.codex/config.toml"
  cp "$proj/.codex/config.toml" "$CASE_DIR/edited.toml"
  out=$("$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" 2>&1); rc=$?
  expect_code 1 "$rc" "cleanup must refuse unexpected configuration edits"
  assert_contains "$out" "configuration changed" "cleanup must explain the conflict"
  cmp -s "$CASE_DIR/edited.toml" "$proj/.codex/config.toml" || fail "refused cleanup must preserve edits"
  # Simulate interruption after restoring the file but before restoring Git flags.
  cp "$original" "$proj/.codex/config.toml"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "interrupted restoration must converge"
  [ "$(git -C "$proj" ls-files -v -- .codex/config.toml)" = "H .codex/config.toml" ] || fail "recovered cleanup must clear skip-worktree"
  cmp -s "$original" "$proj/.codex/config.toml" || fail "recovery must preserve original bytes"
  # TOML syntax, rather than textual spelling, determines policy ownership.
  for policy in '["shell_environment_policy"]' 'shell_environment_policy.set.FOO = "bar"' 'shell_environment_policy = { set = { FOO = "bar" } }'; do
    printf '%s\n' "$policy" > "$proj/.codex/config.toml"
    out=$("$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" 2>&1); rc=$?
    expect_code 1 "$rc" "every TOML spelling of a project policy must refuse"
    assert_contains "$out" "[shell_environment_policy]" "policy conflict must name the table"
  done
  pass "tracked Codex overlay: edited files survive refusal, interrupted restoration recovers, quoted and dotted policy keys refuse"
}

test_spawn_claude_refuses_tracked_claude_local_md() {
  local proj wt data state id out rc fb
  id=$(t3_uid t3claudetrk1)
  t3_case spawn-claude-tracked
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  printf 'project instructions\n' > "$proj/CLAUDE.local.md"
  git -C "$proj" add CLAUDE.local.md
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track local instructions"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --scout --model claude-sonnet-5 --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a claude t3code spawn must refuse a project that tracks CLAUDE.local.md"$'\n'"$out"
  assert_contains "$out" "tracks CLAUDE.local.md" "the refusal must name the tracked file"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code claude: refuses to overwrite a project's tracked CLAUDE.local.md before any mutation"
}

test_spawn_claude_refuses_worktree_symlink() {
  local proj wt data state id out rc fb target exclude
  id=$(t3_uid t3claudelink)
  t3_task_id "$id"
  t3_case spawn-claude-symlink
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  target="$CASE_DIR/project-instructions"
  printf 'keep these instructions\n' > "$target"
  ln -s "$target" "$wt/CLAUDE.local.md"
  exclude=$(git -C "$wt" rev-parse --git-path info/exclude)
  printf 'CLAUDE.local.md\n' >> "$exclude"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --scout --model claude-sonnet-5 --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a symlinked worktree channel must refuse"
  assert_contains "$out" "CLAUDE.local.md already exists" "refusal must name the channel"
  [ "$(cat "$target")" = 'keep these instructions' ] || fail "symlink target was changed"
  [ -L "$wt/CLAUDE.local.md" ] || fail "symlink must remain after refused spawn"
  pass "Claude channel refuses a symlink in the leased worktree without following it"
}

test_untracked_codex_config_is_preserved() {
  local proj out rc
  t3_case untracked-codex
  proj="$CASE_DIR/project"
  fm_git_init_commit "$proj"
  mkdir -p "$proj/.codex"
  printf 'model = "captain-model"\n' > "$proj/.codex/config.toml"
  out=$("$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" 2>&1); rc=$?
  expect_code 1 "$rc" "pre-existing untracked Codex config must refuse"
  assert_contains "$out" "untracked configuration already exists" "refusal must explain ownership"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "cleanup must leave a pre-existing config alone"
  [ "$(cat "$proj/.codex/config.toml")" = 'model = "captain-model"' ] || fail "cleanup changed the captain's config"
  printf '# Generated by Firstmate T3 Code\n[shell_environment_policy]\n' > "$proj/.codex/config.toml"
  "$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" || fail "marked config should be accepted"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "marked config should be removed"
  [ ! -e "$proj/.codex/config.toml" ] || fail "cleanup left a Firstmate config behind"
  pass "untracked Codex config is preserved unless Firstmate's marker owns it"
}

# A worker's leased worktree never shares the main checkout's untracked files,
# so a personal Codex config there does not refuse the worker's spawn.
test_codex_worker_ignores_untracked_config_in_main_checkout() {
  local id out rc
  id=$(t3_uid t3codexmainz)
  t3_case codex-main-untracked
  t3_worker_setup "$id"
  # The project tracks other .codex content, but not the config itself.
  mkdir -p "$WORKER_PROJ/.codex/skills/x"
  printf '# Skill\n' > "$WORKER_PROJ/.codex/skills/x/SKILL.md"
  git -C "$WORKER_PROJ" add .codex/skills/x/SKILL.md
  git -C "$WORKER_PROJ" -c user.name=t -c user.email=t@example.invalid commit -qm skill
  printf 'model = "personal-model"\n' > "$WORKER_PROJ/.codex/config.toml"
  out=$(t3_worker_spawn "$id" codex --model gpt-5.6-sol); rc=$?
  expect_code 0 "$rc" "an untracked Codex config in the main checkout must not refuse a worker spawn"$'\n'"$out"
  [ "$(cat "$WORKER_PROJ/.codex/config.toml")" = 'model = "personal-model"' ] || fail "the main checkout's own Codex config must be untouched"
  [ "$(head -n 1 "$WORKER_WT/.codex/config.toml")" = '# Generated by Firstmate T3 Code' ] \
    || fail "the worker's environment must be written into its leased worktree"
  pass "fm-spawn.sh --backend t3code codex: an untracked Codex config in the main checkout does not refuse a worker"
}

# Teardown runs cleanup for every T3 task, so without an installed overlay it
# must neither need Python nor refuse a project's own .codex layout.
test_codex_cleanup_without_journal_needs_no_python() {
  local fb py proj out rc
  t3_case codex-cleanup-no-journal
  fb="$CASE_DIR/no-tomllib"
  mkdir -p "$fb"
  for py in python3 python3.11 python3.12 python3.13 python3.14; do
    printf '#!/bin/sh\nexit 1\n' > "$fb/$py"
    chmod +x "$fb/$py"
  done
  proj="$CASE_DIR/tracked-config"
  fm_git_init_commit "$proj"
  mkdir -p "$proj/.codex"
  printf 'model = "project-model"\n' > "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm codex
  out=$(PATH="$fb:$PATH" "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" 2>&1); rc=$?
  expect_code 0 "$rc" "cleanup of a tracked config Firstmate never overlaid must not need Python: $out"
  [ "$(cat "$proj/.codex/config.toml")" = 'model = "project-model"' ] || fail "cleanup changed the project's tracked config"
  proj="$CASE_DIR/tracked-codex-link"
  fm_git_init_commit "$proj"
  mkdir -p "$proj/codex-real"
  printf '# Generated by Firstmate T3 Code\n' > "$proj/codex-real/config.toml"
  ln -s codex-real "$proj/.codex"
  git -C "$proj" add -A
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm link
  out=$(PATH="$fb:$PATH" "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" 2>&1); rc=$?
  expect_code 0 "$rc" "cleanup must not refuse a project that tracks .codex as a symlink: $out"
  assert_present "$proj/codex-real/config.toml" "cleanup must never delete through a symlinked .codex"
  pass "fm-t3code-codex-env.sh cleanup: without an installed overlay it needs no Python and never refuses"
}

t3_account_fixture() {
  mkdir -p "$1"
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  'auth status') printf 'github.com\n  x Logged in to github.com account other (keyring)\n  x Logged in to github.com account selected (keyring)\n' ;;
  'auth token') printf 'fixture-token-%s\n' "$4" ;;
  *) [ "${GH_TOKEN:-}" = fixture-token-selected ] && printf 'selected\n' ;;
esac
SH
  chmod +x "$1/gh"
}

test_spawn_leases_slot_creates_thread_and_starts_launch_turn() {
  local proj wt data state id out fb thread
  id=$(t3_uid t3spawnz1)
  t3_task_id "$id"
  t3_case spawn
  t3_account_fixture "$CASE_DIR/account-bin"
  local PATH="$CASE_DIR/account-bin:$PATH" FM_GH_ACCOUNT=selected
  export PATH FM_GH_ACCOUNT
  proj="$CASE_DIR/spawn-project"
  wt="$CASE_DIR/spawn-wt"
  data="$CASE_DIR/data"
  state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --model claude-sonnet-5 --effort high --backend t3code 2>&1 )
  expect_code 0 $? "fm-spawn.sh --backend t3code should succeed against the fake T3 server"$'\n'"$out"
  assert_contains "$out" "spawned $id harness=claude kind=ship mode=no-mistakes yolo=off window=fm-$id worktree=$wt" \
    "spawn output missing the T3 window alias and worktree summary"
  assert_grep "backend=t3code" "$state/$id.meta" "meta missing backend=t3code"
  assert_grep "window=fm-$id" "$state/$id.meta" "meta missing the stable window alias"
  assert_grep "t3_project_id=proj-1" "$state/$id.meta" "meta missing the matched T3 project id"
  assert_grep "worktree=$wt" "$state/$id.meta" "meta missing the leased worktree"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$state/$id.meta")
  case "$thread" in mcp:*) ;; *) fail "meta t3_thread_id should be the id T3 assigned, got '$thread'" ;; esac
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch an idle thread, then send the brief, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args === "get --lease --lease-holder '"$id"'" && r.cwd === "'"$proj"'"')" -gt 0 ] \
    || fail "spawn must lease the slot with treehouse get --lease --lease-holder <id> from the project"
  local create turn
  create=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  turn=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.type')" = existing_worktree ] || fail "the launch must bind an existing worktree"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.worktreePath')" = "$wt" ] || fail "the launch must point at the leased worktree"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.branch')" = "fm/$id" ] || fail "the launch must carry the slot's branch"
  [ "$(t3_request "$create" 'r.arguments.title')" = "fm-$id" ] || fail "the launch title should be the window alias"
  [ "$(t3_request "$create" 'r.arguments.runtimeMode')" = full-access ] || fail "the launch must run full-access"
  [ "$(t3_request "$create" 'r.arguments.modelSelection')" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "the launch must carry --model/--effort as the model selection"
  [ "$(t3_request "$turn" 'r.arguments.threadId')" = "$thread" ] || fail "the brief must go to the launched thread"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "FIRSTMATE_OP: v1 launch-brief:" "the first message must carry the encoded launch brief"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "Verify the T3 lifecycle behavior under test." "the first message must carry the brief body"
  assert_present "$wt/.claude/settings.local.json" "spawn must still arm the Claude busy hooks in the worktree before the launch turn"
  local settings="$wt/.claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'Object.keys(d.hooks).sort().join(" ")')" = "SessionEnd Stop StopFailure UserPromptSubmit" ] \
    || fail "the env merge must keep the busy hooks, got hooks '$(t3_json_field "$settings" 'Object.keys(d.hooks || {})')'"
  [ "$(t3_json_field "$settings" 'd.env.GOTMPDIR')" = "/tmp/fm-$id/gotmp" ] || fail "settings env must carry GOTMPDIR, got '$(t3_json_field "$settings" 'd.env')'"
  [ "$(t3_json_field "$settings" 'd.env.FM_TASK_ID')" = "$id" ] || fail "a ship worker's settings env must carry FM_TASK_ID"
  [ "$(t3_json_field "$settings" 'd.env.FM_TASK_INBOX')" = "$state/$id.inbox" ] || fail "a ship worker's settings env must carry its steering inbox"
  [ "$(t3_json_field "$settings" 'd.env.FM_HOME')" = "$CASE_DIR/home" ] || fail "a ship worker's settings env must carry the active home"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_VALUE_0')" = "$state/$id.git-hooks" ] || fail "T3 workers must select the installed Git hook"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_KEY_0')" = core.hooksPath ] || fail "T3 workers must select core.hooksPath"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_COUNT')" = 1 ] || fail "T3 workers must select one Git config override"
  [ "$(t3_json_field "$settings" 'd.env.TRACEPARENT')" = undefined ] || fail "TRACEPARENT must be absent when trace context is off"
  [ "$(t3_json_field "$settings" 'd.env.COMPACT_ADVISER_DISABLE')" = 1 ] || fail "settings env must carry the compact-adviser kill switch every launch carries"
  [ "$(t3_json_field "$settings" 'd.env.FM_GH_ACCOUNT')" = selected ] || fail "T3 must carry the selected login"
  [ "$(t3_json_field "$settings" 'd.env.PATH')" = "/tmp/fm-$id/gh-bin:$fb:$PATH" ] \
    || fail "settings env must carry the spawn's PATH behind the account shim, got '$(t3_json_field "$settings" 'd.env.PATH')'"
  node - "$settings" "$wt" <<'JS' || fail "T3's generated Claude environment must select the account without storing a token"
const fs = require('fs'), cp = require('child_process');
const env = JSON.parse(fs.readFileSync(process.argv[2])).env;
if (Object.values(env).some(v => String(v).includes('fixture-token-'))) process.exit(1);
const result = cp.spawnSync('gh', ['pr', 'list', '--repo', 'o/r'], {cwd: process.argv[3], env: {...process.env, ...env, GH_TOKEN:'', GITHUB_TOKEN:''}, encoding:'utf8'});
if (result.status !== 0 || result.stdout.trim() !== 'selected') process.exit(1);
JS
  case "$out" in *fixture-token-*) fail "launch output leaked a credential" ;; esac
  t3_excluded "$wt" .claude/settings.local.json || fail "the settings file must be git-excluded"
  assert_present "$wt/CLAUDE.local.md" "a claude worker gets the task-worker channel statement as CLAUDE.local.md"
  assert_grep "task worker launched by Firstmate" "$wt/CLAUDE.local.md" "CLAUDE.local.md must carry the channel statement"
  assert_grep "first-party task instructions" "$wt/CLAUDE.local.md" "CLAUDE.local.md must name the brief and inbox as first-party"
  assert_grep "link_pull_request, list_thread_pull_requests, and unlink_pull_request tools were verified" "$wt/CLAUDE.local.md" \
    "on a server older than the verified build CLAUDE.local.md must steer the worker off T3's PR tools"
  assert_grep "done: PR <url> status line" "$wt/CLAUDE.local.md" "CLAUDE.local.md must name Firstmate's PR-recording channel"
  t3_excluded "$wt" CLAUDE.local.md || fail "CLAUDE.local.md must be git-excluded"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_launch"')" -gt "$(t3_log_line_of 'r.tool === "treehouse"')" ] \
    || fail "the thread launch must follow the lease"
  pass "fm-spawn.sh --backend t3code: leases the slot, launches the thread on it, records metadata, sends the launch brief"
}

test_spawn_codex_scout_writes_toml_env_with_traceparent() {
  local proj wt data state id out fb toml tp
  t3_require_tomllib test_spawn_codex_scout_writes_toml_env_with_traceparent || return 0
  id=$(t3_uid t3codexz1)
  t3_task_id "$id"
  t3_case spawn-codex
  t3_account_fixture "$CASE_DIR/account-bin"
  local PATH="$CASE_DIR/account-bin:$PATH" FM_GH_ACCOUNT=selected
  export PATH FM_GH_ACCOUNT
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  # A worker's trace context is this home's frozen session decision
  # (bin/fm-trace-context-lib.sh): the session lock pid plus an `on` record.
  printf '%s\n' "$$" > "$state/.lock"
  printf '%s on\n' "$$" > "$state/.trace-context-effective"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 )
  expect_code 0 $? "a codex scout on t3code should spawn against the fake T3 server"$'\n'"$out"
  toml="$wt/.codex/config.toml"
  assert_present "$toml" "a codex worker gets .codex/config.toml in its worktree"
  "$T3_PYTHON" - "$toml" "$wt" <<'PY' || fail "T3's generated Codex environment must select the account without storing a token"
import os, subprocess, sys, tomllib
with open(sys.argv[1], 'rb') as f:
    env = tomllib.load(f)['shell_environment_policy']['set']
assert env['FM_GH_ACCOUNT'] == 'selected'
assert not any('fixture-token-' in v for v in env.values())
result = subprocess.run(['gh', 'pr', 'list', '--repo', 'o/r'], cwd=sys.argv[2], env={**os.environ, **env, 'GH_TOKEN':'', 'GITHUB_TOKEN':''}, capture_output=True, text=True)
assert result.returncode == 0 and result.stdout.strip() == 'selected', result.stderr
PY
  case "$out" in *fixture-token-*) fail "launch output leaked a credential" ;; esac
  [ "$(t3_toml_env "$toml" GOTMPDIR)" = "/tmp/fm-$id/gotmp" ] || fail "config.toml must set GOTMPDIR, got '$(cat "$toml")'"
  [ "$(t3_toml_env "$toml" FM_TASK_ID)" = "$id" ] || fail "a scout's config.toml must set FM_TASK_ID"
  [ "$(t3_toml_env "$toml" FM_TASK_INBOX)" = "$state/$id.inbox" ] || fail "a scout's config.toml must set FM_TASK_INBOX"
  [ "$(t3_toml_env "$toml" GIT_CONFIG_VALUE_0)" = "$state/$id.git-hooks" ] || fail "a scout's config.toml must select the installed Git hook"
  [ "$(t3_toml_env "$toml" COMPACT_ADVISER_DISABLE)" = 1 ] || fail "config.toml must set the compact-adviser kill switch"
  tp=$(t3_toml_env "$toml" TRACEPARENT)
  case "$tp" in 00-????????????????????????????????-????????????????-??) ;; *) fail "config.toml must set a W3C TRACEPARENT when trace context is on, got '$(cat "$toml")'" ;; esac
  grep -qxF "traceparent=$tp" "$state/$id.meta" || fail "the delivered TRACEPARENT must be the one recorded in the meta, got '$(grep '^traceparent=' "$state/$id.meta")'"
  assert_absent "$wt/.claude/settings.local.json" "a codex worker writes no Claude settings"
  assert_absent "$wt/CLAUDE.local.md" "a codex worker gets no Claude channel statement"
  t3_excluded "$wt" .codex/config.toml || fail "config.toml must be git-excluded"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch then send the brief, got '$(t3_dispatch_types)'"
  pass "fm-spawn.sh --backend t3code codex: writes .codex/config.toml with GOTMPDIR, FM_TASK_ID, and TRACEPARENT"
}

# Codex applies the worktree's .codex/config.toml only when its main checkout
# is trusted, so spawn warns once, and still launches, unless the Codex
# configuration shows that trust. Trust resolves from the thread's launch
# directory: a worker's leased worktree is covered only by its main checkout's
# entry, never a parent directory's or a linked checkout's own, while a
# secondmate's home is also covered by its own.
test_spawn_codex_warns_unless_codex_trusts_the_project() {
  local proj wt data state id out rc fb codex_home trust linked warning='could not confirm that'
  t3_require_tomllib test_spawn_codex_warns_unless_codex_trusts_the_project || return 0
  for trust in absent project; do
    id=$(t3_uid "t3trust$trust")
    t3_task_id "$id"
    t3_case "spawn-codex-trust-$trust"
    proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
    codex_home="$CASE_DIR/codex-home"
    fm_git_worktree "$proj" "$wt" "fm/$id"
    mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state" "$codex_home"
    [ "$trust" = absent ] || printf '[projects."%s"]\ntrust_level = "trusted"\n' "$(cd -P "$proj" && pwd)" > "$codex_home/config.toml"
    write_spawn_brief "$data" "$id"
    touch "$state/.last-watcher-beat"
    FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
    fb=$(make_treehouse_fakebin "$CASE_DIR")
    out=$( HOME="$SPAWN_HOME" CODEX_HOME="$codex_home" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
      FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
      FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
      "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
    expect_code 0 "$rc" "a codex t3code spawn with Codex trust '$trust' must still launch"$'\n'"$out"
    [ "$(t3_toml_env "$wt/.codex/config.toml" PATH)" = "$fb:$PATH" ] \
      || fail "trust '$trust': with no account pinned, config.toml must set the spawn's own PATH, got '$(t3_toml_env "$wt/.codex/config.toml" PATH)'"
    [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "trust '$trust': spawn must launch then send the brief, got '$(t3_dispatch_types)'"
    if [ "$trust" = project ]; then
      case "$out" in *"$warning"*) fail "a project the Codex configuration trusts must not warn, got '$out'" ;; esac
    else
      assert_equals 1 "$(printf '%s\n' "$out" | grep -c "$warning")" "trust '$trust' must warn exactly once"
      assert_contains "$out" "$codex_home/config.toml trusts $proj" "the warning must name the configuration and project it checked"
      assert_contains "$out" "FM_TASK_ID, FM_TASK_INBOX, GOTMPDIR, and the core.hooksPath push guard" "the warning must name what the thread runs without"
      assert_contains "$out" "trust the project in the Codex configuration T3 uses" "the warning must name the fix"
    fi
  done
  linked="$CASE_DIR/linked-checkout"
  git -C "$proj" worktree add --quiet -b fm/linked "$linked"
  codex_trusts() {  # <trusted-path> <project> <kind>
    printf '[projects."%s"]\ntrust_level = "trusted"\n' "$(cd -P "$1" && pwd)" > "$codex_home/config.toml"
    CODEX_HOME="$codex_home" t3_run 'fm_backend_t3code_codex_trusted "$1" "$2"' "$2" "$3"
  }
  codex_trusts "$CASE_DIR" "$proj" scout && fail "a trusted parent directory must not confirm a worker's trust"
  codex_trusts "$linked" "$linked" scout && fail "a linked checkout trusted only by its own path must not confirm a worker's trust"
  codex_trusts "$proj" "$linked" ship || fail "the main checkout's trust must confirm a worker spawned from its linked checkout"
  codex_trusts "$linked" "$linked" secondmate || fail "a secondmate home trusted by its own path must confirm its trust"
  pass "fm-spawn.sh --backend t3code codex: warns once, and still launches, unless the Codex configuration trusts the launch directory's main checkout"
}

# A seeded secondmate home on its own git branch, with the charter the launch
# turn must carry (validate_firstmate_home_for_spawn needs the marker,
# AGENTS.md, and bin/). The primary home is $CASE_DIR/home with the case's
# config dir, so the bearer is read from there.
make_t3_secondmate_home() {  # <home> <id>
  local home=$1 id=$2
  t3_task_id "$id"
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Charter\nRun the fleet for the T3 secondmate test.\n' > "$home/data/charter.md"
  git -C "$home" init -q -b sm/home
  git -C "$home" add -A
  git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm seed
}

# spawn_t3_secondmate <id> <home> <harness> <model> -> spawn output; status in $?
spawn_t3_secondmate() {
  local id=$1 home=$2 harness=$3 model=$4
  mkdir -p "$CASE_DIR/home/state" "$CASE_DIR/home/data"
  touch "$CASE_DIR/home/state/.last-watcher-beat"
  HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/home/state" FM_DATA_OVERRIDE="$CASE_DIR/home/data" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_PROJECTS_OVERRIDE="$CASE_DIR/home/projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$home" "$harness" --model "$model" --backend t3code --secondmate 2>&1
}

# A t3code secondmate receives the pane launch facts plus its supervisor,
# steering inbox, and Git hook identity through the per-directory environment.
assert_t3_secondmate_env() {  # <reader "<file>"> <label> <home> <thread> <supervision-model> <id>
  local read=$1 label=$2 home=$3 thread=$4 model=$5 id=$6 name expect
  while IFS='=' read -r name expect; do
    [ "$($read "$name")" = "$expect" ] || fail "$label: $name should be '$expect', got '$($read "$name")'"
  done <<EOF
FM_ROOT_OVERRIDE=
FM_STATE_OVERRIDE=
FM_DATA_OVERRIDE=
FM_PROJECTS_OVERRIDE=
FM_CONFIG_OVERRIDE=
COMPACT_ADVISER_DISABLE=1
FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$CASE_DIR/home
FM_HOME=$home
FM_TRACE_CONTEXT=off
FM_SUPERVISION_MODEL=$model
FM_SUPERVISOR_BACKEND=t3code
FM_SUPERVISOR_TARGET=$thread
FM_TASK_INBOX=$CASE_DIR/home/state/$id.inbox
GIT_CONFIG_COUNT=1
GIT_CONFIG_KEY_0=core.hooksPath
GIT_CONFIG_VALUE_0=$CASE_DIR/home/state/$id.git-hooks
PATH=$PATH
EOF
  [ "$($read FM_TASK_ID)" = undefined ] || fail "$label: a secondmate is not a task worker and must not carry FM_TASK_ID"
  [ "$($read TRACEPARENT)" = undefined ] || fail "$label: TRACEPARENT must be absent when trace context is off"
}

test_spawn_secondmate_runs_thread_in_home_with_env() {
  local id home out thread project create turn settings
  id=$(t3_uid t3smz1)
  t3_case spawn-secondmate
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"
  # The home's own settings, plus a key an earlier spawn wrote that this one does not.
  mkdir -p "$home/.claude"
  printf '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep","LAVISH_AXI_HOST":"stale","FM_T3CODE_ENV_KEYS":"LAVISH_AXI_HOST"}}\n' \
    > "$home/.claude/settings.local.json"
  out=$(spawn_t3_secondmate "$id" "$home" claude claude-sonnet-5)
  expect_code 0 $? "fm-spawn.sh --backend t3code --secondmate should succeed against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] \
    || fail "a secondmate spawn must create the home's project, then launch the thread, then send the charter, got '$(t3_dispatch_types)'"
  create=$(t3_log_line_of 'r.tool === "t3_project_create"')
  [ "$(t3_request "$create" 'r.arguments.title')" = fm-sm-home ] || fail "the home's T3 project must carry the fm- prefixed title, got '$(t3_request "$create" 'r.arguments.title')'"
  [ "$(t3_request "$create" 'r.arguments.workspaceRoot')" = "$(cd "$home" && pwd -P)" ] || fail "the home's T3 project workspaceRoot must be the home"
  project=$(bash -c '. "$1"; fm_meta_get "$2" t3_project_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  create=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$create" 'r.arguments.projectId')" = "$project" ] || fail "the thread must be launched on the home's project"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy')" = '{"type":"root","branch":"sm/home"}' ] || fail "a secondmate thread runs at the home's root on its current branch, got '$(t3_request "$create" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$create" 'r.arguments.title')" = "fm-$id" ] || fail "the launch title should be the window alias"
  [ "$(t3_request "$create" 'r.arguments.modelSelection')" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5"}' ] || fail "the launch must carry the secondmate's model selection"
  turn=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$turn" 'r.arguments.threadId')" = "$thread" ] || fail "the charter must go to the launched thread"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "FIRSTMATE_OP: v1 launch-brief:" "the first message must carry the encoded brief"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "Run the fleet for the T3 secondmate test." "the first message must carry the charter body"
  assert_grep "backend=t3code" "$CASE_DIR/home/state/$id.meta" "meta missing backend=t3code"
  assert_grep "kind=secondmate" "$CASE_DIR/home/state/$id.meta" "meta missing kind=secondmate"
  assert_grep "home=$home" "$CASE_DIR/home/state/$id.meta" "meta missing home="
  assert_absent "$home/CLAUDE.local.md" "a secondmate runs under its own supervisor contract and gets no task-worker statement"
  assert_grep "t3_thread_id=$thread" "$CASE_DIR/home/state/$id.meta" "meta missing the created thread id"
  assert_grep "t3_project_id=$project" "$CASE_DIR/home/state/$id.meta" "meta missing the created project id"
  [ ! -L "$home/state/.t3-supervisor-thread" ] && [ "$(cat "$home/state/.t3-supervisor-thread" 2>/dev/null)" = "$thread" ] \
    || fail "the secondmate home must record its T3 thread id in state/.t3-supervisor-thread"
  settings="$home/.claude/settings.local.json"
  assert_present "$settings" "a claude secondmate home gets .claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'd.hooks')" = undefined ] || fail "a secondmate home carries no busy hooks"
  [ "$(t3_json_field "$settings" 'd.env.FM_T3CODE_ENV_KEYS.split(",").length')" = 18 ] || fail "the env block should carry GOTMPDIR plus the secondmate environment, got $(t3_json_field "$settings" 'Object.keys(d.env)')"
  [ "$(t3_json_field "$settings" 'd.env.CAPTAIN_VAR')" = keep ] || fail "the home's own env entries must survive the T3 environment install"
  [ "$(t3_json_field "$settings" 'd.permissions.allow[0]')" = 'Bash(ls:*)' ] || fail "the home's own settings must survive the T3 environment install"
  [ "$(t3_json_field "$settings" 'd.env.LAVISH_AXI_HOST')" = undefined ] || fail "a key an earlier spawn wrote and this one does not must not linger"
  [ "$(t3_json_field "$settings" 'Object.keys(d.env).length')" = 20 ] || fail "the env block should hold the home's entry, the 18 Firstmate keys, and their list, got $(t3_json_field "$settings" 'Object.keys(d.env)')"
  [ "$(t3_json_field "$settings" 'd.env.GOTMPDIR')" = "/tmp/fm-$id/gotmp" ] || fail "settings env must carry GOTMPDIR"
  read_settings() { t3_json_field "$settings" "d.env[\"$1\"]"; }
  assert_t3_secondmate_env read_settings "claude secondmate settings env" "$home" "$thread" autoarm "$id"
  t3_excluded "$home" .claude/settings.local.json || fail "the settings file must be git-excluded in the home"
  assert_absent "$home/.codex/config.toml" "a claude secondmate writes no codex config"
  [ -L "$home/config/t3code-token" ] || fail "the secondmate home must link the primary's credential, not copy it"
  cmp -s "$home/config/t3code-token" "$CONFIG/t3code-token" || fail "the home's credential link must resolve to the primary's credential"
  printf 'rotated\n' > "$CONFIG/t3code-token"
  [ "$(cat "$home/config/t3code-token")" = rotated ] || fail "a fresh primary sign-in must reach the secondmate home"
  pass "fm-spawn.sh --backend t3code --secondmate: project on the home, root-strategy thread, charter message, launch prefix as settings env"
}

# A secondmate home's origin is the firstmate repository, but the home works
# across many repositories and resolves each from its own config/gh-accounts, so
# its launch must carry no account: no FM_GH_ACCOUNT and no per-task gh shim on
# PATH, even where the home's own origin owner would select one, and a pin an
# earlier spawn wrote must not survive the relaunch.
test_spawn_secondmate_carries_no_github_account() {
  local id home out settings
  id=$(t3_uid t3smgh1)
  t3_case spawn-secondmate-gh
  home="$CASE_DIR/sm-home-gh"
  make_t3_secondmate_home "$home" "$id"
  git -C "$home" remote add origin https://github.com/selected/firstmate.git
  t3_account_fixture "$CASE_DIR/account-bin"
  local PATH="$CASE_DIR/account-bin:$PATH"
  export PATH
  mkdir -p "$home/.claude"
  printf '{"env":{"FM_GH_ACCOUNT":"selected","FM_T3CODE_ENV_KEYS":"FM_GH_ACCOUNT"}}\n' > "$home/.claude/settings.local.json"
  # No per-invocation override: the home's own origin owner is what selects.
  out=$(unset FM_GH_ACCOUNT; spawn_t3_secondmate "$id" "$home" claude claude-sonnet-5)
  expect_code 0 $? "a t3code secondmate in a multi-account home should spawn"$'\n'"$out"
  settings="$home/.claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'd.env.FM_GH_ACCOUNT')" = undefined ] \
    || fail "a secondmate launch must not pin one GitHub account, got '$(t3_json_field "$settings" 'd.env.FM_GH_ACCOUNT')'"
  [ "$(t3_json_field "$settings" 'd.env.PATH')" = "$PATH" ] \
    || fail "a secondmate launch must not put a single-account gh shim on PATH, got '$(t3_json_field "$settings" 'd.env.PATH')'"
  assert_absent "/tmp/fm-$id/gh-bin" "a secondmate launch must install no per-task gh shim"
  assert_no_grep gh_account= "$CASE_DIR/home/state/$id.meta" "a secondmate record must name no GitHub account"
  pass "fm-spawn.sh --backend t3code --secondmate: carries no GitHub account pin, even when the home's origin selects one"
}

test_spawn_codex_secondmate_writes_toml_env() {
  local id home out thread toml
  t3_require_tomllib test_spawn_codex_secondmate_writes_toml_env || return 0
  id=$(t3_uid t3smz2)
  t3_case spawn-secondmate-codex
  home="$CASE_DIR/sm-home-codex"
  make_t3_secondmate_home "$home" "$id"
  out=$(spawn_t3_secondmate "$id" "$home" codex gpt-5.6-sol)
  expect_code 0 $? "a codex secondmate on t3code should spawn against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] || fail "unexpected mutations '$(t3_dispatch_types)'"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  toml="$home/.codex/config.toml"
  assert_present "$toml" "a codex secondmate home gets .codex/config.toml"
  [ "$(t3_toml_env "$toml" GOTMPDIR)" = "/tmp/fm-$id/gotmp" ] || fail "config.toml must set GOTMPDIR, got '$(cat "$toml")'"
  read_toml() { t3_toml_env "$toml" "$1"; }
  assert_t3_secondmate_env read_toml "codex secondmate config.toml" "$home" "$thread" persistent "$id"
  t3_excluded "$home" .codex/config.toml || fail "config.toml must be git-excluded in the home"
  assert_absent "$home/.claude/settings.local.json" "a codex secondmate writes no Claude settings"
  pass "fm-spawn.sh --backend t3code --secondmate codex: launch prefix as .codex/config.toml shell_environment_policy"
}

test_spawn_refuses_t3code_when_token_rejected() {
  local proj data state id out status fb
  id=$(t3_uid t3authz1)
  t3_case spawn-bad-token
  t3_world_set 'w.revoked = true'
  proj="$CASE_DIR/project"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$proj" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend t3code 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "fm-spawn.sh --backend t3code should refuse when the T3 server rejects the credential"
  assert_contains "$out" "signs in again" "the refusal must name the fresh sign-in"
  assert_absent "$state/$id.meta" "a runtime refusal must not record metadata"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "spawn must refuse before leasing a slot"
  [ -z "$(t3_dispatch_types)" ] || fail "spawn must refuse before dispatching anything"
  pass "fm-spawn.sh --backend t3code: refuses before mutation when the credential is rejected"
}

# t3_worker_setup <id> -> sets WORKER_PROJ and WORKER_WT: a project and the
# worktree the fake treehouse leases for it, in the current case.
t3_worker_setup() {
  local id=$1
  t3_task_id "$id"
  WORKER_PROJ="$CASE_DIR/spawn-project"; WORKER_WT="$CASE_DIR/spawn-wt"
  fm_git_worktree "$WORKER_PROJ" "$WORKER_WT" "fm/$id"
  mkdir -p "$CASE_DIR/data/$id" "$CASE_DIR/state" "$CASE_DIR/home/state"
  write_spawn_brief "$CASE_DIR/data" "$id"
  touch "$CASE_DIR/state/.last-watcher-beat"
  FM_T3_PROJ="$WORKER_PROJ" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
}

# t3_worker_spawn <id> <harness> [spawn-arg ...] -> output; status in $?.
t3_worker_spawn() {
  local id=$1 harness=$2 fb
  shift 2
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$WORKER_WT" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/state" FM_DATA_OVERRIDE="$CASE_DIR/data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$WORKER_PROJ" "$harness" --scout --backend t3code "$@" 2>&1
}

test_spawn_refuses_launch_settings_t3_cannot_honor() {  # <config-file> <content> <expected-error> [harness]
  local file=$1 content=$2 expect=$3 harness=${4:-claude} model id out rc
  case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; pi) model=anthropic/claude-sonnet-5 ;; esac
  id=$(t3_uid "t3cfgz-$file")
  t3_case "spawn-refuse-$file"
  [ "$harness" != pi ] || t3_world_set 'w.launchEnvironment = true'
  printf '%s\n' "$content" > "$CONFIG/$file"
  t3_worker_setup "$id"
  out=$(t3_pi_path t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
  expect_code 1 "$rc" "a t3code $harness spawn must refuse config/$file=$content"$'\n'"$out"
  assert_contains "$out" "$expect" "the refusal must name config/$file"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code $harness: refuses config/$file=$content it cannot honor before any mutation"
}

# t3_pi_path <command...>: run <command> with a stand-in `pi` first on PATH, so
# a pi spawn resolves its executable without a real Pi install.
t3_pi_path() {
  local bin="$CASE_DIR/pi-bin"
  mkdir -p "$bin"
  printf '#!/usr/bin/env bash\necho "usage: pi [options]"\n' > "$bin/pi"
  chmod +x "$bin/pi"
  PATH="$bin:$PATH" "$@"
}

# An explicit --effort default is the driver's own default, as an omitted
# --effort and the helper's resolve-selection read it.
test_spawn_effort_default_keeps_driver_default() {
  local id out rc launch
  id=$(t3_uid t3effdefz1)
  t3_case spawn-effort-default
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5 --effort default); rc=$?
  expect_code 0 "$rc" "a t3code claude spawn with --effort default should succeed"$'\n'"$out"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5"}' ] \
    || fail "--effort default must keep the driver's default options, got '$(t3_request "$launch" 'r.arguments.modelSelection')'"
  assert_grep "effort=default" "$CASE_DIR/state/$id.meta" "meta must record the default effort"
  pass "fm-spawn.sh --backend t3code claude: --effort default launches with the driver's default effort"
}

# A pi worker has no per-directory environment file, so its whole task
# environment rides t3_thread_launch, launched once every fact in it exists
# (the Git hook directory included) and before its record names the thread.
test_spawn_pi_worker_launches_with_environment() {
  local id out rc launch thread env tp
  id=$(t3_uid t3piz1)
  t3_case spawn-pi
  t3_world_set 'w.launchEnvironment = true'
  t3_worker_setup "$id"
  printf '%s\n' "$$" > "$CASE_DIR/state/.lock"
  printf '%s on\n' "$$" > "$CASE_DIR/state/.trace-context-effective"
  FM_T3_PROBE="$CASE_DIR/state/$id.git-hooks" t3_world_set 'w.probePath = process.env.FM_T3_PROBE'
  out=$(t3_pi_path t3_worker_spawn "$id" pi --model anthropic/claude-sonnet-5 --effort low); rc=$?
  expect_code 0 "$rc" "a pi scout on t3code should spawn against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch then send the brief, got '$(t3_dispatch_types)'"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.probe')" = true ] || fail "the pi thread must launch only after its Git hook directory exists"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = '{"instanceId":"pi","model":"anthropic/claude-sonnet-5","options":[{"id":"thinking","value":"low"}]}' ] \
    || fail "the launch must carry the pi selection, got '$(t3_request "$launch" 'r.arguments.modelSelection')'"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy.worktreePath')" = "$WORKER_WT" ] || fail "the launch must bind the leased worktree"
  env=$(t3_request "$launch" 'r.arguments.environment')
  [ "$(printf '%s' "$env" | node -e 'const e = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write([e.FM_TASK_ID, e.FM_TASK_INBOX, e.GOTMPDIR, e.COMPACT_ADVISER_DISABLE, e.GIT_CONFIG_COUNT, e.GIT_CONFIG_KEY_0, e.GIT_CONFIG_VALUE_0].join("|"))')" = \
    "$id|$CASE_DIR/state/$id.inbox|/tmp/fm-$id/gotmp|1|1|core.hooksPath|$CASE_DIR/state/$id.git-hooks" ] \
    || fail "the launch environment must carry the task id, inbox, temp dir, kill switch, and Git hook entry, got '$env'"
  assert_contains "$(printf '%s' "$env" | node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(0, "utf8")).PATH))')" \
    "$CASE_DIR/fakebin:$CASE_DIR/pi-bin:" "the launch environment must carry the spawn's PATH"
  case "$env" in *FM_T3CODE_ENV_KEYS*) fail "the launch environment must not carry the file channel's bookkeeping" ;; esac
  tp=$(printf '%s' "$env" | node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(0, "utf8")).TRACEPARENT))')
  case "$tp" in 00-????????????????????????????????-????????????????-??) ;; *) fail "the launch environment must carry TRACEPARENT when trace context is on, got '$tp'" ;; esac
  grep -qxF "traceparent=$tp" "$CASE_DIR/state/$id.meta" || fail "the launched TRACEPARENT must be the one recorded in the meta"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/state/$id.meta")
  case "$thread" in mcp:*) ;; *) fail "meta t3_thread_id should be the id T3 assigned, got '$thread'" ;; esac
  [ "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.threadId')" = "$thread" ] || fail "the brief must go to the launched thread"
  assert_grep "harness=pi" "$CASE_DIR/state/$id.meta" "meta must record the pi harness"
  assert_absent "$WORKER_WT/.claude/settings.local.json" "a pi worker writes no Claude settings"
  assert_absent "$WORKER_WT/.codex/config.toml" "a pi worker writes no Codex config"
  assert_absent "$WORKER_WT/CLAUDE.local.md" "a pi worker gets no Claude channel statement"
  assert_absent "$CASE_DIR/state/$id.pi-ext.ts" "T3 cannot load the pi busy extension, so spawn writes none"
  pass "fm-spawn.sh --backend t3code pi: the task environment rides t3_thread_launch, launched after the Git hook exists and recorded as the task's thread"
}

test_spawn_pi_refuses_without_launch_environment() {
  local id out rc
  id=$(t3_uid t3pinoenvz)
  t3_case spawn-pi-no-environment
  t3_worker_setup "$id"
  out=$(t3_pi_path t3_worker_spawn "$id" pi --model anthropic/claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a pi spawn on a T3 without per-thread environment must refuse"$'\n'"$out"
  assert_contains "$out" "does not offer a per-thread environment" "the refusal must name the missing launch environment"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code pi: refuses before any lease or launch when T3 cannot carry the task environment"
}

# The deferred launch's own gate fails after the lease: nothing was launched,
# so the slot goes back with no thread to archive.
test_spawn_pi_deferred_launch_gate_failure_returns_lease() {
  local id out rc
  id=$(t3_uid t3pigatez)
  t3_case spawn-pi-launch-gate-down
  t3_world_set 'w.launchEnvironment = true'
  t3_worker_setup "$id"
  out=$(T3_FAKE_WORLD="$T3_FAKE_WORLD" FM_T3_TREEHOUSE_GET_WORLD='w.dropTools = { t3_environment_read: 1 }' \
    t3_pi_path t3_worker_spawn "$id" pi --model anthropic/claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a deferred pi launch whose gate failed must abort spawn"$'\n'"$out"
  [ -z "$(t3_dispatch_types)" ] || fail "no launch may be requested after the gate failed, got '$(t3_dispatch_types)'"
  assert_not_contains "$out" "did not report an outcome" "a launch that was never requested is not an uncertain launch"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt 0 ] \
    || fail "a deferred launch that was never requested must return the lease"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code pi: a gate failure at the deferred launch returns the lease with no thread"
}

# t3_no_cli_path <command...>: run <command> on a clean PATH carrying node, git,
# jq, and standard POSIX tools, with neither `agy` nor `pi` resolvable, so T3
# tests prove neither standalone CLI is required on PATH.
t3_no_cli_path() {
  local bin="$CASE_DIR/no-cli-bin" tool target clean_path
  mkdir -p "$bin"
  for tool in node git jq bash python3 treehouse; do
    target=$(command -v "$tool" 2>/dev/null || true)
    [ -n "$target" ] && ln -sf "$target" "$bin/$tool"
  done
  clean_path="$bin:/usr/bin:/bin"
  if PATH="$clean_path" command -v agy >/dev/null 2>&1 || PATH="$clean_path" command -v pi >/dev/null 2>&1; then
    fail "t3_no_cli_path fixture is vacuous: agy or pi is still resolvable on $clean_path"
  fi
  PATH="$clean_path" "$@"
}

test_spawn_agy_and_pi_need_no_standalone_cli_on_t3code() {
  local id out rc
  # 1. agy worker spawns cleanly under backend=t3code with no standalone agy on PATH.
  id=$(t3_uid t3agynoagycli)
  t3_case spawn-agy-no-cli
  t3_world_set 'w.launchEnvironment = true'
  t3_worker_setup "$id"
  out=$(t3_no_cli_path t3_worker_spawn "$id" agy --model gemini-4-neon-high); rc=$?
  expect_code 0 "$rc" "an agy worker on t3code must not require standalone agy on PATH"$'\n'"$out"
  assert_grep "harness=agy" "$CASE_DIR/state/$id.meta" "agy worker without host CLI did not record harness=agy"

  # 2. pi worker spawns cleanly under backend=t3code with no standalone pi on PATH.
  id=$(t3_uid t3pinopicli)
  t3_case spawn-pi-no-cli
  t3_world_set 'w.launchEnvironment = true'
  t3_worker_setup "$id"
  out=$(t3_no_cli_path t3_worker_spawn "$id" pi --model anthropic/claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a pi worker on t3code must not require standalone pi on PATH"$'\n'"$out"
  assert_grep "harness=pi" "$CASE_DIR/state/$id.meta" "pi worker without host CLI did not record harness=pi"

  # 3. A declared config/pi-account pin still refuses on backend=t3code without running pi.
  id=$(t3_uid t3piacctnocli)
  t3_case spawn-pi-account-no-cli
  t3_world_set 'w.launchEnvironment = true'
  printf 'work-pi\n' > "$CONFIG/pi-account"
  t3_worker_setup "$id"
  out=$(t3_no_cli_path t3_worker_spawn "$id" pi --model anthropic/claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a declared config/pi-account pin on t3code must still refuse without pi on PATH"$'\n'"$out"
  assert_contains "$out" "pi worker account pin" "the refusal must explain the pi worker account pin"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused pi-account pin must not mutate T3, got '$(t3_dispatch_types)'"
  pass "fm-spawn.sh --backend t3code: agy and pi launch with no standalone CLI on PATH, and config/pi-account still refuses"
}

test_spawn_pi_secondmate_launches_with_environment() {
  local id home out rc project thread launch env
  id=$(t3_uid t3pismz)
  t3_case spawn-pi-secondmate
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"

  # Without launchEnvironment, T3 refuses cleanly before any mutation or credential link.
  out=$(t3_no_cli_path spawn_t3_secondmate "$id" "$home" pi anthropic/claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a pi secondmate without T3 launchEnvironment must refuse"$'\n'"$out"
  assert_contains "$out" "does not offer a per-thread environment" "the refusal must name the missing launch environment"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  assert_absent "$home/config/t3code-token" "the refusal must come before the credential link"

  # With launchEnvironment, pi secondmate launches natively without pi on PATH.
  t3_world_set 'w.launchEnvironment = true'
  FM_T3_PROBE="$CASE_DIR/home/state/$id.git-hooks" t3_world_set 'w.probePath = process.env.FM_T3_PROBE'
  out=$(t3_no_cli_path spawn_t3_secondmate "$id" "$home" pi anthropic/claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a pi secondmate on t3code should launch"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] \
    || fail "pi secondmate spawn must create project, launch thread, then send charter, got '$(t3_dispatch_types)'"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.probe')" = true ] || fail "pi secondmate must launch only after its Git hook directory exists"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = '{"type":"root","branch":"sm/home"}' ] \
    || fail "pi secondmate must use root workspace strategy, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = '{"instanceId":"pi","model":"anthropic/claude-sonnet-5"}' ] \
    || fail "pi secondmate must carry Pi model selection, got '$(t3_request "$launch" 'r.arguments.modelSelection')'"
  env=$(t3_request "$launch" 'r.arguments.environment')
  [ "$(printf '%s' "$env" | node -e 'const e = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write([e.FM_HOME, e.FM_SUPERVISOR_BACKEND, e.FM_SUPERVISION_MODEL, e.FM_TASK_INBOX, e.GOTMPDIR, e.GIT_CONFIG_KEY_0, String(e.FM_TASK_ID), String(e.FM_SUPERVISOR_TARGET)].join("|"))')" = \
    "$home|t3code|extension|$CASE_DIR/home/state/$id.inbox|/tmp/fm-$id/gotmp|core.hooksPath|undefined|undefined" ] \
    || fail "pi secondmate launch environment mismatch, got '$env'"
  project=$(bash -c '. "$1"; fm_meta_get "$2" t3_project_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  [ -n "$project" ] && [ -n "$thread" ] || fail "pi secondmate meta missing project or thread id"
  [ ! -L "$home/state/.t3-supervisor-thread" ] && [ "$(cat "$home/state/.t3-supervisor-thread" 2>/dev/null)" = "$thread" ] \
    || fail "pi secondmate must record its thread id in state/.t3-supervisor-thread"
  [ -L "$home/config/t3code-token" ] || fail "pi secondmate home must link the primary credential"
  assert_grep "kind=secondmate" "$CASE_DIR/home/state/$id.meta" "pi secondmate meta missing kind=secondmate"
  assert_grep "harness=pi" "$CASE_DIR/home/state/$id.meta" "pi secondmate meta missing harness=pi"
  assert_absent "$home/.claude/settings.local.json" "pi secondmate writes no Claude settings"
  assert_absent "$home/.codex/config.toml" "pi secondmate writes no Codex config"
  pass "fm-spawn.sh --backend t3code --secondmate pi: launches with per-thread environment and records state/.t3-supervisor-thread"
}

# t3_agy_path <command...>: run <command> with a stand-in `agy` first on PATH
# that logs each invocation to $CASE_DIR/agy.log, so an agy spawn resolves its
# executable without a real Antigravity install and a test can prove the T3
# path never runs the agy CLI.
t3_agy_path() {
  local bin="$CASE_DIR/agy-bin"
  mkdir -p "$bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\necho "gemini-4-neon-high\tGemini 4 Neon (High)"\n' "$CASE_DIR/agy.log" > "$bin/agy"
  chmod +x "$bin/agy"
  PATH="$bin:$PATH" "$@"
}

# An agy worker runs as an ordinary top-level T3 thread on the Antigravity
# provider: its task environment rides t3_thread_launch as Pi's does, an agy
# CLI model id becomes the catalog model plus its reasoning level, and none of the
# agy CLI's own pane steps (model listing, workspace-trust store, readiness
# gate) run.
test_spawn_agy_worker_launches_with_environment() {
  local id out rc launch thread env
  id=$(t3_uid t3agyz1)
  t3_case spawn-agy
  t3_world_set 'w.launchEnvironment = true'
  t3_worker_setup "$id"
  FM_T3_PROBE="$CASE_DIR/state/$id.git-hooks" t3_world_set 'w.probePath = process.env.FM_T3_PROBE'
  out=$(t3_agy_path t3_worker_spawn "$id" agy --model gemini-4-neon-high); rc=$?
  expect_code 0 "$rc" "an agy scout on t3code should spawn against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch then send the brief, got '$(t3_dispatch_types)'"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.probe')" = true ] || fail "the agy thread must launch only after its Git hook directory exists"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = '{"instanceId":"antigravity","model":"gemini-4-neon","options":[{"id":"thought_level","value":"high"}]}' ] \
    || fail "the launch must carry the Antigravity selection, got '$(t3_request "$launch" 'r.arguments.modelSelection')'"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy.worktreePath')" = "$WORKER_WT" ] || fail "the launch must bind the leased worktree"
  env=$(t3_request "$launch" 'r.arguments.environment')
  [ "$(printf '%s' "$env" | node -e 'const e = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write([e.FM_TASK_ID, e.FM_TASK_INBOX, e.GOTMPDIR, e.GIT_CONFIG_KEY_0].join("|"))')" = \
    "$id|$CASE_DIR/state/$id.inbox|/tmp/fm-$id/gotmp|core.hooksPath" ] \
    || fail "the launch environment must carry the task id, inbox, temp dir, and Git hook entry, got '$env'"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/state/$id.meta")
  case "$thread" in mcp:*) ;; *) fail "meta t3_thread_id should be the id T3 assigned, got '$thread'" ;; esac
  [ "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.threadId')" = "$thread" ] || fail "the brief must go to the launched thread"
  assert_grep "harness=agy" "$CASE_DIR/state/$id.meta" "meta must record the agy harness"
  assert_grep "t3_instance=antigravity" "$CASE_DIR/state/$id.meta" "meta must record the Antigravity instance"
  assert_absent "$CASE_DIR/agy.log" "a T3 agy spawn must never run the agy CLI (no 'agy models' listing)"
  if [ -e "$SPAWN_HOME/.gemini/antigravity-cli/settings.json" ] && grep -qF "$WORKER_WT" "$SPAWN_HOME/.gemini/antigravity-cli/settings.json"; then
    fail "a T3 agy spawn must not pre-register the worktree in the agy CLI trust store"
  fi
  assert_absent "$WORKER_WT/.claude/settings.local.json" "an agy worker writes no Claude settings"
  assert_absent "$WORKER_WT/.codex/config.toml" "an agy worker writes no Codex config"
  assert_absent "$WORKER_WT/CLAUDE.local.md" "an agy worker gets no Claude channel statement"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = busy ] || fail "the launched agy thread's liveness must come from T3's status table"
  pass "fm-spawn.sh --backend t3code agy: a top-level Antigravity thread whose environment rides t3_thread_launch, with no agy CLI pane steps"
}

test_spawn_agy_refuses_without_launch_environment() {
  local id out rc
  id=$(t3_uid t3agynoenvz)
  t3_case spawn-agy-no-environment
  t3_worker_setup "$id"
  out=$(t3_agy_path t3_worker_spawn "$id" agy --model gemini-4-neon); rc=$?
  expect_code 1 "$rc" "an agy spawn on a T3 without per-thread environment must refuse"$'\n'"$out"
  assert_contains "$out" "does not offer a per-thread environment" "the refusal must name the missing launch environment"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code agy: refuses before any lease or launch when T3 cannot carry the task environment"
}

test_spawn_agy_secondmate_launches_with_environment() {
  local id home out rc project thread launch env
  id=$(t3_uid t3agysmz)
  t3_case spawn-agy-secondmate
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"

  # Without launchEnvironment, T3 refuses cleanly before any mutation or credential link.
  out=$(t3_no_cli_path spawn_t3_secondmate "$id" "$home" agy gemini-4-neon-high); rc=$?
  expect_code 1 "$rc" "an agy secondmate without T3 launchEnvironment must refuse"$'\n'"$out"
  assert_contains "$out" "does not offer a per-thread environment" "the refusal must name the missing launch environment"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  assert_absent "$home/config/t3code-token" "the refusal must come before the credential link"

  # With launchEnvironment, agy secondmate launches natively without agy on PATH.
  t3_world_set 'w.launchEnvironment = true'
  FM_T3_PROBE="$CASE_DIR/home/state/$id.git-hooks" t3_world_set 'w.probePath = process.env.FM_T3_PROBE'
  out=$(t3_no_cli_path spawn_t3_secondmate "$id" "$home" agy gemini-4-neon-high); rc=$?
  expect_code 0 "$rc" "an agy secondmate on t3code should launch"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] \
    || fail "agy secondmate spawn must create project, launch thread, then send charter, got '$(t3_dispatch_types)'"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.probe')" = true ] || fail "agy secondmate must launch only after its Git hook directory exists"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = '{"type":"root","branch":"sm/home"}' ] \
    || fail "agy secondmate must use root workspace strategy, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = '{"instanceId":"antigravity","model":"gemini-4-neon","options":[{"id":"thought_level","value":"high"}]}' ] \
    || fail "agy secondmate must carry Antigravity model selection, got '$(t3_request "$launch" 'r.arguments.modelSelection')'"
  env=$(t3_request "$launch" 'r.arguments.environment')
  [ "$(printf '%s' "$env" | node -e 'const e = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write([e.FM_HOME, e.FM_SUPERVISOR_BACKEND, e.FM_SUPERVISION_MODEL, e.FM_TASK_INBOX, e.GOTMPDIR, e.GIT_CONFIG_KEY_0, String(e.FM_TASK_ID), String(e.FM_SUPERVISOR_TARGET)].join("|"))')" = \
    "$home|t3code|persistent|$CASE_DIR/home/state/$id.inbox|/tmp/fm-$id/gotmp|core.hooksPath|undefined|undefined" ] \
    || fail "agy secondmate launch environment mismatch (expected persistent supervision model), got '$env'"
  project=$(bash -c '. "$1"; fm_meta_get "$2" t3_project_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  [ -n "$project" ] && [ -n "$thread" ] || fail "agy secondmate meta missing project or thread id"
  [ ! -L "$home/state/.t3-supervisor-thread" ] && [ "$(cat "$home/state/.t3-supervisor-thread" 2>/dev/null)" = "$thread" ] \
    || fail "agy secondmate must record its thread id in state/.t3-supervisor-thread"
  [ -L "$home/config/t3code-token" ] || fail "agy secondmate home must link the primary credential"
  assert_grep "kind=secondmate" "$CASE_DIR/home/state/$id.meta" "agy secondmate meta missing kind=secondmate"
  assert_grep "harness=agy" "$CASE_DIR/home/state/$id.meta" "agy secondmate meta missing harness=agy"
  assert_grep "t3_instance=antigravity" "$CASE_DIR/home/state/$id.meta" "agy secondmate meta missing t3_instance=antigravity"
  if [ -e "$SPAWN_HOME/.gemini/antigravity-cli/settings.json" ] && grep -qF "$home" "$SPAWN_HOME/.gemini/antigravity-cli/settings.json"; then
    fail "a T3 agy secondmate must not pre-register the home in the standalone agy CLI trust store"
  fi
  assert_absent "$home/.claude/settings.local.json" "agy secondmate writes no Claude settings"
  assert_absent "$home/.codex/config.toml" "agy secondmate writes no Codex config"
  pass "fm-spawn.sh --backend t3code --secondmate agy: launches with persistent supervision model and records state/.t3-supervisor-thread"
}

# The default posture is T3's own full-access mode, so an explicit bypass file
# changes nothing and the codex worker still launches.
test_spawn_codex_accepts_bypass_approval_mode() {
  local id out rc mode
  id=$(t3_uid t3cfgzcodexbypass)
  t3_case spawn-codex-approval-bypass
  printf 'bypass\n' > "$CONFIG/codex-approval-mode"
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" codex --model gpt-5.6-sol); rc=$?
  expect_code 0 "$rc" "a t3code codex spawn with config/codex-approval-mode=bypass should launch"$'\n'"$out"
  mode=$(sed -n 's/^approval_mode=//p' "$CASE_DIR/state/$id.meta")
  [ "$mode" = bypass ] || fail "the launched codex worker records approval_mode=bypass, got '$mode'"
  pass "fm-spawn.sh --backend t3code codex: config/codex-approval-mode=bypass still launches"
}

test_spawn_refuses_raw_launch_command() {
  local id out rc
  id=$(t3_uid t3rawz)
  t3_case spawn-refuse-raw-launch
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" 'claude --dangerously-skip-permissions --verbose'); rc=$?
  expect_code 1 "$rc" "a t3code spawn must refuse a raw launch command"$'\n'"$out"
  assert_contains "$out" "backend=t3code cannot run a raw launch command" "the refusal must name the raw launch command"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: refuses a raw launch command before any mutation"
}

test_spawn_abort_returns_lease_only_after_archive() {  # <ok|fail>
  local archive=$1 id out rc return_line
  id=$(t3_uid "t3abortz$archive")
  t3_case "spawn-abort-$archive"
  [ "$archive" = ok ] || t3_world_set 'w.failTools = { t3_thread_organize: { code: "boom", message: "archive failed" } }'
  # A regular file where the Claude hooks go aborts the spawn after the
  # thread exists and before its record is published.
  t3_worker_setup "$id"
  printf 'blocker\n' > "$WORKER_WT/.claude"
  printf '.claude\n' >> "$(git -C "$WORKER_WT" rev-parse --git-path info/exclude)"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  [ "$rc" -ne 0 ] || fail "the blocked spawn should abort"$'\n'"$out"
  return_line=$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')
  if [ "$archive" = ok ]; then
    [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_organize" ] || fail "an abort must archive the idle thread, got '$(t3_dispatch_types)'"
    [ "$return_line" -gt "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "an abort must return the lease after the archive"$'\n'"$out"
    pass "fm-spawn.sh --backend t3code: an abort archives the thread, then returns the lease"
  else
    [ "$return_line" -eq 0 ] || fail "an abort whose archive failed must keep the lease a live thread still points at"
    assert_contains "$out" "stays leased" "the warning must say the lease was kept"
    assert_contains "$out" "treehouse return --force" "the warning must name the manual return"
    pass "fm-spawn.sh --backend t3code: an abort that cannot archive the thread keeps the lease"
  fi
}

test_uncertain_thread_launch_keeps_lease() {
  local id out rc
  id=$(t3_uid t3uncertain)
  t3_case spawn-uncertain
  t3_world_set 'w.dropTools = { t3_thread_launch: 1 }'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a lost launch response must abort spawn"
  [ "$(t3_dispatch_types)" = 't3_thread_launch!' ] || fail "a launch without an idempotency key must not be retried, got '$(t3_dispatch_types)'"
  assert_contains "$out" "did not report an outcome" "an uncertain launch must say so"
  assert_contains "$out" "stays leased until any thread T3 bound to it is found" "an uncertain launch must retain the slot"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] || fail "an uncertain launch returned the lease"
  assert_absent "$CASE_DIR/state/$id.meta" "an uncertain launch must not publish metadata"
  pass "fm-spawn.sh --backend t3code: a launch whose response was lost keeps the lease"
}

# Inherited Git config can carry credentials (an extraheader bearer token, a
# url.insteadOf with an embedded token), so the T3 env file carries only
# Firstmate's own hook entry, for every harness's file.
test_spawn_never_writes_inherited_git_config() {
  local harness model id out rc settings secret=fm-inherited-secret-7f3a
  for harness in claude codex; do
    case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; esac
    id=$(t3_uid "t3gitcfgz$harness")
    t3_case "spawn-git-config-$harness"
    t3_worker_setup "$id"
    out=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://example.invalid/.extraheader \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: bearer $secret" \
      t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
    expect_code 0 "$rc" "a $harness spawn with inherited Git config entries should succeed"$'\n'"$out"
    if grep -rqF "$secret" "$WORKER_WT" "$CASE_DIR/state"; then
      fail "an inherited GIT_CONFIG_VALUE must never be written to disk by a $harness spawn: $(grep -rlF "$secret" "$WORKER_WT" "$CASE_DIR/state")"
    fi
  done
  t3_case spawn-git-config-entries
  id=$(t3_uid t3gitcfgzentries)
  t3_worker_setup "$id"
  out=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=fm-inherited-helper \
    t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a claude spawn with an inherited credential helper should succeed"$'\n'"$out"
  settings="$WORKER_WT/.claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'Object.keys(d.env).filter((k) => k.startsWith("GIT_CONFIG_")).sort().join(" ")')" = \
    "GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0" ] || fail "the env file carries exactly one Git config entry, got $(t3_json_field "$settings" 'd.env')"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_COUNT')" = 1 ] || fail "the env file's Git config count is Firstmate's one hook entry"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_KEY_0')" = core.hooksPath ] || fail "the env file's one Git config entry is core.hooksPath"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_VALUE_0')" = "$CASE_DIR/state/$id.git-hooks" ] \
    || fail "the env file's hook entry selects the installed hook"
  pass "fm-spawn.sh --backend t3code: inherited Git config values never reach the env file, which carries only Firstmate's hook entry"
}

test_spawn_secondmate_refuses_symlinked_claude_settings() {
  local id home out rc target
  id=$(t3_uid t3smlinkz)
  t3_case spawn-secondmate-settings-link
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"
  target="$CASE_DIR/outside-settings.json"
  printf '{"env":{"OUTSIDE":"1"}}\n' > "$target"
  mkdir -p "$home/.claude"
  ln -s "$target" "$home/.claude/settings.local.json"
  out=$(spawn_t3_secondmate "$id" "$home" claude claude-sonnet-5); rc=$?
  [ "$rc" -ne 0 ] || fail "a symlinked Claude settings file must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "is a symlink" "the refusal names the symlink"
  [ "$(cat "$target")" = '{"env":{"OUTSIDE":"1"}}' ] || fail "the symlink's target must be left untouched, got '$(cat "$target")'"
  pass "fm-spawn.sh --backend t3code --secondmate: a symlinked .claude/settings.local.json is refused, never written through"
}

test_launch_gate_failure_returns_lease() {
  local id out rc
  id=$(t3_uid t3gatez)
  t3_case spawn-launch-gate-down
  t3_worker_setup "$id"
  out=$(T3_FAKE_WORLD="$T3_FAKE_WORLD" FM_T3_TREEHOUSE_GET_WORLD='w.dropTools = { t3_environment_read: 1 }' \
    t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a launch whose gate failed must abort spawn"$'\n'"$out"
  [ -z "$(t3_dispatch_types)" ] || fail "no launch may be requested after the gate failed, got '$(t3_dispatch_types)'"
  assert_not_contains "$out" "did not report an outcome" "a launch that was never requested is not an uncertain launch"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt 0 ] \
    || fail "a launch that was never requested must return the lease"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a gate failure before the launch request returns the lease"
}

test_refused_launch_turn_archives_thread_and_returns_lease() {
  local harness model id out rc
  for harness in claude codex pi agy; do
    case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; pi) model=anthropic/claude-sonnet-5 ;; agy) model=gemini-4-neon ;; esac
    id=$(t3_uid "t3turnz$harness")
    t3_case "spawn-launch-turn-refused-$harness"
    t3_world_set 'w.failTools = { t3_thread_send: { code: "turn_refused", message: "launch turn refused" } }; w.launchEnvironment = true'
    t3_worker_setup "$id"
    out=$(t3_agy_path t3_pi_path t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
    expect_code 1 "$rc" "a refused $harness launch turn must abort spawn"$'\n'"$out"
    assert_contains "$out" "T3 refused the launch turn" "the refusal is reported"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" -gt "$(t3_log_line_of 'r.tool === "t3_thread_send"')" ] \
      || fail "the idle thread of a rolled-back $harness dispatch must be archived"$'\n'"$out"
    [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt \
      "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "the lease must return after the archive"$'\n'"$out"
    assert_absent "$CASE_DIR/state/$id.meta" "the rolled-back dispatch leaves no record"
    assert_absent "$WORKER_WT/.claude/settings.local.json" "a returned $harness slot must not keep the aborted spawn's Claude settings"
    assert_absent "$WORKER_WT/CLAUDE.local.md" "a returned $harness slot must not keep the aborted spawn's channel statement"
    assert_absent "$WORKER_WT/.codex/config.toml" "a returned $harness slot must not keep the aborted spawn's Codex environment"
  done
  pass "fm-spawn.sh --backend t3code: a refused launch turn archives the thread, removes its environment files, then returns the lease"
}

test_misbound_thread_launch_returns_lease() {
  local id out rc
  id=$(t3_uid t3misbound)
  t3_case spawn-misbound
  t3_world_set 'w.bindWorktree = "/somewhere/else"'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a thread T3 bound to another worktree must abort spawn"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_organize" ] || fail "the mis-bound thread must be archived, got '$(t3_dispatch_types)'"
  assert_not_contains "$out" "did not report an outcome" "an archived mis-bound thread is not an uncertain launch"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt \
    "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "the lease must return after the archive"$'\n'"$out"
  pass "fm-spawn.sh --backend t3code: a thread T3 bound elsewhere is archived and the lease returned"
}

# The lease is returned with --force, which discards what the slot holds, so a
# slot holding uncommitted work gets no thread and is never returned.
test_dirty_leased_slot_is_kept_without_a_thread() {
  local id out rc
  id=$(t3_uid t3dirtyz)
  t3_case spawn-dirty-slot
  t3_worker_setup "$id"
  printf 'uncommitted\n' > "$WORKER_WT/work-in-progress.txt"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a leased slot holding uncommitted work must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "refusing to discard uncommitted work" "the refusal names the uncommitted work"
  assert_contains "$out" "treehouse return --force $WORKER_WT" "the refusal must name the manual return"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a slot holding uncommitted work, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] \
    || fail "a slot holding uncommitted work must never be force-returned"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a leased slot holding uncommitted work gets no thread and keeps its lease"
}

# A clean slot whose refresh fails holds nothing to lose, so it gets no thread
# and goes back to the pool.
test_clean_slot_refresh_failure_returns_lease() {
  local id out rc
  id=$(t3_uid t3fetchz)
  t3_case spawn-fetch-failure
  t3_worker_setup "$id"
  git -C "$WORKER_PROJ" remote set-url origin "$CASE_DIR/missing-origin.git"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a leased slot whose origin cannot be fetched must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "could not fetch origin" "the refusal names the failed fetch"
  assert_not_contains "$out" "stays leased" "a clean slot must not be kept leased"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a slot that could not be brought current, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt 0 ] \
    || fail "a clean slot whose refresh failed must be returned"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a clean leased slot whose refresh fails gets no thread and is returned"
}

# A secondmate home outlives an aborted spawn, so once the thread's archive is
# proven the T3 environment the spawn wrote there leaves with it, and the
# home's own settings stay.
test_aborted_t3_secondmate_spawn_removes_home_env() {
  local harness model id home out rc settings
  for harness in claude codex pi agy; do
    case "$harness" in
      claude) model=claude-sonnet-5 ;;
      codex) model=gpt-5.6-sol ;;
      pi) model=anthropic/claude-sonnet-5 ;;
      agy) model=gemini-4-neon-high ;;
    esac
    id=$(t3_uid "t3smabortz$harness")
    t3_case "spawn-secondmate-abort-$harness"
    t3_world_set 'w.failTools = { t3_thread_send: { code: "turn_refused", message: "launch turn refused" } }'
    if [ "$harness" = pi ] || [ "$harness" = agy ]; then
      t3_world_set 'w.launchEnvironment = true'
    fi
    home="$CASE_DIR/sm-home"
    make_t3_secondmate_home "$home" "$id"
    settings="$home/.claude/settings.local.json"
    mkdir -p "$home/.claude"
    printf '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep"}}\n' > "$settings"
    if [ "$harness" = pi ] || [ "$harness" = agy ]; then
      out=$(t3_no_cli_path spawn_t3_secondmate "$id" "$home" "$harness" "$model"); rc=$?
    else
      out=$(spawn_t3_secondmate "$id" "$home" "$harness" "$model"); rc=$?
    fi
    expect_code 1 "$rc" "a refused $harness secondmate launch turn must abort spawn"$'\n'"$out"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" -gt "$(t3_log_line_of 'r.tool === "t3_thread_send"')" ] \
      || fail "the aborted $harness secondmate's thread must be archived"$'\n'"$out"
    [ "$(t3_json_field "$settings" 'JSON.stringify(d)')" = '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep"}}' ] \
      || fail "an aborted $harness secondmate spawn must leave only the home's own settings, got '$(cat "$settings")'"
    assert_absent "$home/.codex/config.toml" "an aborted $harness secondmate spawn must not leave its Codex environment"
    assert_absent "$home/state/.t3-supervisor-thread" "an aborted $harness secondmate spawn must not leave a recorded supervisor thread id"
    [ ! -L "$home/config/t3code-token" ] || fail "an aborted $harness secondmate spawn must not leave the credential link"
    [ -e "$CONFIG/t3code-token" ] || fail "removing the home's credential link must leave the primary's credential"
    assert_absent "$CASE_DIR/home/state/$id.meta" "the rolled-back secondmate leaves no record"
  done
  pass "fm-spawn.sh --backend t3code --secondmate: an aborted spawn archives its thread, then removes the T3 environment it wrote into the home"
}

test_uncertain_launch_message_keeps_task_record() {
  local id out rc thread
  id=$(t3_uid t3uncertainturn)
  t3_case spawn-uncertain-turn
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a launch brief whose reply was lost must still fail the spawn"$'\n'"$out"
  assert_not_contains "$out" "T3 refused the launch turn" "a possibly delivered brief must never be reported as refused"
  assert_contains "$out" "may already have been delivered" "a lost launch reply must say the brief may have landed"
  assert_contains "$out" "resend only the identical brief text, which reuses its request id" "the error must name the only safe resend"
  assert_present "$CASE_DIR/state/$id.meta" "a possibly delivered launch must keep its task record"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/state/$id.meta")
  assert_contains "$out" "T3 thread $thread" "the error must name the thread to inspect"
  [ "$(t3_fake_calls t3_thread_send | grep -c .)" = 1 ] || fail "the launch brief must never be retried automatically"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "the thread must be neither archived nor relaunched, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] || fail "a possibly running worker must keep its lease"
  [ -d "$CASE_DIR/state/$id.git-hooks" ] || fail "an uncertain accepted launch must keep the Git hook directory its thread uses"$'\n'"$out"
  pass "fm-spawn.sh --backend t3code: a launch brief whose reply is lost is reported unconfirmed and keeps its task record"
}

test_scout_teardown_stops_and_archives_before_slot_return() {  # [harness]
  local harness=${1:-codex} proj wt data state id out rc neutral fb thread=mcp:2c8f0d4e-7b1a-4f3c-9e2d-abcdef012345
  id=$(t3_uid "t3teardownz1$harness")
  t3_case "teardown-$harness" running
  t3_world "$(t3_thread_json "$thread" running false)"
  proj="$CASE_DIR/project"; wt="$CASE_DIR/wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    "harness=$harness" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1" \
    "decisions_reviewed=1" "decision_keys="
  # A pi or agy worker's environment rode its launch, so its slot holds no env files.
  if [ "$harness" != pi ] && [ "$harness" != agy ]; then
    mkdir -p "$wt/.codex"
    printf '# Generated by Firstmate T3 Code\n[shell_environment_policy]\nset = { FM_TASK_ID = "%s" }\n' "$id" > "$wt/.codex/config.toml"
    printf 'statement\n' > "$wt/CLAUDE.local.md"
  fi
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  out=$( PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  expect_code 0 "$rc" "t3code scout teardown should succeed once the report exists"$'\n'"$out"
  assert_absent "$wt/.codex/config.toml" "teardown must remove the codex env config before the slot is reused"
  assert_absent "$wt/CLAUDE.local.md" "teardown must remove the channel statement before the slot is reused"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] || fail "teardown must interrupt then archive exactly once, got '$(t3_dispatch_types)'"
  local archive_line return_line
  archive_line=$(t3_log_line_of 'r.tool === "t3_thread_organize"')
  return_line=$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')
  [ "$return_line" -gt 0 ] || fail "teardown must return the slot through treehouse"
  [ "$archive_line" -lt "$return_line" ] || fail "the thread must be archived before the slot is returned (archive line $archive_line, return line $return_line)"
  assert_absent "$state/$id.meta" "teardown should remove task metadata"
  pass "fm-teardown.sh backend=t3code $harness: interrupts and archives the thread with a proven close, then returns the slot"
}

test_secondmate_teardown_archives_thread_before_home_removal_without_project_delete() {
  local home data state config id out rc thread=mcp:4e0f2a6b-9d3c-4b5e-af4f-0123456789cd archive_line harness=${1:-claude} journal='' nolsof
  t3_require_tomllib test_secondmate_teardown_archives_thread_before_home_removal_without_project_delete || return 0
  command -v lsof >/dev/null 2>&1 || { printf 'note: %s skipped: lsof is required to prove a process left the home\n' "${FUNCNAME[0]}"; return 0; }
  id=$(t3_uid "t3smtdz1-$harness")
  t3_case "teardown-secondmate-$harness" running
  t3_world "$(t3_thread_json "$thread" running false)"
  home="$CASE_DIR/sm-home"; data="$CASE_DIR/data"; state="$CASE_DIR/state"; config="$CONFIG"
  if [ "$harness" = codex ]; then
    fm_git_worktree "$CASE_DIR/home-project" "$home" "fm/$id"
    mkdir "$home/.codex"
    printf 'model = "gpt-5.6-sol"\n' > "$home/.codex/config.toml"
    git -C "$home" add .codex/config.toml
    git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm config
    "$ROOT/bin/fm-t3code-codex-env.sh" install "$home" "FM_HOME=$home" || fail "install secondmate overlay"
    journal=$(git -C "$home" rev-parse --git-path fm-t3code-codex-env.json)
  fi
  mkdir -p "$data" "$state" "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin" "$home/.claude"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '{"env":{"FM_HOME":"%s"}}\n' "$home" > "$home/.claude/settings.local.json"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$home" "project=$home" \
    "harness=$harness" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-sm" "home=$home"
  FM_T3_HOME="$home" t3_world_set 'w.probePath = process.env.FM_T3_HOME'
  # T3 detaches the provider asynchronously after the archive reads back, so a
  # process rooted in the home can outlive the proven archive.
  (cd "$home/state" && exec sleep 300) &
  PROVIDER_PID=$!
  out=$( PATH="$(fm_test_base_path_sans "$PATH" lsof)" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1 )
  rc=$?
  [ "$rc" -ne 0 ] || fail "teardown must refuse a T3 secondmate when lsof is unavailable"$'\n'"$out"
  assert_contains "$out" "lsof is unavailable" "the refusal names the missing lsof"
  [ -z "$(t3_dispatch_types)" ] || fail "a missing lsof must refuse before the thread is interrupted or archived, got '$(t3_dispatch_types)'"
  assert_present "$state/$id.meta" "a missing lsof keeps the endpoint record"
  [ -z "$journal" ] || assert_present "$journal" "a missing lsof keeps the T3 environment the home still runs on"
  nolsof="$CASE_DIR/nolsof"
  mkdir -p "$nolsof"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$nolsof/lsof"
  chmod +x "$nolsof/lsof"
  out=$( PATH="$nolsof:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1 )
  rc=$?
  [ "$rc" -ne 0 ] || fail "teardown must refuse when it cannot prove the home's processes ended"$'\n'"$out"
  assert_contains "$out" "cannot determine leaked processes" "the refusal names the unproven process scan"
  assert_present "$home/AGENTS.md" "an unproven shutdown keeps the secondmate home"
  assert_present "$state/$id.meta" "an unproven shutdown keeps the endpoint record"
  kill -0 "$PROVIDER_PID" 2>/dev/null || fail "the refused teardown must not have touched the provider"
  out=$( FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1 )
  rc=$?
  expect_code 0 "$rc" "t3code secondmate teardown should succeed"$'\n'"$out"
  ! kill -0 "$PROVIDER_PID" 2>/dev/null || fail "a provider process rooted in the home must be ended before the home is removed"
  wait "$PROVIDER_PID" 2>/dev/null || true
  PROVIDER_PID=
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] \
    || fail "secondmate teardown must interrupt then archive exactly once and never delete the project, got '$(t3_dispatch_types)'"
  archive_line=$(t3_log_line_of 'r.tool === "t3_thread_organize"')
  [ "$(t3_request "$archive_line" 'r.probe')" = true ] || fail "the thread must be archived while the home still exists"
  assert_absent "$home" "teardown should remove the secondmate home"
  [ -z "$journal" ] || assert_absent "$journal" "secondmate cleanup must retire its tracked Codex overlay before removing the home"
  assert_absent "$state/$id.meta" "teardown should remove task metadata"
  pass "fm-teardown.sh backend=t3code secondmate: interrupts and archives, then ends the home's lingering provider process before the home is removed; an unprovable scan keeps the home"
}

test_teardown_refuses_when_t3_is_unreachable() {
  local proj wt data state id out rc neutral fb down thread=mcp:3d9e1f5a-8c2b-4a4d-8f3e-fedcba543210
  id=$(t3_uid t3teardownz2)
  t3_case teardown-unreachable running
  proj="$CASE_DIR/project"; wt="$CASE_DIR/wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1" \
    "decisions_reviewed=1" "decision_keys="
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  down=$(t3_down_config)
  out=$( PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$down" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  [ "$rc" -ne 0 ] || fail "teardown must refuse when the T3 server cannot be reached"
  assert_contains "$out" "is unreachable" "the early runtime gate must explain the refusal"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "a refused teardown must not return the slot"
  assert_present "$state/$id.meta" "a refused teardown must preserve metadata"
  t3_world_set 'w.tools = ["t3_thread_send","t3_thread_read","t3_thread_wait","t3_thread_interrupt","t3_thread_organize","t3_project_list","t3_project_create","t3_environment_read"]'
  out=$( PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 ); rc=$?
  expect_code 1 "$rc" "a server the capability gate refuses must stop teardown before cleanup"
  assert_contains "$out" "lacks t3_thread_launch" "the gate refusal must name the missing tool"
  [ -z "$(t3_dispatch_types)" ] || fail "a gate-refused teardown must not mutate"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "a gate-refused teardown must not return the slot"
  assert_present "$state/$id.meta" "a gate-refused teardown must preserve metadata"
  pass "fm-teardown.sh backend=t3code: an unreachable or gate-refused server keeps the slot a live thread still points at"
}

# t3_item_count <thread-id> <text>: how many items of the fake thread carry <text>.
t3_item_count() {
  node -e 'const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String((w.threads[process.argv[2]].items || []).filter((i) => i.text === process.argv[3]).length))' "$T3_FAKE_WORLD" "$1" "$2"
}

# A request id that may already be in flight stays unproven when the next
# attempt fails locally before its request goes out, so the logical delivery
# is retried under the same id instead of being rebuilt under a new one.
test_held_send_local_failure_stays_unconfirmed() {
  local thread=mcp:7e8f9a0b-2c3d-4e5f-9a0b-456789abcdef rc out
  t3_case send-held-local-failure
  t3_world "$(t3_thread_json "$thread" completed false)"
  t3_run 'FM_T3CODE_CLIENT_REQUEST_ID=req-held TMPDIR="$2/no-such-dir" fm_backend_t3code_turn_start "$1" "frozen digest"' \
    "$thread" "$CASE_DIR" 2>/dev/null; rc=$?
  expect_code 7 "$rc" "a caller-held request id must stay unconfirmed when the attempt fails before its request goes out"
  t3_run 'TMPDIR="$2/no-such-dir" fm_backend_t3code_turn_start "$1" "fresh text"' "$thread" "$CASE_DIR" 2>/dev/null; rc=$?
  expect_code 1 "$rc" "a fresh delivery that fails before its request goes out is proven non-delivery"
  [ -z "$(t3_dispatch_types)" ] || fail "no send may go out when the attempt fails locally, got '$(t3_dispatch_types)'"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a reply lost after commit must read unconfirmed, got '$out'"
  out=$(t3_run 'TMPDIR="$2/no-such-dir" fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" "$CASE_DIR" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry of a recorded request id that fails locally must stay unconfirmed, got '$out'"
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = empty ] || fail "the next retry under the recorded id must be accepted, got '$out'"
  [ "$(t3_item_count "$thread" "deliver once")" = 1 ] || fail "the retried logical delivery must land once"
  pass "t3code send: a held request id stays unconfirmed when the next attempt fails locally, and the retry lands once"
}

# T3 commits a send before replying. A reply lost after the request went out
# must read unconfirmed, through the adapter and through fm-send, and a resend
# must reuse the request id so the message lands once.
test_lost_send_reply_is_unconfirmed_and_resend_is_idempotent() {
  local id out rc sends accepted down thread=mcp:5c6d7e8f-0a1b-4c2d-9e3f-23456789abcd
  t3_case send-lost-reply
  t3_world "$(t3_thread_json "$thread" completed false)"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a reply lost after commit must read unconfirmed, not a proven failure, got '$out'"
  # A retry that fails before its request goes out proves nothing about the
  # committed attempt: it stays unconfirmed and keeps the request id.
  down=$(t3_down_config)
  out=$(FM_CONFIG_OVERRIDE="$down" FM_STATE_OVERRIDE="$CASE_DIR/state" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$ROOT" "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry against an unreachable server must stay unconfirmed, got '$out'"
  t3_world_set 'w.failTools = { t3_environment_read: { code: "unavailable", message: "starting up" } }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry whose gate read fails must stay unconfirmed, got '$out'"
  t3_world_set 'w.failTools = {}'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = empty ] || fail "the resend must succeed, got '$out'"
  [ "$(t3_item_count "$thread" "deliver once")" = 1 ] || fail "the committed send and its resend must be one delivery"
  [ "$(t3_fake_calls t3_thread_send | node -e 'const ids=new Set(require("fs").readFileSync(0,"utf8").trim().split("\n").map((l)=>JSON.parse(l).clientRequestId)); process.stdout.write(String(ids.size))')" = 1 ] \
    || fail "the resend must reuse the logical delivery's request id"
  sends="$CASE_DIR/state/t3code-sends"
  accepted=$(find "$sends" -name '*.accepted')
  [ "$(printf '%s\n' "$accepted" | grep -c .)" = 1 ] || fail "the accepted delivery's outcome must be retained, got '$accepted'"
  node -e '
const o = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const id = require("path").basename(process.argv[1], ".accepted");
if (o.clientRequestId !== id || !/^msg:/.test(o.messageId || "") || !o.runId || o.delivery !== "started") process.exit(1);
' "$accepted" || fail "the retained outcome must carry the request id, messageId, runId, and delivery, got '$(cat "$accepted")'"
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$(t3_item_count "$thread" "deliver once")" = 2 ] || fail "after a proven delivery the same text later is a new delivery"
  [ "$(find "$sends" -name '*.accepted' | grep -c .)" = 2 ] || fail "each accepted delivery keeps its own outcome"
  [ -z "$(find "$sends" -type f ! -name '*.accepted')" ] || fail "a proven delivery leaves no in-flight record behind"
  fm_touch_epoch "$(( $(date +%s) - 172800 ))" "$accepted"
  t3_run 'fm_backend_t3code_send_text_submit "$1" "another" 3 0.01 0.01' "$thread" >/dev/null 2>&1
  [ ! -e "$accepted" ] || fail "an accepted outcome older than a day is pruned"

  id=$(t3_uid t3sendlost1)
  make_t3_control_task send-lost-fm-send "$id" "$thread" completed
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/compact now" 2>&1); rc=$?
  expect_code 3 "$rc" "fm-send must report a lost T3 reply as delivered-unconfirmed (exit 3), never as not sent"$'\n'"$out"
  assert_contains "$out" "verdict=unconfirmed" "fm-send names the unconfirmed verdict"
  assert_not_contains "$out" "text not sent" "a possibly delivered message must never be reported as not sent"
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/compact now" 2>&1); rc=$?
  expect_code 0 "$rc" "the identical resend through fm-send succeeds"$'\n'"$out"
  [ "$(t3_item_count "$thread" "/compact now")" = 1 ] || fail "fm-send's resend after a lost reply must land as one delivery"
  pass "t3code send: a reply lost after commit is unconfirmed through the adapter and fm-send, and the resend lands once"
}

# A marked secondmate request on the typed plane (a slash command) carries a
# fresh correlation on every plain rerun, so a lost reply must never be
# answered with advice to resend the same text.
test_lost_send_reply_to_secondmate_names_armed_correlation() {
  local id out rc thread=mcp:1c2d3e4f-6a7b-4c8d-9e0f-89abcdef0123
  id=$(t3_uid t3smlost1)
  make_t3_control_task send-lost-secondmate "$id" "$thread" completed
  fm_write_meta "$CTRL_STATE/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "home=$CASE_DIR/sm-home" "project=$CTRL_PROJ" \
    "harness=claude" "kind=secondmate" "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/status" 2>&1); rc=$?
  expect_code 3 "$rc" "a lost reply to a typed secondmate request is delivered-unconfirmed (exit 3)"$'\n'"$out"
  assert_contains "$out" "verdict=unconfirmed" "fm-send names the unconfirmed verdict"
  assert_not_contains "$out" "resend only the identical text" "a marked request must not be told to resend: a rerun mints a new correlation"
  assert_contains "$out" "do not resend" "a marked request is told not to resend"
  assert_contains "$out" "stays armed" "the armed correlation is named"
  pass "t3code send: a lost reply to a secondmate names its armed correlation instead of advising a resend"
}

# t3_watch_cycles <state-dir> <n>: source the real watcher (its guard returns
# before the lock and loop) and run <n> event-wait cycles, recording each wake
# reason in $CASE_DIR/wakes. The poll budget covers discovery and MCP setup
# even on a contended runner. The fake server caps the run wait independently.
t3_watch_cycles() {
  FM_STATE_OVERRIDE="$1" FM_CONFIG_OVERRIDE="$CONFIG" FM_ROOT_OVERRIDE="$ROOT" \
    FM_POLL=15 FM_GUARD_GRACE=60 FM_WATCHER_STALE_GRACE=60 WAKES="$CASE_DIR/wakes" \
    bash -c '. "$0/bin/fm-watch.sh"; wake() { printf "%s\n" "$1" >> "$WAKES"; }; for _ in $(seq "$1"); do event_wait_or_sleep; done' "$ROOT" "$2"
}

# A pending question surfaces through the watcher's push splice at once, once
# per request, with the way to answer it; a run's end wakes the wait early.
test_push_wait_escalates_pending_question_once() {
  local thread=mcp:6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde state
  t3_case push-pending running
  t3_world "$(t3_thread_json "$thread" running false)"
  t3_world_set 'w.waitCapMs = 100'
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [{ id: "q1", header: "h", question: "Which?", options: [] }] }, { id: "req-perm", kind: "approval", status: "pending" }]'
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/t3push1.meta" "window=fm-t3push1" "backend=t3code" "t3_thread_id=$thread" "kind=ship" "harness=claude"
  t3_watch_cycles "$state" 2 || fail "the watcher's event wait failed"
  [ "$(wc -l < "$CASE_DIR/wakes")" -eq 1 ] || fail "one pending request set must wake exactly once, got: $(cat "$CASE_DIR/wakes")"
  assert_grep "$thread (t3code: agent blocked - waiting on human" "$CASE_DIR/wakes" "the wake names the T3 worker and the blocked cause"
  assert_grep "T3 question req-q1 pending - read and answer with bin/fm-t3-answer.sh" "$CASE_DIR/wakes" "the wake names the question and how to answer it"
  assert_grep "1 T3 permission approval(s) pending - only T3 Code itself can approve" "$CASE_DIR/wakes" "the wake separates the approval the question tools cannot answer"
  assert_grep "$thread" "$state/.wake-queue" "the escalation is durably queued"
  assert_present "$state/.t3code-escalated-mcp_6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde" "the escalated request set must be recorded"
  [ "$(t3_fake_calls t3_thread_wait | tail -1 | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0,"utf8")).runId||"")')" = run-1 ] \
    || fail "the event wait must wait on the exact active run"
  # Answering clears the escalation; the next distinct request escalates again.
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = []'
  t3_watch_cycles "$state" 1 || fail "the watcher's event wait failed after the answer"
  [ ! -e "$state/.t3code-escalated-mcp_6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde" ] || fail "an answered request must clear its escalation marker"
  [ "$(wc -l < "$CASE_DIR/wakes")" -eq 1 ] || fail "with nothing pending there is no new wake"
  pass "t3code push wait: a pending question wakes the supervisor once with how to answer it, approvals are named apart, and answering clears it"
}

test_answer_script_reads_and_answers_questions() {
  local id thread=mcp:7e8f9a0b-2c3d-4e4f-9a5b-456789abcdef out rc
  id=$(t3_uid t3answer1)
  make_t3_control_task answer "$id" "$thread" running
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [{ id: "q1", header: "h", question: "Ship it?", options: [{ label: "yes", description: "y" }] }] }]'
  run_answer() { FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$ROOT/bin/fm-t3-answer.sh" "$@" 2>&1; }
  out=$(run_answer "$id"); rc=$?
  expect_code 0 "$rc" "listing pending questions: $out"
  assert_contains "$out" '"requestId":"req-q1"' "the question id is listed"
  assert_contains "$out" "Ship it?" "the question's content is listed"
  out=$(run_answer "$id" req-q1 '{"q1":"yes"}'); rc=$?
  expect_code 0 "$rc" "answering: $out"
  [ "$(t3_fake_calls t3_pending_request_respond | tail -1)" = "{\"threadId\":\"$thread\",\"requestId\":\"req-q1\",\"answers\":{\"q1\":\"yes\"}}" ] \
    || fail "the answer must reach t3_pending_request_respond, got '$(t3_fake_calls t3_pending_request_respond)'"
  fm_write_meta "$CTRL_STATE/tmuxtask.meta" "window=s:w" "kind=ship"
  out=$(run_answer tmuxtask); rc=$?
  expect_code 1 "$rc" "a non-T3 task has no pending requests to answer"
  pass "fm-t3-answer.sh: lists a T3 worker's pending questions and answers one by request id"
}

# A secondmate whose last T3 run failed still has a readable thread; recovery
# continues it there instead of archiving it and launching a second thread.
test_failed_t3_secondmate_is_resumed_in_place() {
  local thread=mcp:8f9a0b1c-3d4e-4f5a-8b6c-56789abcdef0 state out
  t3_case secondmate-failed failed
  t3_world "$(t3_thread_json "$thread" failed false)"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/smfail.meta" "window=fm-smfail" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
  out=$(STATE="$state" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smfail poll
printf "probe=%s resume=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_RESUME" "$FM_SM_LIVE_KILL"
fm_secondmate_liveness_relaunch "$1" smfail && echo relaunched=yes || echo relaunched=no
' "$ROOT" "$state/smfail.meta" 2>&1)
  assert_contains "$out" "probe=relaunchable resume=1 kill=0" "a failed T3 run is resumed in place, never killed: $out"
  assert_contains "$out" "relaunched=yes" "the resume succeeds: $out"
  [ "$(t3_dispatch_types)" = t3_thread_send ] || fail "recovery must only send a resume turn to the existing thread (no archive, no launch), got '$(t3_dispatch_types)'"
  [ "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.threadId')" = "$thread" ] || fail "the resume turn goes to the recorded thread"
  assert_contains "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.message')" \
    "Re-read your AGENTS.md and your home's config first" "the resumed conversation is told to re-read, as a fresh launch would"
  assert_grep "t3_thread_id=$thread" "$state/smfail.meta" "the endpoint record is unchanged"
  assert_grep relaunched "$state/.secondmate-relaunch-smfail" "the resume is recorded in the relaunch ledger"
  pass "secondmate liveness backend=t3code: a failed run is resumed on its own thread, never archived and replaced"
}

# A secondmate whose thread was archived while its run still drains is not
# proven closed: recovery leaves it in place instead of launching a second
# supervisor beside the draining one.
test_draining_archived_t3_secondmate_is_not_relaunched() {
  local thread=mcp:0b1c2d3e-5f6a-4b7c-8d9e-789abcdef012 state out
  t3_case secondmate-draining running
  t3_world "$(t3_thread_json "$thread" running true)"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/smdrain.meta" "window=fm-smdrain" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
  out=$(STATE="$state" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smdrain poll
printf "probe=%s state=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_STATE"
' "$ROOT" "$state/smdrain.meta" 2>&1)
  assert_not_contains "$out" "probe=relaunchable" "an archived thread with an active run must not be relaunchable: $out"
  assert_contains "$out" "state=unreadable" "an archived thread with an active run reads unreadable: $out"
  [ -z "$(t3_dispatch_types)" ] || fail "probing a draining thread must dispatch nothing, got '$(t3_dispatch_types)'"
  pass "secondmate liveness backend=t3code: an archived thread whose run still drains is left in place, not replaced"
}

# A pooled secondmate home (a Treehouse slot of the Firstmate root) is
# returned only after the provider process T3 detaches asynchronously has
# ended, so the next holder never shares the slot with it.
test_pooled_t3_secondmate_home_returned_only_after_provider_exits() {
  local id thread=mcp:9a0b1c2d-4e5f-4a6b-9c7d-6789abcdef01 root home state data fb out rc provider
  id=$(t3_uid t3smpool1)
  command -v lsof >/dev/null 2>&1 || { printf 'note: %s skipped: lsof is required to prove a process left the home\n' "${FUNCNAME[0]}"; return 0; }
  t3_case teardown-secondmate-pooled running
  t3_world "$(t3_thread_json "$thread" running false)"
  root="$CASE_DIR/fm-root"; home="$CASE_DIR/pool-slot"; state="$CASE_DIR/state"; data="$CASE_DIR/data"
  fm_git_worktree "$root" "$home" "fm/$id"
  mkdir -p "$data" "$state" "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$home" "project=$home" \
    "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-sm" "home=$home"
  # What the T3 spawn wrote into the home, beside the home's own settings.
  mkdir -p "$home/.claude" "$home/.codex"
  printf '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep","FM_SUPERVISOR_TARGET":"%s","FM_T3CODE_ENV_KEYS":"FM_SUPERVISOR_TARGET"}}\n' \
    "$thread" > "$home/.claude/settings.local.json"
  printf '# Generated by Firstmate T3 Code\n[shell_environment_policy]\nset = { FM_HOME = "%s" }\n' "$home" > "$home/.codex/config.toml"
  ln -s "$CONFIG/t3code-token" "$home/config/t3code-token"
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  (cd "$home/state" && exec sleep 300) &
  provider=$!
  cat > "$fb/treehouse" <<TH
#!/usr/bin/env bash
if kill -0 $provider 2>/dev/null; then printf 'provider-alive\n'; else printf 'provider-gone\n'; fi >> '$CASE_DIR/return.log'
if [ -e '$home/.codex/config.toml' ] || [ -L '$home/config/t3code-token' ] \
  || grep -q FM_SUPERVISOR_TARGET '$home/.claude/settings.local.json'; then
  printf 't3-env-present\n' >> '$CASE_DIR/return.log'
fi
exit 0
TH
  chmod +x "$fb/treehouse"
  out=$( PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$root" FM_HOME="$CASE_DIR/home" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1 )
  rc=$?
  kill "$provider" 2>/dev/null || true
  wait "$provider" 2>/dev/null || true
  expect_code 0 "$rc" "pooled t3code secondmate teardown should succeed"$'\n'"$out"
  [ "$(cat "$CASE_DIR/return.log" 2>/dev/null)" = provider-gone ] \
    || fail "the slot must be returned exactly once, after the provider process ended and without the T3 environment, got '$(cat "$CASE_DIR/return.log" 2>/dev/null)'"$'\n'"$out"
  [ "$(t3_json_field "$home/.claude/settings.local.json" 'JSON.stringify(d)')" = '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep"}}' ] \
    || fail "the home's own settings must survive while Firstmate's keys leave, got '$(cat "$home/.claude/settings.local.json")'"
  [ -e "$CONFIG/t3code-token" ] || fail "removing the home's credential link must leave the primary's credential"
  pass "fm-teardown.sh backend=t3code pooled secondmate: the slot returns only after the provider ended, without the T3 environment the spawn wrote"
}

# A T3 secondmate torn down as the child of another secondmate goes through
# the same shutdown barrier before its own home is removed.
test_nested_t3_secondmate_home_reaped_before_removal() {
  local id child=t3smnestzchild thread=mcp:1f2e3d4c-5b6a-4978-8a9b-0c1d2e3f4a5b child_thread=mcp:6a7b8c9d-0e1f-4a2b-9c3d-4e5f6a7b8c9d
  id=$(t3_uid t3smnestz)
  local home child_home data state out rc h
  command -v lsof >/dev/null 2>&1 || { printf 'note: %s skipped: lsof is required to prove a process left the home\n' "${FUNCNAME[0]}"; return 0; }
  t3_case teardown-secondmate-nested running
  t3_world "$(t3_thread_json "$thread" running false)" "$(t3_thread_json "$child_thread" running false)"
  home="$CASE_DIR/sm-home"; child_home="$CASE_DIR/child-home"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  for h in "$home" "$child_home"; do
    mkdir -p "$h/state" "$h/data" "$h/config" "$h/projects" "$h/bin"
    printf '# Firstmate\n' > "$h/AGENTS.md"
  done
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '%s\n' "$child" > "$child_home/.fm-secondmate-home"
  mkdir -p "$data" "$state"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$home" "project=$home" \
    "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-sm" "home=$home"
  fm_write_meta "$home/state/$child.meta" \
    "window=fm-$child" "endpoint_task_id=$child" "worktree=$child_home" "project=$child_home" \
    "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" \
    "backend=t3code" "t3_thread_id=$child_thread" "t3_project_id=proj-sm" "home=$child_home"
  (cd "$child_home/state" && exec sleep 300) &
  PROVIDER_PID=$!
  out=$( FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1 )
  rc=$?
  expect_code 0 "$rc" "forced teardown of a T3 secondmate with a nested T3 secondmate should succeed"$'\n'"$out"
  ! kill -0 "$PROVIDER_PID" 2>/dev/null || fail "a provider process rooted in the nested secondmate's home must be ended before that home is removed"$'\n'"$out"
  wait "$PROVIDER_PID" 2>/dev/null || true
  PROVIDER_PID=
  [ "$(t3_fake_calls t3_thread_organize | grep -c "$child_thread")" = 1 ] || fail "the nested secondmate's thread must be archived"
  assert_absent "$child_home" "teardown should remove the nested secondmate home"
  assert_absent "$home" "teardown should remove the secondmate home"
  pass "fm-teardown.sh backend=t3code: a nested T3 secondmate's home is reaped before it is removed"
}

# The Claude PR-tool clause is scoped to servers older than the first build
# on which T3's pull-request tools were verified safe in a Claude session.
test_claude_pr_tool_clause_version_boundary() {
  local version
  t3_case pr-tool-boundary
  for version in 0.0.46-nightly.20261010.2935:yes 0.0.46-nightly.20261011.1:yes 0.0.46:yes 0.0.47-nightly.20261001.1:yes \
      0.0.46-nightly.20261010.2934:no 0.0.46-nightly.20261008.2833:no 0.0.45:no 0.0.46-nightly.fake:no; do
    FM_T3_V="${version%%:*}" t3_world_set 'w.serverVersion = process.env.FM_T3_V'
    if t3_run 'fm_backend_t3code_claude_pr_tools_verified'; then
      [ "${version#*:}" = yes ] || fail "T3 ${version%%:*} predates the verified build, so its Claude workers keep the PR-tool clause"
    else
      [ "${version#*:}" = no ] || fail "T3 ${version%%:*} is at or past the verified build, so its Claude workers need no PR-tool clause"
    fi
  done
  t3_world_set 'w.serverVersion = "0.0.46-nightly.20261010.2935"; w.revoked = true'
  t3_run 'fm_backend_t3code_claude_pr_tools_verified' && fail "an unreadable server must keep the safer clause"
  pass "t3code Claude PR-tool clause: dropped only at or past the verified T3 build, kept for older or unreadable servers"
}

# A T3 secondmate whose thread reads missing (archived) re-proves the close
# through the idempotent kill before any replacement thread is launched; when
# that proof fails, the thread and its record stay and nothing is spawned.
test_t3_secondmate_missing_thread_reproves_close_before_replacement() {
  local thread=mcp:0b1c2d3e-5f6a-4b7c-8d9e-789abcdef012 root state out
  t3_case secondmate-missing completed
  t3_world "$(t3_thread_json "$thread" completed true)"
  root="$CASE_DIR/fake-root"
  mkdir -p "$root/bin"
  printf '#!/usr/bin/env bash\nprintf "SPAWN %%s\\n" "$*" >> "%s"\n' "$CASE_DIR/spawns" > "$root/bin/fm-spawn.sh"
  chmod +x "$root/bin/fm-spawn.sh"
  run_relaunch() {  # <state-dir> <js run between probe and relaunch>
    mkdir -p "$1"
    fm_write_meta "$1/smgone.meta" "window=fm-smgone" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
    STATE="$1" FM_STATE_OVERRIDE="$1" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" FM_ROOT_OVERRIDE="$root" \
      WORLD="$T3_FAKE_WORLD" BETWEEN="$2" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smgone poll
printf "probe=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_KILL"
node -e "const fs=require(\"fs\"); let w=JSON.parse(fs.readFileSync(process.env.WORLD,\"utf8\")); eval(process.env.BETWEEN); fs.writeFileSync(process.env.WORLD, JSON.stringify(w))"
fm_secondmate_liveness_relaunch "$1" smgone && echo relaunched=yes || echo "relaunched=no status=$FM_SM_LIVE_STATUS reason=$FM_SM_LIVE_REASON"
' "$ROOT" "$1/smgone.meta" 2>&1
  }
  out=$(run_relaunch "$CASE_DIR/state-ok" '')
  assert_contains "$out" "probe=relaunchable kill=1" "a missing T3 thread must re-prove its close before replacement: $out"
  assert_contains "$out" "relaunched=yes" "a proven archive lets the replacement launch: $out"
  assert_grep "SPAWN smgone --secondmate" "$CASE_DIR/spawns" "the guarded secondmate spawn runs after the proven close"
  : > "$CASE_DIR/spawns"
  out=$(run_relaunch "$CASE_DIR/state-fail" 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }')
  assert_contains "$out" "relaunched=no status=skipped reason=could not prove the old t3code endpoint $thread closed" "an unproved close must stop recovery: $out"
  [ ! -s "$CASE_DIR/spawns" ] || fail "no replacement may be spawned after an unproved close, got $(cat "$CASE_DIR/spawns")"
  assert_grep "t3_thread_id=$thread" "$CASE_DIR/state-fail/smgone.meta" "the endpoint record is kept"
  assert_grep failed "$CASE_DIR/state-fail/.secondmate-relaunch-smgone" "the refused attempt is recorded in the relaunch ledger"
  pass "secondmate liveness backend=t3code: a missing thread re-proves its archive before replacement, and an unproved close spawns nothing"
}

# Treehouse handing back the spawning project itself is refused by the
# isolation guard; the abort then leaves that checkout and its lease alone.
test_spawn_rejected_lease_is_neither_cleaned_nor_returned() {
  local id out rc
  id=$(t3_uid t3rejectz)
  t3_case spawn-rejected-lease
  t3_worker_setup "$id"
  mkdir -p "$WORKER_PROJ/.claude"
  printf '{"permissions":{"allow":["Bash(ls)"]}}\n' > "$WORKER_PROJ/.claude/settings.local.json"
  WORKER_WT=$WORKER_PROJ
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a lease on the spawning project must be refused"$'\n'"$out"
  assert_contains "$out" "did not yield an isolated worktree" "the isolation guard must refuse the project itself"
  assert_contains "$out" "treehouse return --force $WORKER_PROJ" "the refusal must name the manual return"
  assert_grep "Bash(ls)" "$WORKER_PROJ/.claude/settings.local.json" "the abort must leave the project's own settings in place"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] \
    || fail "the abort must not return a path the isolation guard rejected"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a rejected path, got '$(t3_dispatch_types)'"
  pass "fm-spawn.sh --backend t3code: a lease the isolation guard rejects is neither cleaned nor returned"
}

# A Codex worker never writes CLAUDE.local.md, so one the project tracks is
# project instructions that teardown leaves in the slot.
test_teardown_keeps_tracked_claude_local_md() {
  local proj wt data state id out rc neutral fb thread=mcp:5a9b1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c2d
  id=$(t3_uid t3teardownz2)
  t3_case teardown-tracked-claude-local running
  t3_world "$(t3_thread_json "$thread" running false)"
  proj="$CASE_DIR/project"; wt="$CASE_DIR/wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  printf 'project instructions\n' > "$wt/CLAUDE.local.md"
  git -C "$wt" add CLAUDE.local.md
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid -c core.hooksPath=/dev/null commit -qm instructions
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  printf 'report\n' > "$data/$id/report.md"
  touch "$state/.last-watcher-beat"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$proj" \
    "harness=codex" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1" \
    "decisions_reviewed=1" "decision_keys="
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  out=$( PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 )
  rc=$?
  expect_code 0 "$rc" "t3code scout teardown should succeed once the report exists"$'\n'"$out"
  assert_grep "project instructions" "$wt/CLAUDE.local.md" "teardown must keep a CLAUDE.local.md the project tracks"
  pass "fm-teardown.sh backend=t3code: a tracked CLAUDE.local.md stays in the slot"
}

# The watcher accepts a fractional poll interval, so the T3 event wait does too.
test_fractional_poll_event_wait() {
  local state rec rc
  t3_case push-fractional running
  state="$CASE_DIR/state"; mkdir -p "$state"
  rec=$(t3_run '. "$0/bin/fm-transition-lib.sh"; fm_backend_t3code_wait_transition sess 0.5 "$1" thread-live' "$state" 2>&1); rc=$?
  expect_code 1 "$rc" "a fractional poll must run a full event wait, got '$rec'"
  assert_equals 500 "$(field_of_last_wait_call)" "the wait budget is the poll in milliseconds"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [] }]'
  rec=$(t3_run '. "$0/bin/fm-transition-lib.sh"; fm_backend_t3code_wait_transition sess 0.5 "$1" thread-live' "$state" 2>&1); rc=$?
  expect_code 0 "$rc" "a fractional poll must still escalate a pending request, got '$rec'"
  assert_contains "$rec" "thread-live"$'\t'"q:req-q1;a:0" "the pending question is reported under a fractional poll"
  pass "t3code push wait: a fractional poll interval runs the event wait with its budget in milliseconds"
}

field_of_last_wait_call() {
  node -e '
let last = null;
for (const line of require("fs").readFileSync(process.argv[1], "utf8").split("\n")) {
  if (!line) continue;
  const e = JSON.parse(line);
  if (e.tool === "t3_thread_wait") last = e.arguments;
}
process.stdout.write(String(last?.timeoutMs ?? ""));
' "$LOG"
}

# Two task records that resolve the same endpoint: the stale recheck removes
# the marker it is iterating, not the one the endpoint maps back to.
test_housekeeping_removes_the_iterated_stale_marker() {
  local state
  t3_case housekeeping-shared-endpoint running
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/aworker.meta" "window=fm-aworker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  printf 1 > "$state/.subsuper-stale-worker"
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    housekeeping "$1"
  ' "$state" || fail "housekeeping failed"
  assert_absent "$state/.subsuper-stale-worker" "a busy endpoint must clear the very marker being rechecked"
  pass "away housekeeping clears the stale marker it rechecked when two records share an endpoint"
}

# --- Claude seat balancing and usage-limit failover -------------------------

# t3_two_seats: a world whose catalog holds two Claude seats, claudeAgent and
# claude_b, and a config/t3code-instances naming both with quota identities.
t3_two_seats() {
  t3_world_set 'w.providers = ["claudeAgent", "claude_b"].map((providerInstanceId) => ({ providerInstanceId, driverKind: "claudeAgent", constraints: [],
    models: ["claude-sonnet-5", "claude-fable-5-1"].map((id) => ({ id, options: [{ id: "effort", values: ["low", "high", "max"] }] })) }))'
  mkdir -p "$CASE_DIR/seat-a" "$CASE_DIR/seat-b"
  printf 'claude=claudeAgent %s\nclaude=claude_b %s\n' "$CASE_DIR/seat-a" "$CASE_DIR/seat-b" > "$CONFIG/t3code-instances"
}

# t3_quota_snapshot <file> <dir>=<spendPriority>:<runway>... - a quota-axi
# --full --json snapshot with one Claude lane per config directory.
t3_quota_snapshot() {
  local file=$1
  shift
  node -e '
const providers = process.argv.slice(2).map((arg) => {
  const [dir, rest] = arg.split("=");
  const [sp, runway] = rest.split(":");
  return { provider: "claude", accountLocator: { kind: "config-dir", path: dir },
    quotaSemantics: { status: "known", effectiveAvailability: [{ scope: "all_models", effectivePercentRemaining: runway === "exhausted_now" ? 0 : 50,
      runway: { status: runway }, selection: { spendPriority: sp === "unknown" ? null : Number(sp) } }] } };
});
require("fs").writeFileSync(process.argv[1], JSON.stringify({ providers }));
' "$file" "$@"
}

t3_choose() {  # <snapshot-file> [args for fm_backend_t3code_instance_choose...]
  local snap=$1
  shift
  FM_T3CODE_QUOTA_SNAPSHOT=$snap t3_run 'h=$1; m=$2; shift 2; fm_backend_t3code_instance_choose "$h" "$m" proj-1 "$@"' "$@"
}

test_seat_pool_parsing_is_backward_compatible() {
  local out
  t3_case seat-pool
  out=$(t3_run 'fm_backend_t3code_instance_pool claude')
  [ "$out" = $'claudeAgent\t' ] || fail "with no instances file claude must default to claudeAgent, got '$out'"
  printf 'claude=claude-pool\ncodex=codex-a\ncodex=codex-b /tmp\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_instance_pool claude')
  [ "$out" = $'claude-pool\t' ] || fail "a single claude= line must stay a single seat, got '$out'"
  out=$(t3_run 'fm_backend_t3code_instance_id codex')
  [ "$out" = codex-b ] || fail "codex must keep the last line's instance, got '$out'"
  printf 'claude=a ordinary\nclaude=b /x/y\nclaude=a /ignored\n' > "$CONFIG/t3code-instances"
  out=$(HOME=/home/me t3_run 'fm_backend_t3code_instance_pool claude')
  [ "$out" = $'a\t/home/me/.claude\nb\t/x/y' ] || fail "several claude= lines must form a deduplicated pool, got '$out'"
  printf 'claude=a relative/dir\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_instance_pool claude' 2>&1) && fail "a relative quota identity must refuse"
  assert_contains "$out" "neither 'ordinary' nor an absolute Claude config directory" "the refusal must name the accepted forms"
  pass "fm_backend_t3code_instance_pool: one line stays one seat, claude lines pool, codex keeps last-wins, bad identity refuses"
}

test_seat_choice_by_quota_rotation_and_marks() {
  local out snap
  t3_case seat-choose
  t3_two_seats
  snap="$CASE_DIR/snap.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.6:through_reset"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claude_b","basis":"quota"' "the seat with the higher spendPriority must win"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.9:exhausted_now"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claudeAgent","basis":"quota"' "an exhausted_now seat must be vetoed whatever its spendPriority"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"basis":"rotation"' "a seat quota cannot map must fall back to rotation"
  assert_contains "$out" "quota-axi reports no lane for $CASE_DIR/seat-b" "the unmapped seat must be disclosed"
  local first second
  first=$(t3_choose /dev/null claude claude-sonnet-5 | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0,"utf8")).instance)')
  second=$(t3_choose /dev/null claude claude-sonnet-5 | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0,"utf8")).instance)')
  [ "$first" != "$second" ] || fail "rotation must alternate between the two seats, got '$first' twice"
  mkdir -p "$CASE_DIR/state/t3code-exhausted"
  date +%s > "$CASE_DIR/state/t3code-exhausted/claude_b"
  out=$(t3_choose /dev/null claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claudeAgent"' "a freshly exhausted, unmeasured seat must be passed over"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.6:through_reset"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claude_b","basis":"quota"' "a healthy quota measurement must outweigh an exhaustion mark"
  out=$(t3_choose /dev/null claude claude-sonnet-5 claudeAgent)
  assert_contains "$out" '"allExhausted":true' "excluding the only unmarked seat must report every seat exhausted"
  out=$(t3_choose /dev/null claude claude-sonnet-5 claudeAgent claude_b 2>&1) && fail "excluding every seat must fail"
  assert_contains "$out" "no other T3 seat" "the refusal must say no seat remains"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-fable-5-1" }'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default high proj-1 claude_b')
  [ "$out" = '{"instanceId":"claude_b","model":"claude-fable-5-1","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "the project default model must ride onto another configured seat, got '$out'"
  pass "fm_backend_t3code_instance_choose: quota spendPriority wins, exhausted vetoes, unmapped seats rotate, marks pass over a seat until quota clears it"
}

test_spawn_balances_claude_seats() {
  local id out rc launch snap
  t3_case spawn-seats
  t3_two_seats
  snap="$CASE_DIR/snap.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.1:through_reset" "$CASE_DIR/seat-b=0.7:through_reset"
  id=$(t3_uid t3seatz1)
  t3_worker_setup "$id"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT=$snap t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a two-seat claude spawn should succeed"$'\n'"$out"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.arguments.modelSelection.instanceId')" = claude_b ] || fail "the launch must go to the seat with more quota headroom"
  assert_grep "t3_instance=claude_b" "$CASE_DIR/state/$id.meta" "meta must record the chosen seat"
  assert_grep "t3_instance_basis=quota" "$CASE_DIR/state/$id.meta" "meta must record how the seat was chosen"
  assert_contains "$out" "notice: T3 seat claude_b (most quota headroom)" "the choice must be disclosed"

  t3_case spawn-seats-unmapped
  t3_two_seats
  id=$(t3_uid t3seatz4)
  t3_worker_setup "$id"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT=/dev/null t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "an unmeasurable two-seat spawn should still launch"$'\n'"$out"
  assert_grep "t3_instance_basis=rotation" "$CASE_DIR/state/$id.meta" "unmeasurable quota must fall back to rotation"
  assert_contains "$out" "rotation, since not every seat could be ranked by quota" "the rotation must be disclosed"
  pass "fm-spawn.sh --backend t3code claude: balances seats by quota, unmeasurable quota rotates"
}

# t3_limited_thread <final-assistant-text> [run-status] [run-error] [error-item]:
# a world whose thread-live last run ended with that message and status; an
# error-item adds a terminal error item after it, the way the live server
# records a failed run's provider error.
t3_limited_thread() {
  FM_T3_TEXT=$1 FM_T3_RUN_STATUS=${2:-completed} FM_T3_RUN_ERROR=${3:-} FM_T3_ERROR_ITEM=${4:-} t3_world_set '
const t = w.threads["thread-live"];
t.status = process.env.FM_T3_RUN_STATUS; t.activeRunId = null; t.providerInstanceId = "claudeAgent";
t.modelSelection = { instanceId: "claudeAgent", model: "claude-sonnet-5", options: [{ id: "effort", value: "high" }] };
t.runs = [{ runId: "run-limit", ordinal: 1, status: process.env.FM_T3_RUN_STATUS, providerInstanceId: "claudeAgent",
  requestedAt: "2026-11-04T00:00:00.000Z", startedAt: "2026-11-04T00:00:00.000Z", completedAt: "2026-11-04T00:01:00.000Z",
  ...(process.env.FM_T3_RUN_ERROR ? { error: { message: process.env.FM_T3_RUN_ERROR } } : {}) }];
t.items = [{ type: "user_message", status: "completed", text: "go", runId: "run-limit" },
  { type: "assistant_message", status: "completed", text: process.env.FM_T3_TEXT, runId: "run-limit" },
  ...(process.env.FM_T3_ERROR_ITEM ? [{ type: "error", status: "failed", text: process.env.FM_T3_ERROR_ITEM, runId: "run-limit" }] : [])];'
}

# t3_failover_task <id> [kind]: a recorded T3 Claude task on thread-live.
t3_failover_task() {
  mkdir -p "$CASE_DIR/state" "$CASE_DIR/home"
  printf 'window=fm-%s\nbackend=t3code\nharness=claude\nkind=%s\nmodel=claude-sonnet-5\nt3_thread_id=thread-live\nt3_instance=claudeAgent\n' \
    "$1" "${2:-ship}" > "$CASE_DIR/state/$1.meta"
}

t3_failover() {  # <id> -> output, status in $?
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/state" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_T3CODE_QUOTA_SNAPSHOT="${FM_T3CODE_QUOTA_SNAPSHOT:-/dev/null}" "$ROOT/bin/fm-t3-seat-failover.sh" "$1" 2>&1
}

test_seat_failover_moves_a_limited_thread() {
  local id=t3seatfo1 out rc configure send
  t3_case seat-failover
  t3_two_seats
  t3_failover_task "$id"
  t3_limited_thread "You've hit your session limit · resets 3:10pm (America/New_York)"
  out=$(t3_failover "$id"); rc=$?
  expect_code 10 "$rc" "a run that ended on a usage limit must move"$'\n'"$out"
  assert_contains "$out" "seat-failover: $id moved from claudeAgent to claude_b" "the move must name both seats"
  configure=$(t3_log_line_of 'r.tool === "t3_thread_configure" && r.arguments.modelSelection')
  [ "$configure" -gt 0 ] || fail "the move must write the thread's configuration"
  [ "$(t3_request "$configure" 'r.arguments.modelSelection')" = '{"instanceId":"claude_b","model":"claude-sonnet-5","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "the move must keep the model and options, got '$(t3_request "$configure" 'r.arguments.modelSelection')'"
  send=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$send" -gt "$configure" ] || fail "the continuation steer must follow the move"
  assert_grep "t3_instance=claude_b" "$CASE_DIR/state/$id.meta" "meta must record the new seat"
  assert_grep "t3_failover_sent=1" "$CASE_DIR/state/$id.meta" "meta must record the continuation"
  [ -n "$(find "$CASE_DIR/state/$id.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null)" ] || fail "the continuation must be a durable steering-inbox record"
  grep -rq "now runs on seat claude_b" "$CASE_DIR/state/$id.inbox" || fail "the continuation must name the new seat"
  assert_present "$CASE_DIR/state/t3code-exhausted/claudeAgent" "the exhausted seat must be marked"
  [ "$(t3_json_field "$T3_FAKE_WORLD" 'd.threads["thread-live"].items.length >= 2')" = true ] || fail "the transcript must be kept"
  out=$(t3_failover "$id"); rc=$?
  expect_code 0 "$rc" "the continuation's new run is not limited"$'\n'"$out"
  t3_limited_thread "You've hit your session limit · resets 3:10pm (America/New_York)"
  out=$(t3_failover "$id"); rc=$?
  expect_code 0 "$rc" "the same limited run must be handled once"$'\n'"$out"
  assert_contains "$out" "already handled" "a repeat call for the same run must say it was handled"

  t3_case seat-failover-secondmate
  t3_two_seats
  t3_failover_task t3seatsm1 secondmate
  t3_limited_thread "You've hit your 5-hour limit · resets 6:10pm (America/New_York)"
  out=$(t3_failover t3seatsm1); rc=$?
  expect_code 10 "$rc" "a usage-limited secondmate must move like a worker"$'\n'"$out"
  assert_grep "t3_instance=claude_b" "$CASE_DIR/state/t3seatsm1.meta" "meta must record the secondmate's new seat"
  grep -rq "through your parent channel" "$CASE_DIR/state/t3seatsm1.inbox" || fail "a secondmate's continuation must keep its charter's return channel"
  pass "fm-t3-seat-failover.sh: a usage-limited run moves its thread to another seat, keeps model and transcript, steers once; a secondmate moves the same way"
}

test_seat_failover_evidence_and_limits() {
  local id=t3seatfo2 out rc
  t3_case seat-failover-evidence
  t3_two_seats
  t3_failover_task "$id"
  t3_limited_thread "The usage limit you've hit your limit on is discussed in the docs; I finished the task and the PR is ready."
  out=$(t3_failover "$id"); rc=$?
  expect_code 0 "$rc" "a message that only mentions a limit must not move"$'\n'"$out"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_configure" && r.arguments.modelSelection')" -eq 0 ] || fail "no move may be written without a limit"
  t3_limited_thread "Done." failed "Claude AI usage limit reached|1793900000"
  out=$(t3_failover "$id"); rc=$?
  expect_code 10 "$rc" "a failed run whose error names the usage limit must move"$'\n'"$out"

  t3_case seat-failover-error-item
  t3_two_seats
  t3_failover_task "$id"
  t3_limited_thread "Working on the tests now." completed "" "Claude API rate limit reached. Try again later."
  out=$(t3_failover "$id"); rc=$?
  expect_code 0 "$rc" "an error item on a run that did not fail must not move"$'\n'"$out"
  t3_limited_thread "Working on the tests now." failed "" "Claude API rate limit reached. Try again later."
  out=$(t3_failover "$id"); rc=$?
  expect_code 10 "$rc" "a failed run whose error item names the limit must move"$'\n'"$out"
  assert_contains "$out" "run error: Claude API rate limit reached" "the evidence must quote the error item"

  t3_case seat-failover-exhausted
  t3_two_seats
  t3_failover_task "$id"
  t3_limited_thread "Claude AI usage limit reached|1793900000"
  t3_quota_snapshot "$CASE_DIR/snap.json" "$CASE_DIR/seat-b=0.5:exhausted_now"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT="$CASE_DIR/snap.json" t3_failover "$id"); rc=$?
  expect_code 3 "$rc" "every other seat exhausted must stop without moving"$'\n'"$out"
  assert_contains "$out" "every other Claude seat is exhausted too" "the outcome must say every seat is out"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_configure" && r.arguments.modelSelection')" -eq 0 ] || fail "an exhausted fleet must not be moved"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT="$CASE_DIR/snap.json" t3_failover "$id"); rc=$?
  expect_code 3 "$rc" "the exhausted verdict must persist for the same run"$'\n'"$out"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_send"')" -eq 0 ] || fail "an exhausted run must not resume"

  t3_case seat-failover-unproven
  t3_two_seats
  t3_failover_task "$id"
  t3_limited_thread "You've hit your session limit · resets 3:10pm"
  t3_world_set 'w.configureIgnored = true'
  out=$(t3_failover "$id"); rc=$?
  expect_code 1 "$rc" "a move T3 does not read back must fail"$'\n'"$out"
  assert_contains "$out" "reads back instance claudeAgent" "the failure must name the read-back"
  assert_grep "t3_instance=claudeAgent" "$CASE_DIR/state/$id.meta" "an unproven move must not be recorded"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_send"')" -eq 0 ] || fail "an unproven move must not steer"

  t3_case seat-failover-single
  t3_failover_task "$id"
  t3_limited_thread "You've hit your session limit · resets 3:10pm"
  out=$(t3_failover "$id"); rc=$?
  expect_code 0 "$rc" "one configured seat leaves nothing to move to"$'\n'"$out"
  assert_contains "$out" "one Claude seat configured" "the no-op must say why"
  pass "fm-t3-seat-failover.sh: only a limit notice or limit error moves; all-exhausted, unproven, and single-seat cases do not"
}

test_seat_model_scope_regressions() {
  local snap out rc id launch
  t3_case seat-model-scopes
  t3_two_seats
  snap="$CASE_DIR/snap.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.9:through_reset" "$CASE_DIR/seat-b=0.5:through_reset"
  node -e '
const fs = require("fs"), file = process.argv[1], d = JSON.parse(fs.readFileSync(file));
d.providers[0].quotaSemantics.effectiveAvailability.push({ scope: "model:fable", effectivePercentRemaining: 0, runway: { status: "exhausted_now" }, selection: { spendPriority: 0.9 } });
fs.writeFileSync(file, JSON.stringify(d));
' "$snap"
  out=$(t3_choose "$snap" claude claude-fable-5-1)
  assert_contains "$out" '"instance":"claude_b"' "dispatch-auth's exhausted model:fable bound must veto the higher account priority"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claudeAgent"' "Fable's bound must not constrain Sonnet"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-fable-5-1" }'
  out=$(t3_choose "$snap" claude default)
  assert_contains "$out" '"instance":"claude_b"' "the project default must be concrete before quota ranking"
  id=$(t3_uid t3seatdefault)
  t3_worker_setup "$id"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT=$snap t3_worker_spawn "$id" claude --model default); rc=$?
  expect_code 0 "$rc" "default-model balancing must launch"$'\n'"$out"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  assert_equals claude_b "$(t3_request "$launch" 'r.arguments.modelSelection.instanceId')" "a default-model launch must avoid the family-exhausted seat"
  assert_equals claude-fable-5-1 "$(t3_request "$launch" 'r.arguments.modelSelection.model')" "balancing must retain the project's model"

  t3_case seat-failover-model
  t3_two_seats
  t3_failover_task t3seatmodel
  fm_write_meta "$CASE_DIR/state/t3seatmodel.meta" "window=fm-t3seatmodel" "backend=t3code" "harness=claude" "kind=ship" "model=default" "t3_thread_id=thread-live" "t3_instance=claudeAgent"
  t3_limited_thread "Claude AI usage limit reached|1793900000" failed "Claude AI usage limit reached|1793900000"
  t3_world_set 'w.threads["thread-live"].modelSelection.model = "claude-fable-5-1"'
  snap="$CASE_DIR/snap.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-b=0.9:through_reset"
  node -e '
const fs = require("fs"), file = process.argv[1], d = JSON.parse(fs.readFileSync(file));
d.providers[0].quotaSemantics.effectiveAvailability.push({ scope: "product:fable", effectivePercentRemaining: 0, runway: { status: "exhausted_now" }, selection: { spendPriority: 0.9 } });
fs.writeFileSync(file, JSON.stringify(d));
' "$snap"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT=$snap t3_failover t3seatmodel); rc=$?
  expect_code 3 "$rc" "failover must rank the thread's concrete model, not metadata default"$'\n'"$out"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_configure" && r.arguments.modelSelection')" -eq 0 ] || fail "a model-exhausted alternative must not receive the thread"
  pass "concrete Claude model scopes constrain explicit/default launches and failover without constraining sibling models"
}

test_seat_failover_serialization_and_replenishment() {
  local id=t3seatserial p1 p2 rc1 rc2 out snap n
  t3_case seat-failover-serial
  t3_two_seats
  t3_failover_task "$id" secondmate
  t3_limited_thread "You've hit your session limit · resets 3:10pm"
  t3_failover "$id" > "$CASE_DIR/first.out" & p1=$!
  t3_failover "$id" > "$CASE_DIR/second.out" & p2=$!
  wait "$p1"; rc1=$?
  wait "$p2"; rc2=$?
  [ "$((rc1 + rc2))" -eq 10 ] || fail "concurrent callers must produce one move and one no-op, got $rc1 and $rc2"
  out=$(node -e '
const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean).map(JSON.parse);
process.stdout.write(String(rows.filter((r) => r.tool === "t3_thread_configure" && r.arguments.modelSelection).length));
' "$LOG")
  assert_equals 1 "$out" "concurrent recovery and watcher checks must configure once"
  out=$(find "$CASE_DIR/state/$id.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  assert_equals 1 "$out" "concurrent checks must enqueue exactly one continuation"

  snap="$CASE_DIR/snap.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.5:through_reset" "$CASE_DIR/seat-b=0.5:through_reset"
  for n in 2 3 4 5; do
    t3_limited_thread "You've hit your session limit · resets 3:10pm"
    FM_T3_RUN_NUMBER=$n t3_world_set '
const t = w.threads["thread-live"], from = Number(process.env.FM_T3_RUN_NUMBER) % 2 === 0 ? "claude_b" : "claudeAgent";
t.providerInstanceId = from; t.modelSelection.instanceId = from;
t.runs[0].runId = `run-limit-${process.env.FM_T3_RUN_NUMBER}`; t.runs[0].providerInstanceId = from;
for (const item of t.items) item.runId = t.runs[0].runId;'
    out=$(FM_T3CODE_QUOTA_SNAPSHOT=$snap t3_failover "$id"); rc1=$?
    expect_code 10 "$rc1" "replenished seats must remain usable beyond three moves"$'\n'"$out"
  done
  pass "failover serializes competing callers and permits switches across replenished windows"
}

test_seat_rotation_serializes_shared_choices() {
  local fb barrier snap mode p1 p2 rc1 rc2 first second out
  t3_case seat-rotation-concurrent
  t3_two_seats
  fb="$CASE_DIR/fakebin"; mkdir -p "$fb"
  printf '%s\n' '#!/usr/bin/env bash' \
    'mktemp "$FM_T3_QUOTA_BARRIER/ready.XXXXXX" >/dev/null || exit 1' \
    'for ((i=0; i<100; i++)); do' \
    '  count=$(find "$FM_T3_QUOTA_BARRIER" -name "ready.*" | wc -l)' \
    '  if [ "$count" -ge 2 ]; then cat "$FM_T3_QUOTA_TEST_SNAPSHOT"; exit; fi' \
    '  sleep 0.05' \
    'done' \
    'exit 1' > "$fb/quota-axi"
  chmod +x "$fb/quota-axi"
  snap="$CASE_DIR/quota.json"
  for mode in unavailable tied exhausted; do
    barrier="$CASE_DIR/barrier-$mode"; mkdir -p "$barrier"
    case "$mode" in
      unavailable) printf '{}' > "$snap" ;;
      tied) t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.5:through_reset" "$CASE_DIR/seat-b=0.5:through_reset" ;;
      exhausted) t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.5:exhausted_now" "$CASE_DIR/seat-b=0.5:exhausted_now" ;;
    esac
    PATH="$fb:$PATH" FM_T3CODE_QUOTA_SNAPSHOT='' FM_T3CODE_QUOTA_SECONDS=10 \
      FM_T3_QUOTA_BARRIER="$barrier" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" \
      t3_run 'fm_backend_t3code_instance_choose claude claude-sonnet-5 proj-1' > "$CASE_DIR/first.json" & p1=$!
    PATH="$fb:$PATH" FM_T3CODE_QUOTA_SNAPSHOT='' FM_T3CODE_QUOTA_SECONDS=10 \
      FM_T3_QUOTA_BARRIER="$barrier" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" \
      t3_run 'fm_backend_t3code_instance_choose claude claude-sonnet-5 proj-1' > "$CASE_DIR/second.json" & p2=$!
    wait "$p1"; rc1=$?
    wait "$p2"; rc2=$?
    expect_code 0 "$rc1" "the first concurrent $mode choice must succeed"
    expect_code 0 "$rc2" "the second concurrent $mode choice must succeed"
    [ "$(find "$barrier" -name 'ready.*' | wc -l | tr -d ' ')" = 2 ] || fail "both callers must reach the quota boundary"
    first=$(t3_json_field "$CASE_DIR/first.json" 'd.instance')
    second=$(t3_json_field "$CASE_DIR/second.json" 'd.instance')
    case "$first/$second" in
      claudeAgent/claude_b|claude_b/claudeAgent) ;;
      *) fail "load balancing must consume different seats for concurrent $mode choices, got $first/$second" ;;
    esac
    assert_equals rotation "$(t3_json_field "$CASE_DIR/first.json" 'd.basis')" "the first $mode choice must use rotation"
    assert_equals rotation "$(t3_json_field "$CASE_DIR/second.json" 'd.basis')" "the second $mode choice must use rotation"
  done
  out=$(t3_choose /dev/null claude claude-sonnet-5 claudeAgent claude_b 2>&1) && fail "excluding every seat must fail"
  out=$(t3_choose /dev/null claude claude-sonnet-5 claudeAgent)
  assert_contains "$out" '"instance":"claude_b"' "a failed choice must release its lock for the next excluded-seat choice"
  pass "shared seat rotation balances concurrent choices with unavailable, tied, or exhausted quota and releases locks on errors"
}

test_seat_shared_quota_opt_out() {
  local fb calls snap out rc id launch mode
  t3_case seat-shared-quota
  t3_two_seats
  fb="$CASE_DIR/quota-bin"; mkdir -p "$fb"
  calls="$CASE_DIR/quota-calls"
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "called\\n" >> "$FM_T3_QUOTA_CALL_LOG"' \
    'cat "$FM_T3_QUOTA_TEST_SNAPSHOT"' > "$fb/quota-axi"
  chmod +x "$fb/quota-axi"
  snap="$CASE_DIR/quota.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.8:through_reset"
  printf '{"shared_quota":false}' > "$CONFIG/crew-dispatch.json"
  out=$(PATH="$fb:$PATH" FM_T3_QUOTA_CALL_LOG="$calls" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" FM_T3CODE_QUOTA_SNAPSHOT='' \
    t3_run 'fm_backend_t3code_instance_choose claude claude-sonnet-5 proj-1')
  assert_contains "$out" '"instance":"claude_b","basis":"quota"' "shared_quota false must retain quota ranking"
  assert_present "$calls" "the quota boundary stub must record calls when quota is enabled"
  rm -f "$calls" "$CASE_DIR/state/t3code-rotation-claude"
  printf '{"shared_quota":true}' > "$CONFIG/crew-dispatch.json"
  out=$(PATH="$fb:$PATH" FM_T3_QUOTA_CALL_LOG="$calls" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" FM_T3CODE_QUOTA_SNAPSHOT='' \
    t3_run 'fm_backend_t3code_instance_choose claude claude-sonnet-5 proj-1')
  assert_contains "$out" '"instance":"claudeAgent","basis":"rotation"' "the shared budget must rotate instead of preferring higher per-seat quota"
  assert_contains "$out" 'quota ranking off' "the disabled quota evidence must be disclosed"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.8:exhausted_now"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claude_b","basis":"rotation"' "a supplied snapshot must not veto a seat in a shared-budget home"
  mkdir -p "$CASE_DIR/state/t3code-exhausted"
  date +%s > "$CASE_DIR/state/t3code-exhausted/claude_b"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.8:through_reset"
  out=$(t3_choose "$snap" claude claude-sonnet-5)
  assert_contains "$out" '"instance":"claudeAgent"' "quota must not clear a real usage-limit mark under the opt-out"
  rm -f "$CASE_DIR/state/t3code-exhausted/claude_b" "$CASE_DIR/state/t3code-rotation-claude"
  id=$(t3_uid t3sharedspawn)
  t3_worker_setup "$id"
  # An active config/crew-dispatch.json requires the task's recorded dispatch
  # resolution, so record the clear selection this spawn's flags carry.
  printf '{"task":"%s","status":"clear","profile":{"harness":"claude","model":"claude-sonnet-5"}}\n' "$id" \
    > "$CASE_DIR/data/$id/dispatch-resolution.json"
  out=$(PATH="$fb:$PATH" FM_T3_QUOTA_CALL_LOG="$calls" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" FM_T3CODE_QUOTA_SNAPSHOT='' \
    t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a shared-budget spawn must succeed"$'\n'"$out"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  assert_equals claudeAgent "$(t3_request "$launch" 'r.arguments.modelSelection.instanceId')" "spawn must rotate rather than rank the higher-priority second seat"
  assert_absent "$calls" "shared-budget choice and spawn must make no quota-axi call"

  for mode in snapshot live; do
    t3_case "seat-shared-failover-$mode"
    t3_two_seats
    t3_failover_task t3sharedfo
    t3_limited_thread "You've hit your session limit · resets 3:10pm"
    printf '{"shared_quota":true}' > "$CONFIG/crew-dispatch.json"
    snap="$CASE_DIR/quota.json"
    t3_quota_snapshot "$snap" "$CASE_DIR/seat-b=0.8:exhausted_now"
    if [ "$mode" = snapshot ]; then
      out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_failover t3sharedfo); rc=$?
    else
      out=$(PATH="$fb:$PATH" FM_T3_QUOTA_CALL_LOG="$calls" FM_T3_QUOTA_TEST_SNAPSHOT="$snap" FM_T3CODE_QUOTA_SNAPSHOT='' \
        FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/state" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$ROOT/bin/fm-t3-seat-failover.sh" t3sharedfo 2>&1); rc=$?
    fi
    expect_code 10 "$rc" "shared-budget failover must ignore $mode quota exhaustion"$'\n'"$out"
    assert_grep 't3_instance=claude_b' "$CASE_DIR/state/t3sharedfo.meta" "the alternate seat must receive the thread"
    assert_absent "$calls" "shared-budget failover must make no quota-axi call"
    t3_failover_task t3sharedfo
    t3_limited_thread "You've hit your session limit · resets 3:10pm"
    date +%s > "$CASE_DIR/state/t3code-exhausted/claude_b"
    t3_quota_snapshot "$snap" "$CASE_DIR/seat-b=0.8:through_reset"
    out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_failover t3sharedfo); rc=$?
    expect_code 3 "$rc" "shared-budget failover must still refuse an actually exhausted alternate"$'\n'"$out"
  done
  printf '{"shared_quota":"true"}' > "$CONFIG/crew-dispatch.json"
  out=$(t3_choose "$snap" claude claude-sonnet-5 2>&1) && fail "a non-boolean opt-out must refuse"
  assert_contains "$out" 'shared_quota must be true or false' "malformed shared quota must be actionable"
  pass "shared-quota opt-out suppresses calls, ranking, and quota vetoes for spawn and failover while retaining real exhaustion marks"
}

test_default_model_does_not_validate_unselected_seat() {
  local mode snap out rc id launch
  for mode in quota rotation; do
    t3_case "seat-default-unselected-$mode"
    t3_two_seats
    t3_world_set '
w.providers[0].constraints = ["disabled"];
w.projects[0].defaultModelSelection = { instanceId: "claude_b", model: "claude-fable-5-1" };'
    snap="$CASE_DIR/quota.json"
    if [ "$mode" = quota ]; then
      t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.8:through_reset"
    else
      printf '{}' > "$snap"
    fi
    mkdir -p "$CASE_DIR/state"
    printf claudeAgent > "$CASE_DIR/state/t3code-rotation-claude"
    out=$(t3_choose "$snap" claude default); rc=$?
    expect_code 0 "$rc" "default-model $mode choice must not validate the unselected disabled seat"$'\n'"$out"
    assert_contains "$out" '"instance":"claude_b"' "the usable alternate must be chosen"
    printf claudeAgent > "$CASE_DIR/state/t3code-rotation-claude"
    id=$(t3_uid "t3default$mode")
    t3_worker_setup "$id"
    out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_worker_spawn "$id" claude --model default); rc=$?
    expect_code 0 "$rc" "a default-model spawn must launch on the healthy selected seat"$'\n'"$out"
    launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
    assert_equals claude_b "$(t3_request "$launch" 'r.arguments.modelSelection.instanceId')" "the thread must launch on the chosen seat"
    assert_equals claude-fable-5-1 "$(t3_request "$launch" 'r.arguments.modelSelection.model')" "the launch must retain the concrete project default"
  done
  t3_case seat-default-selected-disabled
  t3_two_seats
  t3_world_set '
w.providers[1].constraints = ["disabled"];
w.projects[0].defaultModelSelection = { instanceId: "claude_b", model: "claude-fable-5-1" };'
  snap="$CASE_DIR/quota.json"
  t3_quota_snapshot "$snap" "$CASE_DIR/seat-a=0.2:through_reset" "$CASE_DIR/seat-b=0.8:through_reset"
  id=$(t3_uid t3defaultdisabled)
  t3_worker_setup "$id"
  out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_worker_spawn "$id" claude --model default); rc=$?
  expect_code 1 "$rc" "the selected disabled seat must still refuse before leasing"$'\n'"$out"
  assert_contains "$out" 'cannot run threads' "the refusal must explain the selected seat's constraints"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "an unusable selected seat must refuse before leasing"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_launch"')" -eq 0 ] || fail "an unusable selected seat must not launch"
  pass "default model resolution is independent of unselected seats while launch still validates the selected seat"
}

test_seat_failover_retries_chooser_errors() {
  local mode out rc
  for mode in malformed nonboolean; do
    t3_case "seat-chooser-retry-$mode"
    t3_two_seats
    t3_failover_task t3chooserretry secondmate
    t3_limited_thread "You've hit your session limit · resets 3:10pm"
    cp "$CASE_DIR/state/t3chooserretry.meta" "$CASE_DIR/meta-before"
    case "$mode" in
      malformed) printf '{' > "$CONFIG/crew-dispatch.json" ;;
      nonboolean) printf '{"shared_quota":"true"}' > "$CONFIG/crew-dispatch.json" ;;
    esac
    out=$(t3_failover t3chooserretry); rc=$?
    expect_code 1 "$rc" "a $mode chooser configuration must be a retryable failure"$'\n'"$out"
    assert_contains "$out" 'could not choose an alternate Claude seat' "the error must not claim seats are exhausted"
    cmp -s "$CASE_DIR/meta-before" "$CASE_DIR/state/t3chooserretry.meta" || fail "a chooser error must not persist a handled run or exhaustion verdict"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_configure" && r.arguments.modelSelection')" -eq 0 ] || fail "a chooser error must not move the thread"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_send"')" -eq 0 ] || fail "a chooser error must not resume the limited run"
    printf '{"shared_quota":false}' > "$CONFIG/crew-dispatch.json"
    out=$(t3_failover t3chooserretry); rc=$?
    expect_code 10 "$rc" "correcting only the configuration must allow the same limited run to move"$'\n'"$out"
    assert_grep 't3_instance=claude_b' "$CASE_DIR/state/t3chooserretry.meta" "the recovered run must reach the alternate seat"
  done
  pass "chooser failures leave runs retryable and corrected configuration allows failover without resetting task state"
}

assert_seat_recovery_running() {
  assert_equals true "$(t3_json_field "$T3_FAKE_WORLD" 'd.threads["thread-live"].status === "running" && !!d.threads["thread-live"].activeRunId && d.threads["thread-live"].activeRunId !== "run-limit"')" "failover must start an actual continuation run, not merely enqueue a message"
  assert_equals claude_b "$(t3_json_field "$T3_FAKE_WORLD" 'd.threads["thread-live"].modelSelection.instanceId')" "the continuation must run on the alternate seat"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_send"')" -gt 0 ] || fail "recovery must reach the T3 send interface"
}

test_seat_failover_rechecks_exhaustion() {
  local mode kind snap out rc first
  for mode in quota expiry; do
    for kind in ship secondmate; do
      t3_case "seat-replenished-$mode-$kind"
      t3_two_seats
      t3_failover_task t3replenished "$kind"
      t3_limited_thread "Working." failed "Claude AI usage limit reached|1793900000"
      snap="$CASE_DIR/quota.json"
      if [ "$mode" = quota ]; then
        t3_quota_snapshot "$snap" "$CASE_DIR/seat-b=0.8:exhausted_now"
      else
        printf '{}' > "$snap"
        mkdir -p "$CASE_DIR/state/t3code-exhausted"
        date +%s > "$CASE_DIR/state/t3code-exhausted/claude_b"
      fi
      out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_failover t3replenished); rc=$?
      expect_code 3 "$rc" "an exhausted alternate must leave the $kind stopped"$'\n'"$out"
      first=$out
      out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_failover t3replenished); rc=$?
      expect_code 3 "$rc" "the exhausted alternate must still block ordinary recovery"$'\n'"$out"
      assert_equals "$first" "$out" "repeated exhaustion must preserve the watcher's notification deduplication key"
      [ "$(t3_log_line_of 'r.tool === "t3_thread_send"')" -eq 0 ] || fail "an exhausted alternate must not start a turn"
      if [ "$mode" = quota ]; then
        t3_quota_snapshot "$snap" "$CASE_DIR/seat-b=0.8:through_reset"
      else
        printf 1 > "$CASE_DIR/state/t3code-exhausted/claude_b"
      fi
      out=$(FM_T3CODE_QUOTA_SNAPSHOT="$snap" t3_failover t3replenished); rc=$?
      expect_code 10 "$rc" "the same stopped $kind run must recover after $mode replenishment"$'\n'"$out"
      assert_seat_recovery_running
      assert_grep 't3_failover_sent=1' "$CASE_DIR/state/t3replenished.meta" "accepted recovery must be recorded"
    done
  done
  pass "exhaustion is rechecked without duplicate notifications and replenished quota or expired marks restart ships and secondmates"
}

test_failed_seat_recovery_requires_accepted_turn() {
  local kind out rc first_id second_id
  for kind in ship secondmate; do
    t3_case "seat-recovery-acceptance-$kind"
    t3_two_seats
    t3_failover_task t3accepted "$kind"
    t3_limited_thread "Working." failed "Claude AI usage limit reached|1793900000"
    t3_world_set 'w.failTools = { t3_thread_send: { code: "invalid_request", message: "send refused" } }'
    out=$(t3_failover t3accepted); rc=$?
    expect_code 1 "$rc" "a refused recovery turn must not report a successful $kind move"$'\n'"$out"
    assert_contains "$out" 'recovery turn was not accepted' "the failure must name the delivery boundary"
    assert_grep 't3_instance=claude_b' "$CASE_DIR/state/t3accepted.meta" "the proven seat move must remain recorded"
    assert_grep 't3_failover_sent=0' "$CASE_DIR/state/t3accepted.meta" "an enqueued but unaccepted continuation must remain pending"
    assert_equals failed "$(t3_json_field "$T3_FAKE_WORLD" 'd.threads["thread-live"].status')" "a refused turn must leave the thread failed"
    first_id=$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.clientRequestId')
    t3_world_set 'w.failTools = {}'
    out=$(t3_failover t3accepted); rc=$?
    expect_code 10 "$rc" "a pending $kind continuation must recover once its turn is accepted"$'\n'"$out"
    assert_seat_recovery_running
    assert_grep 't3_failover_sent=1' "$CASE_DIR/state/t3accepted.meta" "only an accepted recovery may be recorded as sent"
    second_id=$(node -e '
const sends = require("fs").readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean).map(JSON.parse).filter((r) => r.tool === "t3_thread_send");
if (sends.length !== 2) process.exit(1);
process.stdout.write(sends[1].arguments.clientRequestId);
' "$LOG") || fail "the pending recovery must make exactly one retry send"
    assert_equals "$first_id" "$second_id" "recovery retries must reuse their T3 idempotency key"
    out=$(t3_failover t3accepted); rc=$?
    expect_code 0 "$rc" "the accepted running continuation must not trigger another recovery"$'\n'"$out"
  done
  pass "failed ships and secondmates report recovery only after an accepted continuation turn on the alternate seat"
}

test_seat_rechecks_do_not_renew_marks() {
  local mode id seat out rc stamp actual _
  for mode in unavailable shared; do
    t3_case "seat-mutual-exhaustion-$mode"
    t3_two_seats
    if [ "$mode" = shared ]; then
      printf '{"shared_quota":true}' > "$CONFIG/crew-dispatch.json"
    fi
    t3_failover_task t3stoppeda ship
    t3_limited_thread "Working." failed "Claude AI usage limit reached|1793900000"
    t3_world_set '
const b = structuredClone(w.threads["thread-live"]);
b.threadId = "thread-b"; b.providerInstanceId = "claude_b"; b.modelSelection.instanceId = "claude_b";
b.runs[0].runId = "run-limit-b"; b.runs[0].providerInstanceId = "claude_b";
for (const item of b.items) item.runId = "run-limit-b";
w.threads["thread-b"] = b;'
    fm_write_meta "$CASE_DIR/state/t3stoppedb.meta" "window=fm-t3stoppedb" "backend=t3code" "harness=claude" "kind=secondmate" "model=claude-sonnet-5" "t3_thread_id=thread-b" "t3_instance=claude_b"
    mkdir -p "$CASE_DIR/state/t3code-exhausted"
    for seat in claudeAgent claude_b; do
      date +%s > "$CASE_DIR/state/t3code-exhausted/$seat"
    done
    for id in t3stoppeda t3stoppedb; do
      out=$(FM_T3CODE_EXHAUSTED_SECS=18000 t3_failover "$id"); rc=$?
      expect_code 3 "$rc" "both workers must initially stop with $mode quota"$'\n'"$out"
    done
    stamp=$(( $(date +%s) - 60 ))
    for seat in claudeAgent claude_b; do
      printf '%s\n' "$stamp" > "$CASE_DIR/state/t3code-exhausted/$seat"
    done
    for _ in 1 2; do
      for id in t3stoppeda t3stoppedb; do
        out=$(FM_T3CODE_EXHAUSTED_SECS=18000 t3_failover "$id"); rc=$?
        expect_code 3 "$rc" "polling either stopped worker must still respect the unexpired alternate mark"$'\n'"$out"
      done
      for seat in claudeAgent claude_b; do
        IFS= read -r actual < "$CASE_DIR/state/t3code-exhausted/$seat"
        assert_equals "$stamp" "$actual" "polling both owners must preserve the persisted exhaustion time of $seat"
      done
    done
    for id in t3stoppeda t3stoppedb; do
      out=$(FM_T3CODE_EXHAUSTED_SECS=30 t3_failover "$id"); rc=$?
      expect_code 10 "$rc" "both stopped workers must recover when their original marks outlive the exhaustion horizon"$'\n'"$out"
    done
    assert_seat_recovery_running
    assert_equals true "$(t3_json_field "$T3_FAKE_WORLD" 'd.threads["thread-b"].status === "running" && !!d.threads["thread-b"].activeRunId && d.threads["thread-b"].modelSelection.instanceId === "claudeAgent"')" "the worker originally on B must also restart on A"
  done
  pass "polling both stopped workers preserves original exhaustion times and permits both to recover after expiry"
}

test_seat_review_regressions() {
  test_seat_pool_parsing_is_backward_compatible
  test_seat_choice_by_quota_rotation_and_marks
  test_spawn_balances_claude_seats
  test_seat_failover_moves_a_limited_thread
  test_seat_failover_evidence_and_limits
  test_seat_model_scope_regressions
  test_seat_failover_serialization_and_replenishment
  test_seat_rotation_serializes_shared_choices
  test_seat_shared_quota_opt_out
  test_default_model_does_not_validate_unselected_seat
  test_seat_failover_retries_chooser_errors
  test_seat_failover_rechecks_exhaustion
  test_failed_seat_recovery_requires_accepted_turn
  test_seat_rechecks_do_not_renew_marks
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit
fi


if [ "${1:-}" = --keep-alive-only ]; then
  test_bootstrap_pins_only_the_supervisor_thread
  exit 0
fi

test_native_restart_rearms_undelivered_stale_warning
test_housekeeping_preserves_unknown_stale_recheck
test_reported_unknown_stall_is_not_escalated_again_when_idle
test_t3_stale_watcher failed dead codex fresh
test_unreadable_thread_defers_like_busy
test_stale_classifier_resolves_t3_thread
test_t3_stale_watcher running absorb
test_t3_stale_watcher running absorb claude
test_t3_stale_watcher waiting absorb
test_t3_stale_watcher starting surface
test_t3_stale_watcher completed surface
test_t3_stale_watcher failed dead
test_t3_stale_watcher running surface codex '' hung
test_t3_stale_watcher waiting absorb pi
test_t3_stale_watcher completed surface pi
test_t3_stale_watcher waiting absorb agy
test_t3_stale_watcher completed surface agy
test_missing_credential_names_signin
test_revoked_credential_names_signin
test_capability_gate_refuses_control
test_project_ensure_matches_realpath_or_creates
test_model_selection_table
test_pi_selection_needs_launch_environment
test_agy_selection_maps_cli_ids_to_the_reasoning_option
test_thread_create_and_turn_start_payloads
test_thread_create_carries_environment
test_thread_create_uncertain_and_refused_outcomes
test_thread_for_home_zero_one_and_ambiguous
test_bootstrap_pins_only_the_supervisor_thread
test_explicit_t3_selection_and_precedence
test_capture_renders_activity_and_status
test_send_key_mapping
test_send_text_submit_verdicts
test_lost_send_reply_is_unconfirmed_and_resend_is_idempotent
test_held_send_local_failure_stays_unconfirmed
test_lost_send_reply_to_secondmate_names_armed_correlation
test_status_table
test_push_wait_escalates_pending_question_once
test_answer_script_reads_and_answers_questions
test_failed_t3_secondmate_is_resumed_in_place
test_t3_secondmate_missing_thread_reproves_close_before_replacement
test_daemon_unconfirmed_digest_is_frozen_and_retried_verbatim
test_frozen_flush_keeps_the_next_generation_arrival
test_daemon_defers_digest_while_supervisor_waits_on_request
test_helper_through_symlinked_root_reaches_t3_and_kill_fails_closed
test_draining_archived_t3_secondmate_is_not_relaunched
test_kill_interrupts_then_archives_and_tolerates_gone
test_dispatcher_routes_and_validates_t3code_meta
test_harness_admission_and_typing_refusals
test_busy_classify_trusts_native_idle_and_busy
test_control_lib_tables
test_control_exit_refused_before_any_call
test_control_exit_stops_the_session
test_control_exit_failed_run_stops_the_session
test_control_exit_lost_stop_reply_retries_the_same_request
test_control_relaunch_refused_before_any_dispatch
test_control_agy_thread_interrupt_exit_and_relaunch
test_spawn_leases_slot_creates_thread_and_starts_launch_turn
test_claude_pr_tool_clause_version_boundary
test_spawn_codex_preserves_tracked_codex_config
test_tracked_codex_overlay_recovery
test_spawn_codex_refuses_tracked_codex_config
test_spawn_claude_refuses_tracked_claude_local_md
test_spawn_claude_refuses_worktree_symlink
test_untracked_codex_config_is_preserved
test_codex_cleanup_without_journal_needs_no_python
test_codex_worker_ignores_untracked_config_in_main_checkout
test_spawn_codex_scout_writes_toml_env_with_traceparent
test_spawn_codex_warns_unless_codex_trusts_the_project
test_spawn_secondmate_runs_thread_in_home_with_env
test_spawn_codex_secondmate_writes_toml_env
test_spawn_refuses_t3code_when_token_rejected
test_scout_teardown_stops_and_archives_before_slot_return
test_scout_teardown_stops_and_archives_before_slot_return pi
test_scout_teardown_stops_and_archives_before_slot_return agy
test_secondmate_teardown_archives_thread_before_home_removal_without_project_delete
test_secondmate_teardown_archives_thread_before_home_removal_without_project_delete codex
test_pooled_t3_secondmate_home_returned_only_after_provider_exits
test_teardown_refuses_when_t3_is_unreachable
test_spawn_refuses_launch_settings_t3_cannot_honor claude-permission-mode auto "config/claude-permission-mode=auto"
test_spawn_refuses_launch_settings_t3_cannot_honor codex-approval-mode approve-for-me "config/codex-approval-mode=approve-for-me" codex
test_spawn_refuses_launch_settings_t3_cannot_honor codex-permission-mode restricted "config/codex-permission-mode=restricted" codex
test_spawn_codex_accepts_bypass_approval_mode
test_spawn_refuses_launch_settings_t3_cannot_honor launch-env-allowlist HOME "config/launch-env-allowlist"
test_spawn_refuses_launch_settings_t3_cannot_honor crew-exclude-tools bash "config/crew-exclude-tools" pi
test_spawn_effort_default_keeps_driver_default
test_spawn_pi_worker_launches_with_environment
test_spawn_pi_refuses_without_launch_environment
test_spawn_pi_deferred_launch_gate_failure_returns_lease
test_spawn_agy_and_pi_need_no_standalone_cli_on_t3code
test_spawn_agy_worker_launches_with_environment
test_spawn_agy_refuses_without_launch_environment
test_spawn_agy_secondmate_launches_with_environment
test_spawn_pi_secondmate_launches_with_environment
test_spawn_refuses_raw_launch_command
test_spawn_abort_returns_lease_only_after_archive ok
test_spawn_abort_returns_lease_only_after_archive fail
test_uncertain_thread_launch_keeps_lease
test_spawn_never_writes_inherited_git_config
test_spawn_secondmate_refuses_symlinked_claude_settings
test_spawn_secondmate_carries_no_github_account
test_launch_gate_failure_returns_lease
test_refused_launch_turn_archives_thread_and_returns_lease
test_misbound_thread_launch_returns_lease
test_dirty_leased_slot_is_kept_without_a_thread
test_clean_slot_refresh_failure_returns_lease
test_aborted_t3_secondmate_spawn_removes_home_env
test_nested_t3_secondmate_home_reaped_before_removal
test_uncertain_launch_message_keeps_task_record
test_spawn_rejected_lease_is_neither_cleaned_nor_returned
test_teardown_keeps_tracked_claude_local_md
test_fractional_poll_event_wait
test_housekeeping_removes_the_iterated_stale_marker
test_seat_pool_parsing_is_backward_compatible
test_seat_choice_by_quota_rotation_and_marks
test_spawn_balances_claude_seats
test_seat_failover_moves_a_limited_thread
test_seat_failover_evidence_and_limits
test_seat_model_scope_regressions
test_seat_failover_serialization_and_replenishment
test_seat_rotation_serializes_shared_choices
test_seat_shared_quota_opt_out
test_default_model_does_not_validate_unselected_seat
test_seat_failover_retries_chooser_errors
test_seat_failover_rechecks_exhaustion
test_failed_seat_recovery_requires_accepted_turn
test_seat_rechecks_do_not_renew_marks
