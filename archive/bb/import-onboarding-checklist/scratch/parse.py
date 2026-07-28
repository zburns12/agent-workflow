import re, sys, json

data = open('/Users/zachburns/code/.worktrees/bb/import-onboarding-checklist/.agent/source/document.xml', encoding='utf-8').read()

# Split into paragraphs
paras = re.findall(r'<w:p [^>]*>.*?</w:p>|<w:p [^>]*/>', data, re.DOTALL)

def parse_para(p):
    # numbering
    ilvl = None; numId = None
    m = re.search(r'<w:ilvl w:val="(\d+)"', p)
    if m: ilvl = int(m.group(1))
    m = re.search(r'<w:numId w:val="(\d+)"', p)
    if m: numId = int(m.group(1))
    # runs
    runs = re.findall(r'<w:r(?: [^>]*)?>.*?</w:r>', p, re.DOTALL)
    out_runs = []
    for r in runs:
        # text
        texts = re.findall(r'<w:t[^>]*>(.*?)</w:t>', r, re.DOTALL)
        text = ''.join(texts)
        # unescape basic entities
        text = text.replace('&amp;','&').replace('&lt;','<').replace('&gt;','>').replace('&quot;','"').replace('&apos;',"'")
        if text == '': continue
        rpr = re.search(r'<w:rPr>.*?</w:rPr>', r, re.DOTALL)
        rpr = rpr.group(0) if rpr else ''
        bold = bool(re.search(r'<w:b w:val="1"', rpr)) or ('<w:b/>' in rpr)
        cm = re.search(r'<w:color w:val="([0-9a-fA-F]{6}|auto)"', rpr)
        color = cm.group(1).lower() if cm else None
        out_runs.append({'text': text, 'bold': bold, 'color': color})
    full = ''.join(r['text'] for r in out_runs)
    return {'ilvl': ilvl, 'numId': numId, 'runs': out_runs, 'text': full}

parsed = [parse_para(p) for p in paras]
# Keep only non-empty text paragraphs but also record blanks as separators
result = []
for pp in parsed:
    if pp['text'].strip() == '' and pp['numId'] is None:
        continue
    result.append(pp)

json.dump(result, open('/Users/zachburns/code/.worktrees/bb/import-onboarding-checklist/.agent/scratch/parsed.json','w'), indent=1)
print('total paras:', len(paras), 'non-empty:', len(result))
