# review11

Review of commit 4832ea4 (cache results pass through files) and a re-check of
round-two items A to E against fca862e. Nothing here edits the repository.

## Layout

- `.six/six`, `.six/worker`: copies of the main checkout's binaries, taken at
  03:32 UTC on 2026-12-29 (built from 4832ea4).
- `src/`: `git archive 4832ea4`, for reading and `zig test platform.zig`.
- `runtime/`, `tests/`: copies, so that `python3 tests/roots.py` runs against
  `.six/` here.
- `mut/`: a mutant. `mut/cache.zig` has a `digest` that reads one buffer and
  does not loop; `mut/.six/worker` is built from it (`six` is unchanged).
  `cd mut && python3 tests/roots.py` passes with it.
- `probes/`: the probe scripts.

## Setup

    export TMPDIR=/home/user/workspace/repo/.amp/in/orb-backup PATH=$TMPDIR/sdk:$PATH
    cd /home/user/workspace/repo/.amp/in/orb-backup/review11

Every probe makes its files under `probes/run-*` and `/tmp/r11*` and removes
them when it ends.

## Probes for 4832ea4

- `probes/cachelib.py`, `probes/workerlib.py`: helpers (a real `six cache`
  server, the wire protocol in Python, requests given straight to the worker).
- `probes/gen.c` (`gen`): the tool the steps run; writes pseudo-random trees.
- `python3 probes/c1_sizes.py`: server, archives of 1 byte to 5 MiB around the
  64 KiB piece, wrong signatures, announced lengths.
- `python3 probes/c2_server.py`: server, 24 MiB entries: damage and repair,
  concurrent repair, an entry that changes while it is sent, kill -9 in an upload.
- `python3 probes/c3_unsigned.py`: server, what a client without the key makes
  it hold on disk and for how long (takes 270 s).
- `python3 probes/w1_roundtrip.py`: worker and server, publish from one store
  and restore into another at sizes around the piece. `w1_roundtrip.py big`
  does one 270 MiB result (about 2 GB of disk for a minute or two).
  `R11_WORKER=$PWD/mut/.six/worker python3 probes/w1_roundtrip.py` shows the
  mutant failing from two pieces on.
- `python3 probes/w2_failures.py [mode ...]`: worker against a scripted server:
  miss, half a result, damaged, other key, stalls, uploads not taken, kills,
  and the `download` file shrinking or changing once complete.
  `w2_failures.py announce-2GiB:` takes 270 s.

## Probes for items A to E (fca862e)

- A: `R11_COARSE=<mount of an ext4 image made with mke2fs -I 128>
  python3 probes/p_coarse2.py` and `probes/p_coarse_race.py`.
- B: `python3 probes/p_cache.py`.
- C: `python3 probes/p_stamp.py`.
- D: `python3 probes/p_large.py overhead-100k-small-plus-420MB`.
- E: `python3 probes/p_library3.py`.

`harness.py`, `tool.c` (`t`), `cp.c` (`cp`), `p_coarse.py` and `p_library.py`
are the round-two helpers these use.
