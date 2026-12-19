# Ophelia's Omniversal Synchronator

A cozy, Syncthing-inspired folder sync prototype for small-to-medium files
(notes, journals, configs, docs). Peers are native Guile processes. Folder
operations are Spritely Goblins object-capability actors. CapTP bytes travel
over Veilid private routes.

This is an R&D prototype. It talks to the live Veilid network. There is no
fake transport and no local mock of Goblins or Veilid.

## Architecture

```
CLI / peer
  -> Goblins vat + folder capabilities
    -> Veilid OCapN netlayer
      -> local veilid-bridge (Unix socket, length-prefixed JSON)
        -> veilid-core private routes (app_call / app_call_reply)
```

- `veilid-bridge` is a small Rust helper around `veilid-core` 0.5.8. Each peer
  starts its own bridge, attaches to Veilid, and allocates a private route.
- The Guile netlayer frames CapTP messages (`OOS1`), chunks them under Veilid's
  32768-byte limit, and sends each frame with `app_call`. The receiver acks
  with `app_call_reply`. Failed sends are retried and the remote route is
  re-imported.
- A sturdyref looks like
  `ocapn://<designator>.veilid/s/<swiss>?route=<base64url blob>`.
  The `route` hint is the Veilid private-route blob needed to reach the peer.
- Sharing a folder mints two sturdyrefs:
  - read-write: the folder host
  - read-only: a wrapper that can `manifest` and `read-file`, and rejects
    `write-file` / `delete-file`
- A joining peer polls once a second. Concurrent edits keep the remote bytes
  and save the local copy as `name.sync-conflict-<timestamp>-<peer>`.

## Prerequisites

The development environment is declared with [devenv](https://devenv.sh).
Install [Nix](https://nixos.org/download/) and devenv, then enter the shell:

```sh
devenv shell
```

That environment provides:

- Guile 3.0
- Spritely Goblins and its Guile dependencies (Fibers, gcrypt, GnuTLS, websocket)
- a Rust toolchain new enough for `veilid-core` 0.5.8 (`rustc` >= 1.89)
- Cap'n Proto, pkg-config, and the other native libraries the bridge needs

direnv users can `direnv allow` and let `.envrc` load the same shell.

Build the local Veilid helper once after entering the environment:

```sh
build-bridge
```

The bridge binary is written to
`bridge/veilid-bridge/target/release/veilid-bridge`.
`devenv.lock` pins the Nix inputs used to realize this environment.

## CLI

Run these commands from `devenv shell`, or prefix them with
`devenv shell --`.

Share a folder. The process prints a read-only sturdyref and a read-write
sturdyref, and keeps running:

```sh
./bin/synchronator share \
  --folder ~/Notes \
  --state ~/.synchronator/notes-share \
  --refs /tmp/notes-refs.txt
```

Join read-write into another local directory:

```sh
./bin/synchronator join \
  --folder ~/Notes-laptop \
  --state ~/.synchronator/notes-join \
  --sturdyref 'ocapn://....veilid/s/...?route=...' \
  --mode read-write
```

Join read-only:

```sh
./bin/synchronator join \
  --folder ~/Notes-readonly \
  --state ~/.synchronator/notes-ro \
  --sturdyref 'ocapn://....veilid/s/...?route=...' \
  --mode read-only
```

`--state` holds the Veilid node data, the peer designator, and the sync index.
The sturdyref's route hint is required. Anyone who holds a sturdyref can
exercise that capability, so treat read-write refs as secrets.

## Tests

Unit tests cover framing, JSON, and the local read-only capability wrapper.
They do not use Veilid:

```sh
devenv shell -- test-unit
```

The end-to-end suite starts two or more live Veilid peers on separate folders:

```sh
devenv shell -- build-bridge
devenv shell -- test-e2e
```

It checks initial sync, create/edit/delete propagation, an 80 KiB file
(larger than one Veilid message), conflict files, read-only pull, and a
direct read-only `write-file` rejection.

## What was verified live

On this development VM, Nix 2.36.1 and devenv 2.4.0 were installed, then
`devenv shell` realized Guile 3.0.11, Goblins 0.18.0, and rustc 1.99.1.
`build-bridge` compiled `veilid-bridge` inside that shell. `test-unit`
passed. Veilid bootstrap attached and `test-e2e` passed over live private
routes:

- initial sync of existing files
- create, edit, and delete propagation
- sync of an 80 KiB file, chunked under the 32 KiB Veilid limit
- concurrent edit produced a `.sync-conflict-...` file
- a read-only join received `access = read` and pulled updates
- a local file created on the read-only peer was kept locally and not pushed
- a direct `write-file` on the read-only sturdyref was rejected, and
  `nope.txt` was not created on the share

No local fake network mode was used for that run.

## Limitations

- Prototype scope: one shared folder per process, 1-second polling, whole-file
  reads and writes.
- CapTP currently reports a rejected remote write as a generic remote error.
  The share process logs `read-only capability: write-file denied`.
- Sturdyrefs embed a private-route blob. If that route dies and cannot be
  re-imported, the peer must be restarted and a new sturdyref shared.
- The bridge stores Veilid node state with insecure local storage, which is
  acceptable for this prototype and not for production secrets.
- There is no GUI, no multi-folder index, and no NAT story beyond whatever
  Veilid provides on the host network.
- Files with `..` or absolute paths are rejected. Names starting with
  `.synchronator` are ignored.
