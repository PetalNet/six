import json,hashlib,os,shutil
from pathlib import Path
base=Path(__file__).resolve().parent
pkg=base/'sixpkgs'
project=hashlib.sha256(bytes(pkg)).hexdigest()
old=base/'guix/.cache/six-0.2'/project/'store'
files=[entry for f in ['verified','recovered'] for entry in json.loads((base/(f+'.json')).read_text()) if entry]
assert len(files)==len(set(x[0] for x in files))==280
manifest=[]
for line in (base/'upstream/steps/manifest').read_text().splitlines():
    if not line or line.startswith('#') or ' (' in line or line.startswith('define:'): continue
    if line in ['improve: finalize_fhs','improve: populate_device_nodes','improve: clean_sources']: continue
    manifest.append(line)
    if line=='build: gcc-10.5.0': break
assert manifest[-1]=='build: gcc-10.5.0'
with (pkg/'Sources.roc').open('w') as out:
    print('# Inputs from live-bootstrap 390b0f2633f1fbcf0da8120fae580df6ab81e178, steps/manifest and steps/*/sources.\nSources := [].{',file=out)
    print('    manifest = '+json.dumps('\n'.join(manifest)+'\n'),file=out)
    print('    archives = [',file=out)
    for triple in sorted(files[4:]): print('        ('+', '.join(map(json.dumps,triple))+'),',file=out)
    print('    ]\n}',file=out)
for name,url,sha in files:
    def key(v):return hashlib.sha256(b'six:'+v+b':linux:x86_64:file:\0'+sha.encode()).hexdigest()
    src=old/key(b'1')/'source'
    if not src.is_file(): src=old/key(b'2')/'source'
    assert hashlib.file_digest(src.open('rb'),'sha256').hexdigest()==sha,name
    for mode in ['overlay','copy']:
        dst=base/('gcc-'+mode)/'.cache/six-0.2'/project/'store'/key(b'2')/'source'
        dst.parent.mkdir(exist_ok=True,parents=True)
        if not dst.exists(): shutil.copyfile(src,dst)
        dst.chmod(0o644);os.utime(dst,(0,0))
        assert hashlib.file_digest(dst.open('rb'),'sha256').hexdigest()==sha
print(len(files),'verified downloads;',len(manifest),'directives')
