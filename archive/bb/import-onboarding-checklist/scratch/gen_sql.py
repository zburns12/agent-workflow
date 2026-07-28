import json
steps=json.load(open('steps.json'))

PHASE_NORM = {
 "PHASE 1 - Business Setup, Site Selection and Lease Signing":
   "Phase 1 – Business Setup, Site Selection and Lease Signing",
 "PHASE 2 - Layout Development, Contractor Bidding and Location Permitting":
   "Phase 2 – Layout Development, Contractor Bidding and Location Permitting",
 "Phase 3 - Grand Opening Timeline, Vendor Setup, Franchisee Training and Hiring":
   "Phase 3 – Grand Opening Timeline, Vendor Setup, Franchisee Training and Hiring",
 "Phase 4 - Final Inspections + Store setup":
   "Phase 4 – Final Inspections + Store Setup",
 "Phase 5 - Final Walkthrough, Team Training and Grand Opening":
   "Phase 5 – Final Walkthrough, Team Training and Grand Opening",
}

def q(s):
    if s is None: return "null"
    return "'" + s.replace("'", "''") + "'"

def build_detail(dl):
    lines=[]
    for m,t in dl:
        if m=='l2': lines.append("   – "+t)
        else: lines.append("• "+t)
    return "\n".join(lines) if lines else None

rows=[]
CNAME="New Store Onboarding Checklist"
for s in steps:
    phase = PHASE_NORM[s['phase']]
    label = s['label']
    detail = build_detail(s['detail_lines'])
    owner = s['owner']
    rows.append(f"    ({q(CNAME)}, {q(label)}, {s['position']}, {q(phase)}, {q(owner)}, {q(detail)})")

body = ",\n".join(rows)
sql = "  insert into checklist_items (checklist_id, label, position, phase, owner, detail)\n"
sql += "  select c.id, x.label, x.position, x.phase, x.owner, x.detail\n"
sql += "  from checklists c\n"
sql += "  join (values\n" + body + "\n  ) as x(cname, label, position, phase, owner, detail) on x.cname = c.name;\n"

open('seed_items.sql','w').write(sql)
print("rows:", len(rows), "bytes:", len(sql))
# quick validation: count null owners
print("null owners:", sum(1 for s in steps if s['owner'] is None))
print("phases:", sorted(set(PHASE_NORM.values())))
