#!/usr/bin/env python3
"""REMAC OpenHands recovery v1.1 — clean Linux amd64 host, Docker API >= 1.44."""
import argparse
import copy
import fcntl
import getpass
import hashlib
import http.client
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import socket
import stat
import subprocess as sp
import sys
import tarfile
import tempfile
import time
import urllib.request
import signal

BASE = Path("/opt/dynamic/openhands/restoration-new-spin-up")
REPO = "remac542/openhands-recovery"
FIRST = REPO + "@sha256:50d02fdc3a98029f37f6aa9ef8303cf3d300295ad5e19fc32ad9d70a9bf3bff7"
FIRST_RUNTIME = REPO + "@sha256:42b5f3cb53c6921dd7eb6fe27a66337a5e9a4ad767aee8270949336b1ab5b52a"
KEY_FPR = "B4B17D3576D8B91A1C0D361A9E28CAFBA0922654"
SERVICES = ("remac-llm-gateway", "remac-auto-router", "remac-ai-gateway", "openhands")
HOST_DIRS = ("/opt/openhands", "/opt/remac-llm-gateway", "/opt/remac-ai-gateway")
NETWORK = "remac-llm-net"
VOLUME = "openhands-state"
SOCK = "/var/run/docker.sock"
PORTS = {"openhands": ("8000/tcp", "8000"), "remac-ai-gateway": ("8010/tcp", "8010"),
         "remac-llm-gateway": ("4000/tcp", "4010"), "remac-auto-router": ("4000/tcp", "4011")}
NETS = {"openhands": {"bridge", NETWORK}, "remac-ai-gateway": {"bridge"},
        "remac-llm-gateway": {NETWORK}, "remac-auto-router": {NETWORK}}
CFG_KEYS = ("Hostname Domainname User AttachStdin AttachStdout AttachStderr ExposedPorts "
            "Tty OpenStdin StdinOnce Env Cmd Healthcheck ArgsEscaped Volumes WorkingDir "
            "Entrypoint NetworkDisabled MacAddress OnBuild Labels StopSignal StopTimeout Shell").split()
RECEIPT = BASE / "restore-receipt.json"
DOCKER_CONFIG = None
API_VERSION = None

class RecoveryError(Exception):
    pass

def require(cond, message):
    if not cond:
        raise RecoveryError(message)

def say(message):
    print(message, flush=True)

def run(args, *, capture=False, input=None, quiet=False, env=None):
    try:
        p = sp.run(list(map(str, args)), input=input,
                   stdout=sp.PIPE if capture or quiet else None,
                   stderr=sp.PIPE if quiet else None, env=env, check=True)
    except sp.CalledProcessError:
        # Avoid printing command arguments or provider response bodies containing secrets.
        raise RecoveryError("Command failed: " + str(args[0]) + " " + str(args[1] if len(args)>1 else ""))
    return p.stdout

def docker(*args, capture=False, quiet=False, input=None):
    cmd = ["docker", "--host", "unix://" + SOCK]
    if DOCKER_CONFIG:
        cmd += ["--config", str(DOCKER_CONFIG)]
    return run(cmd + list(args), capture=capture, quiet=quiet, input=input)

def dj(*args):
    return json.loads(docker(*args, capture=True))

def read_json(path):
    return json.loads(path.read_text())

def save_json(path, obj):
    tmp = path.with_suffix(".new")
    with tmp.open("w") as f:
        json.dump(obj, f, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)

def is_ref(value):
    return isinstance(value, str) and re.fullmatch(re.escape(REPO) + r"@sha256:[a-f0-9]{64}", value)

def verify_files(folder, names):
    expected = set(names)
    sums = {}
    for line in (folder / "SHA256SUMS").read_text().splitlines():
        m = re.fullmatch(r"([a-f0-9]{64})  ([A-Za-z0-9_.-]+)", line)
        require(m and m[2] in expected and m[2] not in sums, "Invalid checksum manifest")
        sums[m[2]] = m[1]
    require(set(sums) == expected, "Incomplete checksum manifest")
    for name, digest in sums.items():
        p = folder/name
        require(p.is_file() and not p.is_symlink(), "Missing or unsafe archive file")
        h = hashlib.sha256()
        with p.open("rb") as f:
            for block in iter(lambda: f.read(1024*1024), b""):
                h.update(block)
        require(h.hexdigest() == digest, "Checksum mismatch: " + name)
        say("[PASS] SHA-256 " + name)

def manifest(folder, data_ref, expected_fpr):
    obj = read_json(folder/"manifest.json")
    require(obj.get("format") == "remac-openhands-recovery-v1", "Unsupported backup format")
    require(obj.get("architecture") == platform.machine() == "x86_64", "Architecture mismatch; use amd64 Linux")
    require(re.fullmatch(r"\d{8}T\d{6}Z", obj.get("snapshot_utc","")), "Invalid snapshot timestamp")
    require(obj.get("recipient","").upper() == expected_fpr, "Unexpected encryption recipient")
    require(is_ref(obj.get("runtime_ref")), "Invalid runtime digest")
    if data_ref == FIRST:
        require(obj["runtime_ref"] == FIRST_RUNTIME, "First backup runtime digest mismatch")
    return obj

def runtime_tags(folder):
    tags = {}
    stamps = set()
    for line in (folder/"image-tags.txt").read_text().splitlines():
        m = re.fullmatch(r"remac-recovery-local/([a-z-]+):(\d{8}T\d{6}Z)", line)
        require(m and m[1] in SERVICES and m[1] not in tags, "Unexpected runtime tag")
        tags[m[1]] = line
        stamps.add(m[2])
    require(set(tags) == set(SERVICES) and len(stamps) == 1, "Incomplete runtime image list")
    return tags

def pull_payload(ref, folder, files):
    require(is_ref(ref), "Only pinned recovery repository digests are accepted")
    folder.mkdir(mode=0o700)
    say("[INFO] Pulling " + ref)
    docker("pull", ref)
    info = dj("image", "inspect", ref)[0]
    require(ref in info.get("RepoDigests", []), "Pulled image digest does not match")
    # Create but NEVER start the archive carrier container.
    cid = docker("create", "--entrypoint", "/bin/true", ref, capture=True).decode().strip()
    try:
        for file in files:
            docker("cp", cid + ":/" + file, str(folder/file))
            require((folder/file).is_file() and not (folder/file).is_symlink(), "Unsafe payload")
            os.chmod(folder/file, 0o600)
    finally:
        docker("rm", cid, quiet=True)
    docker("image", "rm", ref, quiet=True)

def gpg_cmd(home, cipher):
    return ["gpg", "--homedir", str(home), "--decrypt", str(cipher)]

def decrypt_pipe(home, cipher, downstream):
    a = sp.Popen(gpg_cmd(home, cipher), stdout=sp.PIPE)
    try:
        b = sp.Popen(list(map(str, downstream)), stdin=a.stdout)
        a.stdout.close()
        rc = b.wait()
        grc = a.wait()
        require(rc == 0 and grc == 0, "Decryption/consumer failed; no services started")
    finally:
        if a.poll() is None:
            a.terminate()
            a.wait()

def check_archive(home, cipher):
    # Validate member locations before extracting. The digest is independently pinned.
    allowed = ("opt/openhands", "opt/remac-llm-gateway", "opt/remac-ai-gateway",
               "etc/nginx", "etc/letsencrypt", "metadata")
    vol_re = re.compile(r"(?:[^/]+/)*volumes/openhands-state/_data(?:/.*)?")
    def allowed_path(name):
        return any(name == x or name.startswith(x+"/") for x in allowed) or bool(vol_re.fullmatch(name))
    seen = set()
    symlinks = set()
    a = sp.Popen(gpg_cmd(home, cipher), stdout=sp.PIPE)
    try:
        with tarfile.open(fileobj=a.stdout, mode="r|gz") as tf:
            for member in tf:
                name = member.name.rstrip("/")
                p = PurePosixPath(name)
                require(not p.is_absolute() and ".." not in p.parts and allowed_path(name), "Unexpected data archive path")
                require(not (member.isdev() or member.isfifo()), "Special device/FIFO in data archive")
                # GNU tar preserves internal hardlinks; never allow one to target outside archive.
                if member.islnk():
                    target = PurePosixPath(member.linkname)
                    require(not target.is_absolute() and ".." not in target.parts and allowed_path(str(target)), "Unsafe hardlink")
                if member.issym():
                    symlinks.add(name)
                seen.add(name)
        require(not any(str(parent) in symlinks for name in seen for parent in PurePosixPath(name).parents),
                "Archive contains members beneath a symbolic link")
        # Consume remaining bytes so GPG verifies final integrity data.
        while a.stdout.read(1024*1024):
            pass
        require(a.wait() == 0, "GPG authentication/integrity failed")
        require(all(x in seen for x in allowed), "Missing archive root")
    finally:
        a.stdout.close()
        if a.poll() is None:
            a.terminate()
            a.wait()
    say("[PASS] Data archive layout and GPG integrity verified")

class UnixConnection(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(120)
        self.sock.connect(SOCK)

def api_create(name, body):
    conn = UnixConnection("localhost", timeout=120)
    try:
        data = json.dumps(body).encode()
        conn.request("POST", "/v" + API_VERSION + "/containers/create?name=" + name,
                     body=data, headers={"Content-Type":"application/json"})
        response = conn.getresponse()
        raw = response.read()
        require(response.status == 201, "Docker create failed for " + name + " (HTTP " + str(response.status) + "); inspect daemon journal")
        return json.loads(raw)["Id"]
    finally:
        conn.close()

def expected_mounts(old_vol):
    return {
        "openhands": {old_vol: ("/home/openhands/.openhands", True),
                      "/opt/openhands/projects": ("/projects", True)},
        "remac-auto-router": {"/opt/remac-llm-gateway/auto-router/router.py": ("/remac_auto.py", False)},
        "remac-llm-gateway": {"/opt/remac-llm-gateway/config.yaml": ("/app/config.yaml", False)},
        "remac-ai-gateway": {"/opt/remac-ai-gateway/state": ("/state", True)}}

def build_body(c, tag, old_vol):
    name = c["Name"].lstrip("/")
    require(name in SERVICES, "Unexpected container name")
    cfg = c["Config"]
    hc = copy.deepcopy(c["HostConfig"])
    require(not any(hc.get(k) for k in ("Privileged","Devices","DeviceRequests","DeviceCgroupRules","VolumesFrom","Links","PublishAllPorts")), "Unsupported or unsafe host settings: " + name)
    # Only the two exact, size-limited /tmp mounts from the source inventory are permitted.
    expected_tmpfs = {
        "remac-auto-router": {"/tmp": "size=32m"},
        "remac-ai-gateway": {"/tmp": "rw,noexec,nosuid,size=32m"},
    }
    require((hc.get("Tmpfs") or {}) == expected_tmpfs.get(name, {}),
            "Unexpected tmpfs configuration: " + name)
    require(hc.get("PidMode","") != "host" and hc.get("IpcMode","") != "host" and hc.get("NetworkMode","") != "host", "Host namespace requested: " + name)
    found = {m["Source"]:(m["Destination"],m["RW"]) for m in c["Mounts"]}
    require(found == expected_mounts(old_vol)[name] and len(found)==len(c["Mounts"]), "Mount layout changed: " + name)
    binds=[]
    for m in c["Mounts"]:
        mode = m.get("Mode","") or ("rw" if m["RW"] else "ro")
        if m["Type"] == "volume":
            require(m.get("Name")==VOLUME and m["Source"]==old_vol, "Unexpected volume")
            source = VOLUME
        else:
            require(m["Type"]=="bind", "Unsupported mount type")
            source = m["Source"]
        binds.append(source+":"+m["Destination"]+":"+mode)
    hc["Binds"]=binds
    hc.pop("Mounts",None)
    hc.pop("ContainerIDFile",None)
    hc.pop("ConsoleSize",None)
    port, hp = PORTS[name]
    require(hc.get("PortBindings")=={port:[{"HostIp":"127.0.0.1","HostPort":hp}]}, "Unexpected port layout: "+name)
    networks = c["NetworkSettings"]["Networks"]
    require(set(networks)==NETS[name],"Unexpected network layout: "+name)
    endpoints={}
    for network, e in networks.items():
        endpoint={}
        if network != "bridge":
            aliases=[x for x in (e.get("Aliases") or []) if x not in (c["Id"],c["Id"][:12])]
            endpoint["Aliases"]=list(dict.fromkeys(aliases+[name]))
            if e.get("IPAMConfig"):
                endpoint["IPAMConfig"]=e["IPAMConfig"]
        endpoints[network]=endpoint
    mode=hc.get("NetworkMode","default")
    if mode=="default":
        mode="bridge"
    require(mode in networks,"Unexpected primary network")
    hc["NetworkMode"]=mode
    original_restart=hc.get("RestartPolicy") or {"Name":"no","MaximumRetryCount":0}
    hc["RestartPolicy"]={"Name":"no","MaximumRetryCount":0}
    body={k:copy.deepcopy(cfg[k]) for k in CFG_KEYS if k in cfg and cfg[k] is not None}
    if body.get("Hostname")==c["Id"][:12]:
        body.pop("Hostname")
    body["Image"]=tag
    body["HostConfig"]=hc
    body["NetworkingConfig"]={"EndpointsConfig":endpoints}
    return body,original_restart

def preflight(clean=True):
    global API_VERSION
    require(os.geteuid()==0, "Run as root")
    require(platform.system()=="Linux" and platform.machine()=="x86_64", "Use a Linux x86_64 VM")
    require(socket.gethostname().split(".")[0] != "remacodes-vnic", "Refusing to run on original Oracle host")
    for cmd in ("docker","gpg","gpgconf","tar","rsync"):
        require(shutil.which(cmd), "Missing dependency: "+cmd)
    version=docker("version","--format","{{.Server.APIVersion}}",capture=True).decode().strip()
    require(tuple(map(int,version.split("."))) >= (1,44), "Docker Engine API 1.44+ required")
    API_VERSION=version
    if not clean:
        return
    require(not docker("ps","-aq",capture=True).strip(),"Destination already has containers; use a clean VM")
    require(not RECEIPT.exists(), "Restore receipt already exists; do not overwrite")
    require(not (BASE/"ingress-reference").exists(), "Existing ingress reference; review previous attempt")
    for path in HOST_DIRS:
        require(not os.path.lexists(path),"Destination already exists: "+path)
    require(VOLUME not in docker("volume","ls","-q",capture=True).decode().splitlines(),"Destination volume already exists")
    require(NETWORK not in docker("network","ls","--format","{{.Name}}",capture=True).decode().splitlines(),"Destination network already exists")
    for _, hp in PORTS.values():
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1",int(hp)))
            except OSError:
                raise RecoveryError("Port occupied: "+hp)
    root=Path(docker("info","--format","{{.DockerRootDir}}",capture=True).decode().strip())
    for path in (BASE,root,Path("/opt")):
        require(shutil.disk_usage(path).free >= 20*1024**3, "Need at least 20 GiB free at "+str(path))
    say("[PASS] Clean local destination verified")

def restore(args):
    global DOCKER_CONFIG
    preflight()
    require(is_ref(args.backup), "Supply a pinned backup digest, not a mutable tag")
    fpr=args.fingerprint.upper()
    require(re.fullmatch(r"[A-F0-9]{40,64}",fpr),"Invalid key fingerprint")
    key=Path(args.key).expanduser()
    require(key.is_file() and not key.is_symlink() and not (key.stat().st_mode & 0o077),"Private key must be regular file, mode 600")
    token=getpass.getpass("Docker Hub READ token for remac542: ")
    require(token.strip(),"Token empty")
    with tempfile.TemporaryDirectory(prefix=".restore-",dir=BASE) as tmp:
        work=Path(tmp)
        DOCKER_CONFIG=work/"docker-config"
        DOCKER_CONFIG.mkdir(mode=0o700)
        home=work/"gnupg"
        home.mkdir(mode=0o700)
        try:
            docker("login","-u","remac542","--password-stdin",input=(token+"\n").encode())
            del token
            # Recover archive payloads without executing either carrier image.
            data=work/"data"
            pull_payload(args.backup,data,("data.tar.gz.gpg","manifest.json","SHA256SUMS"))
            verify_files(data,("data.tar.gz.gpg","manifest.json"))
            m=manifest(data,args.backup,fpr)
            runtime=work/"runtime"
            pull_payload(m["runtime_ref"],runtime,("runtime.tar.gz.gpg","image-tags.txt","SHA256SUMS"))
            verify_files(runtime,("runtime.tar.gz.gpg","image-tags.txt"))
            tags=runtime_tags(runtime)
            run(["gpg","--homedir",home,"--import",key])
            keys=run(["gpg","--homedir",home,"--with-colons","--list-secret-keys",fpr],capture=True).decode()
            require(any(line.startswith("fpr:") and line.split(":")[9].upper()==fpr for line in keys.splitlines()),"Required secret key not imported")
            stage=work/"stage"
            stage.mkdir(mode=0o700)
            check_archive(home,data/"data.tar.gz.gpg")
            decrypt_pipe(home,data/"data.tar.gz.gpg",["tar","--extract","--gzip","--file=-","--directory",stage,
                         "--numeric-owner","--same-owner","--same-permissions","--acls","--xattrs","--xattrs-include=*"])
            metadata=stage/"metadata"
            require((metadata/"architecture.txt").read_text().strip()=="x86_64","Source architecture mismatch")
            vols=read_json(metadata/"volume.json")
            require(len(vols)==1 and vols[0]["Name"]==VOLUME and vols[0]["Driver"]=="local" and not vols[0].get("Options"),"Unsupported source volume")
            old_vol=vols[0]["Mountpoint"]
            require(old_vol.startswith("/") and old_vol.endswith("/volumes/"+VOLUME+"/_data") and ".." not in PurePosixPath(old_vol).parts,"Unsafe source volume path")
            expected_paths={p.lstrip("/") for p in HOST_DIRS}|{old_vol.lstrip("/"),"etc/nginx","etc/letsencrypt"}
            require(set((metadata/"paths.txt").read_text().splitlines())==expected_paths,"Unexpected saved path inventory")
            cs=read_json(metadata/"containers.json")
            require(len(cs)==4 and {c["Name"].lstrip("/") for c in cs}==set(SERVICES),"Unexpected container inventory")
            byname={c["Name"].lstrip("/"):c for c in cs}
            plans={n:build_body(byname[n],tags[n],old_vol) for n in SERVICES}
            networks=read_json(metadata/"networks.json")
            require({n["Name"] for n in networks}=={"bridge",NETWORK},"Unexpected networks")
            net=next(n for n in networks if n["Name"]==NETWORK)
            require(net["Driver"]=="bridge" and net["IPAM"]["Driver"]=="default","Unsupported network driver")
            # Check restored source paths exist and are not symlink roots.
            for path in expected_paths:
                p=stage/path
                require(p.is_dir() and not p.is_symlink(),"Missing directory in data: "+path)
            for p in (stage/"opt/remac-llm-gateway/auto-router/router.py",stage/"opt/remac-llm-gateway/config.yaml"):
                require(p.is_file() and not p.is_symlink(),"Missing application configuration")
            say("[PASS] Saved container, volume and network configuration validated")
            # Authenticate runtime before loading any local executable images.
            decrypt_pipe(home,runtime/"runtime.tar.gz.gpg",["gzip","-t"])
            decrypt_pipe(home,runtime/"runtime.tar.gz.gpg",["docker","--host","unix://"+SOCK,"--config",str(DOCKER_CONFIG),"image","load"])
            for n,t in tags.items():
                i=dj("image","inspect",t)[0]
                require(i["Os"]=="linux" and i["Architecture"]=="amd64","Runtime image architecture mismatch")
            say("[PASS] Four captured runtime images loaded")
            # Preserve source subnet and explicit IPAM properties; overlap fails rather than changing silently.
            cmd=["network","create","--driver","bridge"]
            if net.get("Internal"): cmd+=["--internal"]
            if net.get("EnableIPv6"): cmd+=["--ipv6"]
            for ipam in net["IPAM"].get("Config") or []:
                for key2,flag in (("Subnet","--subnet"),("Gateway","--gateway"),("IPRange","--ip-range")):
                    if ipam.get(key2): cmd += [flag,ipam[key2]]
                for k,v in (ipam.get("AuxiliaryAddresses") or {}).items():
                    cmd+=["--aux-address",k+"="+v]
            for k,v in (net.get("Options") or {}).items(): cmd+=["--opt",k+"="+v]
            docker(*cmd,NETWORK)
            docker("volume","create",VOLUME)
            new_vol=Path(dj("volume","inspect",VOLUME)[0]["Mountpoint"])
            require(new_vol.is_dir() and not any(new_vol.iterdir()),"Destination volume not empty")
            def sync(src,dst):
                dst.mkdir(parents=True,exist_ok=True)
                run(["rsync","-aHAX","--numeric-ids",str(src)+"/",str(dst)+"/"])
            for path in HOST_DIRS:
                require(not os.path.lexists(path),"Path created during restore: "+path)
                sync(stage/path.lstrip("/"),Path(path))
            sync(stage/old_vol.lstrip("/"),new_vol)
            reference=BASE/"ingress-reference"
            reference.mkdir(mode=0o700)
            for path in ("nginx","letsencrypt"):
                sync(stage/"etc"/path,reference/path)
            say("[PASS] Persistent data and protected ingress reference restored")
            ids={}
            policies={}
            for n in SERVICES:
                body,policy=plans[n]
                ids[n]=api_create(n,body)
                actual=dj("inspect",n)[0]
                require(actual["Id"]==ids[n] and not actual["State"]["Running"],"Container reconstruction verification failed")
                policies[n]=policy
                say("[PASS] Recreated stopped container: "+n)
            gateway_host=next((v.split("=",1)[1] for v in byname["remac-ai-gateway"]["Config"]["Env"] if v.startswith("GATEWAY_HOST=")), "ai.freckles.dpdns.org")
            require(re.fullmatch(r"[a-zA-Z0-9.-]+",gateway_host),"Invalid gateway host")
            save_json(RECEIPT,{"format":"remac-restore-receipt-v1","snapshot":m["snapshot_utc"],"backup":args.backup,
                               "runtime":m["runtime_ref"],"containers":ids,"restart_policies":policies,
                               "gateway_host":gateway_host,"status":"created-stopped"})
            say("[PASS] Recovery receipt saved. All containers remain STOPPED.")
        finally:
            if (home/"pubring.kbx").exists():
                try:
                    run(["gpgconf","--homedir",home,"--kill","gpg-agent"],quiet=True)
                except RecoveryError:
                    say("[WARN] Temporary GPG agent cleanup could not be verified")
            DOCKER_CONFIG=None

def probe(port,path,host=None):
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    headers={"Host":host,"X-Forwarded-Proto":"https"} if host else {}
    req=urllib.request.Request("http://127.0.0.1:"+str(port)+path,headers=headers)
    try:
        with opener.open(req,timeout=5) as response:
            return response.status==200
    except Exception:
        return False

def start():
    preflight(clean=False)
    require(RECEIPT.is_file(),"No successful reconstruction receipt")
    r=read_json(RECEIPT)
    require(r.get("format")=="remac-restore-receipt-v1" and set(r["containers"])==set(SERVICES),"Invalid receipt")
    probes={"remac-llm-gateway":(4010,"/health/liveliness",None),
            "remac-auto-router":(4011,"/health",None),
            "remac-ai-gateway":(8010,"/gateway/health/",r["gateway_host"]),
            "openhands":(8000,"/server_info",None)}
    for n in SERVICES:
        obj=dj("inspect",n)[0]
        require(obj["Id"]==r["containers"][n],"Container does not match recovery receipt")
        require(not obj["State"]["Running"],"Container already running: "+n)
    started=[]
    try:
        for n in SERVICES:
            docker("start",n)
            started.append(n)
            for _ in range(60):
                if probe(*probes[n]): break
                time.sleep(3)
            else:
                raise RecoveryError("HTTP health check did not return 200: "+n+"; inspect logs")
            say("[PASS] HTTP health: "+n)
        for n, p in r["restart_policies"].items():
            policy=p.get("Name") or "no"
            if policy=="on-failure" and p.get("MaximumRetryCount"):
                policy+=":"+str(p["MaximumRetryCount"])
            docker("update","--restart",policy,n,quiet=True)
        r["status"]="http-health-passed"
        save_json(RECEIPT,r)
        say("[PASS] Four services passed HTTP checks; live model and UI verification still required")
    except BaseException:
        for n in reversed(started):
            try:
                docker("update","--restart","no",n,quiet=True)
                docker("stop","-t","30",n,quiet=True)
            except RecoveryError:
                say("[WARN] Unable to stop "+n)
        raise

def main():
    global BASE
    os.umask(0o077)
    for k in ("DOCKER_HOST","DOCKER_CONTEXT","DOCKER_TLS_VERIFY","DOCKER_CERT_PATH","DOCKER_API_VERSION"):
        os.environ.pop(k,None)
    if os.isatty(0):
        os.environ["GPG_TTY"]=os.ttyname(0)
    signal.signal(signal.SIGTERM,lambda *_: sys.exit(143))
    p=argparse.ArgumentParser(description=__doc__)
    sub=p.add_subparsers(dest="action",required=True)
    sub.add_parser("check",help="Read-only clean-host checks")
    rp=sub.add_parser("restore",help="Pull, decrypt, recreate; leave stopped")
    rp.add_argument("--key",required=True)
    rp.add_argument("--backup",default=FIRST)
    rp.add_argument("--fingerprint",default=KEY_FPR)
    rp.add_argument("--confirm-clean-host",action="store_true",required=True)
    st=sub.add_parser("start",help="Start previously reconstructed services")
    st.add_argument("--confirm-start",action="store_true",required=True)
    args=p.parse_args()
    require(os.geteuid()==0,"Run as root")
    require(socket.gethostname().split(".")[0]!="remacodes-vnic","Refusing to run on original Oracle host")
    BASE.mkdir(parents=True,exist_ok=True,mode=0o700)
    require(not BASE.is_symlink() and BASE.stat().st_uid==0 and not(BASE.stat().st_mode&0o077),"Recovery directory must be root-owned mode 700")
    with (BASE/"restore.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        if args.action=="check": preflight()
        elif args.action=="restore": restore(args)
        else: start()

if __name__=="__main__":
    try:
        main()
    except (RecoveryError, OSError, ValueError, KeyError, TypeError, sp.SubprocessError) as e:
        # Avoid printing potentially secret-bearing JSON values from errors.
        say("[FAIL] "+(str(e) if isinstance(e,RecoveryError) else type(e).__name__))
        say("Review the recovery host. Do not rerun over partial resources. Original Oracle host was not targeted.")
        sys.exit(1)
