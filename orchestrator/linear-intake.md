# Linear intake conventions (W5)

The intake queue is Linear. Native workflow states carry the pipeline so
issues stay phone-friendly and client-status stays visible for free.

## Setup (once, ~5 minutes in Linear)

1. Create a label: `agent-intake`. That label is the queue — the
   orchestrator only ever considers issues carrying it.
2. Create a second label: `pending-artifact`, for captures waiting on a
   client doc.
3. Use your existing per-client projects; no new project needed. A
   project the orchestrator may read must have a row (project id -> client)
   in `routing/projects.tsv`; an issue with no project, or in a project with
   no row, is withheld from every orchestrator.
4. Create two data-class labels: `data-class-client-confidential` and
   `data-class-restricted`. They raise an issue's class above its project's
   client class (never lower it).

## Status pipeline (mapped to Linear's native states)

| Pipeline stage | Linear state | + label | Who moves it |
|---|---|---|---|
| pending-artifact | Backlog | pending-artifact | you (capture) |
| ready | Todo | — | you (artifact landed / capture complete) |
| dispatched | In Progress | — | orchestrator |
| in-review | In Review | — | orchestrator (gates reproduced green) |
| merged | Merged | — | the GitHub merge automation; on a repo without it, the orchestrator with `bin/fleet-linear.sh state <LYS-n> Merged` after `closeout.sh` verified the merge |
| done | Done | — | delivered, moved by a human (Zach or Corbin), never by the kit |

Orchestrator comments and state changes (In Progress, In Review, Merged) go
through `bin/fleet-linear.sh`, as the Linear app "Lysten Engineering Agent";
the script refuses Done, Canceled, Backlog, Todo and Duplicate. Merge is not
delivery: Done means the work reached the client (or, for internal work,
that you consider it finished), and Todo stays your execution approval. The
Linear MCP connector in an interactive session is your own account, not the
agent's.

## Gated path (LYS-791)

Orchestrators read Linear only through `bin/fleet-intake.sh` (`list`,
`show <LYS-n>`, `approval <LYS-n>`), never through the MCP connector. Per
issue it first asks Linear only for the project, labels and state, works out
the data class (project -> client -> class, raised by a data-class label),
and requests the title, description, comments, attachments and history only
when the asking orchestrator may receive that class (Claude Code: internal
and client-confidential; Pi: internal; restricted: none). Every other issue
is printed as `withheld: <LYS-n> (class <class>): <reason>` and nothing else
of it is fetched.

Approval rule: moving the issue to Todo yourself (a human account) is the
execution approval; an issue you create directly in Todo is approved at
creation, and stays approved when the agent moves it to In Progress or In
Review. Any edit of the title or description
after that voids it (`approval void: scope changed`), as does a move out of
Todo to anything but In Progress / In Review / Merged; to re-approve, move
the issue to Todo again. A comment never approves, whatever it says, and a
move to Todo by an agent or by Linear automation is not an approval.
Limits: the orchestrator is declared by its environment, not proven; an
agent acting through your own account looks human to Linear; labels are
read as they are now; Linear groups description edits, so an edit that
started just before the approval can void it; an issue edited while it is
being read shows `approval: unknown … run again` and no content. Full list:
`orchestrator/AGENTS.md`, "Gated intake".

## Capture recipe (phone, between meetings)

Create a Linear issue: dictate the description, assign the client's
project, add the `agent-intake` label. If the client doc hasn't arrived
yet, add `pending-artifact` and leave it in Backlog; when the doc lands,
attach it (or paste the link), remove the label, move to Todo. If you have
the doc already: attach, straight to Todo. That's the whole capture —
under a minute once it's habit. Restricted work (data that must stay on
this Mac): add the `data-class-restricted` label AT CAPTURE, before anything
else; no orchestrator receives it, and you launch it yourself from a plain
terminal. Client-confidential detail in an internal project: add
`data-class-client-confidential`.

Good capture ≈ three dictated sentences: what the client wants (outcome,
not implementation), where it goes (which product/module), and what the
artifact is. For multi-customer products (Outreach SaaS), lead the title
with the customer: "Lysten: checklist triggers" — the orchestrator resolves
the repo from the product, and the customer name flows into the spec
header and the drafted share message. The spec-writer fills gaps
conservatively and logs every gap it filled — your end-of-day assumptions
review is what teaches you, run over run, which gaps were expensive to
leave.

## Orchestrator behavior

On "check intake" (manual nudge; polling is a later upgrade):
1. `bin/fleet-intake.sh list`: issues with label `agent-intake`, state Todo
   (withheld ones are reported to you by identifier and class only).
2. For each shown issue: `bin/fleet-intake.sh show <LYS-n>` → spec-writer on
   that output → post spec + assumptions as a comment → move to In Progress
   → dispatch with the four `--approval-*` values the script printed. An
   issue whose approval is `none`, `void` or `unknown` is not dispatched.
3. Also list Backlog + `pending-artifact` issues and report them, so
   stale waiting-on-client items stay visible.

State transitions after that are owned by the dispatch skill's verify and
close-out procedures. The orchestrator never moves an issue to Done: it
stops at Merged, and Done is a human's move once the work is delivered.
