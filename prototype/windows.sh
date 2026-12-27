#!/usr/bin/env bash
# windows.sh [x86_64|aarch64] builds .out/six.exe, on Linux or in WSL2, for this
# machine's CPU by default. It carries the host library that Roc plans link in
# WSL2, and on x86-64, where Roc runs on Windows itself, the one they link there.
set -euo pipefail
cd "$(dirname "$0")"
machine=$(uname -m)
arch=${1:-$machine}
case $arch in
  x86_64) musl=x64musl ;;
  aarch64) musl=arm64musl ;;
  *) echo 'usage: windows.sh [x86_64|aarch64]' >&2; exit 2 ;;
esac
lock=bootstrap.lock
if [[ $machine != x86_64 ]]; then lock=bootstrap-$machine.lock; fi
bash provision.sh "$lock"
tools="${XDG_CACHE_HOME:-$HOME/.cache}/six/.out/toolchains/$(sha256sum "$lock" | cut -d ' ' -f 1)-2/root"
mingw=$tools/lib/libc/mingw

windows_host() {
  # Without a C runtime nothing sets up thread-local storage, and the host
  # has only one thread.
  "$tools/zig" build-lib host.zig -target x86_64-windows-gnu "${flags[@]}" -fcompiler-rt -fsingle-threaded -femit-bin=platform/targets/x64mingw/host.lib
  # Roc links only what a platform lists, so list the system imports too.
  for dll in kernel32 ntdll; do
    "$tools/zig" cc -w -Qunused-arguments -target x86_64-windows-gnu -E -P -x assembler-with-cpp -DDEF_X64 -I"$mingw/def-include" "$mingw/lib-common/$dll.def.in" -o ".out/$dll.def"
    "$tools/zig" dlltool -m i386:x86-64 -d ".out/$dll.def" -l "platform/targets/x64mingw/$dll.lib"
  done
}

# A copy keeps this checkout's own installed platform as it is.
mkdir -p .out
stage=$(mktemp -d .out/windows.XXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage"/{.out,platform/targets/{$musl,x64mingw}}
cp *.zig *.lock provision.sh "$stage/"
cp platform/*.{roc,zig} "$stage/platform/"
(
  cd "$stage"
  "$tools/roc" glue "$tools/ZigGlue.roc" .out platform/main.roc
  flags=(-mcpu=baseline -O ReleaseSafe -fstrip)
  "$tools/zig" build-lib host.zig -target "$arch-linux-musl" "${flags[@]}" -fPIC -fcompiler-rt -femit-bin=platform/targets/$musl/libhost.a
  if [[ $arch == x86_64 ]]; then windows_host; fi
  "$tools/zig" build-exe executor.zig -target "$arch-windows-gnu" "${flags[@]}" -femit-bin=.out/six.exe
)
mv -f "$stage/.out/six.exe" .out/six.exe
echo "Built .out/six.exe"
