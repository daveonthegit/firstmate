---
name: lessons-loop
description: >-
  Turn mistakes that recur across finished tasks into captain-approved checks, skills, or learnings.
  Load on a `check: lessons due:` wake, when the captain asks what the fleet keeps getting wrong or to review lessons, when the captain answers a lesson proposal, and when filling a ship or scout brief.
user-invocable: false
metadata:
  internal: true
---

# lessons-loop

Every ship and scout worker leaves a structured `## Lessons` block in its task journal: what went wrong or cost an extra round, the root cause, the cheapest deterministic check that would have prevented it, and one canonical theme tag per entry.
This skill closes the loop: a mistake that recurs across tasks becomes a proposal the captain approves, and an approved proposal becomes a check, a skill, or a learning so later work stops repeating it.
`bin/fm-lessons.sh`'s header owns the block format, the clustering rules, the review ledger, and every command's exact behaviour; `bin/fm-brief.sh` owns what workers are told.

## Hard boundary

Never apply a lesson on your own authority.
The digest produces proposals only; nothing lands in a project, a skill, `data/learnings.md`, a brief template, or this repository until the captain approves that specific proposal.
The captain's approval then starts the ordinary path for its kind, with every gate of that path intact.

## Review pass

The watcher repeats a `check: lessons due:` or lessons scan-failure wake at most once every 24 hours while the condition persists, so a deferred review waits up to a day for its reminder.

1. Run `bin/fm-lessons.sh digest --new` and read every theme it prints, including each source's prevention text.
   The date records acknowledgement of evidence.
   Before calling a remedy ineffective, verify it was approved and enforced for the new source tasks when they ran.
2. Read source journals when the digest is insufficient and discard themes whose evidence does not establish a recurring mistake.
3. For each remaining theme, choose the cheapest remedy that would have prevented every listed source:
   - **Check task** - when a deterministic check (a test, lint rule, script guard, CI step, or a runnable brief gate where the home supports one) can catch it; propose a ship task in the project the sources share, or in this repository when the mistake is firstmate's own process.
   - **Skill** - when the fix is a repeatable multi-step procedure rather than a single check; propose it through the approval-gated skill-distillation flow when this home has one, otherwise as a ship task that adds the skill.
   - **Learning** - when it is a fleet-local operational fact firstmate itself must remember; propose the `data/learnings.md` entry text, written under the `stow` skill's curation contract once approved.
   Prefer a check over a skill and a skill over a learning, because a check enforces itself while a learning depends on someone reading it.
4. For each proposed theme, use `captain-hold-lifecycle` to file a captain-held backlog task.
   Before presenting it, persist the canonical theme tag, project scope, exact remedy, remedy kind, and source task references in its task body.
   Match existing proposals by their persisted canonical theme tag and project scope.
   If a matching proposal is still held, add the new references to its note and preserve the proposal awaiting approval.
   If a matching approved fix is queued or in flight, attach the evidence to that work item's note and skip making a new proposal.
   After a rejected or closed proposal, create a new task ID for a recurrence that needs a fresh decision.
5. Run `bin/fm-lessons.sh mark-reviewed <theme:task:digest>...` with the exact review pairs printed for evidence you considered and either proposed, attached, or deliberately discarded.
   In the captain message, say why you discarded each discarded theme.
6. Send the captain one batched message with the mistake in plain language, task count, exact proposed remedy, and recommendation for each decision.
   Follow AGENTS.md section 9 for wording and keep theme tags and task IDs out of captain chat unless needed.

## When the captain answers

Read the persisted proposal before recording the answer and route only the remedy and scope the captain approved.
Reserve attended chat for proposals that have different settlement actions, such as when approval releases a held check or skill task for implementation and rejection closes it.
Those proposals are ineligible for keyed settlement and interactive Bearings cards.
Record the captain's actual words with `bin/fm-captain-hold.sh answer`, using `--release` for approval before following ordinary intake and dispatch, and the normal close path for rejection.
For a decision-only proposal, either answer closes the hold, so the normal close path is also available through keyed settlement.
Read an answer already recorded by keyed settlement and route approved learnings or skill distillation through their existing owners.
For a Bearings board answer, follow the `bearings` skill's board-wake sequence so the approved remedy is routed before the wake is acknowledged.

## Before briefing a ship or scout

Before filling the brief's `## Firstmate spec`, look up approvals by project and work scope in `data/learnings.md`, `data/captain.md`, and existing backlog decision records, including the configured Done archive when present.
Put a short list of applicable, already-approved lessons or checks in the spec so the worker can apply them from the start.
The worker records its finishing Lessons block in its own journal and uses the `template` and `check` commands.
Firstmate can use fleet recall to find evidence when available and carry approved checks into the project's completion gates.
Use review-convergence findings as lesson evidence when workers record them in completed journals.

## Off-cadence requests

When the captain asks what keeps going wrong, run `bin/fm-lessons.sh digest` (without `--new`) for the whole history and answer from it, then offer the review pass above for any theme not yet proposed.
