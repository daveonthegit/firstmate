---
name: lessons-loop
description: >-
  Turn mistakes that recur across finished tasks into captain-approved checks, skills, or learnings.
  Load when `bin/fm-lessons.sh due` prints a due line on a heartbeat, when the captain asks what the fleet keeps getting wrong or to review lessons, and when the captain answers a lesson-theme proposal.
user-invocable: false
metadata:
  internal: true
---

# lessons-loop

Every ship and scout worker leaves a structured `## Lessons` block in its task journal: what went wrong or cost an extra round, the root cause, the cheapest deterministic check that would have prevented it, and theme tags.
This skill closes the loop: a mistake that recurs across tasks becomes a proposal the captain approves, and an approved proposal becomes a check, a skill, or a learning so later work stops repeating it.
`bin/fm-lessons.sh`'s header owns the block format, the clustering rules, the review ledger, and every command's exact behaviour; `bin/fm-brief.sh` owns what workers are told.

## Hard boundary

Never apply a lesson on your own authority.
The digest produces proposals only; nothing lands in a project, a skill, `data/learnings.md`, a brief template, or this repository until the captain approves that specific proposal.
The captain's approval then starts the ordinary path for its kind, with every gate of that path intact.

## Review pass

1. Run `bin/fm-lessons.sh digest --new` and read every theme it prints, including each source's prevention text.
   A theme marked with a last-review date recurred after an earlier decision, so treat it as evidence the earlier remedy did not hold.
2. Discard noise before proposing anything: a keyword-only group that is not one real mistake, or a theme already enforced by a check that the evidence shows is now passing.
   Read a source journal when the one-line digest is not enough to judge.
3. For each remaining theme, choose the cheapest remedy that would have prevented every listed source:
   - **Check task** - when a deterministic check (a test, lint rule, script guard, CI step, or a runnable brief gate where the home supports one) can catch it; propose a ship task in the project the sources share, or in this repository when the mistake is firstmate's own process.
   - **Skill** - when the fix is a repeatable multi-step procedure rather than a single check; propose it through the approval-gated skill-distillation flow when this home has one, otherwise as a ship task that adds the skill.
   - **Learning** - when it is a fleet-local operational fact firstmate itself must remember; propose the `data/learnings.md` entry text, written under the `stow` skill's curation contract once approved.
   Prefer a check over a skill and a skill over a learning, because a check enforces itself while a learning depends on someone reading it.
4. File each proposal as its own backlog task with id `lesson-<theme>` and hold it for the captain through `bin/fm-captain-hold.sh hold`, with the reason naming the remedy kind and the evidence count.
   If that task already exists and is still held, update its note with the new evidence instead; if it was finished, reopen it with the new evidence and hold it again.
5. Run `bin/fm-lessons.sh mark-reviewed <theme>...` for the themes you proposed or deliberately discarded, so they resurface only when a new task reports them again.
   Discarded themes are still marked, and your captain message says why each was discarded.
6. Send the captain one batched message: each proposed theme in plain language, how many tasks hit it, the proposed remedy and its kind, and a recommendation; ask for a decision per theme.
   Follow AGENTS.md section 9 for wording; theme tags and task ids stay out of captain chat unless the captain needs them.

## When the captain answers

Record the answer through `captain-hold-lifecycle` first.
Then route an approved proposal through its normal path: a check or skill task goes through ordinary intake and dispatch, and a learning is written with inspect-then-update.
Until an approved check is enforced, carry its rule into the `## Firstmate spec` of every brief it applies to, so new work reads the lesson before it starts.
A rejected proposal is finished; its theme stays marked reviewed and returns only with new evidence.

## Off-cadence requests

When the captain asks what keeps going wrong, run `bin/fm-lessons.sh digest` (without `--new`) for the whole history and answer from it, then offer the review pass above for any theme not yet proposed.
`bin/fm-lessons.sh tags` shows the existing tag vocabulary when judging whether two themes are the same mistake.
