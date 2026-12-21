{ pkgs, lib, ... }:
{
  # Guile has no devenv language module; pull the interpreter and Goblins
  # stack from nixpkgs. guile-goblins propagates fibers, gcrypt, gnutls,
  # and websocket, and those packages extend Guile's load path.
  packages = [
    pkgs.guile
    pkgs.guile-goblins
    pkgs.guile-fibers
    pkgs.guile-gcrypt
    pkgs.guile-gnutls
    pkgs.guile-websocket
    pkgs.capnproto
    pkgs.pkg-config
    pkgs.openssl
    pkgs.sqlite
    pkgs.python3
    pkgs.which
  ];

  languages.rust = {
    enable = true;
    # veilid-core 0.5.8 needs rustc >= 1.89. The rolling nixpkgs pin in
    # devenv.lock is expected to provide a newer compiler.
    channel = "nixpkgs";
  };

  env = {
    SYNCHRONATOR_ROOT = lib.mkDefault (toString ./.);
  };

  scripts.build-bridge = {
    description = "Build the local veilid-bridge helper";
    exec = ''
      set -eu
      cd "$DEVENV_ROOT/bridge/veilid-bridge"
      cargo build --release
    '';
  };

  scripts.test-unit = {
    description = "Run framing and capability unit tests";
    exec = ''
      set -eu
      "$DEVENV_ROOT/tests/unit-framing.scm"
      "$DEVENV_ROOT/tests/unit-capability.scm"
      "$DEVENV_ROOT/tests/unit-identity.scm"
    '';
  };

  scripts.test-e2e = {
    description = "Run the live two-peer Veilid end-to-end suite";
    exec = ''
      set -eu
      "$DEVENV_ROOT/tests/e2e.sh"
    '';
  };

  scripts.synchronator = {
    description = "Run one Synchronator peer";
    exec = ''
      set -eu
      exec "$DEVENV_ROOT/bin/synchronator" "$@"
    '';
  };

  tasks."synchronator:bridge" = {
    description = "Build veilid-bridge";
    exec = "build-bridge";
    execIfModified = [
      "bridge/veilid-bridge/Cargo.toml"
      "bridge/veilid-bridge/Cargo.lock"
      "bridge/veilid-bridge/src"
    ];
  };

  enterShell = ''
    echo "Ophelia's Omniversal Synchronator"
    echo "  build-bridge   compile veilid-bridge"
    echo "  test-unit      framing, capability, and identity tests"
    echo "  test-e2e       live Veilid two-peer suite"
    echo "  synchronator   share or join a folder"
  '';
}
