#!/usr/bin/env python3
"""Converts LanguageTool's English data (LGPL-2.1) into compact files for lt-engine.

Needs a local LanguageTool (brew install languagetool) and Java only to run this converter;
the app never needs them. Output (in lt-engine/data, LGPL-2.1 like the source data):
  dict.tsv.gz          form <TAB> lemma <TAB> POS tag     (tagger + synthesizer)
  rules.json.gz        grammar + style rules (en + en-US) with their examples
  disambig.json.gz     disambiguation rules
  multiwords.tsv.gz    multi-word expressions <TAB> tag

Usage: python3 lt-engine/tools/convert.py [path to languagetool libexec]
"""
import gzip, json, re, subprocess, sys, tempfile, zipfile
import xml.etree.ElementTree as ET
from pathlib import Path

LT = Path(sys.argv[1] if len(sys.argv) > 1 else
          subprocess.run(['brew', '--prefix', 'languagetool'], capture_output=True, text=True).stdout.strip() + '/libexec')
OUT = Path(__file__).resolve().parents[1] / 'data'
RES = LT / 'org/languagetool/resource/en'
RULES = LT / 'org/languagetool/rules/en'

# ---------------------------------------------------------------- XML with entities

def load_xml(path):
    src = open(path, encoding='utf-8-sig').read()
    ents = {m.group(1): m.group(3) for m in re.finditer(r'<!ENTITY\s+(\S+)\s+(["\'])(.*?)\2\s*>', src, flags=re.S)}
    src = re.sub(r'<!DOCTYPE.*?\]>', '', src, flags=re.S)
    # Escape for XML, but keep numeric character references like &#x00A0; working.
    esc = lambda v: re.sub(r'&(?!#\w+;)', '&amp;', v).replace('<', '&lt;').replace('>', '&gt;').replace('"', '&quot;')
    for _ in range(5):
        src = re.sub(r'&([A-Za-z_][\w.-]*);',
                     lambda m: esc(ents[m.group(1)]) if m.group(1) in ents else m.group(0), src)
    return ET.fromstring(src)

def yes(v): return v == 'yes'

def opt(d, k, v, default=None):
    if v is not None and v != default: d[k] = v

# ---------------------------------------------------------------- pattern elements

def token(t, in_exception=False):
    """<token>/<exception> → dict. Text may contain a <match/> back-reference and <exception> children."""
    d = {}
    # The token's own text can sit before, between or after child elements (<exception>, <match>).
    text = ((t.text or '') + ''.join((c.tail or '') for c in t if c.tag == 'exception')).strip()
    if text: d['text'] = text
    opt(d, 're', True if yes(t.get('regexp')) else None)
    opt(d, 'infl', True if yes(t.get('inflected')) else None)
    opt(d, 'pos', t.get('postag'))
    opt(d, 'pos_re', True if yes(t.get('postag_regexp')) else None)
    opt(d, 'neg', True if yes(t.get('negate')) else None)
    opt(d, 'neg_pos', True if yes(t.get('negate_pos')) else None)
    opt(d, 'cs', {'yes': True, 'no': False}.get(t.get('case_sensitive')))
    opt(d, 'space', {'yes': True, 'no': False}.get(t.get('spacebefore')))
    opt(d, 'chunk', t.get('chunk'))
    opt(d, 'chunk_re', t.get('chunk_re'))
    if t.get('skip') is not None: d['skip'] = int(t.get('skip'))
    if t.get('min') is not None: d['min'] = int(t.get('min'))
    if t.get('max') is not None: d['max'] = int(t.get('max'))
    if in_exception:
        opt(d, 'scope', t.get('scope'), 'current')
        return d
    m = t.find('match')
    if m is not None:
        d['ref'] = match(m)
        tail = (m.tail or '').strip()
        if tail: d['text'] = d.get('text', '') + tail
    exc = [token(e, True) for e in t.findall('exception')]
    if exc: d['exc'] = exc
    return d

def element(e):
    if e.tag == 'token': return token(e)
    if e.tag in ('and', 'or'):
        return {e.tag: [token(t) for t in e.findall('token')]}
    if e.tag == 'unify':
        feats = [f.get('id') for f in e.findall('feature')]
        return {'unify': feats, 'tokens': [element(c) for c in e if c.tag in ('token', 'and', 'or')]}
    return None

def pattern(p):
    """Returns (elements, marker_start, marker_end) with the marker as element indices."""
    elems, ms, me = [], None, None
    def add(children):
        for c in children:
            if c.tag == 'marker':
                nonlocal ms, me
                ms = len(elems); add(list(c)); me = len(elems)
            elif c.tag == 'unify':
                # Flatten: tokens inside unify keep a shared unify group id.
                gid = len(elems)
                feats = [f.get('id') for f in c.findall('feature')]
                for t in c:
                    if t.tag in ('token', 'and', 'or'):
                        el = element(t); el['unify'] = {'group': gid, 'features': feats}; elems.append(el)
                    elif t.tag == 'marker':
                        ms = len(elems)
                        for tt in t:
                            el = element(tt); el['unify'] = {'group': gid, 'features': feats}; elems.append(el)
                        me = len(elems)
            elif c.tag in ('token', 'and', 'or'):
                elems.append(element(c))
    add(list(p))
    if ms is None: ms, me = 0, len(elems)
    return elems, ms, me

# ---------------------------------------------------------------- messages & suggestions

def match(m):
    d = {'no': int(m.get('no'))}
    opt(d, 'case', m.get('case_conversion'))
    opt(d, 're_match', m.get('regexp_match'))
    opt(d, 're_replace', m.get('regexp_replace'))
    opt(d, 'pos', m.get('postag'))
    opt(d, 'pos_re', True if yes(m.get('postag_regexp')) else None)
    opt(d, 'pos_replace', m.get('postag_replace'))
    opt(d, 'skipped', True if yes(m.get('include_skipped')) else None)
    opt(d, 'suppress', True if yes(m.get('suppress_misspelled')) else None)
    if m.text and m.text.strip(): d['text'] = m.text.strip()
    return d

def parts(el):
    """Mixed content → list of strings and {'match': …} / {'sugg': […]} parts."""
    out = []
    if el.text: out.append(el.text)
    for c in el:
        if c.tag == 'match': out.append({'match': match(c)})
        elif c.tag == 'suggestion': out.append({'sugg': parts(c)})
        elif c.tag in ('b', 'i', 'em'): out += parts(c)
        else: out += parts(c)
        if c.tail: out.append(c.tail)
    # merge adjacent strings
    merged = []
    for p in out:
        if isinstance(p, str) and merged and isinstance(merged[-1], str): merged[-1] += p
        else: merged.append(p)
    return merged

def example(e):
    d = {'type': e.get('type', 'correct' if e.get('correction') is None else 'incorrect')}
    if e.get('correction') is not None: d['correction'] = e.get('correction')
    text, mark = e.text or '', None
    for c in e:
        if c.tag == 'marker':
            mark = [len(text), len(text) + len(c.text or '')]
            text += c.text or ''
        if c.tail: text += c.tail
    d['text'] = text
    if mark: d['marker'] = mark
    return d

# ---------------------------------------------------------------- rules

def rule(r, cat, group, src, n):
    d = {'id': (group.get('id') if group is not None else r.get('id')) or r.get('id'), 'sub': n, 'src': src,
         'cat': cat.get('id'), 'cat_type': cat.get('type')}
    name = r.get('name') or (group.get('name') if group is not None else None)
    opt(d, 'name', name)
    off = cat.get('default') == 'off' or (group is not None and group.get('default') in ('off', 'temp_off')) \
        or r.get('default') in ('off', 'temp_off')
    if off: d['off'] = True
    tags = ' '.join(x for x in (cat.get('tags'), group.get('tags') if group is not None else None, r.get('tags')) if x)
    if 'picky' in tags.split(): d['picky'] = True
    opt(d, 'type', r.get('type') or (group.get('type') if group is not None else None))
    p = r.find('pattern')
    if p is not None:
        elems, ms, me = pattern(p)
        d['pattern'] = elems; d['mark'] = [ms, me]
        if yes(p.get('case_sensitive')): d['cs'] = True
    rx = r.find('regexp')
    if rx is not None:
        d['regexp'] = {'re': (rx.text or '').strip(), 'mark': int(rx.get('mark', '0')),
                       'cs': yes(rx.get('case_sensitive'))}
    anti = [pattern(a)[0] for a in r.findall('antipattern')]
    if group is not None: anti += [pattern(a)[0] for a in group.findall('antipattern')]
    if anti: d['anti'] = anti
    msg = r.find('message')
    if msg is not None: d['msg'] = parts(msg)
    sug = [parts(s) for s in r.findall('suggestion')]
    if sug: d['sugg'] = sug
    short = r.find('short') if r.find('short') is not None else (group.find('short') if group is not None else None)
    if short is not None and short.text: d['short'] = short.text.strip()
    f = r.find('filter')
    if f is not None: d['filter'] = {'class': f.get('class', '').split('.')[-1], 'args': f.get('args', '')}
    ex = [example(e) for e in r.findall('example')]
    if ex: d['examples'] = ex
    return d

def rules_from(path, src):
    root = load_xml(path)
    out = []
    for cat in root.iter('category'):
        for child in cat:
            if child.tag == 'rule':
                out.append(rule(child, cat, None, src, 0))
            elif child.tag == 'rulegroup':
                for n, r in enumerate(child.findall('rule'), 1):
                    out.append(rule(r, cat, child, src, n))
    return out

def disambig_from(path):
    root = load_xml(path)
    out = []
    def one(r, group):
        d = {'id': (group.get('id') if group is not None else r.get('id')) or r.get('id')}
        p = r.find('pattern')
        if p is None: return None
        d['pattern'], ms, me = pattern(p)
        d['mark'] = [ms, me]
        anti = [pattern(a)[0] for a in r.findall('antipattern')]
        if group is not None: anti += [pattern(a)[0] for a in group.findall('antipattern')]
        if anti: d['anti'] = anti
        dis = r.find('disambig')
        if dis is None: return None
        d['action'] = dis.get('action', 'replace')
        opt(d, 'pos', dis.get('postag'))
        wds = [{'text': (w.text or ''), **({'lemma': w.get('lemma')} if w.get('lemma') else {}),
                **({'pos': w.get('pos')} if w.get('pos') else {})} for w in dis.findall('wd')]
        if wds: d['wd'] = wds
        m = dis.find('match')
        if m is not None: d['match'] = match(m)
        ex = [{'type': e.get('type'), 'text': ''.join(e.itertext())} for e in r.findall('example')]
        if ex: d['examples'] = ex
        return d
    for child in root:
        if child.tag == 'rule':
            x = one(child, None); x and out.append(x)
        elif child.tag == 'rulegroup':
            for r in child.findall('rule'):
                x = one(r, child); x and out.append(x)
    return out

# ---------------------------------------------------------------- dictionary

def decompile(dict_path):
    java = subprocess.run(['brew', '--prefix', 'openjdk@17'], capture_output=True, text=True).stdout.strip() + '/bin/java'
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / 'out.txt'
        subprocess.run([java, '-cp', f'{LT}/libs/*', 'morfologik.tools.Launcher', 'dict_decompile',
                        '-i', str(dict_path), '-o', str(out)], check=True, capture_output=True)
        return out.read_text(encoding='utf-8').splitlines()

# ---------------------------------------------------------------- OpenNLP models (chunker)

class JavaData:
    """Reads Java DataOutputStream data (big-endian ints/doubles, modified-UTF-8 strings)."""
    def __init__(self, b): self.b, self.i = b, 0
    def int(self):
        import struct; v = struct.unpack('>i', self.b[self.i:self.i + 4])[0]; self.i += 4; return v
    def double(self):
        import struct; v = struct.unpack('>d', self.b[self.i:self.i + 8])[0]; self.i += 8; return v
    def utf(self):
        import struct; n = struct.unpack('>H', self.b[self.i:self.i + 2])[0]; self.i += 2
        raw = self.b[self.i:self.i + n]; self.i += n
        # modified UTF-8: NUL as C0 80, supplementary chars as surrogate pairs (CESU-8)
        return raw.replace(b'\xc0\x80', b'\x00').decode('utf-8', 'surrogatepass').encode('utf-16', 'surrogatepass').decode('utf-16')

def gis_to_compact(model_bytes):
    """OpenNLP GIS model → our format: outcomes, then per predicate its (outcome, weight) pairs."""
    import struct
    r = JavaData(model_bytes)
    assert r.utf() == 'GIS'
    r.int(); r.double()                       # correction constant/param (unused)
    outcomes = [r.utf() for _ in range(r.int())]
    patterns = [[int(x) for x in r.utf().split()] for _ in range(r.int())]
    preds = [r.utf() for _ in range(r.int())]
    out = bytearray(b'GIS1')
    out += struct.pack('<I', len(outcomes))
    for o in outcomes:
        e = o.encode(); out += struct.pack('<H', len(e)) + e
    out += struct.pack('<I', len(preds))
    pid = 0
    for pat in patterns:
        ocs = pat[1:]
        for _ in range(pat[0]):
            e = preds[pid].encode('utf-8', 'surrogatepass'); out += struct.pack('<H', len(e)) + e
            out += struct.pack('<H', len(ocs))
            for oc in ocs: out += struct.pack('<Hd', oc, r.double())
            pid += 1
    return bytes(out)

def convert_opennlp():
    (OUT / 'opennlp').mkdir(exist_ok=True)
    for jar, binname, model in [('opennlp-tokenize-models', 'en-token.bin', 'token.model'),
                                ('opennlp-postag-models', 'en-pos-maxent.bin', 'pos.model'),
                                ('opennlp-chunk-models', 'en-chunker.bin', 'chunker.model')]:
        import io
        with zipfile.ZipFile(LT / f'libs/{jar}.jar') as z:
            inner = zipfile.ZipFile(io.BytesIO(z.read(binname)))
            data = gis_to_compact(inner.read(model))
            with gzip.open(OUT / 'opennlp' / f'{model}.gz', 'wb') as f: f.write(data)
            if model == 'pos.model':
                root = ET.fromstring(inner.read('tags.tagdict'))
                with gzip.open(OUT / 'opennlp' / 'tagdict.tsv.gz', 'wt', encoding='utf-8') as f:
                    for e in root.iter('entry'):
                        tok = e.find('token')
                        if tok is not None and tok.text: f.write(f"{tok.text}\t{e.get('tags')}\n")

def main():
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        with zipfile.ZipFile(LT / 'libs/english-pos-dict.jar') as z:
            for n in ('english.dict', 'english.info', 'english_synth.dict', 'english_synth.info'):
                z.extract(f'org/languagetool/resource/en/{n}', tmp)
        lines = decompile(Path(tmp) / 'org/languagetool/resource/en/english.dict')
        synth_lines = decompile(Path(tmp) / 'org/languagetool/resource/en/english_synth.dict')
    # Synthesis dictionary: "form+lemma|tag" → lemma, tag, form (minus LanguageTool's do-not-synthesize list).
    skip = {tuple(l.split('\t')) for l in (RES / 'do-not-synthesize.txt').read_text(encoding='utf-8').splitlines()
            if l and not l.startswith('#')}
    synth = set()
    for l in synth_lines:
        form, _, rest = l.partition('+')
        lemma, _, tag = rest.partition('|')
        if form and lemma and tag and (form, lemma, tag) not in skip:
            synth.add((lemma, tag, form))
    with gzip.open(OUT / 'synth.tsv.gz', 'wt', encoding='utf-8') as f:
        for r in sorted(synth): f.write('\t'.join(r) + '\n')
    rows = set()
    for l in lines:
        p = l.split('+')
        if len(p) == 3:
            lemma, form, tag = p           # decompiled order: lemma + form + tag
            rows.add((form, lemma, tag))
    with gzip.open(OUT / 'dict.tsv.gz', 'wt', encoding='utf-8') as f:
        for r in sorted(rows): f.write('\t'.join(r) + '\n')

    rules = rules_from(RULES / 'grammar.xml', 'grammar') + rules_from(RULES / 'style.xml', 'style') \
        + rules_from(RULES / 'en-US/grammar.xml', 'grammar-US') + rules_from(RULES / 'en-US/style.xml', 'style-US')
    # One JSON object per line: the engine compiles rules while streaming, without a big parse tree.
    with gzip.open(OUT / 'rules.jsonl.gz', 'wt', encoding='utf-8') as f:
        for r in rules: f.write(json.dumps(r, ensure_ascii=False, separators=(',', ':')) + '\n')
    dis = disambig_from(RES / 'disambiguation.xml')
    with gzip.open(OUT / 'disambig.jsonl.gz', 'wt', encoding='utf-8') as f:
        for d in dis: f.write(json.dumps(d, ensure_ascii=False, separators=(',', ':')) + '\n')
    for old in ('rules.json.gz', 'disambig.json.gz'):
        if (OUT / old).exists(): (OUT / old).unlink()
    mw = [l for l in (RES / 'multiwords.txt').read_text(encoding='utf-8').splitlines() if l and not l.startswith('#')]
    with gzip.open(OUT / 'multiwords.tsv.gz', 'wt', encoding='utf-8') as f: f.write('\n'.join(mw) + '\n')
    convert_opennlp()
    print(f'synth: {len(synth)} entries')
    print(f'dict: {len(rows)} entries, rules: {len(rules)}, disambiguation: {len(dis)}, multiwords: {len(mw)}')
    print('examples:', sum(len(r.get("examples", [])) for r in rules))
    for p in sorted(OUT.rglob('*.gz')): print(f'  {p.relative_to(OUT)}: {p.stat().st_size // 1024} KB')

if __name__ == '__main__':
    main()
