import json
from collections import defaultdict, Counter
data = json.load(open('parsed.json'))
samples = defaultdict(list)
counts = Counter()
for p in data:
    for r in p['runs']:
        if r['text'].strip() and r['color']:
            counts[r['color']]+=1
            if len(samples[r['color']])<3:
                samples[r['color']].append(r['text'].strip()[:70])
for c,n in counts.most_common():
    print(f"{c}  x{n}")
    for s in samples[c]:
        print(f"     {s}")
print("\n--- l0 step count per phase ---")
phase=None; cnt=Counter()
for p in data:
    t=p['text'].strip()
    if p['numId'] is None and t[:5].upper()=='PHASE':
        phase=t; 
    if p['ilvl']==0:
        cnt[phase]+=1
for k,v in cnt.items(): print(v, k)
print("total l0:", sum(cnt.values()))
