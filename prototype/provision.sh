#!/usr/bin/env bash
# Assemble each toolchain once in the user cache, with its lock digest as the
# directory name. The number after it goes up when this script assembles the
# same lock in another way; engine.zig, run.sh and windows.sh have it too.
#
#   bash provision.sh [ARCH]      this checkout's locks
#   bash provision.sh LOCK...     what six runs for a plan's locks
#
# The user cache is ${XDG_CACHE_HOME:-$HOME/.cache}/six. A repository can supply
# a lock, so its archives are unpacked in a sandbox that can write only to the
# new toolchain. Six embeds this script, so it must not read files beside it.
set -euo pipefail
locks=()
if [[ $# == 0 || $1 != *.lock ]]; then
  checkout=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  arch=${1:-$(uname -m)}
  case $arch in
    x86_64) locks=("$checkout/bootstrap.lock" "$checkout/toolchain.lock") ;;
    aarch64) locks=("$checkout/bootstrap-aarch64.lock") ;;
    *) echo 'Unsupported Linux host architecture' >&2; exit 1 ;;
  esac
else
  for lock in "$@"; do locks+=("$(realpath "$lock")"); done
fi
mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}/six/.out/toolchains"
cd "${XDG_CACHE_HOME:-$HOME/.cache}/six"
# Actions see these files' modes.
umask 022
exec 9>.out/provision.lock
flock 9

# The analysis server asks pub.dev for the newest plugins, with no option to
# stay offline. Give its `dart pub upgrade` one.
offline_plugins() {
  mv "$1/dart" "$1/dart.bin"
  cat > "$1/dart" <<'EOF'
#!/bin/sh
case "$1:$PUB_ENVIRONMENT" in pub:*analysis_server.plugin_manager*) set -- "$@" --offline ;; esac
exec /usr/lib/dart/bin/dart.bin "$@"
EOF
  chmod +x "$1/dart"
}

# Does most of the work of unpacking the archive /six/archive, whose URL ends
# in $1, in the scratch directory. Zig and Rust become the files in `tree`, and
# any other .tar.xz the tar file `plain`. Runs in the sandbox, where several do
# at once.
inflate() {
  case $1 in
    node-v*-linux-*.tar.xz|flutter_linux_*.tar.xz) xz -dc /six/archive > plain ;;
    *.tar.xz) mkdir tree && tar -xf /six/archive -C tree --strip-components=1 ;;
  esac
}

# Adds the archive /six/archive, whose URL ends in $1, to /six/root. Runs in the
# sandbox, because an archive's links can lead anywhere. The scratch directory
# is inside /six/root here, so what `inflate` left in `tree` joins the
# toolchain as links, without another copy.
unpack() {
  local name=$1 archive=/six/archive root=/six/root
  case $name in
    zig-*.tar.xz)
      cp -alf tree/. "$root/" ;;
    roc-*.tar.gz)
      tar -xf "$archive" -C "$root" --strip-components=1 ;;
    *.deb)
      # A Debian package, such as glibc for ARM64 or Caddy: its data
      # member, read from the ar archive with coreutils alone.
      [[ $(head -c 8 "$archive") == '!<arch>' ]] || { echo "not a Debian package: $name" >&2; exit 1; }
      offset=8
      while :; do
        header=$(dd if="$archive" iflag=skip_bytes,count_bytes skip="$offset" count=60 status=none)
        (( ${#header} >= 58 )) || { echo "no data member in $name" >&2; exit 1; }
        member=${header:0:16} size=${header:48:10}
        member=${member%% *} size=${size%% *}
        [[ $size =~ ^[0-9]+$ ]] || exit 1
        if [[ ${member%/} == data.tar.[xg]z ]]; then
          [[ ${member%/} == *.xz ]] && filter=-J || filter=-z
          dd if="$archive" iflag=skip_bytes,count_bytes skip="$((offset + 60))" count="$size" bs=64K status=none |
            tar -x "$filter" -C "$root" --exclude=./usr/share
          break
        fi
        offset=$((offset + 60 + size + size % 2))
      done
      [[ $name != dart_* ]] || offline_plugins "$root/usr/lib/dart/bin" ;;
    *.pkg.tar.zst)
      # An Arch Linux package, such as glibc: its files without the package
      # metadata, headers or docs. glibc programs load /lib64's loader.
      tar --zstd -xf "$archive" -C "$root" --exclude='.[A-Z]*' --exclude=usr/include --exclude=usr/share
      [[ -e $root/lib64 || ! -e $root/usr/lib/ld-linux-x86-64.so.2 ]] || ln -s usr/lib "$root/lib64" ;;
    *.tar.zst)
      # Roc's link inputs, for the CPU whose Roc the lock pins.
      musl=x64musl
      ! grep -q '/roc-linux_arm64-' /six/lock || musl=arm64musl
      tar --zstd -xf "$archive" -C "$root" "targets/$musl"/{rcrt1.o,libc.a} ;;
    ZigGlue.roc) cp "$archive" "$root/ZigGlue.roc" ;;
    node-v*-linux-*.tar.xz)
      mkdir -p "$root/usr/local"
      tar -xf "$archive" -C "$root/usr/local" --strip-components=1 ;;
    flutter_linux_*.tar.xz)
      # Without .git, the tool reads its version from a file instead of
      # asking git. It makes the package list that goes in .dart_tool on its
      # first run, which here is an action, so later ones find it there.
      ios=$root/opt/flutter/bin/cache/artifacts
      mkdir -p "$ios"/lib{imobiledevice,usbmuxd} "$root"/usr/{bin,lib}
      tar -xf "$archive" -C "$root/opt" --exclude=flutter/{.git,packages/flutter_tools/.dart_tool}
      ln -s /tmp/work/.six/flutter/config "$root/opt/flutter/packages/flutter_tools/.dart_tool"
      ln -s /opt/flutter/bin/cache/dart-sdk "$root/usr/lib/dart"
      offline_plugins "$root/opt/flutter/bin/cache/dart-sdk/bin"
      # It repeats a download that Linux skips while these macOS tools lack.
      touch "$ios"/{libimobiledevice/{idevicescreenshot,idevicesyslog},libusbmuxd/iproxy}
      # bin/flutter wants bash and git, and then starts this. Git would only
      # tell it about newer releases.
      printf '#!/bin/sh\nexec dart --packages=%s %s --no-version-check "$@"\n' /opt/flutter/packages/flutter_tools/.dart_tool/package_config.json \
        /opt/flutter/bin/cache/flutter_tools.snapshot > "$root/usr/bin/flutter"
      chmod +x "$root/usr/bin/flutter" ;;
    *.apk)
      tar --warning=no-unknown-keyword -xf "$archive" -C "$root" --exclude='.SIGN*' --exclude='.PKGINFO' \
        --exclude='.post-*' --exclude='.pre-*' --exclude='.trigger'
      # Alpine's install trigger would link each busybox applet; do it here.
      if [[ $name == busybox-[0-9]*.apk ]]; then
        while read -r applet; do
          [[ $applet =~ ^[a-z/]+/[^/]+$ && ! -e $root/$applet && ! -L $root/$applet ]] || continue
          mkdir -p "$root/${applet%/*}"
          ln -s /bin/busybox "$root/$applet"
        done < "$root/etc/busybox-paths.d/busybox"
      fi ;;
    *.tar.xz)
      # A Rust archive: each directory that `components` lists holds what goes
      # in the prefix, and a list of that for Rust's own installer.
      mkdir -p "$root/usr/local"
      while read -r component; do
        cp -alf "tree/$component/." "$root/usr/local/"
        rm "$root/usr/local/manifest.in"
      done < tree/components ;;
    *) echo "unsupported toolchain archive: $name" >&2; exit 1 ;;
  esac
}

# Runs the function $1 on $archive, whose URL ends in $2, with the host's own
# tools, and without its other files or network. Only unpack sees the toolchain.
# The archive's scratch directory is inside the toolchain, and lasts from
# inflate to unpack.
sandboxed() {
  local system=() dir scratch=.six-scratch/${archive##*.} place=()
  for dir in /bin /sbin /lib /lib32 /lib64; do
    if [[ -L $dir ]]; then system+=(--symlink "$(readlink "$dir")" "$dir")
    elif [[ -d $dir ]]; then system+=(--ro-bind "$dir" "$dir"); fi
  done
  mkdir -p "$staging/root/$scratch"
  if [[ $1 == unpack ]]; then place=(--bind "$staging/root" /six/root --chdir "/six/root/$scratch")
  else place=(--bind "$staging/root/$scratch" /six/scratch --chdir /six/scratch); fi
  bwrap --die-with-parent --unshare-all --new-session --clearenv --setenv PATH /usr/local/bin:/usr/bin:/bin \
    --ro-bind /usr /usr "${system[@]}" --ro-bind-try /etc/alternatives /etc/alternatives \
    --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache --proc /proc --dev /dev --tmpfs /tmp \
    --ro-bind "$staging/lock" /six/lock --ro-bind "$archive" /six/archive "${place[@]}" \
    -- bash -euo pipefail -c "$(declare -f offline_plugins inflate unpack); $1 \"\$1\"" "$1" "$2" </dev/null 9>&-
  [[ ! -e $staging/root/$scratch/plain ]] || mv "$staging/root/$scratch/plain" "$archive"
  [[ $1 != unpack ]] || rm -rf "$staging/root/$scratch"
}

# A copy of https://ziglang.org/download/community-mirrors.txt for when that is
# down. Six reads these lines for Windows downloads too.
zig_mirrors='
https://pkg.hexops.org/zig
https://zigmirror.hryx.net/zig
https://zig.linus.dev/zig
https://zig.squirl.dev
https://zig.mirror.mschae23.de/zig
https://ziglang.freetls.fastly.net
https://zig.tilok.dev
https://zig-mirror.tsimnet.eu/zig
https://pkg.earth/zig
https://fs.liujiacai.net/zigbuilds
https://zigmirror.com
https://zig.chainsafe.dev
https://zig.savalione.com
https://zig.bcr.ist
https://zig.vortan.dev/zig
https://pkg.alexrp.com/zig
'

# Downloads $2, whose digest is $1, to $archive. Zig asks automated
# downloads to use its community's mirrors, because ziglang.org is one slow
# machine. The digest makes any mirror safe. The mirrors' speed limit is high so
# that a slow one gives way to the next, and ziglang.org's is only for stalls.
# When ziglang.org is down there is nothing to fall back to, so try every mirror.
fetch() {
  local checksum=$1 url=$2 mirror mirrors
  if [[ $url == https://ziglang.org/download/* ]]; then
    mirrors=$(curl --proto '=https' -fsSL --max-time 10 https://ziglang.org/download/community-mirrors.txt | shuf -n 4) ||
      mirrors=$(shuf <<< "$zig_mirrors")
    while read -r mirror; do
      if curl --proto '=https' -fsSL --connect-timeout 5 --speed-limit 500000 --speed-time 10 --max-time 180 \
        "$mirror/${url##*/}?source=six" -o "$archive" && verify "$checksum"; then return; fi
      echo "Zig mirror $mirror failed" >&2
    done < <(grep '^https://' <<< "$mirrors")
  fi
  curl --compressed --retry 3 --proto '=https' -fsSL --connect-timeout 20 --speed-limit 1000 --speed-time 30 "$url" -o "$archive"
  verify "$checksum"
}

verify() { echo "$1  $archive" | sha256sum -c --quiet; }

assemble() (
  staging=$(mktemp -d .out/toolchains/.stage.XXXXXX)
  trap 'rm -rf "$staging"' EXIT
  cp "$1" "$staging/lock"
  base=".out/toolchains/$(sha256sum "$staging/lock" | cut -d ' ' -f 1)-2"
  # The time says that it is in use, for cleanup.zig.
  [[ ! -f "$base/.complete" ]] || { touch "$base/.complete"; exit 0; }
  echo "Provisioning ${1##*/} in $PWD/$base" >&2
  mkdir -p "$staging"/root/{proc,dev,tmp,etc}
  # Actions have a loopback network, but nothing else to look its name up in.
  printf '127.0.0.1 localhost\n::1 localhost\n' > "$staging/root/etc/hosts"
  # Downloading, decompressing and writing files take the longest, so the
  # archives do those side by side. A later archive can replace an earlier
  # one's files, so they join the toolchain one at a time, in the lock's order.
  local pids=() names=() archive i
  while read -r checksum url || [[ -n $checksum ]]; do
    [[ $checksum =~ ^[0-9a-f]{64}$ && $url == https://* ]] || exit 1
    archive=$staging/archive.${#pids[@]}
    (fetch "$checksum" "$url" && sandboxed inflate "${url##*/}") &
    pids+=($!) names+=("${url##*/}")
  done < "$staging/lock"
  for i in "${!pids[@]}"; do
    archive=$staging/archive.$i
    wait "${pids[i]}"
    sandboxed unpack "${names[i]}"
    rm "$archive"
  done
  rmdir "$staging/root/.six-scratch"
  cmp "$1" "$staging/lock"
  touch "$staging/.complete"
  mv -T "$staging" "$base"
)

for lock in "${locks[@]}"; do assemble "$lock"; done
