#!/bin/sh
# Reproducible toolchain setup for Ubuntu 24.04.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
PREFIX=${PREFIX:-/usr}
CACHE="$ROOT/.cache"
mkdir -p "$CACHE"

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing command: $1" >&2
    exit 1
  }
}

echo "== apt packages =="
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    guile-3.0 guile-3.0-dev guile-gcrypt guile-gnutls \
    libgcrypt20-dev libgnutls28-dev pkg-config \
    autoconf automake libtool texinfo gettext autopoint \
    build-essential git curl ca-certificates \
    capnproto libcapnp-dev python3
fi

need_cmd guile
need_cmd cargo
need_cmd capnp

echo "== rust toolchain =="
if command -v rustup >/dev/null 2>&1; then
  rustup toolchain install stable --profile minimal
  rustup default stable
fi
rustc --version
# veilid-core 0.5.8 needs rustc >= 1.89
python3 - <<'PY'
import subprocess, sys
ver = subprocess.check_output(["rustc", "--version"], text=True).split()[1]
major, minor, *_ = ver.split(".")
if (int(major), int(minor)) < (1, 89):
    sys.exit(f"rustc {ver} is too old for veilid-core 0.5.8")
print("rustc is new enough for veilid-core 0.5.8")
PY

build_autotools() {
  name=$1
  src=$2
  echo "== build $name =="
  cd "$src"
  if [ -x ./bootstrap.sh ]; then
    ./bootstrap.sh
  elif [ -x ./bootstrap ]; then
    ./bootstrap
  elif [ ! -f ./configure ]; then
    autoreconf -vfi
  fi
  ./configure --prefix="$PREFIX"
  make -j"$(nproc)"
  if [ "$PREFIX" = /usr ]; then
    sudo make install
  else
    make install
  fi
}

if ! guile -c '(use-modules (fibers))' >/dev/null 2>&1; then
  if [ ! -d "$CACHE/fibers" ]; then
    git clone --depth 1 --branch v1.4.3 https://codeberg.org/guile/fibers.git "$CACHE/fibers"
  fi
  build_autotools fibers "$CACHE/fibers"
fi

if ! guile -c '(use-modules (web socket server))' >/dev/null 2>&1; then
  if [ ! -f "$CACHE/guile-websocket-0.2.1.tar.gz" ]; then
    curl -fsSL -o "$CACHE/guile-websocket-0.2.1.tar.gz" \
      https://files.dthompson.us/releases/guile-websocket/guile-websocket-0.2.1.tar.gz
  fi
  tar -C "$CACHE" -xzf "$CACHE/guile-websocket-0.2.1.tar.gz"
  build_autotools guile-websocket "$CACHE/guile-websocket-0.2.1"
fi

if ! guile -c '(use-modules (goblins) (goblins ocapn captp))' >/dev/null 2>&1; then
  if [ ! -f "$CACHE/guile-goblins-0.18.0.tar.gz" ]; then
    curl -fsSL -o "$CACHE/guile-goblins-0.18.0.tar.gz" \
      https://files.spritely.institute/releases/guile-goblins/guile-goblins-0.18.0.tar.gz
  fi
  tar -C "$CACHE" -xzf "$CACHE/guile-goblins-0.18.0.tar.gz"
  cd "$CACHE/guile-goblins-0.18.0"
  ./configure GUILE="$(command -v guile)" --prefix="$PREFIX"
  make -j"$(nproc)"
  if [ "$PREFIX" = /usr ]; then
    sudo make install
  else
    make install
  fi
fi

echo "== veilid-bridge =="
cd "$ROOT/bridge/veilid-bridge"
cargo build --release

echo "== smoke =="
guile -c '(use-modules (goblins) (fibers) (gnutls)) (display "guile deps ok\n")'
test -x "$ROOT/bridge/veilid-bridge/target/release/veilid-bridge"
echo "setup complete"
