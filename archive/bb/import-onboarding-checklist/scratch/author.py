import json, re
data = json.load(open('parsed.json'))

COLOR2OWNER = {
 '6aa84f':'Macy', 'ff00ff':'Kim', '0000ff':'Isaac',
 'ff9900':'HQ', '61beb7':'Logan', 'ff0000':'Corbin/CBRE',
}
# leading-actor tokens (order matters: check multiword first)
LEADING = [
 ('Corbin/CBRE','Corbin/CBRE'), ('Corbin','Corbin/CBRE'), ('CBRE','Corbin/CBRE'),
 ('Macy','Macy'), ('Isaac','Isaac'), ('Kim','Kim'), ('Logan','Logan'),
 ('HQ','HQ'), ('Franchisee','Franchisee'),
]

def leading_owner(label):
    for tok,owner in LEADING:
        if re.match(r'^'+re.escape(tok)+r'\b', label):
            return owner
    return None

PHASE_CANON = {}  # raw -> canonical display

steps = []
cur = None
phase = None
title = None
for p in data:
    t = p['text'].strip()
    if not t: continue
    # legend + title lines (para, before first phase)
    if p['numId'] is None and re.match(r'^phase\b', t, re.I):
        phase = t
        continue
    if p['numId'] is None and phase is None:
        # legend or title line, skip (title captured separately)
        if t.lower().startswith('new store onboarding'):
            title = t
        continue
    if p['numId'] is None:
        # stray paragraph inside phases (none expected) -> treat as detail
        if cur: cur['detail_lines'].append(('l1', t))
        continue
    lvl = p['ilvl']
    # is this run bold? use first substantive run
    bold = False
    firstcolor=None
    for r in p['runs']:
        if r['text'].strip():
            bold = r['bold']; firstcolor=r['color']; break
    is_step_header = (lvl == 0 and bold)
    if is_step_header:
        cur = {'phase':phase, 'label':t, 'detail_lines':[], 'colors':[]}
        steps.append(cur)
    else:
        if cur is None:  # shouldn't happen
            continue
        marker = 'l1' if lvl <= 1 else 'l2'
        cur['detail_lines'].append((marker, t))
        # collect colors of descendant runs for fallback owner
        for r in p['runs']:
            if r['text'].strip() and r['color'] in COLOR2OWNER:
                cur['colors'].append(COLOR2OWNER[r['color']])

# derive owner
from collections import Counter
for s in steps:
    o = leading_owner(s['label'])
    if o is None and s['colors']:
        o = Counter(s['colors']).most_common(1)[0][0]
    s['owner'] = o

# assign global position
for i,s in enumerate(steps):
    s['position']=i

print("TOTAL STEPS:", len(steps))
print()
for s in steps:
    dl = len(s['detail_lines'])
    print(f"{s['position']:2} | {str(s['owner']):11} | {s['label'][:64]:64} | {dl} detail")

json.dump(steps, open('steps.json','w'), indent=1)
