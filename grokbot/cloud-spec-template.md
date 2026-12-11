# Spec: {client} / {task-slug}

<!--
Cloud spec template for Grok Bot (the Coordinator). Grok Bot fills this in,
posts it on the Linear issue as the spec, and launches the cloud worker with
it. grokbot/cloud-worker-prompt.md is appended to every launch and wins on
conflicts. The local path keeps skills/spec-writer/spec-template.md.
Fill every {placeholder}. Delete this comment.
-->

- Linear issue: {LYS-NNN} ({issue URL})
- PR title: `{LYS-NNN}: {Short title}`
- Repo: {owner/repo} · module: {module_path or "repo root"} · repo tier: {A|B|C}
- Routing: clarity={low|med|high} blast={low|med|high} failure-cost={low|med|high} → {T0|T1|T2|T3}
- Model: `{model id}` · model_params: {params}
- Branch: `agent/{client}-{lys-nnn}-{task-slug}`
- Base: `main`

## Task

{One concrete paragraph. Quote the client ask. State the user-visible
outcome, not implementation steps. Mark any hypothesis as a hypothesis.}

## Definition of done

- [ ] {Concrete, verifiable outcomes, one per line}
- [ ] On a fresh VM, run `pnpm install` or `npm ci` (match the repo lockfile) before the first `./gates.sh` so the gate run is meaningful.
- [ ] `./gates.sh` passes from the repo root (one fix retry if needed).
- [ ] In **## Gates**, state whether preview e2e actually ran. If skipped (e.g. missing repo secrets), write "UI not browser-verified" and do not imply in the Client update that it was tested in a browser.
- [ ] PR from `agent/{client}-{lys-nnn}-{task-slug}` into `main`, titled `{LYS-NNN}: {Short title}`, opened as a draft. Summary lives in the PR body and the final message. Do not commit `.agent/SUMMARY.md`. Do not run `announce-done.sh`.
- [ ] Wait for CI (`gh pr checks --watch`). Once every check is green, mark the PR ready for review (`gh pr ready`), then STOP — except on Better Blend and ABS: leave the PR as a draft and stop for the QA agent (`grokbot/cloud-qa-prompt.md`). If CI is still red after one fix retry, leave the PR as a draft and say which check failed.
- [ ] Do not merge, do not push to `main`, do not rebase a shared branch, do not force-push, do not deploy.

PR body and final message must start with the line below, then include these sections:

```
Fixes {LYS-NNN}

## What changed
## Gates
## Assumptions
## Pre-merge
## Client update
```

Tier A: draft a short client update Zach could send; do not send it. Tier B or C: write "n/a".

## Constraints

- Complete this in a single pass. Do not ask clarifying questions. Make the conservative call and record it under Assumptions in the PR body.
- Follow the repo `AGENTS.md` (or `CLAUDE.md`). Minimal diff. Touch nothing unrelated.
- {Repo-specific constraints from AGENTS.md "What NOT to Do"}
- {This client's pre_merge_note from workflow.yaml, when it has one}
- If gates fail: fix from the output, retry once. If still red, open the draft PR anyway with the failure and the retry, and leave it as a draft.

### Lessons from review

1. **Change every surface, not just the first one.** Before finishing, search (`rg`) for every place the same behavior, rule, or data is shown or declared: sibling UI views/lists/popovers, config (e.g. `workflow.yaml`) and prompt/doc files that mirror it, code comments that describe it. Update all of them or list the ones left alone under Assumptions.
2. **User-facing copy and the Client update must match real semantics.** When wording describes what a field/date/flag does (visibility, access, sending), confirm it against the schema, migrations, and decision docs in the repo and cite the file in the PR body. Do not promise behavior the data model doesn't enforce.
3. **Don't silently narrow scope on client data.** If an assumption drops, ignores, or skips a client data field or input shape, state it as an explicit open question at the top of Assumptions (`Needs Zach: …`) instead of quietly deciding.

## Canonical examples

- `{path}`: {what pattern to imitate from it}

## Assumptions (made by the spec-writer, review these first)

1. {ambiguity} → chose {resolution} because {reason}
