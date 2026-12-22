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
  A sharing peer also creates or reopens a DHT record and publishes that
  route blob there.
- The Guile netlayer frames CapTP messages (`OOS1`), chunks them under Veilid's
  32768-byte limit, and sends each frame with `app_call`. The receiver acks
  with `app_call_reply`. Failed sends are retried, the latest route blob is
  re-fetched from DHT when the sturdyref is DHT-backed, and the remote route
  is re-imported.
- A sturdyref looks like
  `ocapn://<designator>.veilid/s/<swiss>?dht=<base64url record key>`.
  The `dht` hint is a stable Veilid DHT record. The sharing peer publishes
  its current private-route blob to that record, so joiners can resolve a
  fresh route after a restart or route rotation. Legacy `route=` hints are
  still accepted when connecting.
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
- Elm 0.19, used to compile the local status dashboard
- Cap'n Proto, pkg-config, and the other native libraries the bridge needs

The dashboard reuses [Ophelia's Flowers](https://github.com/freddie-freeloader/ophelias-flowers)
as a git submodule at `vendor/ophelias-flowers`. After cloning:

```sh
git submodule update --init
```

direnv users can `direnv allow` and let `.envrc` load the same shell.

Build the local Veilid helper once after entering the environment:

```sh
build-bridge
```

The bridge binary is written to
`bridge/veilid-bridge/target/release/veilid-bridge`.
`devenv.lock` pins the Nix inputs used to realize this environment.

Compile the Elm dashboard when the UI sources change:

```sh
build-ui
```

The compiled assets are written to `ui/dist`. That bundle is committed so
`--ui-port` works without a separate frontend toolchain at runtime.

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
  --sturdyref 'ocapn://....veilid/s/...?dht=...' \
  --mode read-write
```

Join read-only:

```sh
./bin/synchronator join \
  --folder ~/Notes-readonly \
  --state ~/.synchronator/notes-ro \
  --sturdyref 'ocapn://....veilid/s/...?dht=...' \
  --mode read-only
```

`--state` holds the Veilid node data, the peer designator, the DHT record
key and owner keypair, the minted sturdyrefs, and the sync index. Anyone
who holds a sturdyref can exercise that capability, so treat read-write
refs and the `--state` directory as secrets.

## Multi-folder config

One `synchronator` process can manage several folders at once. Shared
folders and joined folders may be mixed. They reuse one Veilid node, one
Goblins vat, and one local status UI.

```sh
./bin/synchronator run --config ./examples/synchronator.json
```

`--config ./examples/synchronator.json` is accepted as a shorthand.
`--refs` writes every shared folder's sturdyrefs, and `--ui-port` overrides
the config UI port.

The config file is JSON:

```json
{
  "state": "~/.synchronator/peer",
  "poll_interval": 1,
  "ui": {
    "bind": "127.0.0.1",
    "port": 8384
  },
  "folders": [
    {
      "id": "notes",
      "name": "Notes",
      "path": "~/Notes",
      "mode": "share"
    },
    {
      "id": "inbox",
      "name": "Inbox",
      "path": "~/Inbox",
      "mode": "join",
      "sturdyref": "ocapn://....veilid/s/...?dht=...",
      "access": "read-write"
    }
  ]
}
```

Top-level `state` is the shared peer directory. Each folder needs an `id`
or `name`, a local `path`, and a `mode` of `share` or `join`. Join folders
also need the remote `sturdyref` and an optional `access` of `read-write`
(default) or `read-only`. Relative paths are resolved from the config file.

A sharing config mints per-folder read-only and read-write sturdyrefs on
the shared DHT-backed identity. Those swiss numbers are stored under
`state/folders/<id>/` so they survive restarts. Join folders keep their
own sync index in the same per-folder state directory and reconnect
through DHT if the remote peer restarts.

The classic `share` and `join` commands still run one folder per process.

## Local status UI

Each peer can serve a local dashboard, similar in spirit to Syncthing's
browser page. The server binds strictly to `127.0.0.1`.

```sh
./bin/synchronator share \
  --folder ~/Notes \
  --state ~/.synchronator/notes-share \
  --ui-port 8384
```

Then open [http://127.0.0.1:8384](http://127.0.0.1:8384). `--ui` is a
shorthand for `--ui-port 8384`. A joining peer uses the same flags; give
each local peer its own port.

The page shows sharing or joining mode, Veilid attachment, the DHT record
and private-route status, sturdyrefs with Copy buttons, the synced file
list, and a live activity feed. A multi-folder peer lists each folder's
name, mode, path, sturdyrefs, files, and activity on the same dashboard.
`/api/status` returns the same snapshot as JSON, including a `folders`
array. The dashboard is an Elm app styled with Ophelia's Flowers.

## Persistent DHT-backed sturdyrefs

A sharing peer keeps a stable identity in `--state`:

- `designator`: the OCapN peer name
- `dht-record` and `dht-owner`: the Veilid DHT record key and owner keypair
- `sturdyref-ro` and `sturdyref-rw`: the minted sturdyrefs, including their
  swiss numbers

On startup the share process reopens that DHT record, allocates a fresh
Veilid private route, and publishes the new route blob to the record.
The printed sturdyrefs keep the same designator, swiss numbers, and DHT
key, so a joiner can keep using the original URI after the share process
restarts. If Veilid later reports that the local route died, the share
peer allocates another route and updates the same DHT record.

A joining peer reads the `dht` hint, fetches the latest route blob, and
connects. If the remote route later breaks, the joiner drops the dead
CapTP session, fetches the DHT record again, and resumes syncing with
the same sturdyref. Read-only and read-write swiss numbers stay bound to
the same capabilities across that restart.

## Tests

Unit tests cover framing, JSON, the local read-only capability wrapper,
persistent DHT sturdyref identity, multi-folder config parsing, per-folder
swiss numbers, and the local status API and dashboard endpoints. They do
not use Veilid:

```sh
devenv shell -- test-unit
```

The end-to-end suite starts two or more live Veilid peers on separate folders:

```sh
devenv shell -- build-bridge
devenv shell -- test-e2e
```

It checks initial sync, create/edit/delete propagation, an 80 KiB file
(larger than one Veilid message), conflict files, read-only pull, a
direct read-only `write-file` rejection, and a sharing-peer restart that
reconnects with the original sturdyrefs. It then starts a config-driven
peer that shares two folders and joins a third, checks folder isolation
and per-folder read-only enforcement, and restarts that peer with the
original sturdyrefs.

## What was verified live

On this development VM, Nix and devenv 2.4.0 were installed, then
`devenv shell` realized Guile 3.0.11, Goblins 0.18.0, and rustc 1.99.1.
`build-bridge` compiled `veilid-bridge` inside that shell. `build-ui`
compiled the Elm dashboard against Ophelia's Flowers v1.3.0. `test-unit`
passed: framing 7, capability 5, identity 10, config 24, UI 37. Veilid
bootstrap attached and `test-e2e` passed over live private routes,
including the loopback status UI on the share, join, and read-only peers,
plus a config-driven multi-folder process:

- initial sync of existing files
- create, edit, and delete propagation
- sync of an 80 KiB file, chunked under the 32 KiB Veilid limit
- concurrent edit produced a `.sync-conflict-...` file
- a read-only join received `access = read` and pulled updates
- a local file created on the read-only peer was kept locally and not pushed
- a direct `write-file` on the read-only sturdyref was rejected, and
  `nope.txt` was not created on the share
- the sharing peer was stopped and restarted, allocated a new private
  route, and republished that route to the same DHT record
- the restarted share reprinted the original read-only and read-write
  sturdyrefs
- the joining peer re-resolved the DHT record, reconnected with the
  original sturdyref, and pulled `after-restart.txt`
- after restart, the original read-only sturdyref still rejected
  `write-file`, and `nope.txt` was not created on the share
- the local dashboard bound to `127.0.0.1`, served the Elm bundle and
  Flowers stylesheet, and `/api/status` reported DHT-backed sturdyrefs
  for share and join peers, including after the sharing-peer restart
- one config-driven process shared Notes and Sketches, joined a remote
  Inbox, kept those folders isolated, enforced read-only on Sketches
  while Notes stayed writable, and reprinted the original per-folder
  sturdyrefs after a restart
- after that restart the joining peer reconnected with the original
  notes sturdyref and pulled `after-restart.txt`

No local fake network mode was used for that run.

## Limitations

- Prototype scope: 1-second polling by default, whole-file reads and writes.
- CapTP currently reports a rejected remote write as a generic remote error.
  The share process logs `read-only capability: write-file denied`.
- DHT-backed sturdyrefs survive sharing-peer restarts and private-route
  rotation, as long as the sharing peer's `--state` directory is kept and
  the peer comes back online to republish its route. Joiners still need
  the original sturdyref; they do not need a newly printed one.
- If the sharing peer stays offline, joiners cannot resolve a live route
  from the DHT record.
- DHT publication and lookup depend on the live Veilid network. A freshly
  published route can take a short time to become visible to other peers.
- The bridge stores Veilid node state with insecure local storage, which is
  acceptable for this prototype and not for production secrets.
- The local status UI is a read-only dashboard. There is no NAT story
  beyond whatever Veilid provides on the host network.
- Files with `..` or absolute paths are rejected. Names starting with
  `.synchronator` are ignored.
