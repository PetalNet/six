#!/bin/bash
# Copies the already fetched toolchain entries (read from ../rs/store) into the Six store of the probe project, so its first build downloads little.
here=$(cd "$(dirname "$0")" && pwd)
id=$(python3 -c "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$here/ws")
dst=$here/home/.cache/six-0.2/$id/store; mkdir -p "$dst"
for key in $(python3 -c "import json;print(' '.join(json.load(open('$here/../rs/keys.json')).values()))"); do
  [ -e "$dst/$key" ] || nice -n 19 cp -a "$here/../rs/store/$key" "$dst/$key"
done
echo seeded; du -sh "$dst"
