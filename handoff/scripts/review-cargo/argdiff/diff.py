"""diff.py NAME PKG: compares, unit by unit, the compiler flags the library gives for the graph collected by collect.sh with the flags
real Cargo passed (`cargo -v`). Paths, hashes, output and linker plumbing are left out; what remains is printed where it differs."""
import json, os, re, shlex, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); name, pkg = sys.argv[1:3]
out = f'{here}/out/{name}'
src = '\\x1f'.join(['Cargo.toml', 'Cargo.lock'] + sorted(d for d in os.listdir(f'{here}/../cws') if os.path.isdir(f'{here}/../cws/{d}')))
ans = subprocess.run(['python3', f'{here}/../../rs/lib.py', f'{here}/../cargo-library', f'test\\nx86_64\\njob\\n{pkg}\\n{src}\\n2', f'{out}/packages.tsv', f'{out}/cfg', f'{out}/test-{pkg}.tsv'], capture_output=True, text=True).stdout
def norm(argv):
    crate = types = None; flags = []; types = []; test = ''; source = ''; ext = []
    i = 0
    while i < len(argv):
        a = argv[i]; nxt = argv[i + 1] if i + 1 < len(argv) else ''
        if a == '--crate-name': crate = nxt; i += 2; continue
        if a == '--crate-type': types.append(nxt); i += 2; continue
        if a == '--test': test = 'test'; i += 1; continue
        if a == '--cfg' and nxt == 'test': test = 'cfg-test'; i += 2; continue
        if a == '--extern': ext.append(nxt.split('=')[0]); i += 2; continue
        if a in ('-L', '--out-dir', '-o', '--sysroot', '--error-format', '--json', '--diagnostic-width'): i += 2; continue
        if a == '-C':
            if not re.match(r'(metadata|extra-filename|incremental|linker|linker-flavor|link-arg)(=|$)', nxt): flags.append('-C ' + nxt)
            i += 2; continue
        if a in ('--cfg', '--check-cfg', '--cap-lints', '-Z', '-l'): flags.append(a + ' ' + nxt); i += 2; continue
        if a.endswith('.rs'): source = a.replace('/src/', '', 1) if a.startswith('/src/') else a; source = re.sub(r'^/(tmp/v|crates)/', '', source); i += 1; continue
        if re.match(r'--(emit|error-format|json|diagnostic-width)=', a) or a in ('-',): i += 1; continue
        flags.append(a); i += 1
    return (crate, source, test, ','.join(types)), sorted(set(flags)), sorted(ext)
six = {}
for line in ans.split('\n'):
    step, req = line.split('\t', 1)
    if not step.startswith('rustc:'): continue
    argv = json.loads(req)['run']['argv']; argv = argv[argv.index('--') + 2:]
    k, f, e = norm(argv); six[k] = (f, e)
cargo = {}
for line in open(f'{out}/cargo-v.txt'):
    m = re.search(r'Running `(.*)`$', line.strip())
    if not m or ' --crate-name ' not in m.group(1): continue
    argv = shlex.split(m.group(1)); argv = argv[next(i for i, a in enumerate(argv) if a.endswith('rustc')) + 1:]
    k, f, e = norm(argv); cargo[k] = (f, e)
same = 0
for k in sorted(set(six) | set(cargo), key=str):
    a, b = six.get(k), cargo.get(k)
    if a is None or b is None: print('ONLY IN', 'Cargo' if a is None else 'Six', k); continue
    ignore = {'--cfg from_config'}; b = ([x for x in b[0] if x != '--force-warn=unused_crate_dependencies'], b[1])
    extra = [x for x in a[0] if x not in b[0] and x not in ignore]; missing = [x for x in b[0] if x not in a[0] and not x.startswith(('--cfg has_', '--check-cfg cfg(has_'))]
    if extra or missing or a[1] != b[1]:
        print('DIFF', k, '\n   Six only:', extra, '\n   Cargo only:', missing, '' if a[1] == b[1] else f'\n   externs {a[1]} vs {b[1]}')
    else: same += 1
print(f'{name}: {same} of {len(set(six) | set(cargo))} units get the same flags')
