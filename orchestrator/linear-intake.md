# Linear intake conventions (W5)

The intake queue is Linear. Native workflow states carry the pipeline so
issues stay phone-friendly and client-status stays visible for free.

## Setup (once, ~5 minutes in Linear)

1. Create a label: `agent-intake`. That label is the queue — the
   orchestrator only ever considers issues carrying it.
2. Create a second label: `pending-artifact`, for captures waiting on a
   client doc.
3. Use your existing per-client projects; no new project needed.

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

## Capture recipe (phone, between meetings)

Create a Linear issue: dictate the description, assign the client's
project, add the `agent-intake` label. If the client doc hasn't arrived
yet, add `pending-artifact` and leave it in Backlog; when the doc lands,
attach it (or paste the link), remove the label, move to Todo. If you have
the doc already: attach, straight to Todo. That's the whole capture —
under a minute once it's habit.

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
1. Query via Linear MCP: issues with label `agent-intake`, state Todo.
2. For each: run spec-writer → post spec + assumptions as a comment →
   move to In Progress → dispatch.
3. Also list Backlog + `pending-artifact` issues and report them, so
   stale waiting-on-client items stay visible.

State transitions after that are owned by the dispatch skill's verify and
close-out procedures. The orchestrator never moves an issue to Done: it
stops at Merged, and Done is a human's move once the work is delivered.
