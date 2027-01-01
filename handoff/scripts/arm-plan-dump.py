import os, subprocess, struct, sys
p = subprocess.Popen([os.environ['TMPDIR'] + '/usr/bin/qemu-aarch64', sys.argv[1], 'guest'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
n_msgs = 0
while True:
    head = p.stdout.read(4)
    if len(head) < 4: break
    n, = struct.unpack('<I', head); msg = p.stdout.read(n).decode()
    print(msg); n_msgs += 1
    p.stdin.write(b'\x02\x00\x00\x00ok'); p.stdin.flush()
    if msg == 'done': break
print('exit', p.wait(), 'messages', n_msgs, file=sys.stderr)
