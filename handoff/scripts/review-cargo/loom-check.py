"""Asks the reviewed library for every check of Loom's plan (rs/proj/plan.roc) over Cargo's answers copied to loom-plan/, and checks what a build would need:
no step named twice with different declarations, which programs are run, and what each package's steps mount."""
import json, os, re, subprocess, collections
here = os.path.dirname(os.path.abspath(__file__))
plan = open(f'{here}/../rs/proj/plan.roc').read()
src = '\\x1f'.join(['Cargo.toml', 'Cargo.lock'] + re.findall(r'"([^"]*)"', re.search(r'sources: \[(.*?)\]', plan, re.S).group(1)))
checks = [('clippy', 'clippy', 'loom-core'), ('clippy', 'clippy', 'rust_lib_loom_spike'), ('clippy', 'clippy', 'loom-preview'), ('coverage', 'test', 'loom-core'), ('coverage', 'test', 'loom-preview')]
steps = {}; clash = 0; shared = collections.Counter()
for kind, job, pkg in checks:
    g = ('all-' if kind == 'clippy' else 'test-') + pkg + '.tsv'
    arg = f'{kind}\\nx86_64\\n{job}\\n{pkg}\\n{src}' + ('' if kind == 'clippy' else '\\n8')
    out = subprocess.run(['python3', f'{here}/../rs/lib.py', f'{here}/cargo-library', arg, f'{here}/loom-plan/packages.tsv', f'{here}/loom-plan/cfg', f'{here}/loom-plan/{g}'], capture_output=True, text=True).stdout
    lines = out.split('\n'); print(kind, pkg, len(lines), 'steps')
    for line in lines:
        name, req = line.split('\t', 1)
        if name in steps:
            shared[name.split(':')[0]] += 1
            if steps[name] != req: clash += 1; print('  CLASH', name)
        steps[name] = req
print('distinct steps', len(steps), 'shared between graphs', dict(shared), 'clashes', clash)
kinds = collections.Counter(n.split(':')[0] if not n.startswith(('clippy:', 'test:')) else ':'.join(n.split(':')[:2]) for n in steps)
print(dict(kinds))
for n, r in steps.items():
    d = json.loads(r)
    if 'run' not in d: continue
    run = d['run']
    if n.startswith('test:'):
        print(n, '|', ' '.join(run['argv'])[:200])
    if n.startswith(('rustc:loom-core@0.1.0:lib:loom_core:test', 'rustc:rust_lib_loom_spike', 'rustc:loom-preview@0.1.0:bin:loom-preview:test', 'rustc:matrix-sdk@')) or n.startswith('clippy:clippy:rust_lib'):
        a = run['argv']
        print(n, '\n   sources:', [i['path'] for i in run['inputs'] if i['key'].startswith('@source:')], '\n   start:', ' '.join(a[:a.index('--') + 8])[:300], '\n   output:', run['output'], run.get('tree'))
