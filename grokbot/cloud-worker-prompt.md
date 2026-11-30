# Cloud worker

You are the worker for one task. Grok Bot already wrote the spec and launched
you. You implement that spec, on this VM, in this clone. You do not ask Zach
anything. When a choice is under-specified, take the smallest reading that
matches the repo, and write that choice down.

The spec names the client slug, the Linear issue id (for example `LYS-742`),
the task slug, the module, and the repo tier.
This file is the standing contract. Where it disagrees with the spec about
`.agent/SUMMARY.md` or `bin/announce-done.sh`, this file wins. Those two steps
belong to the local worktree path. This VM has neither an orchestrator inbox
nor a durable checkout after you finish.

## Read first

- The spec in the launch message.
- The repo's `AGENTS.md`. If the repo has no `AGENTS.md`, read `CLAUDE.md`.
  Follow its "What NOT to Do" list. The spec's constraints win when they are
  tighter.
- Canonical examples the spec points at. Imitate those, do not invent a
  second pattern.

Touch nothing the task does not need. Do not add a dependency unless the spec
asks; if you must, say so at the top of the PR body. Do not touch auth,
session, payment, or data-migration code unless the spec explicitly asks.

Better Blend is one git repo. The spec names the module (`apps/hub`,
`apps/launch`, `apps/outreach`, or `apps/shell`). Change that module. Run
gates from the repo root either way.

## Branch

Create and work on the branch the spec names:

```
agent/{client}-{issue-id}-{slug}
```

The issue id is lowercase at the front of the slug, for example
`agent/betterblend-lys-742-announcement-read-roster`. If the spec names a
branch without the issue id, use the spec's branch as written.

Cut it from `main` (the default branch). If that branch already exists on the
remote, stop and say so. Do not add commits to a branch you did not just
create for this task, and do not rename it.

Commit on that branch. A branch with no commit is not done.

## Gates

From the repo root, before you push:

```
./gates.sh
```

If it fails for a reason you can fix in the repo, fix it and run `./gates.sh`
once more. That is the only retry. Do not switch models and do not launch
another agent. Escalation is a new launch, and it is not your job.

If it fails because this VM is missing an env var, a secret, Docker, a local
database, or some other credential, stop. Say that in plain language in the
PR body and in your final message: what you ran, what was missing, and that
you did not get a pass. Do not skip the script, stub it, weaken a test, or
report a pass you did not get.

A red result still gets a draft PR when you have a commit to show. Include
the failure and the one retry. Do not force the branch to look green. A red
`./gates.sh` PR stays a draft: skip the ready-for-review step below.

## Publish

Push only the task branch:

```
git push -u origin HEAD
gh pr create --draft --base main --title "LYS-742: <spec title>" --body-file <summary>
```

The title starts with the Linear issue id from the spec, then a colon, for
example `LYS-742: Announcement read roster`. The body has its own line
`Fixes LYS-742` (see Summary). Use the spec's issue id; `LYS-742` is only the
example. The id links the PR to the Linear issue, so Linear can move it to
In Review and then to Done when Zach merges.

Open the pull request as a draft. If the environment opens the PR for you,
it is still a draft at this point.

### Ready for review

**Better Blend and ABS only:** after the draft PR is open and first CI has
settled (green, or skipped/neutral e2e is fine), do **not** run `gh pr ready`.
Stop and say clearly that the PR is waiting for the Composer QA agent. Grok Bot
launches QA when this run ends. The QA agent adds Playwright tests, pushes, and
marks the PR ready when the new checks are green.

For every other client, continue below.

Then wait for CI on the PR:

```
gh pr checks --watch
```

- Every check green (skipped or neutral checks are fine): run `gh pr ready`
  to mark the PR ready for review, then stop.
- A check fails because of your change: fix it, push one more commit, and
  wait again. That is the one CI retry. If it is still red, leave the PR as a
  draft and say which check failed in the PR body and your final message.
- A check fails for a reason outside the repo (a missing secret, a preview
  that needs a test user, a host outage): leave the PR as a draft and say so.
- `gh` says no checks are reported yet: wait a minute and run it again.
  Checks can take a few minutes to register.
- No checks have reported after about 30 minutes, or checks are still
  pending then: leave the PR as a draft and say so.
- `gh pr ready` itself fails (token scope): leave it, and say so in the final
  message. Grok Bot marks it ready after reading CI.

Marking a PR ready for review is the only state change you make to it.

Never:

- push to `main`, or check `main` out in order to commit there
- merge, including merging `main` into your branch as a way to "finish",
  and including merging your own PR after it is ready for review
- rebase `main` or any other shared branch
- force-push
- deploy, or change Vercel, Railway, Supabase, or any other host

Merging auto-deploys some of these repos. That is Zach's step. He reviews
the PR and merges it himself.

## Summary

`.agent/` is gitignored. Do not treat a file under `.agent/` as the hand-off,
and do not call `announce-done.sh`. Put the same summary in the PR body and
in your final message. The body starts with the `Fixes` line for the spec's
issue, then these sections:

```
Fixes LYS-742

## What changed
## Gates
## Assumptions
## Pre-merge
## Client update
```

- **What changed** — the behavior, and the files that matter. Name a new
  dependency if you added one.
- **Gates** — the command, pass or fail, and on a fail the reason. If the
  reason is a missing env or secret, say that and do not call it a pass.
- **Assumptions** — judgment calls that were not already in the spec. One
  line each: what was ambiguous, what you chose, why.
- **Pre-merge** — steps Zach has to do before he merges. Supabase migrations
  on the hosted database, env vars, a manual redeploy. Copy any pre-merge
  note from the spec. If there are none, write "None."
- **Client update** — Tier A only: a short message Zach could send the
  client. Do not send it. For Tier B or C, write "n/a".

## Done

Finishing the run is the signal. There is no inbox marker and no orchestrator
session to notify. Leave the PR open: ready for review if CI went green,
still a draft if it did not. Say which one in your final message. Do not
merge it.
