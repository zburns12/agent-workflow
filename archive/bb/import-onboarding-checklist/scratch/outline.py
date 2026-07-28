import json
data = json.load(open('parsed.json'))
COLORMAP = {
 '6aa84f':'Macy(green)', '38761d':'Macy(green)', '00ff00':'Macy(green)',
 '0000ff':'Isaac(blue)', '1155cc':'Isaac(blue)',
 'ff00ff':'Kim(purple)', '9900ff':'Kim(purple)', 'a64d79':'Kim(purple)', '674ea7':'Kim(purple)',
 '008080':'Logan(teal)', '00ffff':'Logan(teal)', '0d9488':'Logan(teal)',
 'ff0000':'Corbin(red)', 'cc0000':'Corbin(red)',
 'ff9900':'HQ(orange)', 'e69138':'HQ(orange)', 'f1c232':'HQ(orange)',
 '000000':'Franchisee(black)', 'auto':'auto/black', None:'-',
}
def cname(c): return COLORMAP.get(c, c)
for i,p in enumerate(data):
    # dominant color = first non-null run color among substantive runs
    col=None; bold=False
    for r in p['runs']:
        if r['text'].strip():
            col=r['color']; bold=r['bold']; break
    lvl = p['ilvl']
    indent = '   '*(lvl if lvl is not None else 0)
    tag = f"[num{p['numId']}.l{lvl}]" if p['numId'] is not None else "[para]"
    b = 'B' if bold else ' '
    txt = p['text'].strip()
    if len(txt)>110: txt=txt[:110]+'…'
    print(f"{i:3} {tag:11} {b} {cname(col):18} {indent}{txt}")
