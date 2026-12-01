# Spec: {client} / {task-slug}

- Linear issue: {issue URL}
- Repo: {repo_root} · module: {module_path or "repo root"} · tier: {A|B|C}
- Data class: {internal|client-confidential|restricted}
- Routing: clarity={low|med|high} blast={low|med|high} failure-cost={low|med|high} → {T0|T1|T2|T3}
- Branch: agent/{client-slug}-{task-slug}

## Task

{One concrete paragraph. Reference the artifact explicitly: "per the
checklist attached to the Linear issue (also saved at {path})". State the
user-visible outcome, not implementation steps.}

## Definition of done

- [ ] {Concrete, verifiable outcomes — one per line}
- [ ] `./gates.sh` passes in the worktree (monorepo: run from repo root)
- [ ] `{absolute-worktree-root}/.agent/SUMMARY.md` written: what changed, gate
      results, assumptions encountered beyond this spec{, drafted
      share-with-client message}. That path is the WORKTREE ROOT, spelled
      absolutely on purpose — in a monorepo your working directory is the
      module, and a relative `.agent/` lands there instead, where the
      orchestrator's completion watch never sees it (LYS-493). Spec-writer:
      substitute the real absolute path when instantiating this template.
- [ ] STOP at the branch. Do not merge, do not push to main, do not deploy.
- [ ] Final step, after everything above: **commit your work to the branch**, then
      run `~/code/agent-workflow/bin/announce-done.sh {client-slug}/{task-slug} finished`
      (or `gates-failed` if gates are still red after your one retry). A branch
      with uncommitted work is not done — there would be nothing to push (LYS-482:
      a worker announced `finished` over an empty branch). "Stop at the branch"
      is satisfied by committing and stopping, not by leaving the work in the
      working tree. Before announcing, confirm both halves yourself:
      `git log --oneline` shows your commit(s), and the SUMMARY.md path above
      exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make
  the conservative judgment call and record it in .agent/SUMMARY.md.
- Follow AGENTS.md. Minimal diff: touch nothing unrelated to the task.
- {Repo-specific constraints from AGENTS.md "What NOT to Do"}
- If gates fail: fix using the failure output, retry ONCE. If still
  failing, stop and write what you tried and the remaining failure to
  .agent/SUMMARY.md.

## Canonical examples

- {path} — {what pattern to imitate from it}

## Assumptions (made by the spec-writer — review these first)

1. {ambiguity} → chose {resolution} because {reason}
