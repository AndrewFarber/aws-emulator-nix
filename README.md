# aws-emulator-nix

[![build](https://github.com/AndrewFarber/aws-emulator-nix/actions/workflows/build.yml/badge.svg)](https://github.com/AndrewFarber/aws-emulator-nix/actions/workflows/build.yml)

Nix flake that packages the [AWS Emulator](https://aws.amazon.com/products/developer-tools/emulator/)
(`aws-emulator`) for Linux from AWS's official prebuilt `.deb`. The package
is downloaded from `downloads.aws.com` at build time. This repo contains no
redistributed binaries.

Supports `x86_64-linux` and `aarch64-linux`. The emulator is CC0-licensed
(Apache-2.0 for its `vendor/` directory;
[source](https://github.com/aws/aws-emulator)), but this package uses AWS's
prebuilt binary.

> [!NOTE]
> This is an unofficial community packaging, not affiliated with or endorsed
> by Amazon Web Services.

## Try it

```sh
nix run github:AndrewFarber/aws-emulator-nix -- --version
nix run github:AndrewFarber/aws-emulator-nix      # serves https://127.0.0.1:9297
```

## Use in a NixOS / Home Manager flake

```nix
inputs.aws-emulator.url = "github:AndrewFarber/aws-emulator-nix";
inputs.aws-emulator.inputs.nixpkgs.follows = "nixpkgs";  # optional

# then either
home.packages = [ inputs.aws-emulator.packages.${pkgs.stdenv.hostPlatform.system}.default ];
# or
nixpkgs.overlays = [ inputs.aws-emulator.overlays.default ];  # -> pkgs.aws-emulator
```

nixpkgs has no `aws-emulator`, so the overlay only adds one.

`packages` is built against this flake's locked nixpkgs (`nixos-unstable`)
unless you set `follows`.

## Running it

`aws-emulator` takes options only and runs in the foreground, serving every
emulated AWS API over HTTPS on one port (`127.0.0.1:9297` by default; `-p 0`
lets the OS pick). It needs no AWS account and no network access. Resources
live in memory and are gone when it stops.

For each run it writes an AWS config, generated credentials and its CA
certificate (also as a Java trust store) to `~/.aws/emulator/<port>/`, and
logs their paths as JSON on stdout. Point the AWS CLI or SDKs at it with
`AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE`, or `--endpoint-url`.
See AWS's [user guide](https://docs.aws.amazon.com/emulator/latest/userguide/getting-started.html)
and `aws-emulator --help`.

The store path is large: the binary alone is about 1.4 GB (a 300 MB
download), and every update adds a new one until you garbage-collect.

## Telemetry

**Off by default in this package.** Upstream turns telemetry on by default;
the `aws-emulator` wrapper sets `EMULATOR_TELEMETRY=off` unless you have
already set it, and the emulator's startup notice says
`telemetry: disabled (via EMULATOR_TELEMETRY=off)`.

To opt in, set `EMULATOR_TELEMETRY=on` in your environment. That is the only
way: the emulator treats any opt-out as final, so `aws-emulator -t on` or
`[telemetry] enabled = true` in `~/.aws/emulator/config.toml` doesn't
override the wrapper's default.

## How it works

AWS lists releases in
<https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS/versions.json>
and signs each package with GPG (a detached `.sig` next to it).

1. [`sources.json`](sources.json) pins one `.deb` per architecture by URL
   and SHA-256, and [`package.nix`](package.nix) fetches it with `fetchurl`.
2. `package.nix` unpacks the `.deb`, installs the binary in `libexec/` and
   `THIRD_PARTY_LICENSES` in `share/doc/aws-emulator`, and puts a small
   wrapper in `bin/aws-emulator` that defaults telemetry to off. The binary
   only links against glibc; `autoPatchelfHook` points it at the store's.
   The package's maintainer scripts only create the `/usr/bin` symlink, so
   nothing else is needed.
3. The build checks the version `aws-emulator --version` reports, then
   starts the server in the (offline) sandbox on a random port, reads the
   health URL and CA file from its startup log, and expects `ok` from
   `/__admin/health` over TLS with that CA. It also checks the startup
   notice reports telemetry disabled by default and enabled with
   `EMULATOR_TELEMETRY=on`.

## Updates

`.github/workflows/update.yml` runs daily at 06:00 UTC. AWS releases several
times a day, so each run picks up the newest release and skips the ones in
between. As a flake input, it's pinned in your `flake.lock`: you only download
a new version (and get a new 1.4 GB store path) when you update that input.
Unpinned `nix run github:AndrewFarber/aws-emulator-nix` follows `main`, so it
can fetch a new version each day.

1. `.github/update-sources.sh` reads `versions.json` and picks the newest LTS
   release. The manifest lists four-part versions (`1.0.1325.1`) for
   packages published as `1.0.1325-1`; the script maps one to the other and
   stops if the last part is ever not `.1`. For a new version it downloads
   each `.deb` and its `.sig` and checks:
   - the signature, with `gpgv` against the pinned key in
     [`keys/aws-emulator.asc`](keys/aws-emulator.asc) (SSM Publishing,
     `98BC F336 A3BE 53B7 34E9 67C5 2E5B F49B D940 F624`, as documented by
     AWS);
   - the `.deb`'s `Package`, `Version` and `Architecture` fields;
   - the ELF architecture of the binary inside.

   `versions.json` itself is unsigned; it only names the version to try. The
   script refuses a version older than the one pinned and architectures that
   disagree on the version. A version that is already pinned is kept without
   downloading it again.
2. If anything changed, the package is built for both architectures
   (`build.yml`; aarch64 on GitHub's `ubuntu-24.04-arm` runner).
3. Only if the build passes, the new `sources.json` is committed to `main`.
   If `main` moved while the run was building, the commit is skipped (that
   combination was never built), and the next run starts over. The workflow
   only runs from `main`.

`.github/workflows/update-lock.yml` does the same weekly (Mondays at 18:00
UTC, away from the daily 06:00 run) with `nix flake update nixpkgs` for
`flake.lock`.

To update locally instead: `just update` (AWS Emulator) or `just update-lock`
(nixpkgs), then `just build`.

The workflows run with read-only tokens. Only the final commit jobs get
`contents: write`, and every action is pinned to a commit SHA (Dependabot
proposes bumps). Those commit jobs push straight to `main`, so branch
protection on `main` must allow `github-actions[bot]` to push.

## Development

```sh
git clone https://github.com/AndrewFarber/aws-emulator-nix
cd aws-emulator-nix
direnv allow   # or: nix develop
```

The dev shell provides `just`, the lint tools, and `curl`/`jq`/`gpg`/`dpkg`
for the update script. The repo ships an `.envrc` (`use flake`), so with
[direnv](https://direnv.net) and nix-direnv the shell loads automatically on
`cd`. Without direnv, enter it with `nix develop` or prefix commands with
`nix develop -c` (e.g. `nix develop -c just update`).

`just` lists the recipes: `lint`, `fmt`, `check`, `build`, `run`, `update`,
`update-lock`.

## Known limitations

- **Linux only.** AWS ships native packages for Linux only; macOS and
  Windows get a Docker image, which this flake doesn't package. Building
  from source needs over 100 GB of disk, so that isn't done either.
- **Key rotation needs a human.** AWS publishes its signing key as
  `keys/gpg/current.asc`. If it rotates, the update script fails until the
  new key is checked and committed to `keys/`.
- **Large downloads.** Each architecture's `.deb` is about 300 MB, and CI
  downloads both on every update.
