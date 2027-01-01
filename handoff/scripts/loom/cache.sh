#!/bin/bash
# Two empty stores share one cache server on the Loom trial project.
# The first build publishes; the second must run no tool. Results go to /tmp/loom-cache.log.
cd "$(dirname "$0")/proj" || exit 1
ulimit -n 65536
cache=/tmp/lc
rm -rf "$cache" ../homeA ../homeB
mkdir -p "$cache"
# Public test key from RFC 8032, section 7.1.
printf '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60' | xxd -r -p > /tmp/lc-seed
export SIX_CACHE=$cache SIX_CACHE_PUBLIC_KEY=d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a
{
    ../../loomsix/six cache &
    server=$!
    while [ ! -S "$cache/socket" ]; do sleep 0.1; done
    start=$(date +%s)
    HOME=$PWD/../homeA SIX_CACHE_SIGNING_KEY=/tmp/lc-seed ../../loomsix/six build > /tmp/loom-cache-a.log 2>&1
    echo "publish: exit $? after $(( $(date +%s) - start ))s; $(tail -1 /tmp/loom-cache-a.log); cache holds $(ls "$cache" | wc -l) entries, $(du -sh "$cache" | cut -f1)"
    start=$(date +%s)
    HOME=$PWD/../homeB strace -f -qq -e trace=execve -o /tmp/loom-cache-b.trace ../../loomsix/six build > /tmp/loom-cache-b.log 2>&1
    echo "reuse: exit $? after $(( $(date +%s) - start ))s; $(tail -1 /tmp/loom-cache-b.log); tool runs: $(grep '"--hostname", "six"' /tmp/loom-cache-b.trace | grep -c ' = 0$')"
    kill $server
    echo finished
} > /tmp/loom-cache.log 2>&1
exec sleep infinity
