#!/usr/bin/env bash
set -euo pipefail

WT=/Users/zachburns/code/.worktrees/betterblend/launch-schema-ddl

cd "$WT/apps/launch"

exec claude --permission-mode acceptEdits --model opus "Your task is fully specified in $WT/.agent/SPEC.md — read that file first, then execute it end to end in a single pass.

You are working in a git worktree on branch agent/betterblend-launch-schema-ddl. Repo root is $WT; your cwd is the apps/launch module inside it. Run ./gates.sh from the repo root, not from here.

Read $WT/AGENTS.md too — its Database conventions section is binding for this task.

Hard stops from the spec, repeated because they are the ones that matter: author and LOCAL-dry-run only. Do not run supabase link, supabase db push, or supabase db reset against any hosted project. Do not apply any SQL to betterblend-launch or betterblend-platform. Do not merge, push, or deploy. Stop at the branch and write $WT/.agent/SUMMARY.md."
