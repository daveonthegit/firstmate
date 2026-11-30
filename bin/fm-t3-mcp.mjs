#!/usr/bin/env node
// fm-t3-mcp.mjs - Firstmate's shell-callable client for a T3 Code server's
// Orchestrator V2 `/mcp` endpoint, the transport of the experimental `t3code`
// runtime backend (docs/t3code-backend.md owns the operator contract).
//
// Only bin/backends/t3code.sh, the captain's own sign-in, the remote
// second-mate readiness and control scripts' host-credential and status
// checks, and bin/fm-handoff-compose.sh's transcript read call this; agents
// never do. Every verb but host-credential opens one
// MCP streamable-HTTP session (protocol 2025-06-18, JSON or SSE replies),
// proves the server is the one the credential was issued by, and runs the
// call; every verb except capture prints exactly one JSON object on stdout.
//
// Usage:
//   fm-t3-mcp.mjs login --access full-access [--url <origin>] [--t3 <t3-bin>] [--base-dir <t3-base-dir>] [--label <label>]
//     Captain-run sign-in. Mints a two-minute one-time pairing code with the
//     operator's own `t3 auth pairing create` scoped to SCOPES, spends it on
//     T3's OAuth decision API at the chosen ceiling, exchanges the code with a PKCE verifier, and writes
//     the credential, the server's origin, its environment id, and its version
//     to the token file (mode 0600). The token and pairing code are never
//     printed. Only the full-access ceiling is accepted. The origin defaults to
//     $FM_T3CODE_ORIGIN, else the `origin` in
//     ~/.t3/userdata/server-runtime.json.
//   fm-t3-mcp.mjs status
//     Credential expiry, the capability gate, whether t3_thread_launch offers
//     a per-thread environment (launchEnvironment), whether the server offers
//     the t3_thread_session stop (sessionStop), whether t3_thread_update
//     offers the keep_alive pin (keepAlive), and whether a loopback
//     server's own process runs with telemetry off (telemetry: off|on|unknown;
//     anything but off adds a stderr warning). Changes nothing.
//   fm-t3-mcp.mjs project-ensure --root <abs-path> [--title <title>]
//     The live T3 project whose workspaceRoot is <root> by real path, created
//     when absent. A create that fails is looked up again, so a project a
//     concurrent spawn registered meanwhile is used rather than refused.
//   fm-t3-mcp.mjs project-read --project <id>
//     That project's record (defaultModelSelection included); exit 3 with
//     code project_not_found when T3 lists no live project with that id.
//   fm-t3-mcp.mjs resolve-selection --harness <claude|codex|pi|agy> --instance <id>
//       --model <slug|default> --effort <level|default> [--project <id>]
//       [--pool <id>[,<id>...]]
//     The model selection a launch sends, resolved against T3's own catalog
//     (orchestrator_capabilities): the instance must exist, be usable, and run
//     the harness's driver (claude: claudeAgent, codex: codex, pi: pi, agy:
//     antigravity); the model must be one that instance lists, except that
//     an agy CLI id naming a listed model plus one of its thinking levels
//     (gemini-4-neon-high) resolves to that model with that level as its
//     effort, refused when an explicit --effort names another level; model
//     default takes the
//     project's default selection, which must name the same instance or, when
//     --pool lists the harness's configured instances, any one of them (its
//     model and options then ride onto the chosen instance). A
//     non-default effort replaces only the driver's reasoning option (claude:
//     effort, codex: reasoningEffort, pi: thinking, agy: the model's own
//     reasoning option, thought_level on current T3) and
//     keeps every other default option; every option is then checked against
//     that model's descriptors. An agy effort the model's catalog cannot take
//     is omitted with a stderr notice and reported as effortOmitted rather
//     than refused, matching the pane-backed agy record-and-omit contract. The pi and agy harnesses read their task
//     environment only from a launch's per-thread environment, so they also
//     refuse a T3 whose t3_thread_launch does not offer one. Exit 4 refuses.
//   fm-t3-mcp.mjs launch --project <id> --title <title> --model-selection <json>
//       [--worktree <abs-path>] [--branch <name>] [--message-file <file>]
//       [--environment <json>]
//     t3_thread_launch at runtimeMode full-access. With --worktree the
//     workspace strategy is existing_worktree; without it, root (the project's
//     own checkout). --environment, a JSON object of string variables, is the
//     thread's per-thread environment, checked against T3's limits (at most
//     64 names matching ^[A-Za-z_][A-Za-z0-9_]*$ of at most 128 characters,
//     values of at most 8192); a T3 whose t3_thread_launch does not offer an
//     environment refuses (exit 4) before anything is launched. T3 stores
//     it in plain text, so it never carries a secret. Reads the thread and
//     its configuration back and
//     archives and refuses it unless T3 bound exactly that workspace, full
//     access, instance, model, and every requested option value, and, when
//     T3 reports it, the environment's variable count; a refused
//     thread that does not then read back archived with no active run exits
//     1, because it may still be live. A read-back that fails also archives
//     and exits 1, since the thread exists but its binding is unproven. T3's
//     catch-all orchestration_error can follow a created thread, so it exits
//     1 as well. A transport or unexpected failure of the
//     gate, before t3_thread_launch is requested, exits 8: no thread was
//     launched. Without --message-file the thread is created idle.
//   fm-t3-mcp.mjs send --thread <id> --message-file <file> --client-request-id <id>
//     t3_thread_send mode auto: start an idle thread's next turn or steer the
//     running one. T3 derives the message and command ids from the client
//     request id within the auth session that sent it, so a retry with the
//     same id under the same sign-in is the same delivery; after a fresh
//     sign-in it is a new delivery and can duplicate. T3 commits a send
//     before it replies, so a reply lost after the request went out, or T3's
//     catch-all orchestration_error, exits 7 (delivery_unconfirmed): the
//     message may have landed, and only a retry with the same client request
//     id is safe. A refusal before the request went out, or T3's own specific
//     typed refusal, is proven non-delivery for this attempt; exit 3 is only
//     T3's refusal of the send itself, so a typed failure of the gate's reads
//     exits 1.
//   fm-t3-mcp.mjs state --thread <id>
//     exists, archived, status, activeRunId, pendingRequestCount,
//     worktreePath, and turnAt (the latest run's completion, else its start or
//     request time); a thread the verified server does not have reads
//     exists:false.
//   fm-t3-mcp.mjs limit-check --thread <id>
//     Whether the thread's latest run ended on a provider usage limit, the
//     cue for moving it to another provider instance (seat). A run still
//     active, or one that ended any other way, reads limited:false. Evidence
//     is a usage-limit phrase in an error field of the terminal run or, for a
//     failed run, in one of its error items (how the live server records a
//     provider failure), or a final assistant message of that run that is itself a short usage-limit
//     notice (USAGE_LIMIT_NOTICE): an ordinary message that merely mentions a
//     limit never matches. Prints runId, runStatus, instanceId (the run's, else
//     the thread's), limited, and evidence. Changes nothing.
//   fm-t3-mcp.mjs configure --thread <id> [--instance <id>]
//       [--harness <claude|codex|pi|agy>] [--model <slug|default>]
//       [--effort <level|default>] [--project <id>] [--pool <id>[,<id>...]]
//     Reconfigure an idle thread with t3_thread_configure modelSelection while
//     keeping its transcript and workspace (T3 hands the conversation to the
//     new binding on the next turn). Without --harness, --model, or --effort,
//     moves the thread to another provider instance of the same driver
//     (--instance required), keeping its model and options; cross-driver moves
//     refuse unless --harness is given explicitly. With --harness, --model, or
//     --effort, validates the target selection against T3's catalog using the
//     same rules as resolve-selection (defaulting --instance to the harness's
//     driver kind when --harness is passed, and defaulting --project to the
//     thread's projectId for --model default). A thread with an active run
//     refuses (exit 4), so nothing is written on refusal. The binding is read
//     back and must name the target instance, model, and options; a read-back
//     that does not exits 1 (configure_unproven). Prints from, to, and model
//     (plus fromModel, driverKind, and options when reconfiguring model or
//     driver).
//   fm-t3-mcp.mjs read --thread <id> [--limit <n>]
//     t3_thread_read: the thread record and its latest run, unchanged. T3
//     caps --limit at 100.
//   fm-t3-mcp.mjs capture --thread <id> [--lines <n>]
//     The activity view rendered as a plain-text tail of at most 500 lines (a
//     larger --lines reads 500); the one verb whose stdout is text rather
//     than JSON.
//   fm-t3-mcp.mjs transcript --thread <id> --budget-bytes <n>
//     A hand-off's transcript tail. Pages the thread's messages view (its
//     user and assistant messages and proposed plans, each read at up to
//     TRANSCRIPT_ITEM_CHARS characters) through every page with afterPosition.
//     It then keeps whole messages in this order
//     while they fit: the first user message, the last user message, the
//     last assistant message, then the rest newest first (T3's own hand-off
//     selection idea). Prints messages (the count read), selected, omitted,
//     bytes, and
//     text: a header line, then the kept messages oldest first with a marker
//     wherever messages were left out. text is at most <n> bytes of UTF-8,
//     and empty when even the header does not fit.
//   fm-t3-mcp.mjs wait --thread <id> [--run <run-id>] [--timeout-ms <n>]
//     t3_thread_wait until that run (the latest run without --run) is
//     terminal or the timeout passes. Every wait re-arms in slices of at
//     most 240 s, under the 300 s Node's fetch allows one reply.
//   fm-t3-mcp.mjs interrupt --thread <id> [--timeout-ms <n>]
//     t3_thread_interrupt (T3 stops the latest active run), then
//     t3_thread_wait on exactly the run T3 named; cancel is confirmed only
//     when that run reads terminal, not-running when there was no active run,
//     and unconfirmed otherwise (timeout, or a wait that answered for a
//     different run). T3 ends the run asynchronously after the request.
//   fm-t3-mcp.mjs session-stop --thread <id> --client-request-id <id> [--timeout-ms <n>]
//     t3_thread_session action stop: T3 stops the thread as its Stop button
//     does and detaches every live provider session, keeping the thread and
//     its conversation (the next message starts a new session). A T3 that
//     does not offer the tool (upstream T3 lists no t3_thread_session)
//     refuses with exit 4, code session_stop_unsupported, before anything is
//     sent. T3 replays the original result for a reused client request id
//     within the auth session that sent it, without stopping a session opened
//     since, so only a retry of an unproven stop reuses the id. Success reads
//     the thread back until it has no active run, and reports
//     stoppedProviderSessionIds (empty: no session was live). A typed T3
//     refusal (3) or a refused credential (4) proves nothing was stopped;
//     a lost reply, T3's catch-all orchestration_error, or a read-back that
//     still shows an active run within the timeout (default 10000 ms) exits
//     7 (stop_unconfirmed), and only a retry with the same id is safe.
//   fm-t3-mcp.mjs keep-alive --thread <id>
//     Pin the thread's agent session against T3's 30-minute idle release with
//     t3_thread_update action keep_alive (the captain's fork; upstream T3's
//     t3_thread_update offers no keepAlive and refuses with exit 4, code
//     keep_alive_unsupported, before anything is sent). Only a supervisor
//     thread is pinned: a thread with a worktree of its own is a worker and
//     refuses with exit 4, code keep_alive_worker_thread. Setting the pin
//     again is harmless, and no /mcp read reports it, so every call sends it;
//     T3's own update result reading keepAlive:true is the proof.
//   fm-t3-mcp.mjs requests --thread <id>
//     The thread's pending runtime requests: questions (each user-input
//     request id with its questions, from T3's pending-request list/read) and
//     approvals, the count of pending requests those tools cannot see or
//     answer (permission approvals, answered only in T3 Code itself). The
//     signature names the question ids, the approval count, and the activity
//     item id of each approval T3 shows among the thread's last 100 items.
//   fm-t3-mcp.mjs respond --thread <id> --request <request-id> --answers-file <file>
//     T3's pending-request respond with the JSON object in <file>, keyed by
//     question id. It cannot approve a permission request.
//   fm-t3-mcp.mjs watch --thread <id>... --timeout-ms <n> [--escalated <id>=<signature>]...
//     The T3 event wait for the watcher. It first reads every thread: one
//     whose pending requests changed from its --escalated signature reports
//     event:blocked with that signature (as requests computes it), its
//     question ids, and its approval count; a thread given --escalated with
//     nothing pending is listed in cleared, returning event:cleared instead
//     of waiting on active runs. Otherwise it waits on the exact
//     active run of every thread at once and reports event:run-ended for the
//     first that turns terminal, event:timeout when none does, or event:none
//     when no thread has an active run (the caller sleeps instead of
//     re-arming). When every wait failed rather than returned, the first
//     failure is the verb's error.
//   fm-t3-mcp.mjs archive --thread <id> [--timeout-ms <n>]
//     t3_thread_organize archive, then read back until the thread reports
//     archived:true and activeRunId:null (closed=true). A thread the verified
//     server no longer has is already closed (missing=true). A close the
//     read-back does not prove within the timeout exits 1 (close_unproven).
//   fm-t3-mcp.mjs thread-for-root --root <abs-path>
//     The one unarchived, worktree-less thread with an active run on the live
//     project rooted at <root>, across every t3_thread_list page; a fork
//     counts, a delegated subagent does not: exit 0 with threadId; exit 5
//     when there is none; exit 6 when there are several (threadIds names
//     them).
//
//   fm-t3-mcp.mjs host-credential
//     Offline: whether the credential is this home's own sign-in to this
//     machine's T3 server. It refuses (exit 4) a token file that is a link
//     rather than a regular file (credential_linked: a link names another
//     home's sign-in), any credential refusal, and an origin that is not a
//     loopback origin (credential_not_local: the server is another machine's).
//     Prints the origin, the credential's expiry (expiresAt), and its days
//     left (daysLeft). A remote second mate's host-local control plane and
//     bin/fm-remote-doctor.sh gate a t3code route on it, and
//     bin/fm-worker-host-home.sh reports a worker host's days left from it.
//
// Every verb accepts --token-file <path>. It defaults to
// $FM_T3CODE_TOKEN_FILE, else ${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/t3code-token,
// with FM_HOME defaulting to this repository.
//
// The capability gate (every verb but the offline host-credential, login
// included) runs tools/list and refuses unless all of REQUIRED_TOOLS and
// t3_environment_read are present and each TOOL_FAMILIES capability is met by
// its current or earlier tools, then reads t3_environment_read and refuses
// unless its environmentId equals the one recorded at sign-in, so a different
// T3 on the same origin is never driven with this credential. It also records
// whether t3_thread_launch's input schema lists an `environment` property, the
// only sign a T3 build carries a per-thread environment to the agent it
// launches, whether the server lists the optional SESSION_STOP_TOOL, and
// whether t3_thread_update's input schema lists `keepAlive`, the only sign a
// T3 build offers the keep-alive pin.
//
// FM_T3CODE_ARCHIVE_TIMEOUT_MS, a positive integer, replaces the 15000 ms bound
// on the read-back that proves an archive (launch's cleanup archive, and
// archive's default --timeout-ms).
//
// Exit: 0 success; 1 transport or unexpected failure, including a JSON-RPC
// server error or any non-2xx HTTP answer, neither of which proves the request
// was not applied; 2 invalid use; 3 a typed T3 failure (a tool error, or a
// JSON-RPC error in a 2xx reply refusing the request itself: parse error,
// invalid request, unknown method, or invalid params; error.code carries T3's
// code, and a tool error without one reads as T3's catch-all
// orchestration_error); 4 a local refusal
// (no credential, expired credential, revoked credential, environment
// mismatch, capability gate, a launch binding mismatch whose thread read
// back archived, or a keep-alive the server or thread refuses as the verb
// says); 5 and 6 as thread-for-root says; 7 a
// mutation whose request went out but whose outcome is unproven (send,
// session-stop); 8 a launch
// that failed before t3_thread_launch was requested (launch). A failure prints {"ok":false,"error":{...}} on stdout and one line on stderr.
// A credential within EXPIRY_WARN_DAYS of expiry adds a stderr warning on
// every verb and a `credentialWarning` field on status.

import { createHash, randomBytes } from "node:crypto";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const PROTOCOL = "2025-06-18";
export const REQUIRED_TOOLS = [
  "t3_thread_launch",
  "t3_thread_send",
  "t3_thread_read",
  "t3_thread_wait",
  "t3_thread_interrupt",
  "t3_thread_organize",
  "t3_thread_list",
  "t3_project_list",
  "t3_project_create",
  "orchestrator_capabilities",
];
// T3 0.1.3 merged two tool families. Each capability below is met by one
// complete family, tried in `prefer` order, so one helper drives T3 before
// and after the merge. The gate records the family it found on the session,
// and the call sites go through threadConfiguration and pendingRequest.
//   configuration: earlier T3 reads a thread's binding with
//     t3_thread_configuration and also lists t3_thread_configure, which there
//     requires modelSelection and only writes, so the dedicated read wins
//     whenever T3 lists it. From 0.1.3, t3_thread_configure called with only
//     threadId is the read. Only the configure verb sends modelSelection, and
//     both generations accept that write.
//   pendingRequests: t3_pending_request with action list|read|respond;
//     earlier T3 served t3_pending_request_list|read|respond.
export const TOOL_FAMILIES = {
  configuration: { prefer: ["earlier", "current"], current: ["t3_thread_configure"], earlier: ["t3_thread_configuration"] },
  pendingRequests: {
    prefer: ["current", "earlier"],
    current: ["t3_pending_request"],
    earlier: ["t3_pending_request_list", "t3_pending_request_read", "t3_pending_request_respond"],
  },
};
const ENVIRONMENT_TOOL = "t3_environment_read";
// Optional: a T3 build that stops a thread's agent session (the captain's
// fork) lists it; upstream T3 does not, and every other verb still works.
const SESSION_STOP_TOOL = "t3_thread_session";
// Optional as well: upstream T3 lists t3_thread_update for titles only, and a
// build with the keep-alive pin adds `keepAlive` to its input schema.
const UPDATE_TOOL = "t3_thread_update";
const EXPIRY_WARN_DAYS = 5;
const DAY_MS = 86_400_000;
const REQUEST_TIMEOUT_MS = 30_000;
const ARCHIVE_TIMEOUT_MS = /^[1-9][0-9]*$/.test(process.env.FM_T3CODE_ARCHIVE_TIMEOUT_MS ?? "") ? Number(process.env.FM_T3CODE_ARCHIVE_TIMEOUT_MS) : 15_000;
const SESSION_CLOSE_TIMEOUT_MS = 2_000;
// Node's fetch drops a reply that takes longer than 300 s, so one
// t3_thread_wait, plus its 15 s grace, stays under that and a longer wait
// re-arms until its own deadline.
const WAIT_SLICE_MS = 240_000;
// JSON-RPC errors that refuse the request itself: parse error, invalid
// request, unknown method, invalid params.
const REFUSED_REQUEST_CODES = new Set([-32700, -32600, -32601, -32602]);
// T3's catch-all tool failure, which can follow a committed mutation, so it
// never proves a send or launch was not applied. A tool error without a code
// of its own is read as this one.
const UNPROVEN_TOOL_ERROR = "orchestration_error";
const CAPTURE_LINES_MAX = 500;
// A provider usage limit, as Claude Code reports it when a seat's window is
// spent: the turn ends with a short notice such as "You've hit your session
// limit · resets 3:10pm (America/New_York)" or "Claude AI usage limit
// reached|<epoch>" (docs/verification/runtime-backends.md). The notice must
// open the final assistant message and that message must be short, so a
// worker that merely discusses limits never reads as limited.
const USAGE_LIMIT_NOTICE = /^(?:claude ai usage limit reached|you(?:'|’)ve (?:hit|reached) your (?:[\w-]+ )?(?:usage )?limit|\d+-hour limit reached|usage limit reached)/i;
const USAGE_LIMIT_NOTICE_MAX = 300;
// A run's own error text names the limit less uniformly, so any usage-limit
// phrase there counts.
const USAGE_LIMIT_ERROR = /usage limit|hit your (?:[\w-]+ )?limit|limit reached|rate_limit_error|out of (?:extra )?usage/i;
const LIMIT_TAIL_ITEMS = 10;
// The activity item T3 keeps for each permission approval, and the status it
// holds until the approval is answered (docs/verification/runtime-backends.md).
const APPROVAL_ITEM = "approval_request";
const APPROVAL_WAITING = "waiting";
// The pairing code must cover every scope T3 grants a full-access mcp-client:
// T3 0.1.0 adds settings:write and source-control:write to the read and
// operate scopes of the 0.0.46 nightlies, and refuses a code that lacks one.
const SCOPES = ["orchestration:read", "orchestration:operate", "settings:write", "source-control:write"];
const ACCESS_CEILINGS = ["full-access"];
const TERMINAL_RUN = new Set(["completed", "failed", "cancelled", "interrupted", "rolled_back"]);
const ACTIVE_STATUSES = ["preparing", "queued", "starting", "running", "waiting"];
const READ_LIMIT_MAX = 100;
// The transcript verb: characters read per message (T3's own hand-off
// recovery hint reads 4000).
const TRANSCRIPT_ITEM_CHARS = 4000;
const TRANSCRIPT_ROLES = { user_message: "user", assistant_message: "assistant", proposed_plan: "assistant" };
// Each Firstmate harness runs on one T3 driver, whose reasoning option id is
// part of that driver's protocol; the values come from T3's catalog. Claude
// and Codex read the task environment from per-directory files in the
// thread's cwd; Pi and Antigravity have no such file, so their harnesses need
// the launch's per-thread environment. The agy CLI names a model and its
// thinking level as one id (gemini-4-neon-high) where T3's Antigravity
// catalog lists the model (gemini-4-neon) with a reasoning option, so agy
// accepts that suffix form too (effortSuffix). That option's id is read from
// each model's catalog (effortOptions): current T3 names it thought_level and
// marks it role "reasoning"; older catalogs named it thinking_level.
const DRIVERS = {
  claude: { driverKind: "claudeAgent", effortOption: "effort" },
  codex: { driverKind: "codex", effortOption: "reasoningEffort" },
  pi: { driverKind: "pi", effortOption: "thinking", launchEnvironment: true },
  agy: { driverKind: "antigravity", effortOptions: ["thought_level", "thinking_level"], launchEnvironment: true, effortSuffix: true, omitUnsupportedEffort: true },
};
// T3's per-thread environment limits (OrchestrationV2ThreadEnvironment).
const ENVIRONMENT_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ENVIRONMENT_MAX_NAMES = 64;
const ENVIRONMENT_MAX_NAME = 128;
const ENVIRONMENT_MAX_VALUE = 8192;
const REPEATABLE = new Set(["option", "thread", "escalated"]);
// Every MCP session this invocation opened, ended when the verb returns.
const SESSIONS = new Set();

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

class Refusal extends Error {
  constructor(code, message, exit = 4, extra = {}) {
    super(message);
    this.code = code;
    this.exit = exit;
    this.extra = extra;
  }
}

function usage(message) {
  throw new Refusal("usage", message ?? "invalid use; see the header of bin/fm-t3-mcp.mjs", 2);
}

// Every flag takes one value; a repeatable flag also collects every value in
// flags.all[key], while flags[key] keeps the last.
function parseFlags(argv) {
  const flags = { all: {} };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith("--")) usage(`unexpected argument '${arg}'`);
    const key = arg.slice(2);
    const value = argv[i + 1];
    if (value === undefined || value.startsWith("--")) usage(`--${key} needs a value`);
    i++;
    if (REPEATABLE.has(key)) (flags.all[key] ??= []).push(value);
    flags[key] = value;
  }
  return flags;
}

function need(flags, key) {
  const v = flags[key];
  if (v === undefined || v === "") usage(`--${key} is required`);
  return v;
}

function positiveInt(flags, key, fallback, max) {
  if (flags[key] === undefined) return fallback;
  const n = Number(flags[key]);
  if (!Number.isInteger(n) || n <= 0 || (max && n > max)) usage(`--${key} must be a positive integer${max ? ` up to ${max}` : ""}`);
  return n;
}

export function tokenFile(flags, env = process.env) {
  if (flags["token-file"]) return flags["token-file"];
  if (env.FM_T3CODE_TOKEN_FILE) return env.FM_T3CODE_TOKEN_FILE;
  const home = env.FM_HOME || env.FM_ROOT_OVERRIDE || root;
  const config = env.FM_CONFIG_OVERRIDE || path.join(home, "config");
  return path.join(config, "t3code-token");
}

// The sign-in origin: --url, else $FM_T3CODE_ORIGIN, else the origin the
// local T3 server writes to its runtime file.
export function loginOrigin(flags, env = process.env) {
  if (flags.url) return normalizeOrigin(flags.url);
  if (env.FM_T3CODE_ORIGIN) return normalizeOrigin(env.FM_T3CODE_ORIGIN);
  const runtime = path.join(env.HOME || os.homedir(), ".t3", "userdata", "server-runtime.json");
  let origin = "";
  try {
    origin = JSON.parse(readFileSync(runtime, "utf8")).origin || "";
  } catch {
    origin = "";
  }
  if (!origin) usage(`no T3 origin: pass --url, set FM_T3CODE_ORIGIN, or start T3 Code so it writes ${runtime}`);
  return normalizeOrigin(origin);
}

function normalizeOrigin(raw) {
  let url;
  try {
    url = new URL(raw);
  } catch {
    usage(`--url '${raw}' is not a URL`);
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") usage("--url must be http or https");
  return url.origin;
}

// --- credential ---------------------------------------------------------

export function readCredential(file, now = Date.now()) {
  if (!existsSync(file)) {
    throw new Refusal("no_credential", `no T3 credential at ${file}; the captain signs in with: bin/fm-t3-mcp.mjs login --access full-access`);
  }
  const mode = statSync(file).mode & 0o777;
  if (mode & 0o077) {
    throw new Refusal("credential_permissions", `T3 credential ${file} is readable by others (mode ${mode.toString(8)}); chmod 600 it or sign in again`);
  }
  let cred;
  try {
    cred = JSON.parse(readFileSync(file, "utf8"));
  } catch (err) {
    throw new Refusal("credential_unreadable", `T3 credential ${file} is not valid JSON: ${err.message}`);
  }
  for (const key of ["origin", "access_token", "expires_at", "environment_id"]) {
    if (!cred[key]) throw new Refusal("credential_unreadable", `T3 credential ${file} lacks ${key}; sign in again`);
  }
  if (cred.expires_at <= now) {
    throw new Refusal("credential_expired", `T3 credential ${file} expired at ${new Date(cred.expires_at).toISOString()}; T3 issues no refresh token, so the captain signs in again`);
  }
  const daysLeft = (cred.expires_at - now) / DAY_MS;
  if (daysLeft <= EXPIRY_WARN_DAYS) {
    cred.warning = `T3 credential expires in ${daysLeft.toFixed(1)} days (${new Date(cred.expires_at).toISOString()}); the captain signs in again before then`;
    process.stderr.write(`warning: ${cred.warning}\n`);
  }
  return cred;
}

function writeCredential(file, record) {
  mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(record)}\n`, { mode: 0o600, flag: "wx" });
  chmodSync(tmp, 0o600);
  renameSync(tmp, file);
}

// --- MCP streamable HTTP ------------------------------------------------

async function httpJson(url, init) {
  const res = await fetch(url, { ...init, signal: AbortSignal.timeout(init.timeoutMs ?? REQUEST_TIMEOUT_MS) });
  const text = await res.text();
  let body = null;
  try {
    body = text ? JSON.parse(text) : null;
  } catch {
    body = null;
  }
  return { res, body, text };
}

async function postJson(url, payload) {
  const { res, body } = await httpJson(url, {
    method: "POST",
    headers: { "content-type": "application/json", accept: "application/json" },
    body: JSON.stringify(payload),
  });
  if (!res.ok || body === null) {
    const detail = body?.error_description || body?.error || body?.message || `HTTP ${res.status}`;
    throw new Refusal("oauth_failed", `${new URL(url).pathname} failed: ${detail}`, 3);
  }
  return body;
}

export class McpSession {
  constructor(origin, token, timeoutMs = REQUEST_TIMEOUT_MS) {
    this.origin = origin;
    this.token = token;
    this.sid = null;
    this.nextId = 1;
    this.timeoutMs = timeoutMs;
    this.server = null;
    SESSIONS.add(this);
  }

  async rpc(method, params, { notify = false, timeoutMs, signal } = {}) {
    const body = notify ? { jsonrpc: "2.0", method, params } : { jsonrpc: "2.0", id: this.nextId++, method, params };
    const headers = {
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      authorization: `Bearer ${this.token}`,
      "mcp-protocol-version": PROTOCOL,
    };
    if (this.sid) headers["mcp-session-id"] = this.sid;
    let res;
    try {
      res = await fetch(`${this.origin}/mcp`, {
        method: "POST",
        headers,
        body: JSON.stringify(body),
        signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(timeoutMs ?? this.timeoutMs)]) : AbortSignal.timeout(timeoutMs ?? this.timeoutMs),
      });
    } catch (err) {
      throw new Refusal("transport", `T3 at ${this.origin} is unreachable: ${err.cause?.code || err.name}: ${err.message}`, 1);
    }
    this.sid = res.headers.get("mcp-session-id") ?? this.sid;
    const text = await res.text();
    if (res.status === 401 || res.status === 403) {
      throw new Refusal("unauthorized", `T3 at ${this.origin} rejected the credential (HTTP ${res.status}); it was revoked or belongs to another server, so the captain signs in again`, 4);
    }
    if (!res.ok && res.status !== 202) {
      throw new Refusal("transport", `T3 /mcp answered HTTP ${res.status}`, 1);
    }
    if (notify) return null;
    if (res.status === 202 || text.length === 0) throw new Refusal("transport", `T3 /mcp returned no reply to ${method}`, 1);
    let msg = null;
    if ((res.headers.get("content-type") ?? "").includes("text/event-stream")) {
      for (const line of text.split("\n")) {
        if (!line.startsWith("data:")) continue;
        let m;
        try {
          m = JSON.parse(line.slice(5));
        } catch {
          continue;
        }
        if (m.id === body.id) msg = m;
      }
    } else {
      try {
        msg = JSON.parse(text);
      } catch {
        throw new Refusal("transport", "T3 /mcp returned a body that is not JSON", 1);
      }
      if (msg?.id !== body.id) msg = null;
    }
    if (!msg || !("result" in msg || msg.error)) throw new Refusal("transport", `T3 /mcp returned no reply to ${method}`, 1);
    if (msg.error) {
      throw new Refusal(String(msg.error.code ?? "rpc_error"), `T3 ${method} failed: ${msg.error.message ?? "unknown error"}`, REFUSED_REQUEST_CODES.has(msg.error.code) ? 3 : 1);
    }
    return msg.result;
  }

  // Best effort: a session T3 opened is ended rather than left to its expiry.
  async close() {
    if (!this.sid) return;
    try {
      await fetch(`${this.origin}/mcp`, {
        method: "DELETE",
        headers: { authorization: `Bearer ${this.token}`, "mcp-protocol-version": PROTOCOL, "mcp-session-id": this.sid },
        signal: AbortSignal.timeout(SESSION_CLOSE_TIMEOUT_MS),
      });
    } catch {
      // The server ends an abandoned session on its own.
    }
  }

  async open() {
    this.server = await this.rpc("initialize", {
      protocolVersion: PROTOCOL,
      capabilities: {},
      clientInfo: { name: "firstmate", version: "1" },
    });
    await this.rpc("notifications/initialized", undefined, { notify: true });
    return this.server;
  }

  // tools/call; a result flagged isError is a typed T3 failure (exit 3).
  async call(name, args, opts) {
    const result = await this.rpc("tools/call", { name, arguments: args ?? {} }, opts);
    const data = result?.structuredContent ?? parseContentJson(result?.content);
    if (result?.isError) {
      const err = toolError(data, result?.content);
      throw new Refusal(err.code, `T3 ${name} failed: ${err.message}`, 3, { tool: name });
    }
    return data;
  }
}

function parseContentJson(content) {
  if (!Array.isArray(content)) return null;
  for (const item of content) {
    if (item?.type !== "text") continue;
    try {
      return JSON.parse(item.text);
    } catch {
      return { text: item.text };
    }
  }
  return null;
}

function toolError(data, content) {
  const e = data?.error ?? data ?? {};
  const text = Array.isArray(content) ? content.filter((c) => c?.type === "text").map((c) => c.text).join(" ") : "";
  return {
    code: typeof e.code === "string" && e.code ? e.code : UNPROVEN_TOOL_ERROR,
    message: String(e.message ?? e.detail ?? (text || "unknown error")),
  };
}

// Whether a tool's input schema lists <property>, following one top-level
// $ref into its definitions.
function schemaHasProperty(schema, property) {
  let s = schema ?? {};
  const ref = typeof s.$ref === "string" ? /^#\/(\$defs|definitions)\/(.+)$/.exec(s.$ref) : null;
  if (ref) s = s[ref[1]]?.[ref[2]] ?? {};
  return Boolean(s.properties && Object.hasOwn(s.properties, property));
}

// The capability gate: required tools present, environment id unchanged.
export async function gate(session, cred) {
  const server = await session.open();
  const listed = await session.rpc("tools/list", {});
  const names = new Set((listed?.tools ?? []).map((t) => t.name));
  const launchTool = (listed?.tools ?? []).find((t) => t.name === "t3_thread_launch");
  const launchEnvironment = schemaHasProperty(launchTool?.inputSchema, "environment");
  const keepAlive = schemaHasProperty((listed?.tools ?? []).find((t) => t.name === UPDATE_TOOL)?.inputSchema, "keepAlive");
  const version = server?.serverInfo?.version ?? null;
  const missing = REQUIRED_TOOLS.filter((t) => !names.has(t));
  const families = {};
  for (const [capability, family] of Object.entries(TOOL_FAMILIES)) {
    const found = family.prefer.find((generation) => family[generation].every((t) => names.has(t)));
    if (found) families[capability] = found;
    else missing.push(`${family.current.join(", ")} (or ${family.earlier.join(", ")})`);
  }
  if (missing.length) {
    throw new Refusal(
      "capability_gate",
      `T3 ${version ?? "(unknown version)"} at ${session.origin} lacks ${missing.join(", ")}; backend=t3code needs a T3 with the Orchestrator V2 thread tools (docs/t3code-backend.md)`,
      4,
      { serverVersion: version, missing },
    );
  }
  if (!names.has(ENVIRONMENT_TOOL)) {
    throw new Refusal("capability_gate", `T3 ${version} lacks ${ENVIRONMENT_TOOL}, so its identity cannot be verified`, 4, { serverVersion: version });
  }
  const envRead = await session.call(ENVIRONMENT_TOOL, {});
  const environmentId = envRead?.environmentId ?? envRead?.environment?.environmentId ?? null;
  if (!environmentId) throw new Refusal("capability_gate", `${ENVIRONMENT_TOOL} returned no environmentId`, 4);
  if (cred && cred.environment_id !== environmentId) {
    throw new Refusal(
      "environment_mismatch",
      `T3 at ${session.origin} is environment ${environmentId}, not the ${cred.environment_id} this credential was issued by; refusing to drive a different server`,
      4,
      { environmentId, expected: cred.environment_id },
    );
  }
  const sessionStop = names.has(SESSION_STOP_TOOL);
  session.toolFamilies = families;
  session.launchEnvironment = launchEnvironment;
  session.sessionStop = sessionStop;
  session.keepAlive = keepAlive;
  return { serverVersion: version, environmentId, serverVersionReported: envRead?.serverVersion ?? null, tools: [...names].sort(), toolFamilies: families, launchEnvironment, sessionStop, keepAlive };
}

// A harness that needs the per-thread environment refuses on a T3 whose
// t3_thread_launch does not offer one, before anything is launched.
function requireLaunchEnvironment(session, g, what, outcome = "") {
  if (session.launchEnvironment) return;
  throw new Refusal(
    "environment_unsupported",
    `T3 ${g.serverVersion ?? "(unknown version)"} at ${session.origin} does not offer a per-thread environment on t3_thread_launch, which ${what} needs for its task id, steering inbox, temp directory, and Git hook entry; run a T3 build whose t3_thread_launch takes \`environment\` (docs/t3code-backend.md#pi-workers)${outcome}`,
    4,
    { serverVersion: g.serverVersion },
  );
}

// A thread's recorded binding (modelSelection, runtimeMode), read through the
// configuration family the gate found.
function threadConfiguration(session, threadId) {
  if (session.toolFamilies?.configuration === "earlier") return session.call("t3_thread_configuration", { threadId });
  return session.call("t3_thread_configure", { threadId });
}

// One pending-request action (list, read, or respond), through the family
// the gate found.
function pendingRequest(session, action, args) {
  if (session.toolFamilies?.pendingRequests === "earlier") return session.call(`t3_pending_request_${action}`, args);
  return session.call("t3_pending_request", { action, ...args });
}

async function verifiedSession(flags) {
  const cred = readCredential(tokenFile(flags));
  const session = new McpSession(cred.origin, cred.access_token);
  const g = await gate(session, cred);
  return { cred, session, gate: g };
}

function isNotFound(err) {
  return err instanceof Refusal && err.exit === 3 && /not[_ ]found/i.test(err.code);
}

// T3 product telemetry is on unless the server process runs with
// T3CODE_TELEMETRY_ENABLED false (apps/server's AnalyticsService config).
// Only a loopback server's own process environment can show that, read from
// the listening process on this machine; anything else reads `unknown`.
export function isLoopbackOrigin(origin) {
  try {
    return ["127.0.0.1", "localhost", "[::1]"].includes(new URL(origin).hostname);
  } catch {
    return false;
  }
}

export function telemetryState(origin, probe = probeListenerEnv) {
  if (!isLoopbackOrigin(origin)) return "unknown";
  const url = new URL(origin);
  const env = probe(url.port || (url.protocol === "https:" ? "443" : "80"));
  if (env === null) return "unknown";
  const m = env.match(/(?:^|\s|\0)T3CODE_TELEMETRY_ENABLED=([^\s\0]*)/);
  if (!m) return "on";
  return /^(false|0|no|off)$/i.test(m[1]) ? "off" : "on";
}

function probeListenerEnv(port) {
  try {
    const pids = execFileSync("lsof", ["-nP", `-iTCP:${port}`, "-sTCP:LISTEN", "-t"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] })
      .split("\n")
      .filter(Boolean);
    if (pids.length !== 1) return null;
    if (process.platform === "linux") return readFileSync(`/proc/${pids[0]}/environ`, "utf8");
    return execFileSync("ps", ["eww", "-o", "command=", "-p", pids[0]], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    return null;
  }
}

// --- verbs ----------------------------------------------------------------

async function login(flags) {
  const access = need(flags, "access");
  if (!ACCESS_CEILINGS.includes(access)) {
    usage(`--access ${access} is not supported: Firstmate workers write their status outside the worktree, which only the full-access ceiling allows (docs/t3code-backend.md)`);
  }
  const origin = loginOrigin(flags);
  const file = tokenFile(flags);
  const t3 = flags.t3 || "t3";
  const label = flags.label || "firstmate";
  const redirect = "http://127.0.0.1:1/fm-t3-callback"; // never contacted: the decision API returns the redirect
  const reg = await postJson(`${origin}/oauth/mcp/register`, { client_name: label, redirect_uris: [redirect] });
  const verifier = randomBytes(48).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const state = randomBytes(12).toString("base64url");
  const resource = `${origin}/mcp`;
  const authorization = {
    response_type: "code",
    client_id: reg.client_id,
    redirect_uri: redirect,
    code_challenge: challenge,
    code_challenge_method: "S256",
    state,
    resource,
  };
  const pairingArgs = ["auth", "pairing", "create"];
  if (flags["base-dir"]) pairingArgs.push("--base-dir", flags["base-dir"]);
  for (const scope of SCOPES) pairingArgs.push("--scope", scope);
  pairingArgs.push("--ttl", "2m", "--label", `${label}-mcp-approval`, "--json");
  let pairing;
  try {
    pairing = JSON.parse(execFileSync(t3, pairingArgs, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }));
  } catch (err) {
    throw new Refusal("pairing_failed", `could not mint a pairing code with '${t3} auth pairing create': ${err.status !== undefined ? `exit ${err.status}` : err.message}`, 1);
  }
  if (!pairing?.credential) throw new Refusal("pairing_failed", "t3 auth pairing create returned no credential", 1);
  const decision = await postJson(`${origin}/oauth/mcp/decision`, {
    authorization,
    decision: { _tag: "pairing-code", access, code: pairing.credential },
  });
  const back = new URL(decision.redirectTo);
  if (back.searchParams.get("state") !== state) throw new Refusal("oauth_failed", "OAuth state mismatch on the decision redirect", 3);
  const code = back.searchParams.get("code");
  if (!code) throw new Refusal("oauth_failed", `the decision returned no code (${back.searchParams.get("error") ?? "no error given"})`, 3);
  const { res, body: tok } = await httpJson(`${origin}/oauth/mcp/token`, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: redirect, client_id: reg.client_id, code_verifier: verifier, resource }),
  });
  if (!res.ok || !tok?.access_token) throw new Refusal("oauth_failed", `token exchange failed: ${tok?.error_description ?? tok?.error ?? `HTTP ${res.status}`}`, 3);
  const issuedAt = Date.now();
  const session = new McpSession(origin, tok.access_token);
  const g = await gate(session, null);
  const record = {
    version: 1,
    origin,
    access_token: tok.access_token,
    issued_at: issuedAt,
    expires_at: issuedAt + Number(tok.expires_in) * 1000,
    scope: tok.scope,
    access,
    label,
    client_id: reg.client_id,
    environment_id: g.environmentId,
    server_version: g.serverVersion,
  };
  writeCredential(file, record);
  return {
    ok: true,
    tokenFile: file,
    origin,
    access,
    scope: tok.scope,
    expiresAt: new Date(record.expires_at).toISOString(),
    environmentId: g.environmentId,
    serverVersion: g.serverVersion,
  };
}

async function status(flags) {
  const { cred, gate: g } = await verifiedSession(flags);
  const telemetry = telemetryState(cred.origin);
  if (telemetry !== "off") {
    process.stderr.write(`warning: T3 telemetry at ${cred.origin} is ${telemetry === "on" ? "on" : "not confirmed off"}; run the server that hosts Firstmate workers with T3CODE_TELEMETRY_ENABLED=false (docs/t3code-backend.md)\n`);
  }
  return {
    ok: true,
    origin: cred.origin,
    access: cred.access,
    expiresAt: new Date(cred.expires_at).toISOString(),
    daysLeft: Number(((cred.expires_at - Date.now()) / DAY_MS).toFixed(1)),
    environmentId: g.environmentId,
    serverVersion: g.serverVersion,
    recordedServerVersion: cred.server_version ?? null,
    launchEnvironment: g.launchEnvironment,
    sessionStop: g.sessionStop,
    keepAlive: g.keepAlive,
    telemetry,
    ...(cred.warning ? { credentialWarning: cred.warning } : {}),
  };
}

async function hostCredential(flags) {
  const file = tokenFile(flags);
  let linked = false;
  try {
    linked = lstatSync(file).isSymbolicLink();
  } catch {
    linked = false;
  }
  if (linked) {
    throw new Refusal("credential_linked", `T3 credential ${file} is a link to another home's sign-in; this home needs its own: remove the link, then sign in on this machine with: bin/fm-t3-mcp.mjs login --access full-access --token-file ${file}`);
  }
  const cred = readCredential(file);
  if (!isLoopbackOrigin(cred.origin)) {
    throw new Refusal("credential_not_local", `T3 credential ${file} names ${cred.origin}, which is not this machine's own T3 server; sign in on this machine against its loopback origin with: bin/fm-t3-mcp.mjs login --access full-access --token-file ${file}`);
  }
  return {
    ok: true,
    origin: cred.origin,
    expiresAt: new Date(cred.expires_at).toISOString(),
    daysLeft: Number(((cred.expires_at - Date.now()) / DAY_MS).toFixed(1)),
  };
}

// state: whether the thread exists, and its archive and run state. A thread
// the verified server does not have reads exists:false rather than failing.
async function state(flags) {
  const threadId = need(flags, "thread");
  const { session } = await verifiedSession(flags);
  let out;
  try {
    out = await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 });
  } catch (err) {
    if (isNotFound(err)) return { ok: true, threadId, exists: false };
    throw err;
  }
  const t = threadOf(out);
  const run = (out?.recentRuns ?? [])[0] ?? {};
  return {
    ok: true,
    threadId,
    exists: true,
    archived: t.archived === true || Boolean(t.archivedAt),
    status: t.status ?? null,
    activeRunId: t.activeRunId ?? null,
    pendingRequestCount: t.pendingRequestCount ?? 0,
    worktreePath: t.worktreePath ?? null,
    turnAt: run.completedAt ?? run.startedAt ?? run.requestedAt ?? null,
  };
}

function realOrRaw(p) {
  try {
    return realpathSync(p);
  } catch {
    return p;
  }
}

// Every live project, across t3_project_list pages.
async function liveProjects(session) {
  const projects = [];
  let cursor;
  for (let page = 0; page < 100; page++) {
    const listed = await session.call("t3_project_list", { limit: 100, ...(cursor !== undefined ? { cursor } : {}) });
    projects.push(...(listed?.projects ?? []));
    if (listed?.nextCursor === null || listed?.nextCursor === undefined) break;
    cursor = listed.nextCursor;
  }
  return projects.filter((p) => !p.deletedAt);
}

async function projectForRoot(session, rootPath) {
  const want = realOrRaw(rootPath);
  return (await liveProjects(session)).find((p) => realOrRaw(p.workspaceRoot ?? "") === want) ?? null;
}

async function projectEnsure(flags) {
  const rootPath = need(flags, "root");
  if (!path.isAbsolute(rootPath)) usage("--root must be an absolute path");
  const { session, gate: g } = await verifiedSession(flags);
  if (flags["require-launch-env"]) {
    const h = String(flags["require-launch-env"]);
    requireLaunchEnvironment(session, g, `${/^[aeiou]/.test(h) ? "an" : "a"} ${h} thread`);
  }
  const found = await projectForRoot(session, rootPath);
  if (found) return { ok: true, projectId: found.id, created: false };
  let made;
  try {
    made = await session.call("t3_project_create", { title: flags.title || path.basename(rootPath), workspaceRoot: realOrRaw(rootPath) });
  } catch (err) {
    const registered = await projectForRoot(session, rootPath);
    if (registered) return { ok: true, projectId: registered.id, created: false };
    throw err;
  }
  const projectId = made?.id ?? made?.projectId ?? made?.project?.id;
  if (!projectId) throw new Refusal("project_unconfirmed", "t3_project_create returned no project id", 1);
  return { ok: true, projectId, created: true };
}

async function projectRead(flags) {
  const projectId = need(flags, "project");
  const { session } = await verifiedSession(flags);
  const project = (await liveProjects(session)).find((p) => p.id === projectId);
  if (!project) throw new Refusal("project_not_found", `T3 lists no live project ${projectId}`, 3);
  return { ok: true, project };
}

function readMessage(flags) {
  const file = need(flags, "message-file");
  const text = readFileSync(file, "utf8");
  if (!text.trim()) usage(`--message-file ${file} is empty`);
  return text;
}

function modelSelection(flags) {
  let sel;
  try {
    sel = JSON.parse(need(flags, "model-selection"));
  } catch {
    usage("--model-selection must be JSON");
  }
  if (!sel || typeof sel.instanceId !== "string" || !sel.instanceId || typeof sel.model !== "string" || !sel.model) {
    usage("--model-selection needs a string instanceId and model");
  }
  return sel;
}

// The launch's per-thread environment, held to T3's own limits so a value it
// would refuse never reaches t3_thread_launch.
function launchEnvironment(flags) {
  if (flags.environment === undefined) return undefined;
  let env;
  try {
    env = JSON.parse(flags.environment);
  } catch {
    usage("--environment must be JSON");
  }
  if (!env || typeof env !== "object" || Array.isArray(env)) usage("--environment must be a JSON object");
  const names = Object.keys(env);
  if (names.length > ENVIRONMENT_MAX_NAMES) usage(`--environment sets ${names.length} variables; T3 takes at most ${ENVIRONMENT_MAX_NAMES}`);
  for (const name of names) {
    if (!ENVIRONMENT_NAME.test(name) || name.length > ENVIRONMENT_MAX_NAME) usage(`--environment name '${name}' is not a variable name T3 accepts`);
    if (typeof env[name] !== "string") usage(`--environment ${name} must be a string`);
    if (env[name].length > ENVIRONMENT_MAX_VALUE) usage(`--environment ${name} is ${env[name].length} characters; T3 takes at most ${ENVIRONMENT_MAX_VALUE}`);
  }
  return env;
}

// An option selection is valid when the model's catalog describes its id and
// lists its value. Current catalogs list the allowed values as a plain
// `values` array (a boolean option lists `[false, true]`); older catalogs
// list them as `options: [{id}]` and type a boolean option as "boolean".
function optionProblem(model, option) {
  const descriptor = (model.options ?? []).find((d) => d.id === option.id);
  if (!descriptor) return `option '${option.id}' is not one model ${model.id} offers`;
  if (descriptor.type === "boolean") return typeof option.value === "boolean" ? null : `option '${option.id}' takes true or false`;
  const values = Array.isArray(descriptor.values) ? descriptor.values : (descriptor.options ?? []).map((c) => c.id);
  return values.includes(option.value) ? null : `option '${option.id}' value '${option.value}' is not one of ${values.join(", ")} for model ${model.id}`;
}

// The option id a model's catalog uses for the driver's reasoning effort: a
// driver with one fixed id uses it; one with several candidate ids takes the
// descriptor T3 marks role "reasoning", else the first candidate the model
// offers, else its first candidate (which then names the refusal).
function effortOptionId(model, driver) {
  if (!driver.effortOptions) return driver.effortOption;
  const opts = model?.options ?? [];
  const d = opts.find((o) => o.role === "reasoning") ?? opts.find((o) => driver.effortOptions.includes(o.id));
  return d ? d.id : driver.effortOptions[0];
}

// effortSuffixModel: the catalog model and level an id like
// gemini-4-neon-high names, when it is a listed model id followed by `-` and
// one of the values that model lists for its reasoning option; the longest
// listed id wins, so a model whose own id ends in a level word is never split
// short.
function effortSuffixModel(models, id, driver) {
  let best = null;
  for (const m of models) {
    if (!id.startsWith(`${m.id}-`)) continue;
    const level = id.slice(m.id.length + 1);
    if (optionProblem(m, { id: effortOptionId(m, driver), value: level })) continue;
    if (!best || m.id.length > best.model.id.length) best = { model: m, level };
  }
  return best;
}

async function resolveModelSelection(session, caps, { harness, instanceId, wantModel, effort, projectId = null, pool = [], omitUnsupportedEffort = false }) {
  const driver = DRIVERS[harness];
  if (!driver) throw new Refusal("harness_unsupported", `backend=t3code supports only the claude, codex, pi, and agy harnesses, not '${harness}'`);
  const provider = (caps?.providers ?? []).find((p) => p.providerInstanceId === instanceId);
  if (!provider) throw new Refusal("instance_unknown", `T3 has no provider instance '${instanceId}' (config/t3code-instances maps the ${harness} harness to it)`);
  if (provider.driverKind !== driver.driverKind) {
    throw new Refusal("driver_mismatch", `T3 instance '${instanceId}' runs the ${provider.driverKind} driver, not ${driver.driverKind}, so it cannot host the ${harness} harness; fix config/t3code-instances`);
  }
  if ((provider.constraints ?? []).length) throw new Refusal("instance_unavailable", `T3 instance '${instanceId}' cannot run threads: ${provider.constraints.join(" ")}`);
  let base = { instanceId, model: wantModel };
  if (wantModel === "default") {
    if (!projectId) usage("missing required --project");
    const project = (await liveProjects(session)).find((p) => p.id === projectId);
    if (!project) throw new Refusal("project_not_found", `T3 lists no live project ${projectId}`);
    const def = project.defaultModelSelection;
    if (!def) throw new Refusal("no_default_model", `T3 project ${projectId} has no default model; pass --model with a slug from the T3 model catalog`);
    if (def.instanceId !== instanceId && !pool.includes(def.instanceId)) {
      throw new Refusal("default_instance_mismatch", `T3 project ${projectId} defaults to instance ${def.instanceId}, but config/t3code-instances selects ${instanceId}; pass --model explicitly`);
    }
    base = { instanceId, model: def.model, ...(def.options !== undefined ? { options: def.options } : {}) };
  }
  let model = (provider.models ?? []).find((m) => m.id === base.model);
  if (!model && driver.effortSuffix && wantModel !== "default") {
    const split = effortSuffixModel(provider.models ?? [], wantModel, driver);
    if (split) {
      if (effort !== "default" && effort !== split.level) {
        throw new Refusal("effort_conflict", `model '${wantModel}' names thinking level '${split.level}' but --effort is '${effort}'; pass --model ${split.model.id} with --effort, or drop one of them`);
      }
      model = split.model;
      base = { ...base, model: model.id };
      effort = split.level;
    } else if (omitUnsupportedEffort && driver.omitUnsupportedEffort) {
      // A catalog that offers the model no thinking_level at all cannot split
      // the suffix above; the listed family still resolves, and the level then
      // takes the record-and-omit path below.
      const m = /^(.+)-(low|medium|high|xhigh|max)$/.exec(wantModel);
      const family = m && (provider.models ?? []).find((x) => x.id === m[1]);
      if (family && !(family.options ?? []).some((d) => d.id === effortOptionId(family, driver))) {
        if (effort !== "default" && effort !== m[2]) {
          throw new Refusal("effort_conflict", `model '${wantModel}' names thinking level '${m[2]}' but --effort is '${effort}'; pass --model ${family.id} with --effort, or drop one of them`);
        }
        model = family;
        base = { ...base, model: model.id };
        effort = m[2];
      }
    }
  }
  if (!model) throw new Refusal("model_unknown", `T3 instance '${instanceId}' does not list model '${base.model}'; pass --model with a slug from its catalog`);
  let options = base.options;
  let effortOmitted = null;
  if (effort !== "default") {
    const chosen = { id: effortOptionId(model, driver), value: effort };
    const problem = optionProblem(model, chosen);
    if (problem && omitUnsupportedEffort && driver.omitUnsupportedEffort) {
      effortOmitted = { effort, reason: problem };
      effort = "default";
    } else if (problem) {
      throw new Refusal("effort_unsupported", `backend=t3code cannot pass effort '${effort}' to harness '${harness}': ${problem}`);
    }
  }
  if (effort !== "default") {
    const chosen = { id: effortOptionId(model, driver), value: effort };
    const kept = options ?? [];
    options = kept.some((o) => o.id === chosen.id) ? kept.map((o) => (o.id === chosen.id ? chosen : o)) : [...kept, chosen];
  }
  for (const option of options ?? []) {
    const problem = optionProblem(model, option);
    if (problem) throw new Refusal("option_unsupported", `the selection for harness '${harness}' is not valid in T3's catalog: ${problem}`);
  }
  return { driverKind: provider.driverKind, selection: { instanceId, model: base.model, ...(options !== undefined ? { options } : {}) }, ...(effortOmitted ? { effortOmitted } : {}) };
}

async function resolveSelection(flags) {
  const harness = need(flags, "harness");
  const driver = DRIVERS[harness];
  if (!driver) throw new Refusal("harness_unsupported", `backend=t3code supports only the claude, codex, pi, and agy harnesses, not '${harness}'`);
  const instanceId = need(flags, "instance");
  const wantModel = need(flags, "model");
  const effort = need(flags, "effort");
  const { session, gate: g } = await verifiedSession(flags);
  if (driver.launchEnvironment) requireLaunchEnvironment(session, g, `${/^[aeiou]/.test(harness) ? "an" : "a"} ${harness} thread`);
  const caps = await session.call("orchestrator_capabilities", {});
  const projectId = wantModel === "default" ? need(flags, "project") : (flags.project ? String(flags.project) : null);
  const pool = flags.pool ? String(flags.pool).split(",").filter(Boolean) : [];
  const { driverKind, selection, effortOmitted } = await resolveModelSelection(session, caps, { harness, instanceId, wantModel, effort, projectId, pool, omitUnsupportedEffort: true });
  if (effortOmitted) process.stderr.write(`notice: T3's catalog cannot take effort '${effortOmitted.effort}' for harness '${harness}' (${effortOmitted.reason}); launching at the model's own reasoning level (effort stays recorded in task metadata)\n`);
  return { ok: true, driverKind, selection, ...(effortOmitted ? { effortOmitted } : {}) };
}

// What a launch must read back: the workspace, full access, and exactly the
// requested instance, model, and option values. T3 never returns a thread's
// environment values; where it reports their count, that count must match.
function bindingProblems(t, config, selection, worktree, environment) {
  const problems = [];
  if (worktree ? realOrRaw(t.worktreePath ?? "") !== realOrRaw(worktree) : (t.worktreePath ?? null) !== null) {
    problems.push(`worktreePath ${t.worktreePath ?? "none"}`);
  }
  if (t.runtimeMode !== "full-access" || config?.runtimeMode !== "full-access") problems.push(`runtimeMode ${config?.runtimeMode ?? t.runtimeMode ?? "none"}`);
  const bound = config?.modelSelection ?? {};
  if (t.providerInstanceId !== selection.instanceId || bound.instanceId !== selection.instanceId) problems.push(`provider ${bound.instanceId ?? t.providerInstanceId ?? "none"}`);
  if (bound.model !== selection.model) problems.push(`model ${bound.model ?? "none"}`);
  for (const option of selection.options ?? []) {
    const got = (bound.options ?? []).find((o) => o.id === option.id);
    if (got?.value !== option.value) problems.push(`option ${option.id}=${got ? got.value : "none"}`);
  }
  const sent = environment === undefined ? 0 : Object.keys(environment).length;
  if (t.environmentCount !== undefined && t.environmentCount !== sent) problems.push(`environmentCount ${t.environmentCount}`);
  return problems;
}

async function launch(flags) {
  const worktree = flags.worktree;
  if (worktree !== undefined && !path.isAbsolute(worktree)) usage("--worktree must be an absolute path");
  const selection = modelSelection(flags);
  const environment = launchEnvironment(flags);
  const message = flags["message-file"] ? readMessage(flags) : null;
  let session;
  let g;
  try {
    ({ session, gate: g } = await verifiedSession(flags));
  } catch (err) {
    if (err instanceof Refusal && err.exit !== 1) throw err;
    throw new Refusal(err instanceof Refusal ? err.code : "unexpected", `${err?.message ?? String(err)}; no thread was launched`, 8, err instanceof Refusal ? err.extra : {});
  }
  if (environment !== undefined) requireLaunchEnvironment(session, g, "this launch", "; no thread was launched");
  const workspaceStrategy = worktree
    ? { type: "existing_worktree", worktreePath: worktree, ...(flags.branch ? { branch: flags.branch } : {}) }
    : { type: "root", ...(flags.branch ? { branch: flags.branch } : {}) };
  const args = {
    projectId: need(flags, "project"),
    title: need(flags, "title"),
    modelSelection: selection,
    runtimeMode: "full-access",
    interactionMode: "default",
    workspaceStrategy,
    ...(environment !== undefined ? { environment } : {}),
    ...(message ? { message } : {}),
  };
  let out;
  try {
    out = await session.call("t3_thread_launch", args);
  } catch (err) {
    if (err instanceof Refusal && err.code === UNPROVEN_TOOL_ERROR) {
      throw new Refusal("launch_unconfirmed", `${err.message}, which can follow a created thread; inspect t3_thread_list before retrying`, 1);
    }
    throw err;
  }
  if (!out?.threadId) throw new Refusal("launch_unconfirmed", "t3_thread_launch returned no threadId; inspect t3_thread_list before retrying", 1);
  const archiveLaunched = () => archiveThread(session, out.threadId, ARCHIVE_TIMEOUT_MS).then((r) => r.archived === true, () => false);
  // Prove the binding T3 recorded before anyone relies on it.
  let t;
  let config;
  try {
    t = threadOf(await session.call("t3_thread_read", { threadId: out.threadId, limit: 1, runLimit: 1 }));
    config = await threadConfiguration(session, out.threadId);
  } catch (e) {
    const archived = await archiveLaunched();
    throw new Refusal(
      "binding_unconfirmed",
      `T3 launched thread ${out.threadId} but reading back its binding failed (${e.message}); ${archived ? "it then read back archived with no active run" : "its archive is unproven, so archive it in T3 Code"}`,
      1,
      { threadId: out.threadId },
    );
  }
  const problems = bindingProblems(t, config, selection, worktree, environment);
  if (problems.length) {
    const archived = await archiveLaunched();
    throw new Refusal(
      "binding_mismatch",
      `T3 bound thread ${out.threadId} to ${problems.join(", ")}, not the requested ${worktree ? "worktree" : "project root"} and model selection at full access; ${archived ? "archived it" : "its archive is unproven, so archive it in T3 Code"}`,
      archived ? 4 : 1,
      { threadId: out.threadId },
    );
  }
  return {
    ok: true,
    threadId: out.threadId,
    projectId: out.projectId ?? args.projectId,
    instanceId: selection.instanceId,
    model: selection.model,
    runId: out.runId ?? null,
    status: t.status ?? null,
    environmentId: g.environmentId,
    origin: session.origin,
    serverVersion: g.serverVersion,
  };
}

async function send(flags) {
  const args = { threadId: need(flags, "thread"), message: readMessage(flags), mode: "auto", clientRequestId: need(flags, "client-request-id") };
  let session;
  try {
    ({ session } = await verifiedSession(flags));
  } catch (err) {
    // Exit 3 means T3 refused this send; a typed failure of the gate's own
    // reads is a failure before the request went out.
    if (err instanceof Refusal && err.exit === 3) throw new Refusal(err.code, err.message, 1, err.extra);
    throw err;
  }
  let out;
  try {
    out = await session.call("t3_thread_send", args);
  } catch (err) {
    // A specific typed T3 refusal (3) or a refused credential (4) proves the
    // message was not taken; anything else happened after the request went
    // out.
    if (err instanceof Refusal && (err.exit === 3 || err.exit === 4) && err.code !== UNPROVEN_TOOL_ERROR) throw err;
    throw new Refusal(
      "delivery_unconfirmed",
      `the outcome of t3_thread_send on thread ${args.threadId} is unproven (${err.message}); T3 may have committed it, so retry only with client request id ${args.clientRequestId}`,
      7,
      { threadId: args.threadId, clientRequestId: args.clientRequestId },
    );
  }
  return { ok: true, threadId: args.threadId, clientRequestId: args.clientRequestId, delivery: out?.delivery ?? null, status: out?.status ?? null, runId: out?.runId ?? null, messageId: out?.messageId ?? null };
}

async function read(flags) {
  const { session } = await verifiedSession(flags);
  const out = await session.call("t3_thread_read", { threadId: need(flags, "thread"), limit: positiveInt(flags, "limit", 1, READ_LIMIT_MAX), runLimit: 1 });
  return { ok: true, ...out };
}

// limit-check: whether the latest run ended on a provider usage limit.
async function limitCheck(flags) {
  const threadId = need(flags, "thread");
  const { session } = await verifiedSession(flags);
  const out = await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 });
  const t = threadOf(out);
  const run = (out?.recentRuns ?? [])[0] ?? null;
  const base = { ok: true, threadId, runId: run?.runId ?? null, runStatus: run?.status ?? null, instanceId: run?.providerInstanceId ?? t.providerInstanceId ?? null };
  if (!run || !TERMINAL_RUN.has(run.status) || t.activeRunId) return { ...base, limited: false, evidence: null };
  base.model = (await threadConfiguration(session, threadId))?.modelSelection?.model ?? null;
  const errorText = runErrorText(run);
  if (USAGE_LIMIT_ERROR.test(errorText)) return { ...base, limited: true, evidence: `run error: ${errorText.slice(0, 300)}` };
  const { items } = await readTail(session, threadId, t.itemCount ?? 0, LIMIT_TAIL_ITEMS);
  const runItems = items.filter((it) => it?.runId === run.runId);
  // A failed run carries its provider failure as an error item rather than a
  // run field on the live server (docs/verification/runtime-backends.md).
  const failure = run.status === "failed" ? runItems.filter((it) => it?.type === "error").map(itemText).find((s) => USAGE_LIMIT_ERROR.test(s)) : undefined;
  if (failure) return { ...base, limited: true, evidence: `run error: ${failure.slice(0, 300)}` };
  const last = runItems.filter((it) => it?.type === "assistant_message").at(-1);
  const text = last ? itemText(last) : "";
  if (text && text.length <= USAGE_LIMIT_NOTICE_MAX && USAGE_LIMIT_NOTICE.test(text)) {
    return { ...base, limited: true, evidence: `final message: ${text}` };
  }
  return { ...base, limited: false, evidence: null };
}

// Every string a run carries under an error-like key, joined: T3 builds name
// the failure differently, so no one field is load-bearing.
function runErrorText(run) {
  const parts = [];
  for (const [key, value] of Object.entries(run ?? {})) {
    if (!/error|fail|reason/i.test(key) || value === null || value === undefined) continue;
    parts.push(typeof value === "string" ? value : JSON.stringify(value));
  }
  return parts.join(" ");
}

// The provider-instance problem that keeps a thread of driver <driverKind>
// on model <model> with <options> from running on <provider>, or null.
function instanceProblem(provider, instanceId, driverKind, model, options) {
  if (!provider) return `T3 has no provider instance '${instanceId}'`;
  if (provider.driverKind !== driverKind) return `T3 instance '${instanceId}' runs the ${provider.driverKind} driver, not ${driverKind}`;
  if ((provider.constraints ?? []).length) return `T3 instance '${instanceId}' cannot run threads: ${provider.constraints.join(" ")}`;
  const listed = (provider.models ?? []).find((m) => m.id === model);
  if (!listed) return `T3 instance '${instanceId}' does not list model '${model}'`;
  for (const option of options ?? []) {
    const problem = optionProblem(listed, option);
    if (problem) return `T3 instance '${instanceId}': ${problem}`;
  }
  return null;
}

// configure: move an idle thread to another instance of the same driver, or
// explicitly rebind it to a new harness/model/effort validated against T3's
// catalog. Cross-driver moves refuse unless --harness is given explicitly.
async function configure(flags) {
  const threadId = need(flags, "thread");
  const wantHarness = flags.harness ? String(flags.harness) : null;
  const wantModel = flags.model ? String(flags.model) : null;
  const wantEffort = flags.effort ? String(flags.effort) : null;
  const explicitReconfig = Boolean(wantHarness || wantModel || wantEffort);
  if (!explicitReconfig) {
    const to = need(flags, "instance");
    const { session } = await verifiedSession(flags);
    const t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
    if (t.activeRunId) throw new Refusal("thread_busy", `T3 thread ${threadId} has an active run ${t.activeRunId}; move it only once the run has ended`, 4, { threadId });
    const current = (await threadConfiguration(session, threadId))?.modelSelection ?? {};
    const from = current.instanceId ?? t.providerInstanceId ?? null;
    if (!current.model || !from) throw new Refusal("configuration_unknown", `T3 thread ${threadId} reports no current instance and model`, 4, { threadId });
    const caps = await session.call("orchestrator_capabilities", {});
    const providers = caps?.providers ?? [];
    const driverKind = providers.find((p) => p.providerInstanceId === from)?.driverKind;
    if (!driverKind) throw new Refusal("instance_unknown", `T3 has no provider instance '${from}', the one thread ${threadId} runs on`, 4, { threadId });
    const options = current.options;
    const problem = instanceProblem(providers.find((p) => p.providerInstanceId === to), to, driverKind, current.model, options);
    if (problem) throw new Refusal("instance_unusable", `cannot move T3 thread ${threadId} to '${to}': ${problem}`, 4, { threadId, from });
    const selection = { instanceId: to, model: current.model, ...(options !== undefined ? { options } : {}) };
    await session.call("t3_thread_configure", { threadId, modelSelection: selection });
    let bound;
    try {
      bound = (await threadConfiguration(session, threadId))?.modelSelection ?? {};
    } catch (e) {
      throw new Refusal("configure_unproven", `T3 accepted the move of thread ${threadId} to '${to}' but reading it back failed (${e.message})`, 1, { threadId, from, to });
    }
    const mismatch = bound.instanceId !== to || bound.model !== current.model
      || (options ?? []).some((o) => (bound.options ?? []).find((b) => b.id === o.id)?.value !== o.value);
    if (mismatch) {
      throw new Refusal("configure_unproven", `T3 thread ${threadId} reads back instance ${bound.instanceId ?? "none"} model ${bound.model ?? "none"} after the move to '${to}'`, 1, { threadId, from, to });
    }
    return { ok: true, threadId, from, to, model: current.model };
  }

  if (wantHarness && !DRIVERS[wantHarness]) {
    throw new Refusal("harness_unsupported", `backend=t3code supports only the claude, codex, pi, and agy harnesses, not '${wantHarness}'`, 4, { threadId });
  }
  const { session } = await verifiedSession(flags);
  const t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
  if (t.activeRunId) throw new Refusal("thread_busy", `T3 thread ${threadId} has an active run ${t.activeRunId}; reconfigure it only once the run has ended`, 4, { threadId });
  const current = (await threadConfiguration(session, threadId))?.modelSelection ?? {};
  const from = current.instanceId ?? t.providerInstanceId ?? null;
  const fromModel = current.model ?? null;
  const caps = await session.call("orchestrator_capabilities", {});
  const providers = caps?.providers ?? [];
  const fromDriverKind = from ? providers.find((p) => p.providerInstanceId === from)?.driverKind ?? null : null;

  let harness = wantHarness;
  let to;
  let modelArg;
  if (harness) {
    const driver = DRIVERS[harness];
    to = flags.instance ? String(flags.instance) : driver.driverKind;
    if (wantModel) {
      modelArg = wantModel;
    } else if (fromDriverKind === driver.driverKind && fromModel) {
      modelArg = fromModel;
    } else {
      throw new Refusal("model_required", `switching T3 thread ${threadId} to harness '${harness}' requires --model <slug|default>`, 4, { threadId, from });
    }
  } else {
    to = flags.instance ? String(flags.instance) : from;
    if (!to) throw new Refusal("configuration_unknown", `T3 thread ${threadId} reports no current instance; pass --instance or --harness`, 4, { threadId });
    const targetProvider = providers.find((p) => p.providerInstanceId === to);
    if (!targetProvider) throw new Refusal("instance_unknown", `T3 has no provider instance '${to}'`, 4, { threadId, from });
    if (fromDriverKind && targetProvider.driverKind !== fromDriverKind) {
      throw new Refusal("driver_mismatch", `cannot switch T3 thread ${threadId} from driver ${fromDriverKind} to ${targetProvider.driverKind} without explicit --harness`, 4, { threadId, from, to });
    }
    harness = Object.entries(DRIVERS).find(([, d]) => d.driverKind === targetProvider.driverKind)?.[0] ?? null;
    if (!harness) {
      throw new Refusal("harness_unsupported", `T3 instance '${to}' runs unsupported driver '${targetProvider.driverKind}'`, 4, { threadId, from, to });
    }
    modelArg = wantModel ?? fromModel;
    if (!modelArg) throw new Refusal("configuration_unknown", `T3 thread ${threadId} reports no current model; pass --model`, 4, { threadId, from, to });
  }

  const effortArg = wantEffort ?? "default";
  const projectId = flags.project ? String(flags.project) : (t.projectId ?? null);
  const pool = flags.pool ? String(flags.pool).split(",").filter(Boolean) : [];
  const { driverKind: toDriverKind, selection } = await resolveModelSelection(session, caps, {
    harness,
    instanceId: to,
    wantModel: modelArg,
    effort: effortArg,
    projectId,
    pool,
  });

  await session.call("t3_thread_configure", { threadId, modelSelection: selection });
  let bound;
  try {
    bound = (await threadConfiguration(session, threadId))?.modelSelection ?? {};
  } catch (e) {
    throw new Refusal("configure_unproven", `T3 accepted reconfiguring thread ${threadId} to '${selection.instanceId}' (${selection.model}) but reading it back failed (${e.message})`, 1, { threadId, from, to: selection.instanceId });
  }
  const mismatch = bound.instanceId !== selection.instanceId || bound.model !== selection.model
    || (selection.options ?? []).some((o) => (bound.options ?? []).find((b) => b.id === o.id)?.value !== o.value);
  if (mismatch) {
    throw new Refusal("configure_unproven", `T3 thread ${threadId} reads back instance ${bound.instanceId ?? "none"} model ${bound.model ?? "none"} after configuring '${selection.instanceId}' (${selection.model})`, 1, { threadId, from, to: selection.instanceId });
  }
  return {
    ok: true,
    threadId,
    from,
    to: selection.instanceId,
    fromModel,
    model: selection.model,
    driverKind: toDriverKind,
    ...(selection.options !== undefined ? { options: selection.options } : {}),
  };
}

function itemText(item) {
  const raw = item?.text ?? item?.summary ?? item?.title ?? item?.message ?? item?.detail ?? "";
  return String(typeof raw === "string" ? raw : JSON.stringify(raw)).replace(/\s+/g, " ").trim();
}

// One `[type/status] text` line per activity item, then the thread's own
// status line last, so the tightest bound still shows the run state.
export function renderCapture(out, lines) {
  const t = out?.thread ?? {};
  const items = out?.items ?? [];
  const body = items.map((it) => {
    const kind = it?.type ?? "item";
    const st = it?.status ? `/${it.status}` : "";
    return `[${kind}${st}] ${itemText(it)}`.slice(0, 600);
  });
  const archived = t.archived === true || Boolean(t.archivedAt);
  const tail = `t3code: status=${archived ? "archived" : (t.status ?? "none")} run=${t.activeRunId ?? "none"}`;
  return [...body, tail].slice(-lines).join("\n");
}

// The last <lines> items of the activity view, with the last page read.
// t3_thread_read pages forward from the oldest item, so the tail starts from
// the thread's itemCount and widens backwards if that undercounts the visible
// timeline (forked or handed-off threads).
async function readTail(session, threadId, itemCount, lines) {
  const read = (afterPosition) =>
    session.call("t3_thread_read", { threadId, view: "activity", limit: READ_LIMIT_MAX, maxCharsPerItem: 600, runLimit: 1, ...(afterPosition >= 0 ? { afterPosition } : {}) });
  let start = Math.max(0, itemCount - lines);
  for (;;) {
    let out = await read(start - 1);
    const items = [...(out?.items ?? [])];
    for (let page = 0; out?.hasMore && out.nextPosition !== null && page < 50; page++) {
      out = await read(out.nextPosition);
      items.push(...(out?.items ?? []));
    }
    if (items.length >= lines || start === 0) return { out, items: items.slice(-lines) };
    start = Math.max(0, start - lines);
  }
}

async function capture(flags) {
  const threadId = need(flags, "thread");
  const lines = Math.min(positiveInt(flags, "lines", 40), CAPTURE_LINES_MAX);
  const { session } = await verifiedSession(flags);
  const head = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
  const { out, items } = await readTail(session, threadId, head.itemCount ?? 0, lines);
  return { text: renderCapture({ ...out, items }, lines) };
}

// transcript: all pages of the messages view.
// Positions are timeline positions, and afterPosition is exclusive.
async function readMessages(session, threadId) {
  const read = (afterPosition) =>
    session.call("t3_thread_read", { threadId, limit: READ_LIMIT_MAX, maxCharsPerItem: TRANSCRIPT_ITEM_CHARS, runLimit: 1, ...(afterPosition >= 0 ? { afterPosition } : {}) });
  let out = await read(-1);
  const items = [...(out?.items ?? [])];
  while (out?.hasMore && out.nextPosition !== null) {
    out = await read(out.nextPosition);
    items.push(...(out?.items ?? []));
  }
  return items;
}

// The transcript selection and rendering (header: transcript). Every count is
// reserved at its widest, so the rendered text never exceeds the budget.
export function selectTranscript(threadId, items, budget) {
  const messages = items
    .filter((it) => TRANSCRIPT_ROLES[it?.type] && typeof it.text === "string" && it.text.trim() !== "")
    .map((it) => ({ position: it.position, role: TRANSCRIPT_ROLES[it.type], kind: it.type, truncated: it.textTruncated === true, text: it.text }));
  const total = messages.length;
  const bytes = (s) => Buffer.byteLength(s, "utf8");
  const header = (n) =>
    `Transcript tail of T3 thread ${threadId}: ${n} of ${total} messages kept, chosen as the first user message, the last user message, the last assistant message, then newest first.`;
  const gap = (n) => `[... ${n} message${n === 1 ? "" : "s"} left out ...]`;
  const block = (m) => `[${m.role}, ${m.kind}, position ${m.position}${m.truncated ? `, cut at ${TRANSCRIPT_ITEM_CHARS} characters` : ""}]\n${m.text}`;
  const gapMax = bytes(gap(total)) + 2;
  let remaining = budget - bytes(header(total)) - gapMax;
  const kept = new Set();
  const tryAdd = (index) => {
    if (index < 0 || kept.has(index)) return;
    const cost = bytes(block(messages[index])) + 2 + gapMax;
    if (cost > remaining) return;
    kept.add(index);
    remaining -= cost;
  };
  if (remaining >= 0) {
    tryAdd(messages.findIndex((m) => m.role === "user"));
    tryAdd(messages.findLastIndex((m) => m.role === "user"));
    tryAdd(messages.findLastIndex((m) => m.role === "assistant"));
    for (let index = total - 1; index >= 0; index--) tryAdd(index);
  }
  if (remaining < 0) return { messages: total, selected: 0, omitted: total, bytes: 0, text: "" };
  const parts = [header(kept.size)];
  let skipped = 0;
  messages.forEach((m, index) => {
    if (!kept.has(index)) {
      skipped++;
      return;
    }
    if (skipped) parts.push(gap(skipped));
    skipped = 0;
    parts.push(block(m));
  });
  if (skipped) parts.push(gap(skipped));
  const text = parts.join("\n\n");
  return { messages: total, selected: kept.size, omitted: total - kept.size, bytes: bytes(text), text };
}

async function transcript(flags) {
  const threadId = need(flags, "thread");
  need(flags, "budget-bytes");
  const budget = positiveInt(flags, "budget-bytes");
  const { session } = await verifiedSession(flags);
  const items = await readMessages(session, threadId);
  return { ok: true, threadId, ...selectTranscript(threadId, items, budget) };
}

// t3_thread_wait in slices of at most WAIT_SLICE_MS until the run is terminal
// or timeoutMs passes; runId selects the exact run, else T3 waits on the
// thread's latest run.
async function waitRun(session, threadId, runId, timeoutMs, signal) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const slice = Math.min(WAIT_SLICE_MS, Math.max(1, deadline - Date.now()));
    const out = await session.call("t3_thread_wait", { threadId, ...(runId ? { runId } : {}), timeoutMs: slice }, { timeoutMs: slice + 15_000, signal });
    if (out?.timedOut !== true || Date.now() >= deadline) return out;
  }
}

async function wait(flags) {
  const timeoutMs = positiveInt(flags, "timeout-ms", 600_000, 3_600_000);
  const { session } = await verifiedSession(flags);
  const out = await waitRun(session, need(flags, "thread"), flags.run, timeoutMs);
  return { ok: true, ...out };
}

// cancel: confirmed (the run T3 interrupted reached a terminal status),
// not-running (there was no active run), or unconfirmed (the wait timed out
// or answered for another run). T3 interrupts its latest active run and ends
// it asynchronously, while a run queued behind it may already be terminal or
// start meanwhile, so only that exact run's state counts.
async function interrupt(flags) {
  const threadId = need(flags, "thread");
  const timeoutMs = positiveInt(flags, "timeout-ms", 10_000, 600_000);
  const { session } = await verifiedSession(flags);
  const requested = await session.call("t3_thread_interrupt", { threadId, clientRequestId: `fm-interrupt-${Date.now()}-${randomBytes(4).toString("hex")}` });
  if (requested?.status === "no_active_run") return { ok: true, threadId, requested: requested.status, cancel: "not-running" };
  const runId = requested?.runId ?? null;
  const base = { ok: true, threadId, runId, requested: requested?.status ?? null };
  if (!runId) return { ...base, cancel: "unconfirmed" };
  if (TERMINAL_RUN.has(requested.status)) return { ...base, status: requested.status, timedOut: false, cancel: "confirmed" };
  const waited = await waitRun(session, threadId, runId, timeoutMs);
  const done = waited?.runId === runId && waited?.timedOut !== true && TERMINAL_RUN.has(waited?.status);
  return { ...base, waitedRunId: waited?.runId ?? null, status: waited?.status ?? null, timedOut: waited?.timedOut === true, cancel: done ? "confirmed" : "unconfirmed" };
}

// session-stop: the agent-session stop that `fm-control exit` needs. T3
// interrupts the run and detaches the sessions in one command, so the proof
// is T3's own list of detached sessions plus a read-back with no active run.
async function sessionStop(flags) {
  const threadId = need(flags, "thread");
  const clientRequestId = need(flags, "client-request-id");
  const timeoutMs = positiveInt(flags, "timeout-ms", 10_000, 600_000);
  let session, g;
  try {
    ({ session, gate: g } = await verifiedSession(flags));
  } catch (err) {
    // As for send, exit 3 means T3 refused this stop, not the gate's reads.
    if (err instanceof Refusal && err.exit === 3) throw new Refusal(err.code, err.message, 1, err.extra);
    throw err;
  }
  if (!session.sessionStop) {
    throw new Refusal(
      "session_stop_unsupported",
      `T3 ${g.serverVersion ?? "(unknown version)"} at ${session.origin} does not offer ${SESSION_STOP_TOOL}, so it cannot stop a thread's agent session; run a T3 build that lists it (docs/t3code-backend.md)`,
      4,
      { serverVersion: g.serverVersion },
    );
  }
  const unconfirmed = (why) =>
    new Refusal(
      "stop_unconfirmed",
      `the outcome of ${SESSION_STOP_TOOL} stop on thread ${threadId} is unproven (${why}); T3 may have stopped it, so retry only with client request id ${clientRequestId}`,
      7,
      { threadId, clientRequestId },
    );
  let out;
  try {
    out = await session.call(SESSION_STOP_TOOL, { threadId, action: "stop", reason: "Firstmate fm-control exit", clientRequestId });
  } catch (err) {
    if (err instanceof Refusal && (err.exit === 3 || err.exit === 4) && err.code !== UNPROVEN_TOOL_ERROR) throw err;
    throw unconfirmed(err.message);
  }
  const stopped = out?.stoppedProviderSessionIds;
  if (!Array.isArray(stopped)) throw unconfirmed("T3 returned no stoppedProviderSessionIds");
  const deadline = Date.now() + timeoutMs;
  let t = {};
  for (;;) {
    try {
      t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
    } catch (err) {
      throw unconfirmed(`the read-back failed: ${err.message}`);
    }
    if ((t.activeRunId ?? null) === null) {
      return { ok: true, threadId, clientRequestId, stoppedProviderSessionIds: stopped, activeRunId: null, status: t.status ?? null };
    }
    if (Date.now() >= deadline) break;
    await new Promise((r) => setTimeout(r, 250));
  }
  throw unconfirmed(`run ${t.activeRunId} was still active after ${timeoutMs} ms`);
}

// keep-alive: the pin a firstmate supervisor thread needs so T3's 30-minute
// idle release never ends the agent session that wakes on events.
async function keepAlive(flags) {
  const threadId = need(flags, "thread");
  const { session, gate: g } = await verifiedSession(flags);
  if (!session.keepAlive) {
    throw new Refusal(
      "keep_alive_unsupported",
      `T3 ${g.serverVersion ?? "(unknown version)"} at ${session.origin} does not offer keepAlive on ${UPDATE_TOOL}, so it cannot pin thread ${threadId} against its 30-minute idle release; run a T3 build that offers it (docs/t3code-backend.md#supervisor-keep-alive)`,
      4,
      { serverVersion: g.serverVersion, threadId },
    );
  }
  const t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
  if ((t.worktreePath ?? null) !== null) {
    throw new Refusal("keep_alive_worker_thread", `thread ${threadId} works in ${t.worktreePath}, so it is a worker, not a supervisor thread; refusing to pin it`, 4, { threadId });
  }
  const out = await session.call(UPDATE_TOOL, { threadId, action: "keep_alive", keepAlive: true });
  if (out?.keepAlive !== true) {
    throw new Refusal("keep_alive_unproven", `T3 ${UPDATE_TOOL} on thread ${threadId} did not return keepAlive:true`, 1, { threadId });
  }
  return { ok: true, threadId, keepAlive: true };
}

function threadOf(out) {
  return out?.thread ?? out ?? {};
}

// The pending runtime requests on one thread: the questions T3's
// pending-request tools can read and answer, and the remainder of
// pendingRequestCount, which are approvals those tools cannot see. Each
// approval is identified by the id of its waiting approval_request item among
// the thread's last READ_LIMIT_MAX activity items, so an approval answered and
// replaced by another between two reads is a new set; a pending request T3
// shows no such item for is counted only.
async function pendingOf(session, threadId, t) {
  const count = t.pendingRequestCount ?? 0;
  if (!count) return { questions: [], approvals: 0, approvalIds: [] };
  const listed = await pendingRequest(session, "list", { threadId });
  const ids = [...new Set(listed?.requestIds ?? [])].sort();
  const approvals = Math.max(0, count - ids.length);
  if (!approvals) return { questions: ids, approvals, approvalIds: [] };
  const { items } = await readTail(session, threadId, t.itemCount ?? 0, READ_LIMIT_MAX);
  const open = items.filter((it) => it?.type === APPROVAL_ITEM && it.status === APPROVAL_WAITING).map((it) => it.itemId);
  return { questions: ids, approvals, approvalIds: open.slice(-approvals) };
}

// The signature the watcher stores once it has escalated a thread's pending
// requests, so the same requests never wake it twice:
// q:<question ids>;a:<approval count>[:<approval item ids>].
const pendingSignature = (p) => `q:${p.questions.join(",")};a:${p.approvals}${p.approvalIds.length ? `:${p.approvalIds.join(",")}` : ""}`;

async function requests(flags) {
  const threadId = need(flags, "thread");
  const { session } = await verifiedSession(flags);
  const t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
  const pending = await pendingOf(session, threadId, t);
  const questions = [];
  for (const requestId of pending.questions) {
    const q = await pendingRequest(session, "read", { threadId, requestId });
    questions.push({ requestId, questions: q?.questions ?? [] });
  }
  return { ok: true, threadId, pendingRequestCount: t.pendingRequestCount ?? 0, questions, approvals: pending.approvals, signature: pendingSignature(pending) };
}

async function respond(flags) {
  const threadId = need(flags, "thread");
  const requestId = need(flags, "request");
  const file = need(flags, "answers-file");
  let answers;
  try {
    answers = JSON.parse(readFileSync(file, "utf8"));
  } catch {
    usage(`--answers-file ${file} must hold JSON`);
  }
  if (!answers || typeof answers !== "object" || Array.isArray(answers)) usage("--answers-file must hold a JSON object keyed by question id");
  const { session } = await verifiedSession(flags);
  await pendingRequest(session, "respond", { threadId, requestId, answers });
  return { ok: true, threadId, requestId };
}

// watch: one bounded supervision wait across threads (see the header).
async function watch(flags) {
  const threadIds = [...new Set(flags.all.thread ?? [])];
  if (!threadIds.length) usage("--thread is required");
  const timeoutMs = positiveInt(flags, "timeout-ms", 60_000, 3_600_000);
  const escalated = new Map();
  for (const pair of flags.all.escalated ?? []) {
    const eq = pair.indexOf("=");
    if (eq <= 0) usage("--escalated takes <thread-id>=<signature>");
    escalated.set(pair.slice(0, eq), pair.slice(eq + 1));
  }
  const { session } = await verifiedSession(flags);
  const cleared = [];
  const runs = [];
  for (const threadId of threadIds) {
    let t;
    try {
      t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
    } catch (err) {
      if (isNotFound(err)) continue;
      throw err;
    }
    if (t.archived === true || t.archivedAt) continue;
    const pending = await pendingOf(session, threadId, t);
    const signature = pendingSignature(pending);
    if (pending.questions.length || pending.approvals) {
      if (escalated.get(threadId) !== signature) return { ok: true, event: "blocked", threadId, signature, questions: pending.questions, approvals: pending.approvals, cleared };
    } else if (escalated.has(threadId)) {
      cleared.push(threadId);
    }
    if (t.activeRunId) runs.push({ threadId, runId: t.activeRunId });
  }
  if (!runs.length) return { ok: true, event: "none", cleared };
  if (cleared.length) return { ok: true, event: "cleared", cleared };
  const abort = new AbortController();
  const notEnded = new Error("not ended");
  try {
    const ended = await Promise.any(
      runs.map(async ({ threadId, runId }) => {
        const waited = await waitRun(session, threadId, runId, timeoutMs, abort.signal);
        if (waited?.runId === runId && waited?.timedOut !== true && TERMINAL_RUN.has(waited?.status)) return { threadId, runId, status: waited.status };
        throw notEnded;
      }),
    ).catch((err) => {
      if (err.errors.every((e) => e !== notEnded)) throw err.errors[0];
      return null;
    });
    return ended ? { ok: true, event: "run-ended", ...ended, cleared } : { ok: true, event: "timeout", cleared };
  } finally {
    abort.abort();
  }
}

async function archive(flags) {
  const threadId = need(flags, "thread");
  const timeoutMs = positiveInt(flags, "timeout-ms", ARCHIVE_TIMEOUT_MS, 600_000);
  const { session } = await verifiedSession(flags);
  return archiveThread(session, threadId, timeoutMs);
}

// t3_thread_organize archive, then the read-back that proves the close:
// archived:true and activeRunId:null, or a thread the server no longer has.
async function archiveThread(session, threadId, timeoutMs) {
  try {
    await session.call("t3_thread_organize", { threadId, action: "archive" });
  } catch (err) {
    if (isNotFound(err)) return { ok: true, threadId, closed: true, missing: true };
    // An already-archived thread is the end state; the read-back decides.
    if (!(err instanceof Refusal && /already archived/i.test(err.message))) throw err;
  }
  const deadline = Date.now() + timeoutMs;
  let t = {};
  for (;;) {
    t = threadOf(await session.call("t3_thread_read", { threadId, limit: 1, runLimit: 1 }));
    const archived = t.archived === true || Boolean(t.archivedAt);
    if (archived && (t.activeRunId ?? null) === null) {
      return { ok: true, threadId, closed: true, archived: true, activeRunId: null, status: t.status ?? null };
    }
    if (Date.now() >= deadline) break;
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Refusal("close_unproven", `thread ${threadId} did not read back archived with no active run within ${timeoutMs} ms (archived=${t.archived === true || Boolean(t.archivedAt)}, activeRunId=${t.activeRunId ?? null})`, 1, { thread: t });
}

// Every thread T3 lists for a project with the given statuses, across pages,
// without delegated subagents.
async function listThreads(session, projectId, statuses) {
  const seen = new Map();
  let cursor;
  for (let page = 0; page < 1000; page++) {
    const listed = await session.call("t3_thread_list", { projectId, statuses, includeSubagents: false, limit: 100, ...(cursor !== undefined ? { cursor } : {}) });
    for (const item of listed?.threads ?? []) seen.set(item.threadId, item);
    if (listed?.nextCursor === null || listed?.nextCursor === undefined) break;
    cursor = listed.nextCursor;
  }
  return [...seen.values()];
}

// thread-for-root: away-mode supervisor discovery. T3 puts no thread id into
// the agent's environment, so the only self-discovery is a cwd match: on the
// project rooted at <root>, the unarchived thread with no worktree of its own
// whose run is active (the daemon starts from inside the captain's own turn).
// A fork is an ordinary conversation and counts; a delegated subagent does not.
async function threadForRoot(flags) {
  const rootPath = need(flags, "root");
  if (!path.isAbsolute(rootPath)) usage("--root must be an absolute path");
  const { session } = await verifiedSession(flags);
  const project = await projectForRoot(session, rootPath);
  if (!project) throw new Refusal("no_thread", `T3 has no project rooted at ${rootPath}`, 5);
  const live = [];
  for (const item of await listThreads(session, project.id, ACTIVE_STATUSES)) {
    if (item.relationshipToParent === "subagent") continue;
    const t = threadOf(await session.call("t3_thread_read", { threadId: item.threadId, limit: 1, runLimit: 1 }));
    if (t.relationshipToParent === "subagent" || t.archived === true || t.archivedAt || (t.worktreePath ?? null) !== null) continue;
    if (ACTIVE_STATUSES.includes(t.status)) live.push(item.threadId);
  }
  if (live.length === 1) return { ok: true, threadId: live[0] };
  if (live.length === 0) throw new Refusal("no_thread", `no live T3 thread runs in ${rootPath}`, 5);
  throw new Refusal("ambiguous_thread", `${live.length} live T3 threads run in ${rootPath} (${live.join(", ")}); set FM_SUPERVISOR_TARGET to the captain thread id`, 6, { threadIds: live });
}

const VERBS = {
  login,
  status,
  "host-credential": hostCredential,
  state,
  "project-ensure": projectEnsure,
  "project-read": projectRead,
  "resolve-selection": resolveSelection,
  launch,
  send,
  "limit-check": limitCheck,
  configure,
  read,
  capture,
  transcript,
  wait,
  interrupt,
  "session-stop": sessionStop,
  "keep-alive": keepAlive,
  requests,
  respond,
  watch,
  archive,
  "thread-for-root": threadForRoot,
};

async function main(argv) {
  const [verb, ...rest] = argv;
  const fn = VERBS[verb];
  if (!fn) usage(`unknown verb '${verb ?? ""}' (verbs: ${Object.keys(VERBS).join(", ")})`);
  let out;
  try {
    out = await fn(parseFlags(rest));
  } finally {
    await Promise.all([...SESSIONS].map((s) => s.close()));
  }
  if (verb === "capture") process.stdout.write(`${out.text}\n`);
  else process.stdout.write(`${JSON.stringify(out)}\n`);
}

function invokedDirectly() {
  const entry = process.argv[1];
  if (!entry) return false;
  const self = fileURLToPath(import.meta.url);
  try {
    return realpathSync(entry) === realpathSync(self);
  } catch {
    return path.resolve(entry) === self;
  }
}

if (invokedDirectly()) {
  main(process.argv.slice(2)).catch((err) => {
    const r = err instanceof Refusal ? err : new Refusal("unexpected", err?.message ?? String(err), 1);
    process.stdout.write(`${JSON.stringify({ ok: false, error: { code: r.code, message: r.message, ...r.extra } })}\n`);
    process.stderr.write(`fm-t3-mcp: ${r.message}\n`);
    process.exit(r.exit);
  });
}
