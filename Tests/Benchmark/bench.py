#!/usr/bin/env python3
"""Grammar benchmark: how many of Tests/Benchmark/sentences.tsv each checker fixes.

  python3 Tests/Benchmark/bench.py app            # the running Grammar Fixer app (Preferences → Dictation on)
  python3 Tests/Benchmark/bench.py harper         # Harper only (builds harper-ffi example bench_harper)
  python3 Tests/Benchmark/bench.py languagetool   # local LanguageTool server on :8081
"""
import json, re, statistics, subprocess, sys, time, urllib.parse, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ROWS = [l.rstrip('\n').split('\t') for l in open(ROOT / 'Tests/Benchmark/sentences.tsv') if l.strip() and not l.startswith('#')]

def post(url, data, headers={}):
    return json.loads(urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers), timeout=120).read())

def run(system):
    inputs = [r[0] for r in ROWS]
    if system == 'harper':
        subprocess.run(['cargo', 'build', '--release', '-q', '--example', 'bench_harper'], cwd=ROOT / 'harper-ffi', check=True)
        p = subprocess.run([ROOT / 'harper-ffi/target/release/examples/bench_harper'], input='\n'.join(inputs) + '\n',
                           capture_output=True, text=True, check=True)
        pairs = [l.rsplit('\t', 1) for l in p.stdout.splitlines()]
        return [o for o, _ in pairs], [int(us) / 1000 for _, us in pairs]
    outs, ms = [], []
    for s in inputs:
        t = time.time()
        if system == 'app':
            r = post('http://127.0.0.1:11500/v1/chat/completions',
                     json.dumps({'model': 'grammar-fixer', 'messages': [{'role': 'user', 'content': s}]}).encode(),
                     {'Content-Type': 'application/json'})
            outs.append(r['choices'][0]['message']['content'])
        elif system == 'languagetool':
            for _ in range(6):
                m = [m for m in post('http://127.0.0.1:8081/v2/check',
                                     urllib.parse.urlencode({'text': s, 'language': 'en-US'}).encode())['matches'] if m['replacements']]
                if not m: break
                s = s[:m[0]['offset']] + m[0]['replacements'][0]['value'] + s[m[0]['offset'] + m[0]['length']:]
            outs.append(s)
        else:
            sys.exit(__doc__)
        ms.append((time.time() - t) * 1000)
    return outs, ms

def norm(s): return re.sub(r'\s+', ' ', s.replace('’', "'")).strip()

system = sys.argv[1] if len(sys.argv) > 1 else sys.exit(__doc__)
outs, ms = run(system)
fixed = ok = 0
misses = []
for (inp, exp), o in zip(ROWS, outs):
    good = norm(o) == norm(inp) if exp == '=' else norm(o) in [norm(x) for x in exp.split(' || ')]
    fixed += good and exp != '='; ok += good and exp == '='
    if not good: misses.append(f'  {inp}  ->  {o}')
n_err = sum(1 for r in ROWS if r[1] != '=')
print(f'{system}: fixed {fixed}/{n_err} ({fixed * 100 // n_err}%), correct left alone {ok}/{len(ROWS) - n_err}, '
      f'median {statistics.median(ms):.0f} ms/sentence')
print('Misses:\n' + '\n'.join(misses))
