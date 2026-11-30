# T3 Code runtime backend

T3 Code is an experimental backend in which the T3 Code server owns the agent session while Treehouse keeps owning the task worktree.
Firstmate drives the server only through its Orchestrator V2 `/mcp` endpoint, signed in as an OAuth `mcp-client`, and nothing is typed into a terminal.
[`bin/fm-t3-mcp.mjs`](../bin/fm-t3-mcp.mjs) owns that transport, the credential, and the capability gate; [`bin/backends/t3code.sh`](../bin/backends/t3code.sh) owns the backend primitives built on it.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.

## Setup

Pick T3 Code when you already run the T3 Code app and want each task to be a visible T3 thread working in a Treehouse worktree, and each secondmate a visible T3 thread working in its own home.
T3 Code runs only the `claude`, `codex`, `pi`, and `agy` harnesses, and `pi` and `agy` only for ship and scout workers ([Pi and Antigravity workers](#pi-workers)); every other harness, and a raw launch command, is refused at spawn.

Prerequisites:

- A running T3 Code server that passes the [capability gate](#capability-gate).
  T3 stable 0.0.45 lacks the Orchestrator V2 thread tools, so it is refused; the verified version is recorded in [`verification/runtime-backends.md`](verification/runtime-backends.md#t3-code).
- `node`, which the adapter uses to speak MCP, and `treehouse`.
- For `pi` and `agy` tasks, a T3 build whose `t3_thread_launch` takes a per-thread `environment`, and T3's Pi or Antigravity provider enabled and usable; see [Pi and Antigravity workers](#pi-workers).
  An `agy` spawn also requires an `agy` executable on the spawning session's `PATH`, even though T3 owns its launch and Firstmate does not invoke that executable.
- For `codex` tasks, Codex trust for each project (the home, for a secondmate) in the Codex configuration T3's Codex provider instance runs with, by default the server user's `~/.codex/config.toml`: a `[projects."<main checkout>"]` table with `trust_level = "trusted"`.
  Codex applies a project's `.codex/config.toml`, which carries a Codex thread's [per-directory environment](#per-directory-harness-environment), only in a trusted project.
  Trusting a project's main checkout covers its Treehouse worktrees; trusting a parent directory does not.
  A `codex` spawn warns, and still launches, when `${CODEX_HOME:-~/.codex}/config.toml` on the spawning host does not show that trust or cannot be read (reading it needs Python 3.11+ with `tomllib`); it cannot see a Codex configuration T3 keeps elsewhere.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).

Run the server that hosts Firstmate workers with T3's product telemetry off, so worker turns are not counted:

```sh
T3CODE_TELEMETRY_ENABLED=false t3 serve --host 127.0.0.1 --port <port> --no-browser
```

Every spawn and control action checks the server's telemetry state and warns unless the listening loopback server's own process proves it off.

Select T3 Code with local `config/backend` containing `t3code`, `FM_BACKEND=t3code` for one launch, or `--backend t3code` for one task.
T3 Code is explicit-only for task dispatch; a configured server does not select this backend automatically.
An explicitly configured T3 home can identify its active supervisor by its home thread.
The shared selection rules and precedence are in [`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend).
The [capability gate](#capability-gate) applies before spawn, control, or teardown mutations.

### Sign-in

Issuing a full-access agent credential is the captain's decision, so the captain runs the sign-in and Firstmate never does:

```sh
bin/fm-t3-mcp.mjs login --access full-access
```

The server origin defaults to `FM_T3CODE_ORIGIN`, else the `origin` in `~/.t3/userdata/server-runtime.json`; `--url <origin>` names it explicitly.
Add `--t3 <path>` when `t3` is not on `PATH`, and `--base-dir <dir>` when the server runs with a non-default T3 base directory.
The sign-in mints a two-minute one-time pairing code with the operator's own `t3 auth pairing create`, scoped to `orchestration:read`, `orchestration:operate`, `settings:write`, and `source-control:write`, and spends it to approve Firstmate as an OAuth `mcp-client` at the full-access ceiling.
T3 0.1.0 grants a full-access `mcp-client` all four scopes and refuses a pairing code that lacks one.
No browser is involved, and the token and pairing code are never printed.

Full access is required because a worker writes its status lines outside its worktree.
Under T3's narrower modes Codex's sandbox blocks that write and Claude parks on an approval that an MCP client cannot grant.
The credential is much narrower than T3's administrative bearer from `t3 auth session issue`, which this backend no longer uses; T3 accepts an `mcp-client` session only on `/mcp`.

The credential, the server's origin, its environment id, and its version are written to the local, gitignored `config/t3code-token`, mode 0600.
A missing credential refuses with an error that names the sign-in command; an expired, revoked, or incomplete one asks the captain to sign in again, an over-readable one asks for `chmod 600` or a fresh sign-in, and one that is not valid JSON names the parse error.
A local secondmate spawned on this backend gets `config/t3code-token` as a symlink to the primary's credential file, so its own daemon and crew use the same credential without a copy of the secret, and a fresh sign-in reaches them.
Teardown removes that link, with the rest of the T3 environment the spawn wrote into the home, before a pooled home returns to the pool.
A [remote second mate](remote-secondmates.md#t3-code-second-mates) instead holds its own sign-in to its host's T3, which the spawn there checks and never links.

### Expiry and revocation

T3 issues the credential for 30 days with no refresh token.
Every call warns within five days of expiry and refuses once it has expired; the captain then signs in again.
The credential appears in `t3 auth session list` as subject `mcp-client` with label `firstmate`.
Revoke it with `t3 auth session revoke <id>` and delete `config/t3code-token` when retiring the backend.

### Provider instances and models

`config/t3code-instances` maps a harness to a T3 provider instance id, one `harness=instanceId` line each; the defaults are `claude=claudeAgent`, `codex=codex`, `pi=pi`, and `agy=antigravity`.
For codex, pi, and agy the last line naming the harness wins; claude may name [several seats](#several-claude-seats).
Spawn resolves the selection against T3's own catalog (`orchestrator_capabilities`) before anything is leased: the instance must exist, be usable, and run the harness's driver (`claudeAgent` for claude, `codex` for codex, `pi` for pi, `antigravity` for agy), so a mapping onto another driver's instance is refused, and a disabled instance is refused with T3's own reason.
The file is part of the primary's inherited local material, so every secondmate home receives the primary's mapping and its own T3 workers launch on the same provider instances; a home without the file falls back to those bare defaults, which need not name a configured account.
A task's `--model` must be a model that instance lists in T3's catalog.
For agy, an agy CLI id that appends a thinking level to a listed model, such as `gemini-4-neon-high`, also resolves, to that model (`gemini-4-neon`) with that level as its effort; an explicit `--effort` naming a different level refuses, and a listed id always resolves as itself.
`--model default` uses the T3 project's default model only when its instance is one `config/t3code-instances` declares for the harness; otherwise it refuses and asks for an explicit `--model`.
When the default names another declared Claude seat, its model and options ride onto the seat the launch chose.
`--effort` rides as the driver's reasoning option, `effort` for claude, `reasoningEffort` for codex, `thinking` for pi, and for agy the model's own catalog reasoning option (`thought_level` on current T3, `thinking_level` on older catalogs), and must be one of the values the catalog lists for that model; a Pi model without reasoning lists no `thinking` option, so only `--effort default` passes for it.
An agy launch instead omits an effort the model's catalog cannot take, with a notice, and keeps it in task metadata, matching the pane-backed agy record-and-omit contract; `configure` still refuses one.
An explicit `--effort default` leaves the selected model's reasoning option unchanged, without inheriting a secondmate effort pin; with an explicit model the driver keeps its default, while `--model default` preserves the project's options.
An effort replaces only that option: `--model default` keeps every other project default option, such as Codex's service tier or Claude's fast mode, while an explicit model sends only the effort.
Every selected option is checked against the model's catalog descriptors, accepting both current values-array catalogs and earlier option-list catalogs.

### Several Claude seats

A home with more than one Claude subscription signed in to T3 can spread Claude workers across them.
Each subscription is its own T3 provider instance (a seat), and every `claude=` line names one, optionally followed by a space and the Claude config directory that seat signs in with, `ordinary` meaning `~/.claude`:

```text
claude=claudeAgent ordinary
claude=claude_second /home/me/.claude-second
```

One `claude=` line, with or without a directory, behaves exactly as before.
A repeated instance keeps its first line, and a directory that is neither `ordinary` nor absolute refuses every Claude spawn.

At each Claude spawn, [`bin/backends/t3code.sh`](../bin/backends/t3code.sh) `fm_backend_t3code_instance_choose` picks the seat before anything is leased:

- Unless [shared-quota mode](configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) disables quota ranking, it reads `quota-axi --provider claude --full --json` once when seat directories are available, with those directories in `QUOTA_AXI_CLAUDE_PROFILES`, and matches each seat to the lane whose account path is that directory.
- It resolves the project's concrete model before ranking a default-model launch.
  Applicable scopes are `all_models`, `all_products`, and `model:` or `product:` scopes naming the model's bare id or Claude family (`sonnet`, `opus`, `haiku`, or `fable`).
  Any applicable exhausted bound excludes the seat; otherwise its score is the lowest `spendPriority` across those scopes, and the highest-scoring seat wins when all remaining seats can be ranked.
- A seat with no directory, no matching lane, or no usable measurement is never guessed: the seats then take turns in file order, remembered in `state/t3code-rotation-claude`, and a quota tie takes the next seat the same way.
- A seat that recently ran a worker into its usage limit is passed over for five hours (`FM_T3CODE_EXHAUSTED_SECS`) unless quota-axi measures it healthy.
- With the home's `config/crew-dispatch.json` declaring `"shared_quota": true`, spawn and failover make no quota call and ignore supplied quota snapshots: seats rotate without quota ranking or quota-based exhaustion vetoes.
  Actual usage-limit marks still exclude seats until they expire.
- If every seat is exhausted, a new spawn still picks the next seat by rotation and discloses that outcome; failover instead leaves the existing thread stopped.

A multi-seat spawn prints the chosen seat with each seat's evidence; [task metadata](configuration.md#task-metadata) records the choice.

#### Usage-limit failover

When a Claude seat runs out of usage, Claude Code ends the turn with a short notice such as `You've hit your session limit · resets 3:10pm`, or the run fails with a usage-limit error.
On each poll, [`bin/fm-watch.sh`](../bin/fm-watch.sh) runs [`bin/fm-t3-seat-failover.sh`](../bin/fm-t3-seat-failover.sh) for every T3 Claude worker and secondmate in this home.
It looks for that notice or error in the thread's latest finished run (`fm-t3-mcp.mjs limit-check`); a message that only discusses limits does not count.
On a match it moves the same thread to another seat with `t3_thread_configure` `modelSelection` (`fm-t3-mcp.mjs configure`).
The move keeps the model, options, transcript, and worktree, and it is read back before it counts.
The script then sends a continuation steer through the steering inbox.
For a failed thread, it explicitly starts a recovery turn to read that inbox and records delivery only after T3 accepts the turn; retries reuse the same request id.
Each limited run is moved once.
A move is routine and only logged.
Firstmate is notified once per distinct outcome when every other seat is exhausted.
The thread stays where it is while subsequent checks re-evaluate the alternate seats without renewing the original run's exhaustion mark, then moves when quota measures a seat healthy or its usage-limit mark expires.
Move and delivery failures are reported for retry.
Secondmate recovery runs the same check before resuming a failed secondmate run, so a usage-limited mate moves to another seat instead of resuming on the exhausted one.

### Capability gate

Every call first runs `tools/list` and refuses unless T3 offers every tool in `REQUIRED_TOOLS` in `bin/fm-t3-mcp.mjs` (the thread, project, and catalog tools), `t3_environment_read`, and one complete family for each `TOOL_FAMILIES` capability.
T3 stable 0.1.3 merged two tool families, and the gate accepts either generation based on the listed tools, without comparing server versions.
When T3 lists both, pending questions use the merged `t3_pending_request`, but the binding read keeps `t3_thread_configuration`, because earlier T3 also lists `t3_thread_configure` as a write that requires `modelSelection`:

| Capability | Current tool family | Earlier tool family |
|---|---|---|
| Read a thread's binding | `t3_thread_configure` with only `threadId` (a read; only a [seat move](#usage-limit-failover) sends `modelSelection`, a write both generations accept) | `t3_thread_configuration` |
| Pending questions | `t3_pending_request` with `action` `list`, `read`, or `respond` | `t3_pending_request_list`, `t3_pending_request_read`, `t3_pending_request_respond` |

It then refuses unless `t3_environment_read` reports the environment id recorded at sign-in, so a different T3 server behind the same address is never driven with this credential.
The gate also records whether `t3_thread_launch`'s input schema lists an `environment` property, which `status` reports as `launchEnvironment`; only [pi and agy](#pi-workers) depend on it.
Likewise it records whether `t3_thread_update`'s input schema lists `keepAlive`, which `status` reports as `keepAlive`; only the [supervisor keep-alive](#supervisor-keep-alive) depends on it.
A refusal names the missing tool or both environment ids, and spawn, control, and teardown stop before their first mutation.
This gate replaces the HTTP dispatch probe and version floor of the pre-V2 transport, which T3 0.0.46 removed.

### Trial run

To try a home on T3 Code for one task while `config/backend` keeps its current value:

1. Install T3 Code with `curl -fsSL https://t3.codes/install.sh | sh` for the `t3` CLI, or `brew install --cask t3-code` for the desktop app on macOS, and start the server as [Setup](#setup) shows.
2. The captain runs the [sign-in](#sign-in), which writes `config/t3code-token`.
3. Confirm the server passes the [capability gate](#capability-gate) with the token-free live guard in [Regression entry points](#regression-entry-points).
4. Spawn one task with `FM_BACKEND=t3code` (or `--backend t3code`) and the `claude`, `codex`, `pi`, or `agy` harness.
5. To roll back, spawn without it; to retire T3, follow [Switching back to Herdr](#switching-back-to-herdr) and [Expiry and revocation](#expiry-and-revocation).

## Task shape and metadata

Each ship or scout task has one Treehouse worktree, leased durably with `treehouse get --lease --lease-holder <id>`, and one T3 thread launched with the `existing_worktree` workspace strategy on that worktree.
A secondmate's T3 project is its home and its thread is launched with the `root` workspace strategy, so the agent runs in the home on whatever branch the home is on.
T3 assigns the thread id at launch (`mcp:<uuid>`), and the task records it as `t3_thread_id`.
The normal isolation and unlanded-work refusal rules still apply.

[`configuration.md`](configuration.md#task-metadata) owns the task metadata fields, and its [task-selector contract](configuration.md#task-selectors) owns routing to the recorded thread.

## Per-directory harness environment

Nothing can be typed into a pane before launch, and upstream T3 sets environment variables per provider instance, never per thread.
Claude and Codex read their own configuration from the thread's working directory instead, and Firstmate writes the facts a pane would have exported into that directory before the launch turn; Pi and Antigravity have no such file, so a [Pi or Antigravity worker](#pi-workers) gets the same facts as its launch's per-thread environment.
For `claude` that is an `env` block in the directory's `.claude/settings.local.json`, merged alongside the busy hooks a worker already carries there; for `codex` it is a `.codex/config.toml` holding a `[shell_environment_policy]` `set` table.
Codex applies that file only in a project it [trusts](#setup); in an untrusted project a Codex thread runs without any of these values, so its Git hook entry, and with it the AI-trailer strip and a `forge=external` ship's push guard, does not apply; Firstmate warns at spawn when it cannot confirm that trust, but never grants it.
The Claude `env` block keeps entries Firstmate did not write, such as a secondmate home's own, and lists the keys Firstmate wrote in `FM_T3CODE_ENV_KEYS` so a respawn replaces exactly those; a symlinked `.claude/settings.local.json` is refused.
The thread's `GIT_CONFIG_*` entries are Firstmate's own `core.hooksPath` hook entry only: inherited `GIT_CONFIG_*` values and arbitrary inherited environment values other than `PATH` are not copied to these files, because they can carry credentials.
[GitHub account selection](configuration.md#github-account-selection-configgh-accounts--fm_gh_account) owns the credential-free account routing added to this environment.
That entry sets `GIT_CONFIG_COUNT=1` and index 0, so numbered `GIT_CONFIG_KEY_<n>`/`GIT_CONFIG_VALUE_<n>` entries in the T3 server's environment do not apply in the thread; with `config/keep-ai-trailers` no hook entry is written and they apply unchanged, except on a [`forge=external`](external-review-forge.md) ship, whose push guard always installs the hook entry.
A T3 server whose agents need extra Git config, such as a `credential.helper`, supplies it through Git config files, which the hook entry leaves alone: for example the service user's global config, or `GIT_CONFIG_GLOBAL` in its service environment.
Firstmate-created untracked environment files are git-excluded and removed at teardown; in a secondmate home, teardown removes only the keys `FM_T3CODE_ENV_KEYS` lists from the home's own `.claude/settings.local.json`.
An existing untracked `.codex/config.toml` without Firstmate's marker is preserved and refused.
A symlinked `.codex` directory, config file, or tracked-overlay journal is refused.
For a tracked `.codex/config.toml`, Firstmate preserves the project bytes and appends its policy only if the file does not already define `shell_environment_policy`, including through dotted or quoted keys.
`bin/fm-t3code-codex-env.sh` owns the tracked overlay, its private worktree Git journal, and its `skip-worktree` protection against ordinary staging and commits.
Teardown restores the original bytes and prior Git flag before returning the slot; unexpected file or index edits refuse cleanup and retain the journal for recovery.
The tracked path requires Python 3.11 or newer for TOML parsing; the script uses the first of `python3`, `python3.14`, `python3.13`, `python3.12`, or `python3.11` on `PATH` that imports `tomllib`, and refuses before any mutation when none does.
Codex's [configuration layers](https://learn.chatgpt.com/docs/config-file/config-basic#configuration-precedence) provide no separate per-directory fragment for a thread launched at the repository root, and T3 cannot select a different CLI override or profile per thread.
Every kind receives `GOTMPDIR`, `COMPACT_ADVISER_DISABLE=1`, `FM_TASK_INBOX`, and `PATH`, plus `LAVISH_AXI_HOST` when `config/lavish-axi-host` is set; ship and scout workers also receive `FM_TASK_ID`.
For Claude and Codex, `TRACEPARENT` rides only when trace context is on and its `traceparent=` line is already recorded; [Pi and Antigravity workers](#pi-workers) record it after launch but before the first turn.
T3 starts every agent with the T3 server's own environment, not a login shell's, and T3's background-service configuration cannot override `PATH`, so tools this home runs on, such as `gh-axi` and `lavish-axi` in an nvm node directory, can be missing from it.
Spawn writes its own `PATH` into this environment, behind the [GitHub account](configuration.md#github-account-selection-configgh-accounts--fm_gh_account) shim directory when an account is selected.
The value is only as complete as the spawning session's own `PATH` and, for Codex, requires the project trust described above.
Codex runs each command through `/bin/zsh -lc` from that `PATH`, so login startup files can still prepend to it, but a startup file that rebuilds `PATH` from scratch, such as one that resets it when a marker variable is missing, hides the toolchain from every Codex worker; Claude's shell tool restores its own login-shell snapshot and is unaffected.
A secondmate additionally receives the launch prefix every other backend types (`FM_ROOT_OVERRIDE`, `FM_STATE_OVERRIDE`, `FM_DATA_OVERRIDE`, `FM_PROJECTS_OVERRIDE`, and `FM_CONFIG_OVERRIDE` empty, `FM_PUBLIC_FOLLOWUP_PRIMARY_HOME`, `FM_HOME`, `FM_TRACE_CONTEXT`, `FM_SUPERVISION_MODEL`) plus `FM_SUPERVISOR_BACKEND=t3code`, and its assigned thread id is persisted to its home's `state/.t3-supervisor-thread` (Claude and Codex secondmates also carry `FM_SUPERVISOR_TARGET` in their per-directory env), so its own away daemon and keep-alive pin resolve the thread without relying on cwd discovery.
A `claude` ship or scout worker also receives the task-worker channel statement that a pane launch appends to the system prompt, written as a `CLAUDE.local.md` in its worktree because T3 owns the system prompt; a secondmate does not, as on every backend.
Without it a Claude worker can refuse the launch brief as prompt injection, which happened live.
The statement's pull-request-tool workaround follows the [verified version boundary](verification/runtime-backends.md#claude-pull-request-tools); an older or unreadable server keeps the clause, while a server at or past the verified build gets none.
Firstmate records the PR from a worker's ready `done:` report; [`config/pr-register-scan`](configuration.md#pr-registration-scan-configpr-register-scan) describes the scan's accepted forms.
A `claude` task checks the leased worktree and refuses a tracked, existing, or symlinked `CLAUDE.local.md`, because that file is the backend's channel and teardown removes it.

<a id="pi-workers"></a>

### Pi and Antigravity threads

A `pi` thread runs on T3's own Pi provider, which uses T3's configured Pi driver; enable that provider in T3 Code, which ships it disabled.
An `agy` thread runs on T3's Antigravity provider, which launches T3's bundled Antigravity ACP server (`agy_acp_server.par`, or `antigravity acp` on current T3 builds) under its signed-in Google account; it is an ordinary top-level T3 thread, like a Claude or Codex thread.
Because T3 launches its own Pi and Antigravity providers, `bin/fm-spawn.sh` does not require standalone `pi` or `agy` CLIs on `PATH` when `backend=t3code`.
Neither reads a per-directory environment file, so the task's facts above, including `FM_TASK_ID` and `FM_HOME` (for ship and scout workers) or the secondmate launch prefix plus `FM_SUPERVISOR_BACKEND=t3code` (for secondmates), `FM_TASK_INBOX`, `GOTMPDIR`, `PATH`, and the Git hook entry, travel as the `environment` of its `t3_thread_launch`, which T3 applies to the agent process it starts for the thread's first turn.
Upstream T3 does not take that parameter; a build that does lists `environment` in `t3_thread_launch`'s input schema, and a `pi` or `agy` spawn on any other T3 refuses before a slot is leased, so the thread never runs without its task environment.
Spawn therefore launches such a thread later than a Claude or Codex one: after the Git hook entry is installed and before the task record is written, so the record still names the thread, and an abort before then returns any leased slot with no thread to archive.
For a `pi` or `agy` secondmate, T3 assigns the thread id only when `t3_thread_launch` returns, so spawn persists that id to the secondmate home's `state/.t3-supervisor-thread` immediately after launch; `bin/fm-supervisor-target-lib.sh` reads that file for away-daemon targeting and keep-alive pinning, and `fm_backend_t3code_home_env_cleanup` removes it on abort or teardown.
`TRACEPARENT` rides that launch whenever trace context is on and is recorded once the task record exists; a recording failure aborts the spawn, which archives the still-idle thread.
T3 keeps the environment's values in its event log in plain text and returns only their count, which the launch read-back checks wherever T3 reports it; Firstmate puts no credential in it.
T3 also owns Pi's command line, so a Pi worker's busy-state extension cannot load and its busy state comes from the [thread status table](#restart-and-liveness-behavior), as for Codex and Antigravity.

The standalone `agy` CLI's pane steps do not apply to an `agy` thread: the model is checked against T3's Antigravity catalog rather than `agy models`, nothing is written to the standalone `agy` CLI's workspace-trust store, and there is no pane readiness gate, because T3 starts the agent in the bound worktree or home and the accepted launch turn is the delivery proof.
Antigravity ACP (`agy_acp_server.par` or `antigravity acp`) runs `.agents/hooks.json` `Stop` hooks only at `session_end` and ignores `{"decision":"continue"}`, so a T3 Antigravity primary or secondmate uses the bounded foreground-checkpoint protocol (`docs/supervision-protocols/agy-acp.md`, supervision model `persistent`) rather than standalone `agy`'s Stop-hook park (`autoarm`).
Antigravity ACP asks before it executes a workspace's `.agents/hooks.json` hooks unless that directory is already trusted in `$GEMINI_HOME/antigravity-acp/trusted_workspaces.json`, and T3 surfaces that prompt as a `user_input` pending request on the thread, which the watcher escalates as a `blocked` wake like any other.
For a ship or scout worker in a project worktree (especially a Firstmate worktree, whose tracked `.agents/hooks.json` holds the supervisor's own hooks), decline it with [`bin/fm-t3-answer.sh`](../bin/fm-t3-answer.sh) choosing `deny` so the worker never runs primary hooks.
For a primary or secondmate home running inside T3 Antigravity ACP, trust the home (`trust` via [`bin/fm-t3-answer.sh`](../bin/fm-t3-answer.sh) or T3 Code) so the `PreToolUse` seatbelts in `.agents/hooks.json` run.

## Current lifecycle and safety

Spawn matches the project (the home, for a secondmate) by real path against T3's live projects, creating one titled `fm-<directory name>` with `t3_project_create` when absent, and leases the worktree for a worker.
It then launches an idle thread with `t3_thread_launch` (the workspace strategy and branch, `full-access` runtime mode, the model selection, and for [pi and agy](#pi-workers), at a later point in the spawn, the per-thread environment) and reads the thread and its configuration back through the [capability gate](#capability-gate)'s configuration tool; a thread T3 bound to another workspace, runtime mode, instance, model, or option value is archived and the spawn refuses.
For Claude and Codex it installs the harness hooks, records metadata, and installs the [per-directory harness environment](#per-directory-harness-environment); [Pi and Antigravity threads](#pi-workers) use their deferred launch sequence instead.
It then sends the encoded brief (the charter, for a secondmate) as the thread's first message with `t3_thread_send`.
Exact call payloads are owned by `bin/fm-t3-mcp.mjs` and `bin/backends/t3code.sh`.
An idle thread's provider, model, or effort can be switched in place with `bin/fm-t3-mcp.mjs configure --thread <id> --harness <claude|codex|pi|agy> --model <slug|default> [--effort <level|default>] [--instance <id>]`, which validates the target selection against T3's catalog, calls `t3_thread_configure`, and verifies the read-back; without `--harness`, `configure` stays restricted to same-driver moves.

`fm-peek.sh` renders the newest items of the thread's activity view as `[type/status] text` lines followed by a `t3code: status=<status> run=<active run>` line.
T3 pages that view oldest first, so the helper starts from the thread's visible item count to read the tail.
An ordinary metadata-routed `fm-send.sh` text steer becomes a durable steering-inbox record, and its doorbell is a `t3_thread_send` in `auto` mode, which starts an idle thread's next turn or steers the running one.
T3 derives the message id from the client request id within the auth session that sent it and commits a send before it replies, so retries must reuse that id, under the same sign-in, to reach the message T3 already committed.
For ordinary sends and doorbells, the adapter reuses the id stored in a record keyed by thread and text for up to 60 minutes from creation, ending that delivery earlier on confirmation or a typed send refusal.
After that window, identical text starts a new delivery, so verify an older unconfirmed send in T3 Code before resending it.
An accepted delivery's outcome (its request id, `messageId`, `runId`, and `delivery`) is kept for a day as `state/t3code-sends/<request-id>.accepted`, so it can be reconciled against T3's own message and run.
The submit primitive reports `empty` when T3 accepts the message, `unconfirmed` when its reply was lost or T3 answered with a JSON-RPC server error, its catch-all `orchestration_error`, or a tool error without a code, none of which proves the message was not taken, and `send-failed` only for proven non-delivery.
The direct-submit plane of `fm-send.sh` reports `unconfirmed` as exit 3 with any reply expectation kept armed; an inbox steer's exit status still follows the [durable-record contract](../bin/fm-send.sh).
After `unconfirmed`, an unmarked send can reuse its request id by resending identical text within that window; a marked secondmate request is not resent, because a rerun mints a new reply correlation and so a new message.
While the logical delivery still holds its id, a retry that fails for any reason other than T3 refusing the send, including an unreachable server, stays `unconfirmed` and keeps that id.
The away daemon mints a request id for each T3 digest.
It freezes an unconfirmed digest and retries its exact text under that id, with no expiry, until T3 accepts or refuses it, while events that arrive meanwhile wait for the next digest.
Task completion remains a separate worker status event.
Escape and Ctrl-C are both a `t3_thread_interrupt`; Enter is a no-op and Ctrl-U is unsupported.

The control plane ([`agent-control.md`](agent-control.md)) reads the same status table.
`interrupt` is a `t3_thread_interrupt` proven by the thread still reading alive afterwards.
T3 stops its latest active run asynchronously and names it, so the `cancel=` verdict waits on exactly that run: `confirmed` when it reached a terminal status, `not-running` when there was no active run, else `unconfirmed`, even when a later queued run is already terminal or has started meanwhile.
`exit` is a `t3_thread_session` stop on a T3 build that lists that tool, such as the captain's fork; `fm-t3-mcp.mjs status` reports it as `sessionStop`.
T3 ends the running turn and detaches the agent session in one command and keeps the thread and its conversation, so no interrupt or typed exit command comes first, and the next message starts a new session.
A stopped thread still reads alive in the status table because it takes that next message, so the proof is T3's detach result, a read-back with no active run, and the thread still present: `stopped` when T3 detached a live session, `already-stopped` when none was live.
A failed run does not prove session detachment, so readable failed threads go through the same session stop.
One exit request keeps one client request id with no expiry until its outcome is proven, so even a delayed retry after a lost reply under the same sign-in replays T3's original result without stopping a newly opened session; a proven outcome drops the id, because T3 replays a reused id without stopping a session opened since.
An unproven stop reports `exit=unconfirmed`, and the next `exit` is that retry.
On a T3 that does not list the tool, such as upstream T3, `exit` is refused before anything is sent; `interrupt` ends the turn there and teardown archives the thread.
`relaunch` is refused before anything is stopped: a T3 thread keeps its conversation, so a new turn continues the same agent, and a provider or model change through `t3_thread_configure` is a context handoff on that same thread rather than the fresh agent a relaunch promises.

The watcher and `fm-crew-state.sh` use the adapter's [thread status table](#restart-and-liveness-behavior) ahead of harness gates and hook records (source `t3code-native`), so a codex crew settles from T3's status even though codex has no verified hook writer.
Native uncertainty stays unknown instead of falling through to a hook record or rendered fallback.
Watcher re-rings for ordinary records treat that uncertainty like busy, so a due doorbell waits and spends the same busy-deferral budget [`bin/fm-task-inbox-lib.sh`](../bin/fm-task-inbox-lib.sh) owns before a stuck-busy escalation.
The initial `fm-send.sh` doorbell follows that library's best-effort ring contract instead.
A thread's capture stays byte-identical through a long tool call, so before reporting a possible wedge the watcher rechecks the [thread status table](#restart-and-liveness-behavior) and resets its stale timer only for the `running` word.
That deferral is itself bounded by `FM_BUSY_TURN_MAX_SECS`, measured from the latest run boundary T3 records (completion, or start while the run is still active), so a hung run still reaches the possible-wedge alert, and a missing run timestamp never defers.
`wedge_defer_t3code_running` in `bin/fm-watch.sh` owns that consult; all other classified words keep the ordinary escalation ladder, including its declared-wait, worktree-write, and dead-record checks.
T3 launches Claude with the `user,project,local` setting sources, so the worktree `.claude/settings.local.json` busy hooks fire as on every other backend.
A second mate whose home is on another host runs as a thread on that host's own T3 server; [`remote-secondmates.md`](remote-secondmates.md#t3-code-second-mates) defines its sign-in, recovery, and limits.

Cleanup keeps all shared Firstmate safety checks.
Before the slot returns to the pool, or before a secondmate home is removed, teardown interrupts any active run, archives the thread with `t3_thread_organize`, and requires T3 to read back `archived:true` with no active run, so no live thread can act in a slot another task may lease.
T3 detaches the provider session as a separate effect after that read-back, so its Claude, Codex, Pi, or Antigravity process can briefly outlive it: a worker's slot is cleared by teardown's worktree-process reaper, and a secondmate home, pooled or standalone, goes through the same reaper before it is returned or removed, keeping the home and its records when the process scan cannot complete.
Secondmate retirement requires `lsof` to prove the home is quiet; without it, teardown refuses before it archives anything, preserving the thread, home, and records for retry.
If spawn aborts after launching the thread and before T3 accepts its launch brief, including when T3 refuses the brief, cleanup uses the same proven close and keeps the lease when it fails, then prints the manual archive, environment-removal, and `treehouse return --force` steps.
After a proven close it removes the environment files the spawn wrote into the slot or secondmate home, as teardown does, and keeps a worker's lease when that fails.
Spawn freshens a leased slot before launching its thread, so a slot it cannot bring current never gets a thread: a slot that is not clean (uncommitted work or a stale submodule checkout) keeps its lease, and spawn prints the manual `treehouse return --force` step; after any other refresh failure, including an uninspectable worktree or an unreachable origin, the slot is returned.
`t3_thread_launch` has no idempotency key, so a lost launch reply, T3's catch-all `orchestration_error` or a tool error without a code, or a failed binding read-back leaves ownership uncertain: spawn keeps the lease and never retries.
A gate failure before `t3_thread_launch` is requested launched nothing, so spawn returns the lease.
A leased path that fails the worktree isolation check may be the spawning checkout itself, so spawn neither cleans nor returns it and prints the manual `treehouse return --force` step to run once it is inspected.
When the thread id is known, the helper archives it and reports its id and whether it then read back archived with no active run, but the lease stays held either way until it is released by hand.
An unproven launch-brief outcome (a lost reply or a T3 error that can follow a commit) means the brief may already be running, so spawn keeps the task record, lease, and thread, never resends the brief itself, and exits nonzero with the thread to inspect.
An identical brief resend follows the [ordinary-send retention window above](#current-lifecycle-and-safety); verify delivery in T3 Code before resending after that window.
Before returning a retained slot by hand, prove both the archive with no active run and the end of its provider and worktree-owned processes, as teardown does above.
The kill is idempotent, so an already archived thread, or one the verified server no longer has, is the end state, and an unreachable or gate-refused server refuses the teardown rather than returning a slot a live thread still points at.
Archiving keeps the transcript visible in T3 Code; this backend never deletes a thread.
The `fm-` project of a torn-down secondmate home stays in T3 Code pointing at the removed directory until the operator deletes it there, because deleting a nonempty project takes the archived thread's transcript with it.

## Restart and liveness behavior

The T3 thread id, transcript, provider binding, and Treehouse worktree outlive a server connection.
A server restart cancels in-flight runs even though the thread still exists, so a worker whose turn ended without a terminal status line needs a steer.
Thread persistence alone does not prove a live agent.

`bin/backends/t3code.sh` owns one status table over the thread's V2 status, read with `t3_thread_read`:

- A thread with a pending runtime request (`pendingRequestCount`, a question or a permission approval) reads `blocked`, idle/alive, so a wait on a human is never taken for progress.
- `preparing`, `queued`, `starting`, `running`, and `waiting` (the run's post-turn drain) read busy/alive.
- `idle`, `completed`, `interrupted`, `cancelled`, and `rolled_back` read idle/alive.
- `failed` reads unknown/dead.
- An archived thread with no active run, or one the verified server does not have, reads missing.
- An archived thread whose run is still draining is not proven closed, so it reads `unknown unreadable` until the run ends.
- An unreachable server, a refused gate, or a failed read reads `unknown unreadable`, which is never treated as proof that a replacement agent is safe.

Inspect a failed worker's thread error before sending a new turn through its normal steer path.
A new turn continues the same driver and transcript; `fm-control.sh relaunch` remains refused.
Automatic local secondmate recovery treats a failed run the same way: the thread is still readable, so recovery resumes it in place with one recovery turn instead of archiving it and launching a second thread, and the relaunch ledger bounds repeats.
That turn tells the secondmate to re-read its `AGENTS.md` and config first, and startup still delivers its queued config re-read retries, because a resumed conversation does not re-read on its own the way a fresh launch does.
A secondmate thread that reads missing is closed again through the idempotent archive before a replacement thread is launched, and when that close cannot be proven the thread and its record stay as recorded and nothing is spawned; other backends keep their existing best-effort close ([`bin/fm-secondmate-liveness-lib.sh`](../bin/fm-secondmate-liveness-lib.sh)).
Remote secondmate recovery follows the [remote launch-or-recover contract](remote-secondmates.md#liveness-recovery), not this local continuation path.
Teardown still requires a proven archive before returning the worktree.

## Supervisor keep-alive

T3 releases an idle agent session after 30 minutes, and a firstmate whose session is gone stops waking on events until its thread gets a message.
So when a firstmate primary or secondmate runs in a T3 thread, its locked session start pins that thread with `t3_thread_update` action `keep_alive`, and idle never ends that thread's agent session.
Session start captures the supervisor identity while its caller's turn is active, before launching the deferred startup stage.
For a primary discovered by cwd, that capture requires a blocking T3 read; the pin itself remains deferred and uses the captured identity even if the turn has since ended.
It pins only the supervisor thread that [supervisor discovery](configuration.md#away-mode-supervisor-backend-fm_supervisor_backend--fm_supervisor_target) resolves: a secondmate's own thread from its launch environment, or a primary's thread by the cwd match.
A home whose supervisor runs in a tmux, Herdr, or Rex pane makes no T3 call, and a worker thread is never pinned, because `bin/fm-t3-mcp.mjs keep-alive` refuses any thread with a worktree of its own.
Pinning again is harmless and no `/mcp` read reports the pin, so every locked session start sends it and prints one `BOOTSTRAP_INFO` line; the proof is T3's own update result.
T3 keeps the pin on the thread, so a later session in the same thread is pinned too; stop, archive, and `fm-control.sh exit` still end the session.
The cost is one resident agent process per pinned thread.

Only a T3 build whose `t3_thread_update` takes `keepAlive`, such as the captain's fork, offers the pin.
On upstream T3 the session start prints a `T3_KEEP_ALIVE` warning and continues, and that supervisor goes quiet after 30 idle minutes.
Any other failed pin prints the same warning with its reason; after the cause is fixed, `bin/fm-startup-network.sh run --locked 1` from the supervisor's own turn retries it.
Discovery failures also print a `T3_KEEP_ALIVE` warning rather than silently skipping the pin.
Do not rely on unattended T3 supervision until the pin succeeds.

## Push events and polling fallback

T3 accepts an `mcp-client` session only on `/mcp`, so its WebSocket event stream is not available to this credential.
`t3_thread_wait` is itself event-driven on T3's stored run updates, so the watcher's push splice uses it instead: each cycle makes one bounded `fm-t3-mcp.mjs watch` call across the recorded T3 workers.
A new or changed set of pending requests is escalated at once, once per set, as a `blocked` wake that names the question ids and any permission approvals.
Each approval is identified by its `approval_request` activity item, which T3 holds at status `waiting` until it is answered, among the thread's last 100 items, so an approval answered and replaced by another before the next cycle is a new set ([source evidence](verification/runtime-backends.md#permission-approvals-in-the-activity-view)).
When a thread's requests are answered, the call returns its marker clear without waiting for the run to finish.
Otherwise the call waits on each thread's exact active run and returns as soon as one turns terminal, so the poll loop reconciles that turn without waiting out its interval; with no active run it sleeps the interval instead of re-arming.
The poll loop, its wedge timer, and the `FM_BUSY_TURN_MAX_SECS` bound on a running thread remain the backstop, and a server the call cannot read drops the cycle to plain polling.
Secondmate threads stay off the splice, as on Herdr.
In a home that also records Herdr or Rex workers, that backend keeps the push wait and the T3 workers stay on the poll loop, so adding a T3 task never slows Herdr or Rex escalation.

Read and answer a worker's pending questions with [`bin/fm-t3-answer.sh`](../bin/fm-t3-answer.sh), which uses T3's pending-request tools (see the [capability gate](#capability-gate) for the two generations).
Those tools list and answer questions only; a permission approval is visible through `t3_thread_read`'s activity view as an `approval_request` item, which is how the wake identifies it, but no `/mcp` tool answers it, so it is surfaced as a count and answered only in T3 Code itself.

<a id="away-mode"></a>

## Away-mode supervisor support

The away daemon can supervise a captain that runs inside a T3 thread.
[`configuration.md`](configuration.md#away-mode-supervisor-backend-fm_supervisor_backend--fm_supervisor_target) owns discovery precedence and the explicit-selection and credential prerequisites.
T3 puts nothing about the thread into the agent's environment, so eligible discovery matches this home's real path to a live project's `workspaceRoot`, lists its threads with an active run through every `t3_thread_list` page, and selects the one unarchived thread with no worktree of its own.
A forked conversation counts; a delegated subagent does not.
Multiple matching threads print an ambiguity diagnostic naming their ids and fall through to the legacy tmux fallback, as do no matches or an unreachable server.
Resolve ambiguity by explicitly setting both `FM_SUPERVISOR_BACKEND=t3code` and `FM_SUPERVISOR_TARGET` to the intended thread id.
Injection is a `t3_thread_send` only into a settled supervisor thread, one the [thread status table](#restart-and-liveness-behavior) reads idle/alive with no pending request; any other row, including `blocked` and an unreadable thread, defers the digest exactly as a busy pane does on every other backend.
An unknown native busy verdict defers new-turn delivery but does not prove that work resumed.
Away housekeeping keeps an overdue stale alert pending and buffers one possible-wedge report while the verdict remains unknown, including a failed run or a transient thread-read failure.
Within the same away session, delivered warnings stay suppressed while the same unknown condition persists.
The [stale-artifact lifecycle](../.agents/skills/afk/SKILL.md#stale-artifact-lifecycle) owns session-boundary cleanup and recheck-window resets.
Refreshing a live daemon preserves the queue and episode markers; a failed start restores the previous queue and episode markers.
Confirmed busy activity, a missing thread, or an idle verdict after the unknown condition was reported clears the stale and reported markers without another report, so a later unknown condition can report again.
Declared external-wait rechecks also survive native uncertainty; the worker's declaration still controls their cadence.
`stale_window_is_busy` and `housekeeping` in `bin/fm-supervise-daemon.sh` own stale tracking; `fm_afk_clear_stale_artifacts` in `bin/fm-afk-start.sh` and the launcher in `bin/fm-afk-launch.sh` own queue discard and startup rollback.
`tests/fm-backend-t3code.test.sh` covers retention, deduplication, and re-arming across native restart.
Only `bin/fm-afk-launch.sh start-native` launches the daemon here, as the captain's own tracked background job; `start` refuses because T3 hosts no terminal to create.
A secondmate spawned on this backend carries its supervisor identity in its environment, so its own daemon needs no discovery.

## Switching back to Herdr

Write `herdr` to `config/backend` and every new spawn uses the Herdr backend again.
In-flight tasks keep the backend recorded in their own `state/<id>.meta`, so they are supervised and torn down through T3 Code until they finish.

## Moving a task from the pre-V2 transport

A home that used the earlier HTTP dispatch transport needs the `/mcp` credential first: run the [sign-in](#sign-in), which replaces the old bearer in `config/t3code-token`.
Keep each task's recorded thread id and use normal steering and teardown after sign-in; [`verification/runtime-backends.md`](verification/runtime-backends.md#adapter-wiring-on-linux) records the pre-V2 thread-read evidence.
If a task's thread no longer reads back, release the task by hand:

1. Archive the task's thread in T3 Code and satisfy the [cleanup proof above](#current-lifecycle-and-safety) before releasing its worktree or home.
2. For a worker, undo the per-worktree environment with `bin/fm-t3code-codex-env.sh cleanup <worktree>`, then remove `.claude/settings.local.json` and, unless the project tracks it, `CLAUDE.local.md` from the worktree.
   Skipping this hands the next holder of the slot a hidden `.codex/config.toml` overlay carrying the dead task's environment, and refuses the next T3 Codex spawn there.
   For a secondmate, release its own tasks in this same order, then run `bin/fm-t3code-codex-env.sh cleanup <home>`, remove the keys `FM_T3CODE_ENV_KEYS` lists, and `FM_T3CODE_ENV_KEYS` itself, from the home's `.claude/settings.local.json`, keeping the home's own entries, and remove the `config/t3code-token` symlink before releasing the home.
3. For a worker, return its slot with `treehouse return --force <worktree>` from its project.
   A secondmate has no separate task worktree, but its home may itself be leased: preserve its durable records and unlanded work, then return a pooled home with `treehouse return --force <home>` from the Firstmate code root, or remove a standalone home by hand.
   Remove its line from the parent's `data/secondmates.md`.
4. Remove the task record, `state/<id>.meta`, and its other `state/<id>.*` files.

## Active limits

- T3 Code remains experimental and runs only `claude`, `codex`, `pi`, and `agy`; `pi-signed`, `cursor`, and every other harness are refused.
- [Pi and Antigravity threads](#pi-workers) (workers and local secondmates) require per-thread launch environment support; a [remote second mate](remote-secondmates.md#t3-code-second-mates) on T3 runs only Claude or Codex.
- A non-empty `config/crew-exclude-tools` refuses a T3 spawn: T3 owns the provider command, so Firstmate cannot add Claude's `--disallowedTools` or Pi's `--exclude-tools` flag.
- T3 starts the agent at `full-access` with its provider instance's account and environment, so a spawn refuses `config/claude-permission-mode=auto` for `claude`, `config/codex-approval-mode=approve-for-me` or `config/codex-permission-mode=restricted` for `codex`, `config/launch-env-allowlist`, a worker account pin or a [declared Claude account list](configuration.md#several-claude-accounts-configclaude-accounts) entry, and a raw launch command; select the account through `config/t3code-instances` instead.
- T3 owns the Claude provider command, so Firstmate cannot add its command-line prompt-suggestion, feedback-draft, or attribution controls; configure equivalent provider-instance settings in T3 when those policies are required.
  Unless `config/keep-ai-trailers` is present, the per-worktree environment selects Firstmate's Git commit hook to strip known AI trailers, including on T3 workers.
- T3 also owns the Codex provider command, so Firstmate cannot apply the pane-backed worker's hook-disable or turn-end notify options.
  Firstmate's pane-backed hook-trust workaround therefore does not apply; supervision uses T3's [thread status table](#restart-and-liveness-behavior).
- For `exit` availability and the `relaunch` refusal, see [Current lifecycle and safety](#current-lifecycle-and-safety).
- The WebSocket event stream is not available to an `mcp-client` credential; the [run wait](#push-events-and-polling-fallback) stands in for it.
- A permission approval cannot be answered through `/mcp`; it waits for T3 Code itself.
- Request-id deduplication holds within one T3 auth session only: every sign-in starts a new session, so resending an unconfirmed send or retrying a frozen away-mode digest after the captain signs in again can deliver it twice; verify such a message in T3 Code first.
  Likewise, retrying an unconfirmed `exit` after a fresh sign-in can stop a newly opened session rather than replay the original stop; inspect the thread and reconcile its session state before retrying.
- A tracked `.codex/config.toml` that already defines `[shell_environment_policy]` is refused by file and table name before a slot is leased.
- While a tracked Codex overlay is installed, do not edit that file or clear its `skip-worktree` flag; configuration changes require cleanup first.
- Shell typing and Ctrl-U are unsupported; runtime Escape and Ctrl-C still interrupt the turn.
- T3-hosted supervision requires the [supervisor keep-alive](#supervisor-keep-alive).
- A Codex supervisor has no away mode on this backend because it has no tracked background tool for `start-native`, and T3 has no terminal for `start` to create.
- T3 checkpoints each turn as hidden refs under `refs/t3/orchestration-v2/checkpoints/` in the project clone; they are never pushed and do not affect the landed-work test.

## Regression entry points

```sh
bin/fm-test-run.sh tests/fm-t3-mcp.test.sh tests/fm-backend-t3code.test.sh
bin/fm-test-run.sh tests/fm-backend.test.sh tests/fm-daemon.test.sh tests/fm-control.test.sh
FM_CONFIG_OVERRIDE=<home>/config bin/fm-test-run.sh tests/fm-backend-t3code-live-e2e.test.sh
FM_T3CODE_PR_TOOLS_LIVE=1 FM_CONFIG_OVERRIDE=<home>/config bin/fm-test-run.sh tests/fm-backend-t3code-pr-tools-live-e2e.test.sh
```

The portable entry points cover the T3 adapter against a [fake `/mcp` server](../tests/t3-fake-server.mjs) and fake Treehouse, plus the shared backend, daemon, and control behavior.
The live guard spends no model tokens and changes nothing on the server: it checks the gate, the project catalog, and a typed missing-thread read against the server the configured credential names, and skips cleanly without one.
Set `FM_T3CODE_LIVE_E2E=0` to disable it or `FM_T3CODE_LIVE_E2E=1` to require it; the shared `FM_LIVE` override also applies.
The pull-request-tool guard is opt-in because it spends model tokens: it launches one scratch Claude thread that links, lists, and unlinks an old merged PR, and archives that thread afterwards.
[`verification/runtime-backends.md`](verification/runtime-backends.md#t3-code) records the dated live results.
