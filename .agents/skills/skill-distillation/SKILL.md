---
name: skill-distillation
description: >-
  Load when a finished ship or scout's report or journal shows a reusable, multi-step domain procedure that workers will need again, when the captain asks to distill, approve, reject, list, pin, or archive local skills, or when reviewing local skills for staleness.
user-invocable: false
metadata:
  internal: true
---

# skill-distillation

A distilled skill is a user-owned, local, untracked skill under the active home clone's `.agents/skills/<name>/`, the same destination the `stow` skill's offload flow defines.
It gives workers a recurring domain playbook only when its trigger fires, instead of taxing every session through `AGENTS.md`, `data/learnings.md`, or a project's committed memory.
`bin/fm-skill-distill.sh` owns staging and approval, `bin/fm-skill-curator.sh` owns usage, staleness, and archival, and `bin/fm-local-skill-lib.sh` owns the record layout; their headers own every flag and path.

## When to propose one

Propose a draft only when all of these hold:

- The finished task's `data/<id>/report.md` or `journal.md` contains a procedure of several concrete steps, not a single fact.
- The procedure is expected to recur across future tasks, such as a toolchain quirk workaround, a migration checklist, or an API rate-limit routine.
- A one-line, condition-stated trigger exists, and a session that never meets it loses nothing by not loading the skill.
- No stronger owner fits under `AGENTS.md` section 6: a one-line fact stays a learning, knowledge useful to almost every contributor of one project is the captain's hand edit to that project's `AGENTS.md`, and a project-intrinsic procedure may instead ship as a project-level skill through that project's delivery mode.
- Knowledge general to every Firstmate user is not a local skill; it routes to shared tracked material only under this home's firstmate-repository publication authority.

## Draft, approve, install

1. Run `draft <task-id> <name> --description "<trigger>"`, then read the printed source files and write the body yourself, or pass the finished body with `--body-file`.
   The body holds only the reusable steps: no task chronology, branch names, temporary paths, credentials, customer data, or other private evidence.
   The description is the skill's entire trigger, so state it as a condition ("Load when ...").
2. Show the captain the draft with `show <name>` and ask in plain chat for approval of that named draft.
   A diagnostic finding, a report recommendation, or your own judgment is never approval.
3. Run `approve <name>` only after the captain's explicit word for that draft; run `reject <name>` when the captain declines.
   Approval re-checks the draft, refuses a tracked or existing destination, and leaves nothing behind on failure, so never work around a refusal by writing the skill by hand.
4. A newly installed skill is listed by harnesses that scan the filesystem at session start, so it reaches workers spawned after installation.

Never distill autonomously, never install without that approval, and never write a distilled skill into tracked `.agents/skills/` content or public `skills/`.
The `/stow` pass itself still never writes a skill; when a stow sweep notices a distillation candidate, it surfaces the proposal, and this flow installs it only after approval.

## Staleness and archival

`stale` is read-only: it lists unpinned local skills idle at least the threshold, counting the skill file's edits, recorded uses, and any task brief that names the skill.
Record `used <name>` when you put a local skill to work outside a brief, so an actively used skill does not look idle.
Report stale skills to the captain as a list with their idle days, and run `archive` only on the captain's request, either for named skills or with `--stale`.
Archival moves a skill into this home's `data/` and never deletes it; `restore` brings the newest archived copy back through the same checked install path.
Pin a skill the captain wants kept regardless of use; `archive` refuses pinned skills.
