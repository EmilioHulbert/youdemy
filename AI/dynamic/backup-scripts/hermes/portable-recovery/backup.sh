#!/usr/bin/env bash
# REMAC Hermes Portable Recovery v1.0
set -Eeuo pipefail
umask 077

BASE=/opt/dynamic/hermes/portable-recovery
KEYBASE=/opt/dynamic/openhands/daily-backup
CONTAINER=remac-hermes
VOLUME=remac-hermes-data
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REMOTE="gdrive:REMAC-Recovery/Hermes/$STAMP"
IMAGE="remac-recovery-local/hermes:$STAMP"

[[ $EUID == 0 && ${1:-} == --allow-stop ]] || {
    echo "Run as root with --allow-stop"
    exit 2
}

mkdir -p "$BASE/receipts"

exec 9>"$BASE/backup.lock"
flock -n 9 || {
    echo "[FAIL] Backup already running"
    exit 1
}

export GNUPGHOME="$KEYBASE/gnupg"

RECIPIENT="$(tr -d '[:space:]' < "$KEYBASE/recipient.txt")"

TMP="$(mktemp -d "$BASE/.work.XXXXXXXX")"

STOPPED=0
COMMITTED=0

cleanup() {
    rc=$?
    trap - EXIT
    set +e

    if (( STOPPED )); then
        docker start "$CONTAINER" >/dev/null || rc=1
    fi

    if (( COMMITTED )); then
        docker image rm "$IMAGE" >/dev/null 2>&1
    fi

    rm -rf -- "$TMP"

    if (( rc )); then
        echo "[FAIL] Backup incomplete"
        echo "Do not restore a snapshot without COMPLETE.json"
    fi

    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "===== PHASE 1: PREFLIGHT ====="

for cmd in docker rclone gpg tar gzip python3 sha256sum flock; do
    command -v "$cmd" >/dev/null
done

gpg --batch --list-keys "$RECIPIENT" >/dev/null

rclone about gdrive:

[[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" == true ]]

VOL="$(docker volume inspect -f '{{.Mountpoint}}' "$VOLUME")"

test -d "$VOL"
test -d /opt/hermes-agent

mkdir -p "$TMP/metadata" "$TMP/data" "$TMP/runtime"

docker inspect "$CONTAINER" > "$TMP/metadata/container.json"
docker volume inspect "$VOLUME" > "$TMP/metadata/volume.json"
docker network inspect remac-hermes-net > "$TMP/metadata/network.json"

python3 - "$TMP/metadata/container.json" "$VOL" <<'PY'
import json
import sys

container = json.load(open(sys.argv[1]))[0]

mounts = {
    m["Source"]: m["Destination"]
    for m in container["Mounts"]
}

assert mounts == {
    sys.argv[2]: "/opt/data"
}, "Unexpected mount layout; backup aborted"

print("[PASS] Hermes mount inventory verified")
PY

printf '%s\n' "$IMAGE" > "$TMP/runtime/image-tags.txt"
uname -m > "$TMP/metadata/architecture.txt"

printf test |
    gpg --batch --yes --trust-model always \
        -r "$RECIPIENT" --encrypt \
        -o "$TMP/key-test.gpg"

echo "[PASS] Encryption verified"

echo
echo "===== PHASE 2: CONSISTENT SNAPSHOT ====="

STOPPED=1
docker stop -t 60 "$CONTAINER" >/dev/null

docker commit --pause=false "$CONTAINER" "$IMAGE" >/dev/null
COMMITTED=1

tar --numeric-owner --acls --xattrs \
    --xattrs-include='*' \
    -C / -cf - \
    opt/hermes-agent \
    "${VOL#/}" \
    -C "$TMP" metadata |
    gzip -1 |
    gpg --batch --yes --trust-model always \
        -r "$RECIPIENT" --encrypt \
        -o "$TMP/data/data.tar.gz.gpg"

test -s "$TMP/data/data.tar.gz.gpg"

docker start "$CONTAINER" >/dev/null

[[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" == true ]]

STOPPED=0

echo "[PASS] Hermes restarted"
echo "[PASS] Consistent snapshot captured"

echo
echo "===== PHASE 3: ENCRYPT RUNTIME ====="

docker image save "$IMAGE" |
    gzip -1 |
    gpg --batch --yes --trust-model always \
        -r "$RECIPIENT" --encrypt \
        -o "$TMP/runtime/runtime.tar.gz.gpg"

test -s "$TMP/runtime/runtime.tar.gz.gpg"

echo "[PASS] Runtime encrypted"

echo
echo "===== PHASE 4: INTEGRITY CHECKSUMS ====="

(
    cd "$TMP"

    sha256sum \
        runtime/runtime.tar.gz.gpg \
        runtime/image-tags.txt \
        data/data.tar.gz.gpg \
        > SHA256SUMS

    sha256sum -c SHA256SUMS
)

python3 - "$TMP/manifest.json" "$STAMP" "$IMAGE" "$RECIPIENT" <<'PY'
import json
import sys
import platform

with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "remac-hermes-portable-v1",
        "snapshot_utc": sys.argv[2],
        "runtime_image": sys.argv[3],
        "recipient": sys.argv[4],
        "architecture": platform.machine(),
        "container": "remac-hermes",
        "volume": "remac-hermes-data",
        "network": "remac-hermes-net"
    }, f, indent=2)
PY

echo
echo "===== PHASE 5: GOOGLE DRIVE UPLOAD ====="

rclone copy "$TMP/runtime" "$REMOTE/runtime" \
    --checksum --progress --transfers 1

rclone copy "$TMP/data" "$REMOTE/data" \
    --checksum --progress --transfers 1

rclone copyto "$TMP/SHA256SUMS" "$REMOTE/SHA256SUMS"

rclone copyto "$TMP/manifest.json" "$REMOTE/manifest.json"

echo
echo "===== PHASE 6: REMOTE VERIFICATION ====="

rclone check "$TMP/runtime" "$REMOTE/runtime" --one-way

rclone check "$TMP/data" "$REMOTE/data" --one-way

rclone cat "$REMOTE/SHA256SUMS" | cmp - "$TMP/SHA256SUMS"

rclone cat "$REMOTE/manifest.json" | cmp - "$TMP/manifest.json"

echo "[PASS] Remote files verified"

# Publish completion marker only after successful verification.
rclone copyto "$TMP/manifest.json" "$REMOTE/COMPLETE.json"

cp "$TMP/manifest.json" "$BASE/receipts/$STAMP.json"
cp "$TMP/SHA256SUMS" "$BASE/receipts/$STAMP.sha256"

printf '%s\n' "$REMOTE" > "$BASE/receipts/$STAMP.ref"

echo
echo "===== BACKUP COMPLETE ====="
echo "Snapshot: $REMOTE"
echo "[PASS] Hermes runtime and persistent data backed up"
echo "[PASS] Google Drive verification complete"
echo "[PASS] No Docker Hub dependency"
echo "[INFO] Restore drill still required"
