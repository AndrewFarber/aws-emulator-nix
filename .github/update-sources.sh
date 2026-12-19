#!/usr/bin/env bash
# Rewrite sources.json from AWS's AWS Emulator release manifest (versions.json).
# Trust chain: pinned key (keys/aws-emulator.asc) -> detached GPG signature
# (.sig) -> the .deb -> its control fields (package, version, architecture)
# and the ELF architecture of the binary inside.
# versions.json is unsigned (HTTPS only); it only picks which version to try,
# and the signature check decides whether that package is accepted. This
# also refuses version downgrades and architectures that disagree on the
# version.
# Needs: curl, jq, gpg, gpgv, dpkg-deb, tar, sha256sum, od, GNU sort.
set -euo pipefail
# Keep errexit inside $(...) too; entry runs in a substitution.
shopt -s inherit_errexit

# Work from the repo root whatever the caller's cwd.
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."

base=https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"

die() {
  echo "update-sources: $*" >&2
  exit 1
}

# Query the current sources.json. A missing file means a fresh start; an
# unreadable one is an error, so it can't silently skip the downgrade check.
pinned() {
  [[ -e sources.json ]] || return 0
  jq "$@" sources.json || die "cannot read sources.json"
}

fetch() { # url file
  curl -fsSL --proto '=https' --tlsv1.2 "$1" -o "$2" || die "could not download $1"
}

gpg --quiet --dearmor --output "$work/key.gpg" keys/aws-emulator.asc

fetch "$base/versions.json" "$work/versions.json"

# The manifest lists four-part versions (1.0.1325.1), but the package is
# published as 1.0.1325-1 (Debian revision 1), matching the GitHub tag
# v1.0.1325. Every entry so far ends in .1; anything else has an unknown
# file name, so stop and let a human look.
latest=$(jq -r '
  .versions[]
  | select(.productId == "aws-emulator" and .releaseStream == "LTS")
  | .version
  | select(type == "string" and test("^[0-9]+(\\.[0-9]+){3}$"))
' "$work/versions.json" | sort -V | tail -1) || die "unexpected versions.json layout"
[[ -n "$latest" ]] || die "no LTS release in versions.json"
[[ "$latest" == *.1 ]] || die "newest version $latest does not end in .1; its package name is unknown"
version=${latest%.1}

# SC2016: the single-quoted $vars are jq variables, passed through pinned().
# shellcheck disable=SC2016
entry() { # nix-system deb-arch elf-machine
  local current newest url deb control header sha256

  current=$(pinned -r --arg sys "$1" '.[$sys].version // empty')
  if [[ -n "$current" ]]; then
    newest=$(printf '%s\n%s\n' "$current" "$version" | sort -V | tail -1)
    [[ "$newest" == "$version" ]] || die "refusing downgrade on $1: $current -> $version"
    # Already pinned (and verified when it was): keep the entry rather than
    # download 300 MB again. Nix enforces its hash on every build.
    if [[ "$current" == "$version" ]]; then
      pinned -c --arg sys "$1" '{($sys): .[$sys]}'
      return
    fi
  fi

  url=$base/aws-emulator_${version}-1_$2.deb
  deb=$work/aws-emulator.deb
  fetch "$url" "$deb"
  fetch "$url.sig" "$deb.sig"
  gpgv --quiet --keyring "$work/key.gpg" "$deb.sig" "$deb" ||
    die "$url: signature does not verify against keys/aws-emulator.asc"

  control=$(dpkg-deb --field "$deb" Package Version Architecture) || die "$url is not a readable .deb"
  [[ "$control" == "$(printf 'Package: aws-emulator\nVersion: %s-1\nArchitecture: %s' "$version" "$2")" ]] ||
    die "unexpected control fields in $url: $(tr '\n' ' ' <<<"$control")"

  # First 20 bytes of the binary, without unpacking all 1.4 GB: od stops
  # reading early, so the rest of the pipe dies of SIGPIPE (hence no
  # pipefail and no stderr here); the length check catches a real failure.
  header=$(
    set +o pipefail
    dpkg-deb --fsys-tarfile "$deb" 2>/dev/null |
      tar -xO ./opt/aws-emulator/bin/aws-emulator 2>/dev/null |
      od -An -tx1 -N20 | tr -d ' \n'
  )
  [[ ${#header} == 40 ]] || die "$url has no readable opt/aws-emulator/bin/aws-emulator"
  # ELF magic, then e_machine (little-endian 16-bit at offset 18).
  [[ "${header:0:8}" == 7f454c46 ]] || die "$url: aws-emulator is not an ELF binary"
  [[ "${header:36:4}" == "$3" ]] || die "$url: aws-emulator has ELF machine ${header:36:4}, expected $3"

  sha256=$(sha256sum "$deb" | cut -d' ' -f1)
  rm -f "$deb" "$deb.sig"

  jq -n --arg sys "$1" --arg version "$version" --arg url "$url" --arg sha256 "$sha256" \
    '{($sys): {$version, $url, $sha256}}'
}

# Build into the work dir: entry() reads the current sources.json, and a
# failure must leave it untouched.
{
  entry x86_64-linux amd64 3e00
  entry aarch64-linux arm64 b700
} | jq -s --sort-keys 'add' >"$work/sources.json"

# Both architectures must be on the same release.
[[ "$(jq '[.[].version] | unique | length' "$work/sources.json")" == 1 ]] ||
  die "architectures disagree on the version: $(jq -c 'map_values(.version)' "$work/sources.json")"

mv "$work/sources.json" sources.json
