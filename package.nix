# Repackages AWS's official prebuilt AWS Emulator (a Rust binary shipped in a
# .deb) for Nix.
# Version and checksums live in sources.json, bumped by .github/workflows/update.yml.
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  autoPatchelfHook,
  makeBinaryWrapper,
  versionCheckHook,
  curl,
  jq,
}:

let
  sources = lib.importJSON ./sources.json;

  # Unlisted systems fall back to an arbitrary entry so `name`, `version` and
  # `meta` still evaluate; `meta.platforms` then rejects the package with
  # Nix's usual unsupported-platform error instead of a hard `throw`.
  source = sources.${stdenv.hostPlatform.system} or sources.x86_64-linux;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "aws-emulator";
  inherit (source) version;

  src = fetchurl {
    inherit (source) url;
    hash = "sha256:${source.sha256}";
  };

  strictDeps = true;
  __structuredAttrs = true;

  # dpkg's setup hook unpacks the .deb into ./root, which becomes the source
  # root. It holds opt/aws-emulator/{bin/aws-emulator,THIRD_PARTY_LICENSES};
  # the package's maintainer scripts only add the /usr/bin symlink, which
  # $out/bin replaces.
  nativeBuildInputs = [
    dpkg
    autoPatchelfHook
    makeBinaryWrapper
  ];

  dontConfigure = true;
  dontBuild = true;

  # Upstream already strips the binary; another pass over its 1.4 GB gains
  # nothing. It links only against glibc, which autoPatchelf points at the
  # store.
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 opt/aws-emulator/bin/aws-emulator $out/libexec/aws-emulator
    install -Dm644 opt/aws-emulator/THIRD_PARTY_LICENSES -t $out/share/doc/aws-emulator
    runHook postInstall
  '';

  # Telemetry is on upstream; default it to off. --set-default keeps a value
  # the user exported, so `EMULATOR_TELEMETRY=on` opts back in. Upstream
  # treats any opt-out as final, so `-t on` and `enabled = true` in
  # config.toml do not override this one.
  # Wrap after autoPatchelf (fixupPhase) so it patches the real binary.
  postFixup = ''
    makeBinaryWrapper $out/libexec/aws-emulator $out/bin/aws-emulator \
      --set-default EMULATOR_TELEMETRY off
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [
    versionCheckHook
    curl
    jq
  ];

  # Beyond `--version`: start the server, find its endpoint in the startup
  # log, and query the health route over TLS with the CA it generated. Then
  # check the telemetry default and that `EMULATOR_TELEMETRY=on` still
  # turns it back on.
  # The sandbox is offline with loopback only. Port 0 lets the OS pick, so
  # unsandboxed builds can't clash with a running emulator.
  installCheckPhase = ''
    runHook preInstallCheck

    export HOME=$TMPDIR/home
    mkdir -p "$HOME"
    unset EMULATOR_TELEMETRY EMULATOR_CONFIG

    # The startup line ("emulator server information") carries the URLs and
    # file paths; search every object so the exact nesting doesn't matter.
    field() { # log key
      # -n with `inputs` so first() can stop at the first match; piping into
      # `head -1` would risk SIGPIPE under stdenv's pipefail.
      jq -nrR --arg k "$2" 'first(inputs | fromjson? | .. | objects | .[$k]? // empty | strings)' "$1"
    }

    # Start the emulator, wait for its startup line, and leave its pid in
    # $pid and its health URL and CA file in $health and $ca.
    start() { # log [args...]
      local log=$1
      shift
      $out/bin/aws-emulator --port 0 --idle-timeout 120 "$@" >"$log" 2>&1 &
      pid=$!
      health= ca=
      for _ in $(seq 120); do
        health=$(field "$log" health_check_url)
        ca=$(field "$log" ca_file)
        [[ -n "$health" && -n "$ca" ]] && return 0
        kill -0 $pid 2>/dev/null || { cat "$log" >&2; echo "aws-emulator exited during startup" >&2; exit 1; }
        sleep 0.5
      done
      cat "$log" >&2
      echo "no health_check_url/ca_file in the startup log" >&2
      kill $pid
      exit 1
    }

    stop() {
      kill $pid
      wait $pid || true
    }

    log=$TMPDIR/default.log
    start "$log"
    status=$(curl -fsS --cacert "$ca" "$health") || { cat "$log" >&2; stop; exit 1; }
    stop
    if [[ "$status" != ok ]]; then
      echo "health check at $health returned '$status', expected 'ok'" >&2
      exit 1
    fi
    echo "health check at $health: $status"

    # The emulator prints a plain-text notice with the telemetry state:
    # "... telemetry: enabled (...)" or "... telemetry: disabled (via ...)".
    expect_telemetry() { # case enabled|disabled log
      if ! grep -q "telemetry: $2" "$3"; then
        cat "$3" >&2
        echo "telemetry with $1: expected '$2' in the startup notice" >&2
        exit 1
      fi
      echo "telemetry with $1: $2"
    }
    expect_telemetry "the package default" disabled "$log"

    log=$TMPDIR/opt-in.log
    EMULATOR_TELEMETRY=on start "$log"
    stop
    expect_telemetry "EMULATOR_TELEMETRY=on" enabled "$log"

    runHook postInstallCheck
  '';

  meta = {
    description = "Local emulator of the AWS APIs, from AWS's official prebuilt package";
    homepage = "https://aws.amazon.com/products/developer-tools/emulator/";
    downloadPage = "https://docs.aws.amazon.com/emulator/latest/userguide/getting-started-linux.html";
    changelog = "https://github.com/aws/aws-emulator/releases/tag/v${finalAttrs.version}";
    # CC0 for the emulator itself, Apache-2.0 for its vendor/ directory;
    # bundled crates' licenses are in share/doc/aws-emulator.
    license = with lib.licenses; [
      cc0
      asl20
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = lib.attrNames sources;
    mainProgram = "aws-emulator";
  };
})
