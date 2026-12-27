#!/usr/bin/env bash
# REMAC OpenHands Portable Recovery v1.0 | Google Drive
set -Eeuo pipefail
umask 077
BASE=/opt/dynamic/openhands/daily-backup
DEST=/opt/dynamic/openhands/portable-recovery
REMOTE_ROOT=gdrive:REMAC-Recovery/OpenHands
SVC=(remac-llm-gateway remac-auto-router remac-ai-gateway openhands)
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REMOTE="$REMOTE_ROOT/$STAMP"
[[ $EUID == 0 && ${1:-} == --allow-stop ]] || {
  echo "Run as root with --allow-stop during an idle maintenance window."; exit 2;
}
mkdir -p "$DEST/receipts"
chmod 700 "$BASE" "$DEST" "$DEST/receipts"
exec 9>"$BASE/backup.lock"
flock -n 9 || { echo "Backup already running"; exit 1; }
for c in docker tar gzip gpg python3 sha256sum flock rclone; do command -v "$c" >/dev/null; done
test -s "$BASE/recipient.txt"
RECIPIENT="$(tr -d '[:space:]' < "$BASE/recipient.txt")"
[[ "$RECIPIENT" =~ ^[A-Fa-f0-9]{40,64}$ ]]
export GNUPGHOME="$BASE/gnupg"
gpg --batch --list-keys "$RECIPIENT" >/dev/null 2>&1
TMP="$(mktemp -d "$BASE/.work.XXXXXXXX")"
mkdir -m 700 "$TMP/metadata" "$TMP/runtime" "$TMP/data"
STOPPED=0
LOCAL_TAGS=()
resume_services() {
  local c bad=0
  for c in "${SVC[@]}"; do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]]; then
      docker start "$c" >/dev/null || bad=1
    fi
  done
  for c in "${SVC[@]}"; do
    [[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" == true ]] || bad=1
  done
  if (( bad )); then echo "[CRITICAL] Service restart failed; inspect docker ps immediately." >&2; return 1; fi
  STOPPED=0
  echo "[PASS] Four services running again"
}
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  set +e
  if (( STOPPED )); then resume_services || rc=1; fi
  for tag in "${LOCAL_TAGS[@]}"; do
    [[ -z "$tag" ]] || docker image rm "$tag" >/dev/null 2>&1
  done
  rm -rf -- "$TMP"
  if (( rc )); then echo "[FAIL] Backup did not complete. Prior verified backups retained." >&2; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "===== GOOGLE DRIVE PREFLIGHT ====="
rclone about gdrive:
rclone lsd "$REMOTE_ROOT" >/dev/null

if rclone lsf "$REMOTE_ROOT" --dirs-only | grep -Fxq "$STAMP/"; then
    echo "[FAIL] Snapshot destination already exists"
    exit 1
fi

echo "[PASS] Google Drive accessible"

# Check both staging and Docker storage, even when on separate mounts.
DOCKER_ROOT="$(docker info --format '{{.DockerRootDir}}')"
for p in "$BASE" "$DOCKER_ROOT"; do
  avail="$(df -Pk "$p" | awk 'END {print $4}')"
  (( avail >= 9*1024*1024 )) || { echo "[FAIL] Need at least 9 GiB free on $p"; exit 1; }
done
for c in "${SVC[@]}"; do
  [[ "$(docker inspect -f '{{.State.Running}}' "$c")" == true ]] || { echo "[FAIL] $c not running"; exit 1; }
done
VOL="$(docker volume inspect -f '{{.Mountpoint}}' openhands-state)"
[[ "$VOL" == /* && "$VOL" != / && -d "$VOL" ]]
# Do not silently omit newly introduced mounts.
docker inspect "${SVC[@]}" > "$TMP/metadata/containers.json"
python3 - "$TMP/metadata/containers.json" "$VOL" <<'PY'
import json,sys,os
expected={
"openhands": {sys.argv[2]:"/home/openhands/.openhands","/opt/openhands/projects":"/projects"},
"remac-auto-router": {"/opt/remac-llm-gateway/auto-router/router.py":"/remac_auto.py"},
"remac-llm-gateway": {"/opt/remac-llm-gateway/config.yaml":"/app/config.yaml"},
"remac-ai-gateway": {"/opt/remac-ai-gateway/state":"/state"}}
for c in json.load(open(sys.argv[1])):
    name=c["Name"].lstrip("/")
    mounts={m["Source"]:m["Destination"] for m in c["Mounts"]}
    if mounts!=expected[name]:
        sys.exit("[FAIL] Unexpected mount layout for "+name+"; update backup inventory.")
PY
PATHS=(opt/openhands opt/remac-llm-gateway opt/remac-ai-gateway "${VOL#/}" etc/nginx etc/letsencrypt)
for p in "${PATHS[@]}"; do test -e "/$p"; done
docker network inspect bridge remac-llm-net > "$TMP/metadata/networks.json"
docker volume inspect openhands-state > "$TMP/metadata/volume.json"
docker version --format '{{json .}}' > "$TMP/metadata/docker-version.json"
cp "$0" "$TMP/metadata/backup.sh"
printf '%s\n' "${PATHS[@]}" > "$TMP/metadata/paths.txt"
uname -m > "$TMP/metadata/architecture.txt"
# An offline key is not needed by backup; verify the public key can encrypt.
printf test | gpg --batch --yes --trust-model always -r "$RECIPIENT" --encrypt -o "$TMP/key-test.gpg"
echo "[PASS] Preflight passed; stopping OpenHands stack for consistent snapshot"
STOPPED=1
for ((i=${#SVC[@]}-1; i>=0; i--)); do docker stop -t 60 "${SVC[i]}" >/dev/null; done
echo "[INFO] Capturing four actual container writable layers"

for c in "${SVC[@]}"; do
    tag="remac-recovery-local/$c:$STAMP"
    LOCAL_TAGS+=("$tag")
    docker commit --pause=false "$c" "$tag" >/dev/null
done

printf '%s\n' "${LOCAL_TAGS[@]}" > "$TMP/runtime/image-tags.txt"

# Validate runtime tag inventory before publishing the snapshot.
python3 - "$TMP/runtime/image-tags.txt" "$STAMP" <<'TAGS'
import sys
from pathlib import Path

path = Path(sys.argv[1])
stamp = sys.argv[2]

services = (
    "remac-llm-gateway",
    "remac-auto-router",
    "remac-ai-gateway",
    "openhands",
)

expected = [
    "remac-recovery-local/%s:%s" % (service, stamp)
    for service in services
]

raw = path.read_text()

if raw != "\n".join(expected) + "\n":
    sys.exit("[FAIL] Invalid runtime image tag inventory")

print("[PASS] Four runtime image tags validated")
TAGS


# Save data while services are stopped; no unencrypted archive on disk.
# Container inspect metadata intentionally includes secrets, inside encryption.
tar --numeric-owner --acls --xattrs --xattrs-include='*' -C / -cf - "${PATHS[@]}" -C "$TMP" metadata |
  gzip -1 | gpg --batch --yes --trust-model always -r "$RECIPIENT" --encrypt -o "$TMP/data/data.tar.gz.gpg"
test -s "$TMP/data/data.tar.gz.gpg"
resume_services
echo "[PASS] Consistent encrypted data snapshot captured"

echo
echo "===== ENCRYPTING OPENHANDS RUNTIME ====="

docker image save "${LOCAL_TAGS[@]}" |
    gzip -1 |
    gpg --batch --yes --trust-model always \
        -r "$RECIPIENT" --encrypt \
        -o "$TMP/runtime/runtime.tar.gz.gpg"

test -s "$TMP/runtime/runtime.tar.gz.gpg"

echo "[PASS] Four runtime images encrypted"

echo
echo "===== GENERATING RECOVERY MANIFEST ====="

python3 - "$TMP/manifest.json" "$STAMP" "$RECIPIENT" <<'MANIFEST'
import json
import sys
import platform

with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "remac-openhands-portable-v1",
        "snapshot_utc": sys.argv[2],
        "recipient": sys.argv[3],
        "architecture": platform.machine(),
        "services": [
            "remac-llm-gateway",
            "remac-auto-router",
            "remac-ai-gateway",
            "openhands"
        ],
        "runtime_archive": "runtime/runtime.tar.gz.gpg",
        "data_archive": "data/data.tar.gz.gpg",
        "image_tags": "runtime/image-tags.txt"
    }, f, indent=2)
MANIFEST

(
    cd "$TMP"
    sha256sum \
        runtime/runtime.tar.gz.gpg \
        runtime/image-tags.txt \
        data/data.tar.gz.gpg \
        manifest.json \
        > SHA256SUMS

    sha256sum -c SHA256SUMS
)

echo
echo "===== ENCRYPTED BACKUP SIZE ====="

du -sh "$TMP/runtime" "$TMP/data"

echo
echo "===== GOOGLE DRIVE UPLOAD ====="

rclone copy "$TMP/runtime" "$REMOTE/runtime" \
    --checksum --progress --transfers 1

rclone copy "$TMP/data" "$REMOTE/data" \
    --checksum --progress --transfers 1

rclone copyto "$TMP/manifest.json" "$REMOTE/manifest.json"
rclone copyto "$TMP/SHA256SUMS" "$REMOTE/SHA256SUMS"

echo
echo "===== REMOTE INTEGRITY VERIFICATION ====="

rclone check "$TMP/runtime" "$REMOTE/runtime" --one-way
rclone check "$TMP/data" "$REMOTE/data" --one-way

rclone cat "$REMOTE/manifest.json" |
    cmp - "$TMP/manifest.json"

rclone cat "$REMOTE/SHA256SUMS" |
    cmp - "$TMP/SHA256SUMS"

echo "[PASS] Remote payloads verified"

# Publish completion marker only after successful verification.
rclone copyto "$TMP/manifest.json" "$REMOTE/COMPLETE.json"

rclone cat "$REMOTE/COMPLETE.json" |
    cmp - "$TMP/manifest.json"

cp "$TMP/manifest.json" "$DEST/receipts/$STAMP.json"
cp "$TMP/SHA256SUMS" "$DEST/receipts/$STAMP.sha256"

printf '%s\n' "$REMOTE" > "$DEST/receipts/$STAMP.ref"

echo
echo "===== OPENHANDS BACKUP COMPLETE ====="
echo "Snapshot: $REMOTE"
echo "[PASS] Four runtime images backed up"
echo "[PASS] Persistent data backed up"
echo "[PASS] Google Drive verification complete"
echo "[PASS] No Docker Hub dependency"
echo "[INFO] Restore drill still required"
