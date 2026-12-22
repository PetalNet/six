#!/usr/bin/env bash
# Print platform/NodeReleases.roc: the published SHA-256 of each Linux build of
# Node from version 18 on. Run it to teach Six about later releases:
#
#   bash node-releases.sh >/tmp/releases && mv /tmp/releases platform/NodeReleases.roc
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
official=https://nodejs.org/dist unofficial=https://unofficial-builds.nodejs.org/download/release
get() { curl --retry 3 --proto '=https' -fsS "$@"; }
list() { get "$1/index.tab" | awk -F '\t' '/^v[0-9]+\.[0-9]+\.[0-9]+\t/ && substr($1, 2) + 0 >= 18 { print substr($1, 2) }' | sort -V; }
list "$official" >"$work/official"
list "$unofficial" >"$work/unofficial"
for site in official unofficial; do
  while read -r version; do
    printf 'url = "%s/v%s/SHASUMS256.txt"\noutput = "%s/%s.%s"\n' "${!site}" "$version" "$work" "$version" "$site"
  done <"$work/$site"
done >"$work/urls"
get --parallel -K "$work/urls"

cat <<'ROC'
## Written by node-releases.sh. Each line of `table` has a version, then the
## SHA-256 of its Linux build for x64 with glibc, x64 with musl, arm64 with
## glibc and arm64 with musl, or `-` where Node has none.
NodeReleases := [].{
	table : Str
	table =
ROC
while read -r version; do
  touch "$work/$version.unofficial"
  row=$version
  for build in official:x64 unofficial:x64-musl official:arm64 unofficial:arm64-musl; do
    sum=$(awk -v name="node-v$version-linux-${build#*:}.tar.xz" '$2 == name { print $1 }' "$work/$version.${build%%:*}")
    [[ -z $sum || $sum =~ ^[0-9a-f]{64}$ ]] || { echo "bad checksum for Node $version" >&2; exit 1; }
    row+=" ${sum:--}"
  done
  printf '\t\t\\\\%s\n' "$row"
done <"$work/official"
echo '}'
