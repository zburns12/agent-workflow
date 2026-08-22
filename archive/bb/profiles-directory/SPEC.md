# Spec: Better Blend / profiles-directory

- Linear issue: https://linear.app/lysten/issue/LYS-488/create-personal-profiles-and-professional-contacts-directories
- Repo: ~/code/betterblend/platform · module: apps/launch · tier: A
- Routing: clarity=med (data model is invented here, pinned below) blast=med-high (new tables + RLS in the module schema) failure-cost=med → T3 + Codex audit at verify
- Branch: agent/bb-profiles-directory
- Worktree root: /Users/zachburns/code/.worktrees/bb/profiles-directory (your cwd is apps/launch inside it)

## Task

Create a **Personal Profiles** area in the Launch module: a directory of people associated with Better Blend, grouped into **Franchisees & General Managers** and **Professional Contacts** (outside vendors — at least contractor, signage company, and equipment vendor relationships). Each profile holds name, role/relationship, email, and cell phone. Profiles are created and maintained independently of any location — assignment to locations is a SEPARATE follow-up issue (LYS-489); do not build assignment here.

Note: the issue references LYS-168 "owner profiles" as the foundation. That feature existed only in the pre-monorepo standalone app and did NOT survive into this repo — there is no owners/people table or page here. Treat this as greenfield; the existing `owner_name` text on `launch_locations` stays untouched.

## Definition of done

- [ ] New migration `apps/launch/supabase/platform-migrations/005_launch_people.sql` (005, not 004 — a parallel task holds 004) creating `launch.people`: `id uuid pk default gen_random_uuid()`, `full_name text NOT NULL`, `category text NOT NULL CHECK (category IN ('franchisee_gm', 'professional'))`, `relationship text` (free text: role for franchisee/GM people, vendor relationship for professional contacts), `email text`, `cell_phone text`, `notes text`, `created_at`/`updated_at` + the house `set_updated_at` trigger. House style per `001_launch_schema.sql` (banner, search_path, idempotent, COMMENT ON for category/relationship semantics, grants for the `launch` schema roles as 001 does). Include the standard RLS pair per `002_launch_policies.sql` (read: any authenticated platform user with a role; write: admin-tier), in the same file under a clearly-bannered POLICIES section.
- [ ] Update `apps/launch/supabase/platform-migrations/APPLY-ORDER.md`'s apply table. Do NOT apply anything to any hosted Supabase project — hosted application is a human step at review time.
- [ ] New domain module `apps/launch/src/lib/people.ts`: hand-written `PersonRow`/`Person` types + row mapping, following `lib/checklists.ts` / `lib/launch.ts` house style (no ORM, no generated types).
- [ ] New area `apps/launch/src/app/(app)/profiles/`: `page.tsx` (server, `force-dynamic`, metadata, fetch + map, throw on query error), `ProfilesClient.tsx` (client), `actions.ts` (`"use server"` CRUD returning the `{ ok } | { ok:false, error }` union, validate before DB, `revalidatePath('/profiles')`), `[id]/page.tsx` + detail/edit client + `[id]/not-found.tsx`, and `loading.tsx` — mirroring the checklists area file-for-file.
- [ ] The directory page shows the two groupings — **Franchisees & General Managers** and **Professional Contacts** — using the existing Tabs or two titled sections (pick whichever reads cleaner with the existing components), with an empty state per grouping.
- [ ] Create/edit form fields: name (required), grouping (the category), role/relationship (for Professional Contacts, offer contractor / signage company / equipment vendor as suggestions while allowing free text), email, cell phone. No location field anywhere.
- [ ] Nav: add a "Personal Profiles" entry to the `NAV` const in `apps/launch/src/components/AppShell.tsx` (href `/profiles`, a unicode glyph icon, prefix-aware `match` like the existing entries).
- [ ] Styling per house rules: inline `React.CSSProperties` from `src/lib/theme.ts` tokens, `PageHeader`/`PageBody`, `useToast` for action results, optimistic state + `useTransition` as the checklists area does. No Tailwind, no CSS files.
- [ ] `./gates.sh` passes — run it from the WORKTREE REPO ROOT (`/Users/zachburns/code/.worktrees/bb/profiles-directory`), not from apps/launch.
- [ ] `/Users/zachburns/code/.worktrees/bb/profiles-directory/.agent/SUMMARY.md` written: what changed, gate results, the data-model decisions you made beyond this spec, and a drafted share-with-client message. That path is the WORKTREE ROOT, spelled absolutely on purpose — your cwd is apps/launch, and a relative `.agent/` lands there where the orchestrator's completion watch never sees it (LYS-493).
- [ ] STOP at the branch. Do not merge, do not push, do not deploy, and NEVER run `supabase db push` / `supabase link` / any DDL against a hosted project.
- [ ] Final step, after everything above: **commit your work to the branch**, then run `~/code/agent-workflow/phase2-kit/bin/announce-done.sh bb/profiles-directory finished` (or `gates-failed` if gates are still red after your one retry). A branch with uncommitted work is not done (LYS-482). Before announcing, confirm both halves yourself: `git log --oneline` shows your commit(s), and the SUMMARY.md path above exists exactly as written.

## Constraints

- Complete this in a single pass. Do not ask clarifying questions — make the conservative judgment call and record it in .agent/SUMMARY.md.
- Follow the repo AGENTS.md and `apps/launch/README.md`. Minimal diff; touch nothing outside apps/launch.
- The new table lives in the `launch` schema ONLY. Do NOT touch `public` (the platform spine), do NOT reference `public.profiles` (that's login identity, not franchise people), do NOT add FK links to locations (that's LYS-489), and NEVER use cross-schema supabase-js embeds (PGRST200 fails at runtime while gates stay green).
- Data access goes through the existing `apps/launch/src/lib/supabase/server.ts` service client (schema is set client-level to `launch`); never instantiate a Supabase client directly, never import the service client into a client component.
- Package manager is pnpm (never npm/yarn). No new dependencies. No test runner — gates are lint + typecheck.
- The legacy `apps/launch/supabase/migrations/` directory is inert — do NOT add DDL there.
- Do NOT commit `.agent/**` or `.claude/settings.local.json` (they are excluded on purpose).
- If gates fail: fix using the failure output, retry ONCE. If still failing, stop and write what you tried and the remaining failure to .agent/SUMMARY.md.

## Canonical examples

- `apps/launch/src/app/(app)/checklists/` (page.tsx, ChecklistsClient.tsx, actions.ts, [id]/…) — the directory-area template to mirror file-for-file.
- `apps/launch/supabase/platform-migrations/001_launch_schema.sql` + `002_launch_policies.sql` — migration + RLS house style.
- `apps/launch/src/components/AppShell.tsx:16-35` — the NAV const to extend.
- `apps/launch/src/lib/checklists.ts` — hand-written row types + mapping style.

## Assumptions (made by the spec-writer — review these first)

1. LYS-168's owner feature is absent from this repo (verified by exhaustive grep) despite the issue calling it the foundation → built greenfield; existing `owner_name`/`co_owners` text on locations left alone, no backfill of those names into `launch.people` (LYS-489 can decide that when it wires assignment).
2. Data model: ONE `launch.people` table with a two-value `category` check + free-text `relationship`, not separate tables or a hard enum of vendor types → "support at least contractor, signage company, and equipment vendor" reads as a minimum vocabulary, and free text with suggestions is reversible where an enum is not.
3. Scope: directory + CRUD only, no location assignment, no hover-cards on Store Summary → those are explicitly LYS-489's acceptance criteria.
4. Route/nav naming: `/profiles`, label "Personal Profiles" → matches the client's words; "People" was rejected as it collides with the platform-identity `public.profiles` concept in conversation.
5. RLS: standard module pair (authenticated read / admin write) in the same migration file as the DDL since it's one table → follows 002's policy shape; a separate policies file for one table adds apply-order surface for no benefit.
