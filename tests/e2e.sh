#!/bin/sh
# Two-peer Synchronator test over live Veilid private routes.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if ! guile -c '(use-modules (goblins) (goblins ocapn captp))' >/dev/null 2>&1; then
  echo "Guile Goblins is not available. Run this suite inside: devenv shell" >&2
  exit 1
fi
if [ ! -x "$ROOT/bridge/veilid-bridge/target/release/veilid-bridge" ]; then
  echo "veilid-bridge is not built. Run: devenv shell -- build-bridge" >&2
  exit 1
fi
WORKDIR=${TMPDIR:-/tmp}/synchronator-e2e-$$
mkdir -p "$WORKDIR"
echo "workdir $WORKDIR"

cleanup() {
  stop_pid "${SHARE_PID:-}"
  stop_pid "${JOIN_PID:-}"
  stop_pid "${RO_PID:-}"
  stop_pid "${RO_BRIDGE_PID:-}"
  stop_pid "${MULTI_A_PID:-}"
  stop_pid "${MULTI_B_PID:-}"
  stop_pid "${MULTI_C_PID:-}"
  # bin/synchronator starts a bridge and a Guile child; reap anything still
  # attached to this test workdir.
  pkill -f "$WORKDIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait_for() {
  path=$1
  seconds=$2
  i=0
  while [ ! -e "$path" ]; do
    i=$((i + 1))
    if [ "$i" -gt "$seconds" ]; then
      echo "timed out waiting for $path" >&2
      return 1
    fi
    sleep 1
  done
}

wait_content() {
  path=$1
  expected=$2
  seconds=$3
  i=0
  while true; do
    if [ -f "$path" ] && [ "$(cat "$path")" = "$expected" ]; then
      return 0
    fi
    i=$((i + 1))
    if [ "$i" -gt "$seconds" ]; then
      echo "timed out waiting for $path to equal '$expected'" >&2
      echo "actual: $(cat "$path" 2>/dev/null || echo MISSING)" >&2
      return 1
    fi
    sleep 1
  done
}

stop_pid() {
  pid=$1
  [ -n "$pid" ] || return 0
  kill "$pid" 2>/dev/null || true
  i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 25 ]; then
      kill -9 "$pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
  done
  wait "$pid" 2>/dev/null || true
}

check_ui() {
  port=$1
  mode=$2
  python3 - "$port" "$mode" <<'PY'
import json, sys, urllib.request
port, mode = sys.argv[1], sys.argv[2]
base = f"http://127.0.0.1:{port}"
html = urllib.request.urlopen(base + "/", timeout=5).read().decode()
if "/elm.js" not in html or "/flowers.css" not in html:
    raise SystemExit(f"{mode} dashboard HTML is missing Elm or Flowers assets")
status = json.load(urllib.request.urlopen(base + "/api/status", timeout=5))
if status.get("mode") != mode:
    raise SystemExit(f"expected {mode} status, got {status.get('mode')}")
veilid = status.get("veilid") or {}
if not veilid.get("dht_record"):
    raise SystemExit(f"{mode} status is missing the DHT record")
refs = status.get("sturdyrefs") or {}
if mode == "share":
    if not refs.get("read_only") or not refs.get("read_write"):
        raise SystemExit("share status is missing sturdyrefs")
else:
    if not refs.get("connected"):
        raise SystemExit("join status is missing the connected sturdyref")
print(f"{mode} UI ok on {port}")
PY
}

check_multi_ui() {
  port=$1
  python3 - "$port" <<'PY'
import json, sys, urllib.request
port = sys.argv[1]
base = f"http://127.0.0.1:{port}"
html = urllib.request.urlopen(base + "/", timeout=5).read().decode()
if "/elm.js" not in html or "/flowers.css" not in html:
    raise SystemExit("multi-folder dashboard HTML is missing Elm or Flowers assets")
status = json.load(urllib.request.urlopen(base + "/api/status", timeout=5))
if status.get("mode") != "multi":
    raise SystemExit(f"expected multi status, got {status.get('mode')}")
folders = status.get("folders") or []
if len(folders) < 2:
    raise SystemExit(f"expected multiple folders, got {folders!r}")
ids = {folder.get("id") for folder in folders}
if "notes" not in ids or "sketches" not in ids or "inbox" not in ids:
    raise SystemExit(f"multi-folder status is missing expected folders: {ids}")
for folder in folders:
    refs = folder.get("sturdyrefs") or {}
    if folder.get("mode") == "share":
        if not refs.get("read_only") or not refs.get("read_write"):
            raise SystemExit(f"share folder {folder.get('id')} is missing sturdyrefs")
    elif folder.get("mode") == "join":
        if not refs.get("connected"):
            raise SystemExit(f"join folder {folder.get('id')} is missing the connected sturdyref")
    else:
        raise SystemExit(f"unexpected folder mode {folder.get('mode')}")
print(f"multi-folder UI ok on {port}")
PY
}

folder_ref() {
  refs_file=$1
  folder_id=$2
  kind=$3
  python3 - "$refs_file" "$folder_id" "$kind" <<'PY'
import sys
path, folder_id, kind = sys.argv[1], sys.argv[2], sys.argv[3]
current = None
with open(path) as handle:
    for raw in handle:
        line = raw.strip()
        if line.startswith("folder: "):
            current = line.split(": ", 1)[1]
        elif current == folder_id and line.startswith(kind + ": "):
            print(line.split(": ", 1)[1])
            raise SystemExit(0)
raise SystemExit(f"missing {kind} sturdyref for {folder_id}")
PY
}

fail() {
  echo "FAIL: $*" >&2
  echo "---- share log ----" >&2
  cat "$WORKDIR/share.log" >&2 || true
  echo "---- share restart log ----" >&2
  cat "$WORKDIR/share-restart.log" >&2 || true
  echo "---- join log ----" >&2
  cat "$WORKDIR/join.log" >&2 || true
  echo "---- ro-reject restart ----" >&2
  cat "$WORKDIR/ro-reject-restart.log" >&2 || true
  echo "---- share bridge ----" >&2
  cat "$WORKDIR/share-state/veilid-bridge.log" >&2 || true
  echo "---- join bridge ----" >&2
  cat "$WORKDIR/join-state/veilid-bridge.log" >&2 || true
  echo "---- ro log ----" >&2
  cat "$WORKDIR/ro.log" >&2 || true
  echo "---- multi A log ----" >&2
  cat "$WORKDIR/multi-a.log" >&2 || true
  echo "---- multi A restart log ----" >&2
  cat "$WORKDIR/multi-a-restart.log" >&2 || true
  echo "---- multi B log ----" >&2
  cat "$WORKDIR/multi-b.log" >&2 || true
  echo "---- multi C log ----" >&2
  cat "$WORKDIR/multi-c.log" >&2 || true
  exit 1
}

mkdir -p "$WORKDIR/share" "$WORKDIR/join" "$WORKDIR/ro"
printf 'hello notes\n' > "$WORKDIR/share/note.txt"
printf 'journal entry\n' > "$WORKDIR/share/journal.md"

"$ROOT/bin/synchronator" share \
  --folder "$WORKDIR/share" \
  --state "$WORKDIR/share-state" \
  --refs "$WORKDIR/refs.txt" \
  --listen-port 24151 \
  --ui-port 24161 \
  >"$WORKDIR/share.log" 2>&1 &
SHARE_PID=$!

wait_for "$WORKDIR/refs.txt" 180 || fail "share peer never minted sturdyrefs"
RO_REF=$(sed -n 's/^read-only: //p' "$WORKDIR/refs.txt")
RW_REF=$(sed -n 's/^read-write: //p' "$WORKDIR/refs.txt")
[ -n "$RO_REF" ] && [ -n "$RW_REF" ] || fail "sturdyrefs missing"
echo "$RO_REF" | grep -q "dht=" || fail "read-only sturdyref is not DHT-backed"
echo "$RW_REF" | grep -q "dht=" || fail "read-write sturdyref is not DHT-backed"
echo "minted DHT-backed sturdyrefs"
check_ui 24161 share || fail "share status UI did not report DHT sturdyrefs"

"$ROOT/bin/synchronator" join \
  --folder "$WORKDIR/join" \
  --state "$WORKDIR/join-state" \
  --sturdyref "$RW_REF" \
  --mode read-write \
  --listen-port 24152 \
  --ui-port 24162 \
  >"$WORKDIR/join.log" 2>&1 &
JOIN_PID=$!

wait_content "$WORKDIR/join/note.txt" "hello notes" 120 || fail "initial sync of note.txt"
check_ui 24162 join || fail "join status UI did not report the connected sturdyref"
wait_content "$WORKDIR/join/journal.md" "journal entry" 30 || fail "initial sync of journal.md"
echo "initial sync ok"

printf 'created on joiner\n' > "$WORKDIR/join/from-join.txt"
wait_content "$WORKDIR/share/from-join.txt" "created on joiner" 60 || fail "create did not propagate"

printf 'edited on share\n' > "$WORKDIR/share/note.txt"
wait_content "$WORKDIR/join/note.txt" "edited on share" 60 || fail "edit did not propagate"

rm "$WORKDIR/share/journal.md"
i=0
while [ -e "$WORKDIR/join/journal.md" ]; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then fail "delete did not propagate"; fi
  sleep 1
done
echo "create/edit/delete ok"

# File larger than Veilid's 32 KiB app-message limit.
dd if=/dev/urandom of="$WORKDIR/share/big.bin" bs=1024 count=80 status=none
i=0
while true; do
  if [ -f "$WORKDIR/join/big.bin" ] && cmp -s "$WORKDIR/share/big.bin" "$WORKDIR/join/big.bin"; then
    break
  fi
  i=$((i + 1))
  if [ "$i" -gt 90 ]; then fail "chunked file larger than 32KiB did not sync"; fi
  sleep 1
done
echo "chunked large file ok"

# Concurrent edits of the same path.
printf 'share version\n' > "$WORKDIR/share/conflict.txt"
printf 'join version\n' > "$WORKDIR/join/conflict.txt"
i=0
found=0
while [ "$i" -le 60 ]; do
  if ls "$WORKDIR/join"/conflict.txt.sync-conflict-* >/dev/null 2>&1; then
    found=1
    break
  fi
  i=$((i + 1))
  sleep 1
done
[ "$found" -eq 1 ] || fail "concurrent edit did not produce a .sync-conflict file"
echo "conflict handling ok"

"$ROOT/bin/synchronator" join \
  --folder "$WORKDIR/ro" \
  --state "$WORKDIR/ro-state" \
  --sturdyref "$RO_REF" \
  --mode read-only \
  --listen-port 24153 \
  --ui-port 24163 \
  >"$WORKDIR/ro.log" 2>&1 &
RO_PID=$!

wait_content "$WORKDIR/ro/note.txt" "edited on share" 180 || fail "read-only peer did not pull"
check_ui 24163 join || fail "read-only join status UI did not come up"
grep -q "enlivened remote folder capability (read)" "$WORKDIR/ro.log" || fail "read-only join did not receive a read capability"
printf 'read-only write attempt\n' > "$WORKDIR/ro/should-not-push.txt"
sleep 8
if grep -q "push new should-not-push.txt" "$WORKDIR/ro.log"; then
  fail "read-only peer attempted to push a local write"
fi
if [ -e "$WORKDIR/share/should-not-push.txt" ]; then
  fail "read-only peer was able to push a write"
fi

# Direct capability check: write-file on the read-only sturdyref must fail.
RO_STATE="$WORKDIR/ro-reject-state"
mkdir -p "$RO_STATE"
"$ROOT/bridge/veilid-bridge/target/release/veilid-bridge" \
  --socket "$RO_STATE/veilid-bridge.sock" \
  --state-dir "$RO_STATE/veilid" \
  --namespace "oos-ro-reject-$$" \
  --listen-port 24154 \
  >"$RO_STATE/veilid-bridge.log" 2>&1 &
RO_BRIDGE_PID=$!
i=0
while [ ! -S "$RO_STATE/veilid-bridge.sock" ]; do
  i=$((i + 1))
  if [ "$i" -gt 100 ]; then fail "ro-reject bridge did not start"; fi
  sleep 0.1
done
if ! GUILE_LOAD_PATH="$ROOT/scheme" guile -L "$ROOT/scheme" "$ROOT/tests/ro-reject.scm" \
    --state "$RO_STATE" \
    --socket "$RO_STATE/veilid-bridge.sock" \
    --sturdyref "$RO_REF" \
    >"$WORKDIR/ro-reject.log" 2>&1; then
  cat "$WORKDIR/ro-reject.log" >&2 || true
  fail "read-only write-file was not rejected"
fi
kill "$RO_BRIDGE_PID" 2>/dev/null || true
grep -q "read-only write rejected" "$WORKDIR/ro-reject.log" || fail "missing rejection message"
if [ -e "$WORKDIR/share/nope.txt" ]; then
  fail "read-only write-file created a file on the share"
fi
echo "read-only enforcement ok"

# Restart the sharing peer. It must allocate a new private route, republish
# that route to the same DHT record, and keep the original sturdyrefs valid.
echo "restarting share peer"
stop_pid "$SHARE_PID"
SHARE_PID=""
# The wrapper's trap should reap the bridge, but also clear any leftover
# Guile/bridge processes that still hold the share state directory.
pkill -f "$WORKDIR/share-state" 2>/dev/null || true
sleep 2
rm -f "$WORKDIR/refs.txt"
"$ROOT/bin/synchronator" share \
  --folder "$WORKDIR/share" \
  --state "$WORKDIR/share-state" \
  --refs "$WORKDIR/refs.txt" \
  --listen-port 24151 \
  --ui-port 24161 \
  >"$WORKDIR/share-restart.log" 2>&1 &
SHARE_PID=$!

wait_for "$WORKDIR/refs.txt" 180 || fail "restarted share peer never reprinted sturdyrefs"
check_ui 24161 share || fail "restarted share status UI did not report DHT sturdyrefs"
RO_REF_RESTART=$(sed -n 's/^read-only: //p' "$WORKDIR/refs.txt")
RW_REF_RESTART=$(sed -n 's/^read-write: //p' "$WORKDIR/refs.txt")
[ "$RO_REF_RESTART" = "$RO_REF" ] || fail "read-only sturdyref changed after restart"
[ "$RW_REF_RESTART" = "$RW_REF" ] || fail "read-write sturdyref changed after restart"
grep -q "published Veilid route blob to DHT" "$WORKDIR/share-restart.log" || fail "restarted share did not publish its route to DHT"
echo "share restart reprinted the original sturdyrefs"

printf 'after restart\n' > "$WORKDIR/share/after-restart.txt"
wait_content "$WORKDIR/join/after-restart.txt" "after restart" 240 || fail "joiner did not reconnect with the original sturdyref"
echo "reconnect with original sturdyref ok"

wait_content "$WORKDIR/ro/after-restart.txt" "after restart" 180 || fail "read-only peer did not pull after restart"
printf 'read-only write after restart\n' > "$WORKDIR/ro/should-not-push-after-restart.txt"
sleep 8
if [ -e "$WORKDIR/share/should-not-push-after-restart.txt" ]; then
  fail "read-only peer pushed a write after restart"
fi

# Direct capability check against the original read-only sturdyref.
RO_STATE="$WORKDIR/ro-reject-restart-state"
mkdir -p "$RO_STATE"
"$ROOT/bridge/veilid-bridge/target/release/veilid-bridge" \
  --socket "$RO_STATE/veilid-bridge.sock" \
  --state-dir "$RO_STATE/veilid" \
  --namespace "oos-ro-reject-restart-$$" \
  --listen-port 24155 \
  >"$RO_STATE/veilid-bridge.log" 2>&1 &
RO_BRIDGE_PID=$!
i=0
while [ ! -S "$RO_STATE/veilid-bridge.sock" ]; do
  i=$((i + 1))
  if [ "$i" -gt 100 ]; then fail "restart ro-reject bridge did not start"; fi
  sleep 0.1
done
if ! GUILE_LOAD_PATH="$ROOT/scheme" guile -L "$ROOT/scheme" "$ROOT/tests/ro-reject.scm" \
    --state "$RO_STATE" \
    --socket "$RO_STATE/veilid-bridge.sock" \
    --sturdyref "$RO_REF" \
    >"$WORKDIR/ro-reject-restart.log" 2>&1; then
  cat "$WORKDIR/ro-reject-restart.log" >&2 || true
  fail "read-only write-file was not rejected after restart"
fi
kill "$RO_BRIDGE_PID" 2>/dev/null || true
grep -q "read-only write rejected" "$WORKDIR/ro-reject-restart.log" || fail "missing post-restart rejection message"
if [ -e "$WORKDIR/share/nope.txt" ]; then
  fail "read-only write-file created a file on the share after restart"
fi
echo "read-only enforcement after restart ok"

# Multi-folder config: one process shares two folders and joins a third,
# using a single Veilid node, vat, and status UI.
echo "starting multi-folder config peers"
stop_pid "$SHARE_PID"
stop_pid "$JOIN_PID"
stop_pid "$RO_PID"
SHARE_PID=""
JOIN_PID=""
RO_PID=""
pkill -f "$WORKDIR/share-state" 2>/dev/null || true
pkill -f "$WORKDIR/join-state" 2>/dev/null || true
pkill -f "$WORKDIR/ro-state" 2>/dev/null || true
sleep 2

mkdir -p "$WORKDIR/multi-a-notes" "$WORKDIR/multi-a-sketches" "$WORKDIR/multi-a-inbox" \
         "$WORKDIR/multi-b-inbox" "$WORKDIR/multi-c-notes" "$WORKDIR/multi-c-sketches"
printf 'notes from A\n' > "$WORKDIR/multi-a-notes/note.txt"
printf 'sketch from A\n' > "$WORKDIR/multi-a-sketches/sketch.txt"
printf 'inbox from B\n' > "$WORKDIR/multi-b-inbox/inbox.txt"

"$ROOT/bin/synchronator" share \
  --folder "$WORKDIR/multi-b-inbox" \
  --state "$WORKDIR/multi-b-state" \
  --refs "$WORKDIR/multi-b-refs.txt" \
  --listen-port 24251 \
  --ui-port 24261 \
  >"$WORKDIR/multi-b.log" 2>&1 &
MULTI_B_PID=$!
wait_for "$WORKDIR/multi-b-refs.txt" 180 || fail "inbox share peer never minted sturdyrefs"
INBOX_RW=$(sed -n 's/^read-write: //p' "$WORKDIR/multi-b-refs.txt")
[ -n "$INBOX_RW" ] || fail "inbox read-write sturdyref missing"

cat > "$WORKDIR/multi-a.json" <<EOF
{
  "state": "$WORKDIR/multi-a-state",
  "poll_interval": 1,
  "ui": { "bind": "127.0.0.1", "port": 24262 },
  "folders": [
    { "id": "notes", "name": "Notes", "path": "$WORKDIR/multi-a-notes", "mode": "share" },
    { "id": "sketches", "name": "Sketches", "path": "$WORKDIR/multi-a-sketches", "mode": "share" },
    { "id": "inbox", "name": "Inbox", "path": "$WORKDIR/multi-a-inbox", "mode": "join",
      "sturdyref": "$INBOX_RW", "access": "read-write" }
  ]
}
EOF

"$ROOT/bin/synchronator" run \
  --config "$WORKDIR/multi-a.json" \
  --refs "$WORKDIR/multi-a-refs.txt" \
  --listen-port 24252 \
  >"$WORKDIR/multi-a.log" 2>&1 &
MULTI_A_PID=$!
wait_for "$WORKDIR/multi-a-refs.txt" 180 || fail "multi-folder peer never minted sturdyrefs"
NOTES_RO=$(folder_ref "$WORKDIR/multi-a-refs.txt" notes read-only) || fail "notes read-only sturdyref missing"
NOTES_RW=$(folder_ref "$WORKDIR/multi-a-refs.txt" notes read-write) || fail "notes read-write sturdyref missing"
SKETCH_RO=$(folder_ref "$WORKDIR/multi-a-refs.txt" sketches read-only) || fail "sketches read-only sturdyref missing"
SKETCH_RW=$(folder_ref "$WORKDIR/multi-a-refs.txt" sketches read-write) || fail "sketches read-write sturdyref missing"
echo "$NOTES_RW" | grep -q "dht=" || fail "notes sturdyref is not DHT-backed"
echo "$SKETCH_RO" | grep -q "dht=" || fail "sketches sturdyref is not DHT-backed"
[ "$NOTES_RW" != "$SKETCH_RW" ] || fail "shared folders minted the same read-write sturdyref"
wait_content "$WORKDIR/multi-a-inbox/inbox.txt" "inbox from B" 180 || fail "multi-folder peer did not join inbox"
check_multi_ui 24262 || fail "multi-folder status UI did not report mixed folders"
echo "multi-folder share+join process is up"

cat > "$WORKDIR/multi-c.json" <<EOF
{
  "state": "$WORKDIR/multi-c-state",
  "poll_interval": 1,
  "ui": { "bind": "127.0.0.1", "port": 24263 },
  "folders": [
    { "id": "notes", "name": "Notes", "path": "$WORKDIR/multi-c-notes", "mode": "join",
      "sturdyref": "$NOTES_RW", "access": "read-write" },
    { "id": "sketches", "name": "Sketches", "path": "$WORKDIR/multi-c-sketches", "mode": "join",
      "sturdyref": "$SKETCH_RO", "access": "read-only" }
  ]
}
EOF

"$ROOT/bin/synchronator" run \
  --config "$WORKDIR/multi-c.json" \
  --listen-port 24253 \
  >"$WORKDIR/multi-c.log" 2>&1 &
MULTI_C_PID=$!
wait_content "$WORKDIR/multi-c-notes/note.txt" "notes from A" 180 || fail "notes folder did not sync to the joining peer"
wait_content "$WORKDIR/multi-c-sketches/sketch.txt" "sketch from A" 180 || fail "sketches folder did not sync to the read-only joiner"
echo "multi-folder initial sync ok"

printf 'created on notes joiner\n' > "$WORKDIR/multi-c-notes/from-c.txt"
wait_content "$WORKDIR/multi-a-notes/from-c.txt" "created on notes joiner" 60 || fail "notes create did not propagate"
if [ -e "$WORKDIR/multi-a-sketches/from-c.txt" ] || [ -e "$WORKDIR/multi-c-sketches/from-c.txt" ]; then
  fail "notes file leaked into the sketches folder"
fi
if [ -e "$WORKDIR/multi-a-inbox/from-c.txt" ]; then
  fail "notes file leaked into the inbox folder"
fi
echo "multi-folder isolation ok"

printf 'read-only sketch write\n' > "$WORKDIR/multi-c-sketches/should-not-push.txt"
sleep 8
if [ -e "$WORKDIR/multi-a-sketches/should-not-push.txt" ]; then
  fail "read-only sketches join pushed a write"
fi
printf 'notes still writable\n' > "$WORKDIR/multi-c-notes/still-writable.txt"
wait_content "$WORKDIR/multi-a-notes/still-writable.txt" "notes still writable" 60 || fail "read-write notes join could not push"
echo "per-folder read-only vs read-write ok"

printf 'inbox update from A\n' > "$WORKDIR/multi-a-inbox/from-a.txt"
wait_content "$WORKDIR/multi-b-inbox/from-a.txt" "inbox update from A" 60 || fail "joined inbox write did not propagate"

echo "restarting multi-folder share peer"
stop_pid "$MULTI_A_PID"
MULTI_A_PID=""
pkill -f "$WORKDIR/multi-a-state" 2>/dev/null || true
sleep 2
rm -f "$WORKDIR/multi-a-refs.txt"
"$ROOT/bin/synchronator" run \
  --config "$WORKDIR/multi-a.json" \
  --refs "$WORKDIR/multi-a-refs.txt" \
  --listen-port 24252 \
  >"$WORKDIR/multi-a-restart.log" 2>&1 &
MULTI_A_PID=$!
wait_for "$WORKDIR/multi-a-refs.txt" 180 || fail "restarted multi-folder peer never reprinted sturdyrefs"
NOTES_RO_RESTART=$(folder_ref "$WORKDIR/multi-a-refs.txt" notes read-only) || fail "restarted notes read-only sturdyref missing"
NOTES_RW_RESTART=$(folder_ref "$WORKDIR/multi-a-refs.txt" notes read-write) || fail "restarted notes read-write sturdyref missing"
SKETCH_RO_RESTART=$(folder_ref "$WORKDIR/multi-a-refs.txt" sketches read-only) || fail "restarted sketches read-only sturdyref missing"
[ "$NOTES_RO_RESTART" = "$NOTES_RO" ] || fail "notes read-only sturdyref changed after restart"
[ "$NOTES_RW_RESTART" = "$NOTES_RW" ] || fail "notes read-write sturdyref changed after restart"
[ "$SKETCH_RO_RESTART" = "$SKETCH_RO" ] || fail "sketches read-only sturdyref changed after restart"
check_multi_ui 24262 || fail "restarted multi-folder status UI did not come back"
printf 'after multi restart\n' > "$WORKDIR/multi-a-notes/after-restart.txt"
wait_content "$WORKDIR/multi-c-notes/after-restart.txt" "after multi restart" 240 || fail "notes joiner did not reconnect after multi-folder restart"
wait_content "$WORKDIR/multi-a-inbox/inbox.txt" "inbox from B" 180 || fail "restarted multi-folder peer did not rejoin inbox"
echo "multi-folder restart ok"

echo "PASS: live Veilid two-peer sync"
echo "logs in $WORKDIR"
