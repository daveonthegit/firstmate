#!/usr/bin/env bash
# bin/backends/t3code.sh - the T3 Code orchestration-server adapter.
#
# T3 owns the agent session (it launches Claude, Codex, Pi, or Antigravity
# itself) while
# Treehouse still owns the task worktree. Firstmate drives the T3 server only
# through its Orchestrator V2 `/mcp` endpoint, signed in as an OAuth
# `mcp-client`; bin/fm-t3-mcp.mjs owns that transport, the credential, the
# `tools/list` capability gate, and the environment-id check, and every
# primitive here is one call to it. There is no terminal: nothing is typed, a
# steer is a t3_thread_send, Escape/Ctrl-C are a t3_thread_interrupt, and an
# exit is a t3_thread_session stop on a T3 build that offers one.
#
# Target string shape: the T3 thread id T3 assigned at launch.
#
# Every fact firstmate would type into a pane before launch (GOTMPDIR,
# COMPACT_ADVISER_DISABLE, FM_TASK_INBOX, the Git hook override, optional
# LAVISH_AXI_HOST, FM_TASK_ID, TRACEPARENT,
# and a secondmate's FM_* launch prefix) travels one of two ways. Claude and
# Codex read it from per-directory harness config that bin/fm-spawn.sh writes
# into the launch directory before the first turn: `.claude/settings.local.json`
# `env` for Claude, `.codex/config.toml` `[shell_environment_policy] set` for
# Codex. Pi and Antigravity have no such file, so their threads carry it as
# the per-thread environment of their t3_thread_launch, which only a T3 build
# that offers that parameter accepts (bin/fm-t3-mcp.mjs owns the check;
# fm_backend_t3code_launch_env_harness names those harnesses).
#
# Config (gitignored config/ of the active home):
#   t3code-token      the mcp-client credential the captain's
#                     `bin/fm-t3-mcp.mjs login` writes, mode 0600
#   t3code-instances  optional `harness=instanceId` lines (claude=claudeAgent,
#                     codex=codex, pi=pi, agy=antigravity by default)

# T3 has no composer, but the shared submit dispatcher in bin/fm-backend.sh
# prepares and reads the composer dialog sink around every adapter, so this
# adapter loads the same library every other backend does.
# shellcheck source=bin/fm-composer-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/../fm-composer-lib.sh"

FM_BACKEND_T3CODE_HELPER="$(cd "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/fm-t3-mcp.mjs"

# Sourced only through fm_backend_source in bin/fm-backend.sh, which owns
# FM_BACKEND_CONFIG_DIR.
fm_backend_t3code_config_dir() {
  printf '%s' "$FM_BACKEND_CONFIG_DIR"
}

fm_backend_t3code_token_file() {
  printf '%s/t3code-token' "$(fm_backend_t3code_config_dir)"
}

fm_backend_t3code_tool_check() {
  command -v node >/dev/null 2>&1 || { echo "error: backend=t3code selected but 'node' is not installed" >&2; return 1; }
  command -v treehouse >/dev/null 2>&1 || { echo "error: backend=t3code selected but 'treehouse' is not installed" >&2; return 1; }
}

# fm_backend_t3code_mcp <verb> [args...] - one helper call against this home's
# credential. It prints one JSON object (capture prints text) and exits as its
# header says, including send's delivery-unconfirmed status 7.
# Every failure prints one stderr line.
fm_backend_t3code_mcp() {
  command -v node >/dev/null 2>&1 || { echo "error: backend=t3code selected but 'node' is not installed" >&2; return 1; }
  node "$FM_BACKEND_T3CODE_HELPER" "$@" --token-file "$(fm_backend_t3code_token_file)"
}

# fm_backend_t3code_json_get <key>: one top-level scalar from the helper's JSON
# on stdin. Fails when the object is not ok or lacks the key.
fm_backend_t3code_json_get() {  # <key>
  node -e '
const key = process.argv[1];
let d;
try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { process.exit(1); }
if (!d || d.ok !== true) process.exit(1);
const v = d[key];
if (v === undefined || v === null || typeof v === "object") process.exit(1);
process.stdout.write(String(v));
' "$1"
}

# The credential, the capability gate (required t3_* tools and the
# environment id recorded at sign-in), and the telemetry warning, before any
# spawn or control mutation. The helper prints its own one-line reason.
fm_backend_t3code_runtime_check() {
  fm_backend_t3code_tool_check || return 1
  fm_backend_t3code_mcp status >/dev/null
}

fm_backend_t3code_project_ensure() {  # <project-path> [harness] -> project id
  local project=$1 harness=${2:-} real
  local -a args=()
  real=$(cd "$project" 2>/dev/null && pwd -P) || { echo "error: project path $project is not a directory" >&2; return 1; }
  args=(project-ensure --root "$real" --title "fm-$(basename "$real")")
  if [ -n "$harness" ] && fm_backend_t3code_launch_env_harness "$harness"; then
    args+=(--require-launch-env "$harness")
  fi
  # The fm- prefix keeps firstmate's projects apart from the owner's own T3
  # project names; matching stays by real path, so the title never binds.
  fm_backend_t3code_mcp "${args[@]}" | fm_backend_t3code_json_get projectId
}

# fm_backend_t3code_instance_pool <harness>: the provider instances (seats)
# config/t3code-instances names for <harness>, one `instance<TAB>quota-dir`
# line each in file order. A line is `harness=instanceId [quota-dir]`, where
# quota-dir is the Claude config directory that instance signs in with
# (`ordinary` is ~/.claude), the identity quota-axi measures it by. Claude
# alone pools: every distinct claude= line is one seat. Codex, pi, and agy
# keep one instance, the last line naming them, and ignore a quota-dir. A
# harness the file never names gets its default instance (claude=claudeAgent,
# codex=codex, pi=pi, agy=antigravity) with no quota identity.
fm_backend_t3code_instance_pool() {  # <harness>
  local harness=$1 file line value instance dir pool='' default
  case "$harness" in
    claude) default=claudeAgent ;;
    codex) default=codex ;;
    pi) default=pi ;;
    agy) default=antigravity ;;
    *) echo "error: backend=t3code supports only the claude, codex, pi, and agy harnesses, not '$harness'" >&2; return 1 ;;
  esac
  file="$(fm_backend_t3code_config_dir)/t3code-instances"
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      case "$line" in "$harness="*) ;; *) continue ;; esac
      value=${line#*=}
      instance=${value%% *}
      dir=
      [ "$instance" = "$value" ] || dir=${value#* }
      [ -n "$instance" ] || { echo "error: $file maps harness '$harness' to an empty instance id" >&2; return 1; }
      if [ "$harness" != claude ]; then
        pool=$instance$'\t'
        continue
      fi
      case "$dir" in
        ''|/*) ;;
        ordinary) dir="${HOME:?HOME is required for an ordinary quota identity}/.claude" ;;
        *) echo "error: $file gives claude instance '$instance' the quota identity '$dir', which is neither 'ordinary' nor an absolute Claude config directory" >&2; return 1 ;;
      esac
      case $'\n'$pool in *$'\n'"$instance"$'\t'*) continue ;; esac
      pool=$pool$instance$'\t'$dir$'\n'
    done < "$file"
  fi
  [ -n "$pool" ] || pool=$default$'\t'
  printf '%s\n' "${pool%$'\n'}"
}

# The single instance a harness launches on when its pool has one seat, and
# the first seat otherwise (a caller that balances seats uses
# fm_backend_t3code_instance_choose instead).
fm_backend_t3code_instance_id() {  # <harness>
  local pool
  pool=$(fm_backend_t3code_instance_pool "$1") || return 1
  pool=${pool%%$'\n'*}
  printf '%s' "${pool%%$'\t'*}"
}

fm_backend_t3code_exhausted_dir() {
  printf '%s/t3code-exhausted' "${FM_STATE_OVERRIDE:-$FM_HOME/state}"
}

# fm_backend_t3code_mark_exhausted <instance>: record that <instance> just ran
# a worker into its usage limit, so seat choice passes over it until quota-axi
# measures it healthy again or FM_T3CODE_EXHAUSTED_SECS (default 18000, the
# five-hour Claude window) has passed.
fm_backend_t3code_mark_exhausted() {  # <instance>
  local dir
  dir=$(fm_backend_t3code_exhausted_dir)
  mkdir -p "$dir" && date +%s > "$dir/$1"
}

# fm_backend_t3code_instance_choose <harness> <model> <project-id> [exclude-instance...]:
# pick the seat a Claude thread launches on, or moves to, among the harness's
# pool less the excluded instances. Prints one JSON object: instance, basis
# (single: one seat; quota: the highest quota-axi spendPriority; rotation:
# the next seat after the last one chosen, used whenever any remaining seat
# cannot be measured or a quota tie must be broken), allExhausted (every
# remaining seat is proven exhausted, by quota-axi's exhausted_now runway or no
# remaining allowance, or by a fresh exhaustion mark quota-axi does not
# contradict; the chosen instance is then only the rotation's next seat), and
# notes (each seat's evidence, for disclosure). Exit 1 when no seat remains.
#
# Quota comes from one `quota-axi --provider claude --full --json` read with
# QUOTA_AXI_CLAUDE_PROFILES naming every seat's quota-dir, matched to its seat
# by the lane's accountLocator.path (real paths on both sides), and bounded by
# FM_T3CODE_QUOTA_SECONDS (default 60). FM_T3CODE_QUOTA_SNAPSHOT names a file
# holding that JSON instead, for tests. A seat with no quota-dir, no matching
# lane, an unknown lane, no applicable scope, or a non-numeric spendPriority
# is unmeasured: seats are then rotated, never guessed. The applicable scopes
# are all_models, all_products, and model:/product: scopes naming the model's
# bare id or Claude family; the seat's spendPriority is the lowest among them. The rotation
# remembers the last seat chosen per harness in state/t3code-rotation-<harness>.
fm_backend_t3code_instance_choose() (  # <harness> <model> <project-id> [exclude...]
  local harness=$1 model=${2:-default} project_id=$3 pool state rotation last='' snapshot='' dirs='' line dir out chosen project rules shared_quota=false
  shift 3
  pool=$(fm_backend_t3code_instance_pool "$harness") || return 1
  rules="$(fm_backend_t3code_config_dir)/crew-dispatch.json"
  if [ -f "$rules" ]; then
    # shellcheck disable=SC2016 # ${...} belongs to the Node snippet.
    shared_quota=$(node -e '
try {
  const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  if (!d || typeof d !== "object" || Array.isArray(d)) throw new Error("expected an object");
  if (Object.hasOwn(d, "shared_quota") && typeof d.shared_quota !== "boolean") throw new Error("shared_quota must be true or false when present");
  process.stdout.write(String(d.shared_quota === true));
} catch (e) { console.error(`error: ${process.argv[1]}: ${e.message}`); process.exit(1); }
' "$rules") || return 1
  fi
  if [ "$model" = default ]; then
    project=$(fm_backend_t3code_mcp project-read --project "$project_id") || return 1
    model=$(printf '%s' "$project" | node -e '
const d = JSON.parse(require("fs").readFileSync(0, "utf8"));
const model = d.project?.defaultModelSelection?.model;
if (!d.ok || typeof model !== "string" || !model) {
  console.error("error: T3 project has no default model; pass --model explicitly");
  process.exit(1);
}
process.stdout.write(model);
') || return 1
  fi
  state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
  rotation="$state/t3code-rotation-$harness"
  if [ "$shared_quota" = false ] && [ "$(printf '%s\n' "$pool" | grep -c .)" -gt 1 ]; then
    while IFS= read -r line; do
      dir=${line#*$'\t'}
      [ -z "$dir" ] || dirs=${dirs:+$dirs:}$dir
    done <<< "$pool"
    if [ -n "${FM_T3CODE_QUOTA_SNAPSHOT:-}" ]; then
      snapshot=$(cat "$FM_T3CODE_QUOTA_SNAPSHOT" 2>/dev/null) || snapshot=
    elif [ -n "$dirs" ] && command -v quota-axi >/dev/null 2>&1; then
      if ! command -v fm_run_timed >/dev/null 2>&1; then
        # shellcheck source=bin/fm-timeout-lib.sh
        . "$(dirname -- "$FM_BACKEND_T3CODE_HELPER")/fm-timeout-lib.sh"
      fi
      snapshot=$(fm_run_timed "${FM_T3CODE_QUOTA_SECONDS:-60}" env -u QUOTA_AXI_SNAPSHOT \
        QUOTA_AXI_CLAUDE_PROFILES="$dirs" quota-axi --provider claude --full --json 2>/dev/null </dev/null) || true
    fi
  fi
  if [ "$(printf '%s\n' "$pool" | grep -c .)" -gt 1 ]; then
    if ! command -v fm_lock_acquire_wait >/dev/null 2>&1; then
      . "$(dirname -- "$FM_BACKEND_T3CODE_HELPER")/fm-wake-lib.sh"
    fi
    mkdir -p "$state" || return 1
    fm_lock_acquire_wait "$rotation.lock" || return 1
    trap 'rm -f "$rotation.$$.tmp"; fm_lock_release "$rotation.lock"' EXIT
    trap 'exit 1' HUP INT TERM
    [ ! -f "$rotation" ] || last=$(cat "$rotation" 2>/dev/null) || return 1
  fi
  # shellcheck disable=SC2016  # ${...} belongs to the Node snippet.
  out=$(FM_T3_POOL=$pool FM_T3_SNAPSHOT=$snapshot FM_T3_SHARED_QUOTA=$shared_quota FM_T3_LAST=$last FM_T3_MODEL=$model \
    FM_T3_EXHAUSTED_DIR=$(fm_backend_t3code_exhausted_dir) FM_T3_EXHAUSTED_SECS=${FM_T3CODE_EXHAUSTED_SECS:-18000} \
    node -e '
const fs = require("fs");
const real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
const exclude = new Set(process.argv.slice(1));
const seats = process.env.FM_T3_POOL.split("\n").filter(Boolean).map((l) => {
  const [instance, dir] = l.split("\t");
  return { instance, dir: dir || "" };
});
const candidates = seats.filter((s) => !exclude.has(s.instance));
if (!candidates.length) { console.error("error: no other T3 seat is configured for this harness in config/t3code-instances"); process.exit(1); }
const rotate = (list) => {
  const order = seats.map((s) => s.instance);
  const from = order.indexOf(process.env.FM_T3_LAST);
  for (let i = 1; i <= order.length; i++) {
    const next = order[(from + i + order.length) % order.length];
    if (list.some((s) => s.instance === next)) return next;
  }
  return list[0].instance;
};
if (seats.length === 1) {
  process.stdout.write(JSON.stringify({ instance: candidates[0].instance, basis: "single", allExhausted: false, notes: [] }));
  process.exit(0);
}
let lanes = [];
try { lanes = (JSON.parse(process.env.FM_T3_SNAPSHOT || "{}").providers ?? []).filter((p) => p.provider === "claude"); } catch { lanes = []; }
const bare = String(process.env.FM_T3_MODEL).split("/").pop();
const family = /^claude-(sonnet|opus|haiku|fable)(?:-|$)/.exec(bare)?.[1];
const names = new Set([bare, ...(family ? [family] : [])]);
const now = Math.floor(Date.now() / 1000);
const notes = [];
for (const s of candidates) {
  let mark = 0;
  try { mark = Number(fs.readFileSync(`${process.env.FM_T3_EXHAUSTED_DIR}/${s.instance}`, "utf8").trim()) || 0; } catch {}
  s.marked = mark > 0 && now - mark < Number(process.env.FM_T3_EXHAUSTED_SECS);
  if (process.env.FM_T3_SHARED_QUOTA === "true") { s.why = "quota ranking off: home declares a single shared quota"; }
  else if (!s.dir) { s.why = "no quota identity in config/t3code-instances"; }
  else {
    const lane = lanes.find((p) => p.accountLocator?.path && real(p.accountLocator.path) === real(s.dir));
    const q = lane?.quotaSemantics;
    if (!lane) s.why = `quota-axi reports no lane for ${s.dir}`;
    else if (!["known", "partial"].includes(q?.status)) s.why = `quota ${q?.status ?? "unknown"}${lane.state?.error ? ` (${lane.state.error})` : ""}`;
    else {
      const scopes = (q.effectiveAvailability ?? []).filter((a) => a.scope === "all_models" || a.scope === "all_products"
        || (["model", "product"].some((kind) => [...names].some((name) => a.scope === `${kind}:${name}`))));
      if (!scopes.length) s.why = "no applicable quota scope";
      else if (scopes.some((a) => a.runway?.status === "exhausted_now" || (typeof a.effectivePercentRemaining === "number" && a.effectivePercentRemaining <= 0))) {
        s.exhausted = true;
        s.why = "quota-axi measures it exhausted now";
      } else if (scopes.some((a) => typeof a.selection?.spendPriority !== "number")) s.why = "spendPriority unknown";
      else s.priority = Math.min(...scopes.map((a) => a.selection.spendPriority));
    }
  }
  if (s.marked && s.priority === undefined) { s.exhausted = true; s.why = `${s.why}; hit its usage limit within ${process.env.FM_T3_EXHAUSTED_SECS}s`; }
  notes.push(`${s.instance}: ${s.priority !== undefined ? `spendPriority ${s.priority}` : s.why}`);
}
const live = candidates.filter((s) => !s.exhausted);
let instance;
let basis;
if (!live.length) { instance = rotate(candidates); basis = "rotation"; }
else if (live.every((s) => s.priority !== undefined)) {
  const best = Math.max(...live.map((s) => s.priority));
  const tied = live.filter((s) => s.priority === best);
  instance = tied.length === 1 ? tied[0].instance : rotate(tied);
  basis = tied.length === 1 ? "quota" : "rotation";
  if (tied.length > 1) notes.push(`quota tie at spendPriority ${best}`);
} else { instance = rotate(live); basis = "rotation"; }
process.stdout.write(JSON.stringify({ instance, basis, allExhausted: !live.length, notes }));
' "$@") || return 1
  chosen=$(printf '%s' "$out" | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0, "utf8")).instance)') || return 1
  if [ "$(printf '%s\n' "$pool" | grep -c .)" -gt 1 ]; then
    { printf '%s' "$chosen" > "$rotation.$$.tmp" && mv -f "$rotation.$$.tmp" "$rotation"; } || return 1
  fi
  printf '%s' "$out"
)

# fm_backend_t3code_model_selection: the launch's model selection, resolved
# against T3's own catalog before anything is leased (bin/fm-t3-mcp.mjs
# resolve-selection owns the driver, model, and option checks). <instance>
# names the seat (default: the harness's single or first configured seat);
# every configured seat of the harness may own the project's default model.
# Prints the selection JSON; the helper prints its own refusal.
fm_backend_t3code_model_selection() {  # <harness> <model> <effort> <project-id> [instance] -> JSON
  local harness=$1 model=${2:-default} effort=${3:-default} project_id=$4 instance=${5:-} pool out
  [ -n "$instance" ] || instance=$(fm_backend_t3code_instance_id "$harness") || return 1
  pool=$(fm_backend_t3code_instance_pool "$harness" | cut -f1 | paste -sd, -) || return 1
  out=$(fm_backend_t3code_mcp resolve-selection --harness "$harness" --instance "$instance" \
    --model "$model" --effort "$effort" --project "$project_id" --pool "$pool") || return 1
  printf '%s' "$out" | node -e '
const d = JSON.parse(require("fs").readFileSync(0, "utf8"));
if (!d.ok || !d.selection) process.exit(1);
process.stdout.write(JSON.stringify(d.selection));
'
}

# fm_backend_t3code_thread_create: launch an idle thread at full access and
# print the id T3 assigned. A worktree launches with the existing_worktree
# strategy; an empty one launches at the project's own root, which is a
# secondmate's home. Any NAME=VALUE arguments (split at the first `=`) become
# the thread's per-thread environment. The helper reads the binding back and archives a thread
# T3 bound anywhere else. Exit 1 means the outcome is uncertain: a lost
# reply can leave a thread behind whose id never came back, a failed binding
# read-back leaves the binding unproven even after requesting archive, and a
# mis-bound thread may not read back archived. In each case spawn keeps the
# lease; the helper owns those failure verdicts.
fm_backend_t3code_thread_create() {  # <project-id> <title> <branch> <worktree> <model-selection-json> [NAME=VALUE...] -> thread id
  local project_id=$1 title=$2 branch=$3 worktree=$4 selection=$5 out rc environment
  shift 5
  local -a args=(launch --project "$project_id" --title "$title" --model-selection "$selection")
  [ -z "$branch" ] || args+=(--branch "$branch")
  [ -z "$worktree" ] || args+=(--worktree "$worktree")
  if [ "$#" -gt 0 ]; then
    environment=$(node -e '
const env = {};
for (const pair of process.argv.slice(1)) {
  const eq = pair.indexOf("=");
  if (eq < 1) process.exit(1);
  env[pair.slice(0, eq)] = pair.slice(eq + 1);
}
process.stdout.write(JSON.stringify(env));
' "$@") || { echo "error: the T3 thread environment needs NAME=VALUE entries" >&2; return 2; }
    args+=(--environment "$environment")
  fi
  out=$(fm_backend_t3code_mcp "${args[@]}") && rc=0 || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s' "$out" | fm_backend_t3code_json_get threadId || return 1
}

# fm_backend_t3code_thread_for_home <home>: the live T3 thread running the
# firstmate whose home is <home>, for away-mode supervisor discovery
# (bin/fm-t3-mcp.mjs thread-for-root owns the cwd match). Exactly one match
# prints its id (0); none prints nothing (1); more than one is an error naming
# the ids (2); an unreadable server is silent (1) so the caller falls through
# to its default.
fm_backend_t3code_thread_for_home() {  # <home> -> thread id
  local home=$1 real out rc
  real=$(cd "$home" 2>/dev/null && pwd -P) || return 1
  out=$(fm_backend_t3code_mcp thread-for-root --root "$real" 2>/dev/null) && rc=0 || rc=$?
  case "$rc" in
    0) printf '%s' "$out" | fm_backend_t3code_json_get threadId ;;
    6)
      printf '%s' "$out" | node -e '
const d = JSON.parse(require("fs").readFileSync(0, "utf8"));
console.error("error: " + d.error.message);
'
      return 2
      ;;
    *) return 1 ;;
  esac
}

# One logical delivery keeps one client request id across retries and
# restarts: T3 derives the message id from it within the auth session that
# sent it, so a resend after a lost reply lands on the message T3 already
# committed instead of a second one, until the captain signs in again; under
# a new sign-in the same id is a new delivery and can duplicate. A caller
# that holds its own logical delivery (the away daemon's frozen digest) passes
# its id in FM_T3CODE_CLIENT_REQUEST_ID, with no expiry. Otherwise the id is
# recorded under state/t3code-sends, keyed by thread and text, until an
# outcome is proven; a record older than an hour starts a new delivery, so
# deliberately repeated text later (a constant doorbell) is not swallowed.
# An accepted delivery's outcome (the helper's JSON: clientRequestId,
# messageId, runId, delivery) stays beside it as <request-id>.accepted for a
# day, so it can be reconciled against T3's own message and run.
fm_backend_t3code_send_record() {  # <thread-id> <text> -> record path
  local dir key
  dir="${FM_STATE_OVERRIDE:-$FM_HOME/state}/t3code-sends"
  key=$(printf '%s\0%s' "$1" "$2" | node -e '
process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(0)).digest("hex"));
') || return 1
  printf '%s/%s' "$dir" "$key"
}

# One durable message: it starts an idle thread's next turn or steers the
# running one (t3_thread_send mode auto). The model selection was fixed at
# launch, so the optional third argument is accepted for the caller's
# symmetry and not sent. Exit 0 delivered (its outcome retained); 7 the
# outcome is unproven (the record keeps its request id for a safe retry); any
# other status is proven non-delivery. A request id that may already be in
# flight (the caller's own, or a fresh record from an earlier attempt) ends
# only on acceptance or T3's typed refusal of the send: any other failure,
# including one before the request went out, leaves the earlier attempt
# unproven and reads 7.
fm_backend_t3code_turn_start() {  # <thread-id> <text> [model-selection-json]
  local thread=$1 text=$2 file='' dir record='' id='' out rc=0 held=0
  dir="${FM_STATE_OVERRIDE:-$FM_HOME/state}/t3code-sends"
  if [ -n "${FM_T3CODE_CLIENT_REQUEST_ID:-}" ]; then
    id=$FM_T3CODE_CLIENT_REQUEST_ID
    held=1
  fi
  if mkdir -p "$dir"; then
    find "$dir" -maxdepth 1 -name '*.accepted' -mmin +1440 -delete 2>/dev/null
  else
    rc=1
  fi
  if [ "$rc" -eq 0 ] && [ "$held" = 0 ]; then
    if ! record=$(fm_backend_t3code_send_record "$thread" "$text"); then
      record=''
      held=1
      rc=1
    elif [ -n "$(find "$record" -mmin -60 2>/dev/null)" ] && id=$(cat "$record" 2>/dev/null) && [ -n "$id" ]; then
      held=1
    else
      id=$(printf 'fm-%s-%s-%s' "$(date +%s)" "${BASHPID:-$$}" "$RANDOM")
      { printf '%s' "$id" > "$record.$$.tmp" && mv -f "$record.$$.tmp" "$record"; } || { rm -f "$record.$$.tmp"; record=''; rc=1; }
    fi
  fi
  # The brief rides a file: it is the one value too large to trust to argv.
  if [ "$rc" -eq 0 ]; then
    file=$(mktemp "${TMPDIR:-/tmp}/fm-t3code-msg.XXXXXX") || { file=''; rc=1; }
  fi
  if [ "$rc" -eq 0 ] && ! printf '%s' "$text" > "$file"; then
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    out=$(fm_backend_t3code_mcp send --thread "$thread" --message-file "$file" \
      --client-request-id "$id") || rc=$?
  fi
  [ -z "$file" ] || rm -f "$file"
  if [ "$rc" -eq 0 ] && { ! printf '%s\n' "$out" > "$dir/$id.accepted.$$.tmp" \
    || ! mv -f "$dir/$id.accepted.$$.tmp" "$dir/$id.accepted"; }; then
    rm -f "$dir/$id.accepted.$$.tmp"
  fi
  if [ "$held" = 1 ] && [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    rc=7
  fi
  [ -z "$record" ] || [ "$rc" -eq 7 ] || rm -f "$record"
  return "$rc"
}

fm_backend_t3code_thread_state() {  # <thread-id>
  fm_backend_t3code_mcp state --thread "$1"
}

# fm_backend_t3code_probe: one word naming the thread's row in the status
# table, from its V2 thread status: blocked (any pending runtime request: a
# question or a permission approval waits on a human), idle, starting
# (preparing, queued, starting), running (running, or waiting while the run
# drains), ready (completed), interrupted (interrupted, cancelled,
# rolled_back), error (failed), archived, closing (archived while its run
# still drains: not yet proven closed, so it reads unreadable rather than
# missing), http-404 (the verified server has no such thread), or
# http-failure (unreachable, refused, or unreadable).
fm_backend_t3code_probe() {  # <thread-id>
  local out
  out=$(fm_backend_t3code_thread_state "$1" 2>/dev/null) || { printf 'http-failure'; return 0; }
  printf '%s' "$out" | node -e '
let d;
try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { d = null; }
const word = () => {
  if (!d || d.ok !== true) return "http-failure";
  if (d.exists === false) return "http-404";
  if (d.archived === true) return d.activeRunId ? "closing" : "archived";
  if (d.pendingRequestCount > 0) return "blocked";
  switch (d.status) {
    case "idle": return "idle";
    case "preparing": case "queued": case "starting": return "starting";
    case "running": case "waiting": return "running";
    case "completed": return "ready";
    case "interrupted": case "cancelled": case "rolled_back": return "interrupted";
    case "failed": return "error";
    default: return "http-failure";
  }
};
process.stdout.write(word());
' 2>/dev/null || printf 'http-failure'
}

# fm_backend_t3code_turn_age: whole seconds since the thread's latest run
# boundary - its completion, or its start while it still runs. Fails when the
# thread is unreadable or carries no parseable run timestamp, so a caller that
# bounds a deferral by this age never defers on missing evidence.
fm_backend_t3code_turn_age() {  # <thread-id>
  local out
  out=$(fm_backend_t3code_thread_state "$1" 2>/dev/null) || return 1
  printf '%s' "$out" | node -e '
const at = Date.parse(JSON.parse(require("fs").readFileSync(0, "utf8")).turnAt || "");
if (!Number.isFinite(at)) process.exit(1);
process.stdout.write(String(Math.max(0, Math.floor((Date.now() - at) / 1000))));
' 2>/dev/null
}

# The one status table: "<busy_state> <agent_state>" per probe row.
fm_backend_t3code_state_row() {  # <probe-row>
  case "$1" in
    starting|running) printf 'busy alive' ;;
    # A pending request is not progress: like a pane's blocked prompt it
    # reads idle, so the wedge ladder never defers it as a running turn.
    blocked|ready|idle|interrupted) printf 'idle alive' ;;
    error) printf 'unknown dead' ;;
    archived|http-404) printf 'unknown missing' ;;
    *) printf 'unknown unreadable' ;;
  esac
}

fm_backend_t3code_busy_state() {  # <thread-id>
  local row
  row=$(fm_backend_t3code_state_row "$(fm_backend_t3code_probe "$1")")
  printf '%s' "${row%% *}"
}

fm_backend_t3code_agent_state() {  # <thread-id>
  local row
  row=$(fm_backend_t3code_state_row "$(fm_backend_t3code_probe "$1")")
  printf '%s' "${row#* }"
}

fm_backend_t3code_target_exists() {  # <thread-id>
  case "$(fm_backend_t3code_agent_state "$1")" in
    alive|dead) return 0 ;;
  esac
  return 1
}

# T3 has no composer to clear, so a live thread is always ready for a steer.
fm_backend_t3code_composer_state() {  # <thread-id> [expected-label] -> empty|unknown
  case "$(fm_backend_t3code_probe "$1")" in
    archived|closing|http-404|http-failure) printf 'unknown' ;;
    *) printf 'empty' ;;
  esac
}

fm_backend_t3code_capture() {  # <thread-id> <lines>
  fm_backend_t3code_mcp capture --thread "$1" --lines "${2:-40}"
}

# empty: T3 accepted the message; unconfirmed: the message may have landed
# (a lost reply, a T3 error that can follow a commit, or a failed retry of a
# held request id); send-failed: proven not delivered.
# docs/t3code-backend.md owns request-id retention and safe retry rules.
fm_backend_t3code_send_text_submit() {  # <thread-id> <text> <retries> <enter-sleep> <settle>
  local rc=0
  fm_backend_t3code_turn_start "$1" "$2" || rc=$?
  case "$rc" in
    0) printf 'empty' ;;
    7) printf 'unconfirmed' ;;
    *) printf 'send-failed' ;;
  esac
}

# fm_backend_t3code_native_interrupt <thread-id>: interrupt the running turn
# and print T3's own claim, confirmed by its run wait: confirmed,
# not-running, or unconfirmed.
fm_backend_t3code_native_interrupt() {  # <thread-id>
  fm_backend_t3code_mcp interrupt --thread "$1" | fm_backend_t3code_json_get cancel
}

# fm_backend_t3code_session_stop <thread-id>: stop the thread's agent session
# (bin/fm-t3-mcp.mjs session-stop owns the T3 call and its read-back proof)
# and print stopped (T3 detached a live session) or already-stopped (none was
# live). Exit 5 is the helper's refusal on a T3 that offers no session stop,
# before anything was sent; 7 means the stop may have landed; any other
# failure is proven not stopped. One exit request keeps one client request id
# across retries, recorded under state/t3code-stops keyed by thread until an
# outcome is proven, so a retry after a lost reply replays T3's original
# result. The record is never kept past a proven outcome, because T3 replays a
# reused id without stopping a session opened since. As for a send, a held id
# has no expiry and ends only on a proven stop
# or T3's typed refusal; any other failure leaves it unproven and reads 7.
fm_backend_t3code_session_stop() {  # <thread-id>
  local thread=$1 dir record id out rc=0 held=0
  dir="${FM_STATE_OVERRIDE:-$FM_HOME/state}/t3code-stops"
  mkdir -p "$dir" || return 1
  record=$(printf '%s' "$thread" | node -e '
process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(0)).digest("hex"));
') || return 1
  record=$dir/$record
  if id=$(cat "$record" 2>/dev/null) && [ -n "$id" ]; then
    held=1
  else
    id=$(printf 'fm-stop-%s-%s-%s' "$(date +%s)" "${BASHPID:-$$}" "$RANDOM")
    { printf '%s' "$id" > "$record.$$.tmp" && mv -f "$record.$$.tmp" "$record"; } || { rm -f "$record.$$.tmp"; return 1; }
  fi
  out=$(fm_backend_t3code_mcp session-stop --thread "$thread" --client-request-id "$id") || rc=$?
  if [ "$rc" -eq 4 ] && [ "$held" = 0 ] && printf '%s' "$out" | node -e '
let d;
try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { process.exit(1); }
process.exit(d?.error?.code === "session_stop_unsupported" ? 0 : 1);
'; then
    rc=5
  fi
  if [ "$held" = 1 ] && [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    rc=7
  fi
  [ "$rc" -eq 7 ] || rm -f "$record"
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s' "$out" | node -e '
let d;
try { d = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { process.exit(1); }
if (!d || d.ok !== true || !Array.isArray(d.stoppedProviderSessionIds)) process.exit(1);
process.stdout.write(d.stoppedProviderSessionIds.length > 0 ? "stopped" : "already-stopped");
'
}

fm_backend_t3code_send_key() {  # <thread-id> <key>
  local thread=$1 key=$2
  case "$key" in
    Escape|escape|Esc|esc|C-c|ctrl+c|Ctrl-c|Ctrl-C)
      fm_backend_t3code_native_interrupt "$thread" >/dev/null
      ;;
    Enter|enter) return 0 ;;
    *)
      echo "error: unsupported T3 key '$key'" >&2
      return 1
      ;;
  esac
}

# Interrupt any running turn, then archive the thread so it can never act in
# a returned slot, and succeed only on T3's read-back of archived:true with no
# active run (the helper's archive owns that proof). Archiving keeps the
# transcript visible in T3. Idempotent: an archived thread with no active run,
# or one the verified server no longer has, is already the end state.
fm_backend_t3code_kill() {  # <thread-id>
  local thread=$1 out exists
  out=$(fm_backend_t3code_thread_state "$thread") || return 1
  exists=$(printf '%s' "$out" | fm_backend_t3code_json_get exists) || return 1
  case "$exists" in
    true) ;;
    false) return 0 ;;
    *) return 1 ;;
  esac
  if [ "$(printf '%s' "$out" | fm_backend_t3code_json_get archived)" = true ] \
    && ! printf '%s' "$out" | fm_backend_t3code_json_get activeRunId >/dev/null; then
    return 0
  fi
  if printf '%s' "$out" | fm_backend_t3code_json_get activeRunId >/dev/null; then
    fm_backend_t3code_native_interrupt "$thread" >/dev/null || return 1
  fi
  out=$(fm_backend_t3code_mcp archive --thread "$thread") || return 1
  [ "$(printf '%s' "$out" | fm_backend_t3code_json_get closed)" = true ]
}

# fm_backend_t3code_home_env_cleanup: remove what a T3 secondmate spawn wrote
# into its home, so the home never reaches its next holder or launch with it:
# the Codex overlay or marked config, Firstmate's keys (FM_T3CODE_ENV_KEYS) in
# the home's own .claude/settings.local.json, and the link to the primary's
# credential. A home without them is left untouched.
fm_backend_t3code_home_env_cleanup() {  # <home>
  local home=$1 git_dir codex="$1/.codex/config.toml" settings="$1/.claude/settings.local.json"
  git_dir=$(git -C "$home" rev-parse --absolute-git-dir 2>/dev/null || true)
  if { [ -n "$git_dir" ] && [ -e "$git_dir/fm-t3code-codex-env.json" ]; } \
    || { [ -f "$codex" ] && [ ! -L "$codex" ] && [ "$(head -n 1 "$codex")" = '# Generated by Firstmate T3 Code' ]; }; then
    "$(dirname -- "$FM_BACKEND_T3CODE_HELPER")/fm-t3code-codex-env.sh" cleanup "$home" || return 1
  fi
  if [ -f "$settings" ] && [ ! -L "$settings" ] && grep -q '"FM_T3CODE_ENV_KEYS"' "$settings"; then
    node -e '
const fs = require("fs");
const file = process.argv[1];
const data = JSON.parse(fs.readFileSync(file, "utf8"));
const env = data.env;
if (env && typeof env === "object" && !Array.isArray(env) && typeof env.FM_T3CODE_ENV_KEYS === "string") {
  for (const key of env.FM_T3CODE_ENV_KEYS.split(",")) delete env[key];
  delete env.FM_T3CODE_ENV_KEYS;
  if (!Object.keys(env).length) delete data.env;
  fs.writeFileSync(file, JSON.stringify(data) + "\n");
}
' "$settings" || {
      echo "error: cannot remove the T3 environment from $settings" >&2
      return 1
    }
  fi
  if [ -L "$home/config/t3code-token" ]; then
    rm -f "$home/config/t3code-token" || return 1
  fi
  if [ -f "$home/state/.t3-supervisor-thread" ] && [ ! -L "$home/state/.t3-supervisor-thread" ]; then
    rm -f "$home/state/.t3-supervisor-thread" || return 1
  fi
}

# --- pending requests ---------------------------------------------------------
#
# A pending runtime request (pendingRequestCount) waits on a human. T3's
# pending-request tools read and answer user-input questions only; a
# permission approval stays answerable in T3 Code itself, so it is surfaced
# as an approval count and never answered here. bin/fm-t3-answer.sh is the
# supervisor's entry point.

fm_backend_t3code_pending_requests() {  # <thread-id> -> requests JSON
  fm_backend_t3code_mcp requests --thread "$1"
}

fm_backend_t3code_answer_request() {  # <thread-id> <request-id> <answers-json-file>
  fm_backend_t3code_mcp respond --thread "$1" --request "$2" --answers-file "$3" >/dev/null
}

# --- native event wait ----------------------------------------------------------
#
# The watcher's push splice (bin/fm-watch.sh event_wait_or_sleep) calls these
# through bin/fm-backend.sh. T3 refuses the `/mcp` credential on its WebSocket
# stream, but t3_thread_wait is itself an event-driven wait on stored run
# updates, so one bounded `fm-t3-mcp.mjs watch` call per cycle covers every
# recorded T3 worker: a new or changed pending request is the actionable
# `blocked` edge, escalated once per request signature; a run reaching a
# terminal status ends the wait early so the poll loop reconciles that turn at
# once; and with no active run the wait sleeps its budget rather than
# re-arming, so idle threads never spin. The poll loop remains the backstop.

FM_BACKEND_T3CODE_ESCALATED_PREFIX=.t3code-escalated-

fm_backend_t3code_escalation_marker() {  # <state_dir> <thread-id>
  printf '%s/%s%s' "$1" "$FM_BACKEND_T3CODE_ESCALATED_PREFIX" "$(printf '%s' "$2" | tr ':/.' '___')"
}

fm_backend_t3code_events_capable() {  # <session>
  fm_backend_t3code_mcp status >/dev/null 2>&1
}

# fm_backend_t3code_wait_transition: 0 with a normalized `blocked` record
# (pane_id = thread id, workspace_id = request signature) on a fresh pending
# request; 1 when a run ended, the budget passed, or nothing was running (the
# budget is slept); 2 when the server could not be read.
fm_backend_t3code_wait_transition() {  # <session> <timeout_secs> <state_dir> <thread...>
  local timeout=$2 state=$3 thread marker out
  shift 3
  local -a args=(watch --timeout-ms "$(awk -v s="$timeout" 'BEGIN { printf "%d", s * 1000 }')")
  for thread in "$@"; do
    args+=(--thread "$thread")
    marker=$(fm_backend_t3code_escalation_marker "$state" "$thread")
    [ ! -f "$marker" ] || args+=(--escalated "$thread=$(cat "$marker")")
  done
  out=$(fm_backend_t3code_mcp "${args[@]}" 2>/dev/null) || return 2
  # shellcheck disable=SC2016  # ${...} belongs to the Node snippet.
  out=$(printf '%s' "$out" | node -e '
const d = JSON.parse(require("fs").readFileSync(0, "utf8"));
for (const id of d.cleared ?? []) console.log(`cleared\t${id}`);
if (d.event === "blocked") console.log(`blocked\t${d.threadId}\t${d.signature}`);
else console.log(`event\t${d.event}`);
') || return 2
  local kind a b
  while IFS=$'\t' read -r kind a b; do
    case "$kind" in
      cleared) rm -f "$(fm_backend_t3code_escalation_marker "$state" "$a")" ;;
      blocked)
        fm_transition_record "$a" "$b" "" blocked t3code
        printf '\n'
        return 0
        ;;
      event) [ "$a" != none ] || sleep "$timeout" ;;
    esac
  done <<< "$out"
  return 1
}

fm_backend_t3code_commit_transition() {  # <state_dir> <session> <record>
  local thread signature
  thread=$(fm_transition_pane_id "$3")
  signature=$(fm_transition_workspace_id "$3")
  [ -n "$thread" ] || return 1
  printf '%s' "$signature" > "$(fm_backend_t3code_escalation_marker "$1" "$thread")"
}

fm_backend_t3code_clear_transition() {  # <state_dir> <thread-id>
  [ -n "$2" ] || return 0
  rm -f "$(fm_backend_t3code_escalation_marker "$1" "$2")"
}

# fm_backend_t3code_transition_note: the escalation detail for a blocked
# record, naming what is pending and how it is answered.
fm_backend_t3code_transition_note() {  # <record>
  local signature questions approvals
  signature=$(fm_transition_workspace_id "$1")
  questions=${signature#q:}
  questions=${questions%%;*}
  approvals=${signature##*;a:}
  approvals=${approvals%%:*}
  [ -z "$questions" ] || printf 'T3 question %s pending - read and answer with bin/fm-t3-answer.sh' "$questions"
  if [ "${approvals:-0}" != 0 ]; then
    [ -z "$questions" ] || printf '; '
    printf '%s T3 permission approval(s) pending - only T3 Code itself can approve' "$approvals"
  fi
}

# T3's pull-request tools (link_pull_request, list_thread_pull_requests,
# unlink_pull_request) once crashed a Claude session on a pre-V2 T3 build, so
# Claude workers were told never to call them. All three ran cleanly in a
# Claude thread on this first verified build (docs/verification/
# runtime-backends.md "Claude pull-request tools"); the opt-in live guard
# tests/fm-backend-t3code-pr-tools-live-e2e.test.sh re-proves it.
FM_BACKEND_T3CODE_PR_TOOLS_VERIFIED_FROM=0.0.46-nightly.20261010.2935

# fm_backend_t3code_version_at_least <version> <floor>: 0 when <version> is at
# or past <floor>. A release outranks every nightly of its own version, and
# nightlies order by date then build; anything unparseable is not at least.
fm_backend_t3code_version_at_least() {  # <version> <floor>
  node -e '
const parse = (v) => {
  const m = /^v?(\d+)\.(\d+)\.(\d+)(?:-nightly\.(\d+)\.(\d+))?$/.exec(String(v).trim());
  if (!m) return null;
  return [+m[1], +m[2], +m[3], m[4] === undefined ? Infinity : +m[4], m[5] === undefined ? Infinity : +m[5]];
};
const [a, b] = [parse(process.argv[1]), parse(process.argv[2])];
if (!a || !b) process.exit(1);
for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) process.exit(a[i] > b[i] ? 0 : 1);
' "$1" "$2"
}

# fm_backend_t3code_claude_pr_tools_verified: 0 when the signed-in server is
# at or past the first build whose pull-request tools were verified safe for
# Claude; an unreadable server keeps the older, safer instruction.
fm_backend_t3code_claude_pr_tools_verified() {
  local version
  version=$(fm_backend_t3code_mcp status 2>/dev/null | fm_backend_t3code_json_get serverVersion) || return 1
  fm_backend_t3code_version_at_least "$version" "$FM_BACKEND_T3CODE_PR_TOOLS_VERIFIED_FROM"
}

# fm_backend_t3code_resume_failed: continue a secondmate whose last run
# failed in its own readable thread, rather than replacing the thread and
# losing its conversation. A new turn runs on the same driver and transcript,
# so it carries the re-read a fresh launch would have done.
fm_backend_t3code_resume_failed() {  # <thread-id>
  fm_backend_t3code_turn_start "$1" "Firstmate recovery: your previous T3 run ended failed. Re-read your AGENTS.md and your home's config first, since either may have changed while the run was down. Then reconcile the work already recorded in your home, report anything your parent needs through your parent channel, then idle as your charter says."
}

fm_backend_t3code_validate_harness() {  # <harness>
  case "$1" in
    claude|codex|pi|agy) return 0 ;;
    *) echo "error: backend=t3code runs only the claude, codex, pi, and agy harnesses, not '$1'" >&2; return 1 ;;
  esac
}

# fm_backend_t3code_launch_env_harness <harness>: 0 when <harness> reads no
# per-directory config in T3, so its whole task environment must ride the
# thread launch's per-thread environment (Pi and Antigravity).
fm_backend_t3code_launch_env_harness() {  # <harness>
  case "$1" in
    pi|agy) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_backend_t3code_codex_trusted: whether ${CODEX_HOME:-~/.codex}/config.toml
# trusts the directory a <kind> thread spawned from <project> runs in, the way
# Codex resolves trust by physical path: the directory itself or the main
# checkout of its repository. A secondmate runs in <project>, its home; a ship
# or scout runs in a leased worktree, which only the main checkout's entry
# covers. That trust is the only case in which Codex applies the launch
# directory's .codex/config.toml. Fails when that file, or a Python with
# tomllib to read it, is missing or the file does not parse.
fm_backend_t3code_codex_trusted() {  # <project-path> <kind>
  local python
  for python in python3 python3.14 python3.13 python3.12 python3.11; do
    command -v "$python" >/dev/null 2>&1 && "$python" -c 'import tomllib' >/dev/null 2>&1 && break
    python=
  done
  [ -n "$python" ] || return 1
  "$python" - "${CODEX_HOME:-$HOME/.codex}/config.toml" "$1" "$2" 2>/dev/null <<'PY'
import os, subprocess, sys, tomllib
config, project, kind = sys.argv[1:]
with open(config, "rb") as stream:
    projects = tomllib.load(stream).get("projects", {})
paths = [os.path.realpath(project)] if kind == "secondmate" else []
common = subprocess.run(["git", "-C", project, "rev-parse", "--path-format=absolute", "--git-common-dir"], capture_output=True, text=True)
if common.returncode == 0:
    paths.append(os.path.dirname(os.path.realpath(common.stdout.strip())))
sys.exit(0 if any(isinstance(projects.get(p), dict) and projects[p].get("trust_level") == "trusted" for p in paths) else 1)
PY
}

# There is no pane: bin/fm-spawn.sh's launch-time typing helpers land here.
fm_backend_t3code_send_literal() {
  echo "error: backend=t3code has no pane to type into" >&2
  return 1
}
