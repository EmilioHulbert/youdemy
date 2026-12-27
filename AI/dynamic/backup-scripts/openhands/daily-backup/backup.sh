#!/usr/bin/env bash
# Version 1.0 | Encrypted, off-host OpenHands disaster recovery.
set -Eeuo pipefail
umask 077
BASE=/opt/dynamic/openhands/daily-backup
REPO=remac542/openhands-recovery
SVC=(remac-llm-gateway remac-auto-router remac-ai-gateway openhands)
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
[[ $EUID == 0 && ${1:-} == --allow-stop ]] || {
  echo "Run as root with --allow-stop during an idle maintenance window."; exit 2;
}
mkdir -p "$BASE/receipts"
chmod 700 "$BASE" "$BASE/receipts"
exec 9>"$BASE/backup.lock"
flock -n 9 || { echo "Backup already running"; exit 1; }
for c in docker tar gzip gpg python3 sha256sum flock; do command -v "$c" >/dev/null; done
test -s "$BASE/.dockerhub-token"
test -s "$BASE/recipient.txt"
RECIPIENT="$(tr -d '[:space:]' < "$BASE/recipient.txt")"
[[ "$RECIPIENT" =~ ^[A-Fa-f0-9]{40,64}$ ]]
export GNUPGHOME="$BASE/gnupg"
gpg --batch --list-keys "$RECIPIENT" >/dev/null 2>&1
TMP="$(mktemp -d "$BASE/.work.XXXXXXXX")"
export DOCKER_CONFIG="$TMP/docker-config"
mkdir -m 700 "$DOCKER_CONFIG" "$TMP/metadata" "$TMP/runtime" "$TMP/data"
STOPPED=0
LOCAL_TAGS=()
ARTIFACT_TAGS=()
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
  for tag in "${ARTIFACT_TAGS[@]}" "${LOCAL_TAGS[@]}"; do
    [[ -z "$tag" ]] || docker image rm "$tag" >/dev/null 2>&1
  done
  rm -rf -- "$TMP"
  if (( rc )); then echo "[FAIL] Backup did not complete. Prior verified backups retained." >&2; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Check private repository via authenticated Hub API before handling data.
python3 - "$BASE/.dockerhub-token" "$REPO" <<'PY'
import json,sys,urllib.request
token=open(sys.argv[1]).read().strip()
owner,repo=sys.argv[2].split("/")
try:
    req=urllib.request.Request("https://hub.docker.com/v2/auth/token",
        data=json.dumps({"identifier":owner,"secret":token}).encode(),
        headers={"Content-Type":"application/json"},method="POST")
    with urllib.request.urlopen(req, timeout=25) as r:
        bearer=json.load(r)["access_token"]
    req=urllib.request.Request("https://hub.docker.com/v2/namespaces/%s/repositories/%s"%(owner,repo),
        headers={"Authorization":"Bearer "+bearer})
    with urllib.request.urlopen(req,timeout=25) as r:
        info=json.load(r)
    if info.get("is_private") is not True:
        raise RuntimeError("repository is not private")
except Exception as e:
    sys.exit("[FAIL] Cannot verify private Docker Hub repository: "+type(e).__name__)
print("[PASS] Docker Hub repository is private")
PY
docker login -u remac542 --password-stdin < "$BASE/.dockerhub-token" >/dev/null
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
# Fingerprint the actual writable layers, not just the original base image.
# If storage driver cannot provide upperdir, take fresh runtime snapshot.
FINGERPRINT="$(
  {
    for c in "${SVC[@]}"; do
      docker inspect -f '{{.Image}} {{json .Config}}' "$c"
      upper="$(docker inspect -f '{{index .GraphDriver.Data "UpperDir"}}' "$c" 2>/dev/null || true)"
      if [[ -n "$upper" && -d "$upper" ]]; then
        tar --format=pax --pax-option=delete=atime,delete=ctime --sort=name --numeric-owner --acls --xattrs --xattrs-include='*' -C "$upper" -cf - . | sha256sum || exit 1
      else
        printf '%s\n' "$STAMP"
      fi
    done
  } | sha256sum | awk '{print $1}'
)" || { echo "[FAIL] Runtime fingerprint failed"; exit 1; }
RUNTIME_REF=""
if [[ -s "$BASE/runtime-cache.json" ]]; then
  RUNTIME_REF="$(python3 - "$BASE/runtime-cache.json" "$FINGERPRINT" "$RECIPIENT" "$REPO" <<'PY'
import json,sys,re
try:
    x=json.load(open(sys.argv[1]))
    ref=x.get("runtime_ref","")
    if x.get("fingerprint")==sys.argv[2] and x.get("recipient")==sys.argv[3] and re.fullmatch(re.escape(sys.argv[4])+r"@sha256:[a-f0-9]{64}",ref):
        print(ref)
except Exception:
    pass
PY
)"
  if [[ -n "$RUNTIME_REF" ]] && ! docker manifest inspect "$RUNTIME_REF" >/dev/null 2>&1; then RUNTIME_REF=""; fi
fi
if [[ -n "$RUNTIME_REF" ]]; then
  echo "[PASS] Unchanged runtime; reusing verified remote image"
else
  echo "[INFO] Capturing four actual container writable layers"
  for c in "${SVC[@]}"; do
    tag="remac-recovery-local/$c:$STAMP"
    LOCAL_TAGS+=("$tag")
    docker commit --pause=false "$c" "$tag" >/dev/null
  done
  printf '%s\n' "${LOCAL_TAGS[@]}" > "$TMP/runtime/image-tags.txt"
fi
# Save data while services are stopped; no unencrypted archive on disk.
# Container inspect metadata intentionally includes secrets, inside encryption.
tar --numeric-owner --acls --xattrs --xattrs-include='*' -C / -cf - "${PATHS[@]}" -C "$TMP" metadata |
  gzip -1 | gpg --batch --yes --trust-model always -r "$RECIPIENT" --encrypt -o "$TMP/data/data.tar.gz.gpg"
test -s "$TMP/data/data.tar.gz.gpg"
resume_services
echo "[PASS] Consistent encrypted data snapshot captured"
# Publishing takes place AFTER services restart.
publish() {
  local dir="$1" tag="$2" digest
  ARTIFACT_TAGS+=("$REPO:$tag")
  tar -C "$dir" -cf - . | docker import - "$REPO:$tag" >/dev/null
  docker push "$REPO:$tag" | tee "$TMP/push.log" >&2
  digest="$(sed -nE 's/.*digest: (sha256:[a-f0-9]{64}).*/\1/p' "$TMP/push.log" | tail -1)"
  [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  docker manifest inspect "$REPO@$digest" >/dev/null
  docker image rm "$REPO:$tag" >/dev/null
  PUBLISHED_REF="$REPO@$digest"
}
if [[ -z "$RUNTIME_REF" ]]; then
  docker image save "${LOCAL_TAGS[@]}" | gzip -1 |
    gpg --batch --yes --trust-model always -r "$RECIPIENT" --encrypt -o "$TMP/runtime/runtime.tar.gz.gpg"
  # Image names are non-secret; all saved image contents are encrypted.
  (cd "$TMP/runtime"; sha256sum runtime.tar.gz.gpg image-tags.txt > SHA256SUMS; sha256sum -c SHA256SUMS)
  publish "$TMP/runtime" "runtime-$STAMP"
  RUNTIME_REF="$PUBLISHED_REF"
  python3 - "$BASE/runtime-cache.json.new" "$FINGERPRINT" "$RUNTIME_REF" "$RECIPIENT" <<'PY'
import json,sys
with open(sys.argv[1],"w") as f:
    json.dump(dict(fingerprint=sys.argv[2],runtime_ref=sys.argv[3],recipient=sys.argv[4]),f)
PY
  mv "$BASE/runtime-cache.json.new" "$BASE/runtime-cache.json"
  rm -f "$TMP/runtime/runtime.tar.gz.gpg"
  echo "[PASS] Runtime pushed: $RUNTIME_REF"
fi
python3 - "$TMP/data/manifest.json" "$STAMP" "$RUNTIME_REF" "$RECIPIENT" <<'PY'
import json,sys,platform
with open(sys.argv[1],"w") as f:
    json.dump(dict(format="remac-openhands-recovery-v1",snapshot_utc=sys.argv[2],
                   runtime_ref=sys.argv[3],recipient=sys.argv[4],architecture=platform.machine()),f,indent=2)
PY
(cd "$TMP/data"; sha256sum data.tar.gz.gpg manifest.json > SHA256SUMS; sha256sum -c SHA256SUMS)
publish "$TMP/data" "backup-$STAMP"
DATA_REF="$PUBLISHED_REF"
cp "$TMP/data/manifest.json" "$BASE/receipts/$STAMP.json"
printf '%s\n' "$DATA_REF" > "$BASE/receipts/$STAMP.ref"
cp "$TMP/data/SHA256SUMS" "$BASE/receipts/$STAMP.sha256"
echo "[PASS] Remote backup manifest verified: $DATA_REF"
echo "[PASS] Runtime reference: $RUNTIME_REF"
echo "[PASS] Receipt: $BASE/receipts/$STAMP.json"
echo "[PASS] Backup published; restore drill still required"
