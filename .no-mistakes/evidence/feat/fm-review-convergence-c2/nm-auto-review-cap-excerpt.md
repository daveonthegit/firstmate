Three firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  Firstmate applies `ask-user-authority` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with `no-mistakes axi respond` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass `--yes` (or `-y`) to `no-mistakes axi run` or `no-mistakes axi respond`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.
- Review convergence: count each accepted `no-mistakes axi respond --action fix` for the Review step as one fix round, using the recorded Review decisions and excluding refused responses.
  Apply this cap only to the Review step. Follow the active gate help for every other step.
  Preserve settled Review dispositions and avoid reselecting resolved defects.
  A materially new failure remains eligible for a fix even when its bug class was flagged before.
  Read the Review history with `no-mistakes axi rounds --step review` when the installed version supports it.
  Otherwise reconstruct the count and decisions from the gate output's recorded dispositions and your earlier accepted Review responses.
  Match prior dispositions by finding content to account for current gate IDs.
  A prior fix selection records a decision to repair the defect.
  Use the active Review result to determine whether it was resolved.
  Put every selected current ID in `--findings`, including previously selected findings that still need repair. Put every remaining undecided current ID in `--ignore`. Omit an unselected finding only when its content already has a recorded Review disposition.
  A new defect that reuses an old ID still needs a disposition.
  After 3 Review fix rounds, select ordinary Review findings for fixes only if they would lose data, leak access or personal data, or break a requirement the captain's intent already accepted.
  Select an authorized repair again when the active Review result still reports the qualifying defect, even if its finding content is unchanged.
  Send `--action approve` under the cap only when the Review gate requires only ordinary finding dispositions and the active Review result shows no qualifying defect remaining.
  Follow the active Review gate help for incomplete coverage or open reviewer questions. Any validation override requires separate authorization.
  The cap never changes the ask-user rule above: an ask-user finding is escalated at every round, never approved past or ignored.
