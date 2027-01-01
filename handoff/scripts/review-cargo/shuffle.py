"""shuffle.py DIR PKG [SEED...]: renumbers the units of DIR/test-PKG.tsv at random (and reorders each unit's dependencies and the roots), asks the library for both,
and says whether the step names and declarations are the same."""
import json, os, random, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); d, pkg = sys.argv[1:3]
rows = [l.split('\t') for l in open(f'{d}/test-{pkg}.tsv').read().split('\n') if l]
units = [r for r in rows if r[0] == 'U']; roots = [int(x) for x in [r for r in rows if r[0] == 'R'][0][1:]]
src = '\\x1f'.join(['Cargo.toml', 'Cargo.lock'] + sorted(x for x in os.listdir(f'{here}/cws') if os.path.isdir(f'{here}/cws/{x}')))
def ask(f, kind):
    out = subprocess.run(['python3', f'{here}/../rs/lib.py', f'{here}/cargo-library', f'{kind}\\nx86_64\\njob\\n{pkg}\\n{src}\\n2', f'{d}/packages.tsv', f'{d}/cfg', f], capture_output=True, text=True).stdout
    return dict(l.split('\t', 1) for l in out.split('\n'))
for seed in [int(s) for s in sys.argv[3:]] or [1, 2, 3]:
    random.seed(seed); n = len(units); perm = list(range(n)); random.shuffle(perm); new = [None] * n
    for i, u in enumerate(units):
        u = list(u); deps = [x.split(':') for x in u[21].split(',')] if len(u) > 21 and u[21] else []
        random.shuffle(deps); u[21:] = [','.join(':'.join([str(perm[int(x[0])])] + x[1:]) for x in deps)]; new[perm[i]] = u
    r = [perm[x] for x in roots]; random.shuffle(r)
    open(f'{d}/shuffled.tsv', 'w').write('\n'.join('\t'.join(u) for u in new) + '\nR\t' + '\t'.join(map(str, r)))
    for kind in ('test', 'coverage'):
        a, b = ask(f'{d}/test-{pkg}.tsv', kind), ask(f'{d}/shuffled.tsv', kind)
        diff = [k for k in a if a[k] != b.get(k)]
        print(f'seed {seed} {kind}: {len(a)} steps; same names: {sorted(a) == sorted(b)}; same declarations: {not diff}', diff[:3])
        for k in diff[:2]:
            x, y = json.loads(a[k])['run'], json.loads(b[k])['run']
            print('   differs in', [f for f in x if x[f] != y[f]], [(p, q) for p, q in zip(x['argv'], y['argv']) if p != q][:4])
