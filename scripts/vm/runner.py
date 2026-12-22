#!/usr/bin/python3
import argparse
import contextlib
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "scripts/vm"
SUPPORT = Path.home() / "Library/Application Support"
STATE = SUPPORT / "NFT Player Test VM"
VM = STATE / "nft-player.vbvm"
LABEL = "org.lil.nft-player.test"
DEVELOPER = "/Applications/Xcode.app/Contents/Developer"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def build_launcher():
    source = (TOOLS / "VMHost.swift").read_bytes()
    rights = (TOOLS / "virtualization.entitlements").read_bytes()
    digest = hashlib.sha256(source + b"\0" + rights).hexdigest()
    launcher = STATE / f"VMHost-{digest}"
    if launcher.is_file():
        return launcher
    with tempfile.TemporaryDirectory(dir=STATE) as temp:
        swift = Path(temp) / "VMHost.swift"
        entitlements = Path(temp) / "virtualization.entitlements"
        swift.write_bytes(source)
        entitlements.write_bytes(rights)
        binary = Path(temp) / "VMHost"
        run("/usr/bin/xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", "-O",
            swift, "-o", binary, env=dict(os.environ, DEVELOPER_DIR=DEVELOPER))
        run("/usr/bin/codesign", "--sign", "-", "--identifier", LABEL + ".host",
            "--entitlements", entitlements, binary)
        return binary.replace(launcher)


def setup(launcher):
    if (STATE / "guest.json").exists():
        print("NFT Player VM already configured.")
        return
    if VM.exists() or (STATE / "client").exists():
        raise RuntimeError(f"Partial setup in {STATE}. Move it aside before retrying setup.")
    template = SUPPORT / "Big Wallet Test VM"
    helpers = ROOT.parent / "big-wallet/Scripts/vm"
    if not (helpers / "guest_access.py").is_file() or not (template / "baseline.json").is_file():
        raise RuntimeError("Setup needs ../big-wallet/Scripts/vm and its verified VM baseline")
    sys.path.insert(0, str(helpers))
    import guest_access
    import host

    record = json.loads((template / "baseline.json").read_text())
    if not record.get("verifiedAt") or record["verificationSigningMode"] != "local":
        raise RuntimeError("Setup requires Big Wallet's verified local-signing baseline")
    user = record["consoleUser"]
    if user != "wallet-test":
        raise RuntimeError("Expected the provisioned wallet-test guest account")
    identity = str(uuid.uuid4())
    print("Creating a private copy-on-write VM from the idle development baseline.", flush=True)
    host.clone_vm(template / "baseline.vbvm", VM, clone_only=True)
    (VM / "MachineIdentifier").unlink()
    run(launcher, "init")
    if (VM / "MachineIdentifier").read_bytes() == (template / "baseline.vbvm/MachineIdentifier").read_bytes():
        raise RuntimeError("VM identifier was not replaced")
    mac = "02:" + ":".join(f"{v:02x}" for v in secrets.token_bytes(5))
    (VM / "MAC").write_text(mac)
    metadata = VM / ".vbdata/Metadata.plist"
    metadata.write_bytes(plistlib.dumps(dict(plistlib.loads(metadata.read_bytes()), uuid=identity)))
    config = VM / ".vbdata/Config.plist"
    plist = plistlib.loads(config.read_bytes())
    hardware = plist["hardware"]
    hardware.update(cpuCount=4, memorySize=8 * 1024 ** 3)
    hardware["networkDevices"][0]["macAddress"] = mac
    hardware["displayDevices"][0].update(width=2560, height=1600, pixelsPerInch=220)
    config.write_bytes(plistlib.dumps(plist))
    run("/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", LABEL, "-f", STATE / "client")
    access = guest_access.prepare_guest_access(VM, STATE, identity, user)
    if not access["knownHosts"]:
        raise RuntimeError("Guest SSH public keys missing")
    pins = access["knownHosts"].read_text().replace(access["hostKeyAlias"], LABEL)
    (STATE / "known_hosts").write_text(pins)
    access["knownHosts"].unlink()
    with guest_access.attached_data(VM, owners=False) as mount:
        home = mount / "Users" / user
        agents = home / "Library/LaunchAgents"
        ssh = home / ".ssh"
        for path in (home, agents, ssh):
            if path.resolve() != path:
                raise RuntimeError("Unexpected guest home layout")
        work = home / ".nft-player"
        work.mkdir(mode=0o700)
        (work / "identity").write_text(identity)
        ssh.mkdir(mode=0o700, exist_ok=True)
        keys = ssh / "authorized_keys"
        if keys.is_symlink():
            raise RuntimeError("Unexpected guest SSH configuration")
        keys.write_text("restrict " + (STATE / "client.pub").read_text())
        keys.chmod(0o600)
        old_agent = agents / "org.lil.big-wallet.vm-guest.plist"
        if old_agent.exists():
            old_agent.rename(work / "disabled-template-agent.plist")
        guest = f"/Users/{user}/.nft-player"
        agent = dict(Label=LABEL, ProgramArguments=["/bin/bash", f"{guest}/run.sh"],
                     LimitLoadToSessionType="Aqua", RunAtLoad=False, KeepAlive=False,
                     StandardOutPath=f"{guest}/output", StandardErrorPath=f"{guest}/output")
        (agents / (LABEL + ".plist")).write_bytes(plistlib.dumps(agent))
    metadata = dict(identity=identity, mac=mac, user=user,
                    machine=hashlib.sha256((VM / "MachineIdentifier").read_bytes()).hexdigest())
    (STATE / "guest.json").write_text(json.dumps(metadata))
    print(f"Prepared {VM} (4 CPUs, 8 GiB).")


@contextlib.contextmanager
def locked_state():
    os.umask(0o077)
    STATE.mkdir(exist_ok=True, mode=0o700)
    if STATE.resolve() != STATE or STATE.stat().st_uid != os.getuid() or STATE.stat().st_mode & 0o077:
        raise RuntimeError(f"VM state must be a private directory at {STATE}")
    with (STATE / "runner.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another NFT Player VM operation is active") from None
        yield lock


def lease(mac):
    leases = Path("/var/db/dhcpd_leases")
    if not leases.exists():
        return None
    active = []
    for block in re.findall(r"\{([^{}]*)\}", leases.read_text()):
        fields = dict(re.findall(r"^\s*([a-z_]+)\s*=\s*([^\r\n]+)", block, re.M))
        if int(fields.get("lease", "0"), 0) <= time.time():
            continue
        address = ipaddress.IPv4Address(fields["ip_address"].strip())
        hw = fields.get("hw_address", "").strip().split(",")[-1]
        hw = ":".join(part.zfill(2) for part in hw.lower().split(":"))
        if address.is_private and not address.is_loopback:
            active.append((hw, str(address)))
    ips = {ip for hw, ip in active if hw == mac}
    if len(ips) == 1 and not any(ip in ips and hw != mac for hw, ip in active):
        return ips.pop()
    return None


def connection(guest, ip, timeout=45):
    return ["/usr/bin/ssh", "-F", "/dev/null", "-T", "-i", str(STATE / "client"),
            "-o", f'UserKnownHostsFile="{STATE / "known_hosts"}"', "-o", f"HostKeyAlias={LABEL}",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "StrictHostKeyChecking=yes",
            "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none", "-o", "BatchMode=yes",
            "-o", f"ConnectTimeout={timeout}", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4",
            "-l", guest["user"], "--", ip]


def guest_guard(guest):
    return (f'set -eu; cd "$HOME/.nft-player"; '
            f'test "$(cat identity)" = {shlex.quote(guest["identity"])}; '
            f'test "$(/usr/bin/stat -f %Su /dev/console)" = "$(id -un)"; '
            f'/sbin/ifconfig en0 | grep -Fq "ether {guest["mac"]}"; '
            'case "$(/usr/sbin/sysctl -n hw.model)" in VirtualMac*) ;; *) exit 1 ;; esac; ')


@contextlib.contextmanager
def boot(lock, suite, launcher):
    if not (STATE / "guest.json").is_file():
        raise RuntimeError("Run scripts/test.sh setup first")
    guest = json.loads((STATE / "guest.json").read_text())
    if VM.resolve() != VM or any((VM / name).is_symlink() or (VM / name).stat().st_nlink != 1
        for name in ["Disk.img", "BuildData.img", "AuxiliaryStorage", "MachineIdentifier", "MAC"]):
        raise RuntimeError("Refusing shared VM files")
    if (plistlib.loads((VM / ".vbdata/Metadata.plist").read_bytes())["uuid"] != guest["identity"]
            or hashlib.sha256((VM / "MachineIdentifier").read_bytes()).hexdigest() != guest["machine"]
            or (VM / "MAC").read_text() != guest["mac"]):
        raise RuntimeError("Wrong NFT Player VM identity")
    print("Booting the dedicated headless NFT Player VM…", flush=True)
    child = subprocess.Popen([launcher, suite], stdin=subprocess.PIPE, start_new_session=True, pass_fds=(lock.fileno(),))
    connected = False
    try:
        deadline = time.monotonic() + 180
        detail = "waiting for DHCP"
        while time.monotonic() < deadline:
            if child.poll() is not None:
                raise RuntimeError("Headless VM stopped during boot")
            ip = lease(guest["mac"])
            if ip:
                guard = guest_guard(guest)
                try:
                    result = subprocess.run(connection(guest, ip, timeout=5) + [guard + 'echo ready'],
                                            capture_output=True, text=True, timeout=15)
                except subprocess.TimeoutExpired:
                    detail = "guest SSH is still starting"
                    continue
                if result.returncode == 0 and result.stdout.strip() == "ready":
                    print("Verified NFT Player guest and graphical session.", flush=True)
                    ssh = connection(guest, ip)
                    connected = True
                    yield ssh, guard, guest["identity"]
                    return
                detail = result.stderr.strip() or "waiting for guest session"
            time.sleep(2)
        raise RuntimeError(f"VM did not become ready: {detail}")
    finally:
        print("Stopping the NFT Player VM…", flush=True)
        if connected and child.poll() is None:
            with contextlib.suppress(subprocess.TimeoutExpired):
                subprocess.run(ssh + [guard + """/usr/bin/osascript -e 'tell application "loginwindow" to «event aevtshut»'"""],
                               capture_output=True, timeout=10)
                child.wait(timeout=15)
        child.stdin.close()
        try:
            child.wait(timeout=130)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
            raise RuntimeError("The NFT Player VM did not shut down in time") from None
        if child.returncode:
            raise RuntimeError("VM host failed")


def snapshot(archive, suite):
    store_inputs = {"metadata", "release", "review"}
    if suite in ("tools", "all", "exec"):
        store_inputs.add("screenshots")
    files = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others",
                                     "--exclude-standard"], cwd=ROOT).split(b"\0")
    with tarfile.open(fileobj=archive, mode="w") as tar:
        def include(path, prefix=""):
            if path.is_file() and path.resolve() == path:
                tar.add(path, arcname=str(Path(prefix) / path.relative_to(ROOT)), recursive=False)

        for name in files:
            rel = Path(os.fsdecode(name))
            if not rel.parts or rel.parts[0] in {"build", ".build", ".git", ".vm-fixtures"}:
                continue
            if rel.parts[0] == ".asc" and rel.parts != (".asc", "workflow.json"):
                continue
            if rel.parts[0] == "app_store" and (len(rel.parts) < 2 or rel.parts[1] not in store_inputs):
                continue
            if any(p.startswith(".env") for p in rel.parts) or rel.suffix in {
                    ".p8", ".p12", ".pem", ".key", ".mobileprovision", ".provisionprofile"}:
                continue
            include(ROOT / rel)
        if suite in ("all", "macos", "ios", "visionos", "artblocks", "build-for-testing", "exec"):
            for folder in ("test-artwork-sources/ArtworkScripts", "test-collection-manifests/CollectionManifests"):
                for path in (ROOT / "build" / folder).glob("*"):
                    if path.suffix in {".js", ".html", ".pde", ".json"}:
                        include(path, ".vm-fixtures")
    archive.seek(0)


PREPARE = """
const fs = require('node:fs')
fs.mkdirSync('source', {recursive:true})
for (const name of fs.readdirSync('source')) {
    if (name !== 'build') fs.rmSync('source/' + name, {recursive:true, force:true})
}
fs.rmSync('exit-code', {force:true})
"""

MONITOR = """
const fs = require('node:fs')
const fd = fs.openSync('job.log', 'r')
const data = Buffer.alloc(65536)
function drain() {
    let count
    while ((count = fs.readSync(fd, data))) {
        let offset = 0
        while (offset < count) offset += fs.writeSync(1, data, offset, count - offset)
    }
}
function poll() {
    drain()
    try { process.kill(Number(process.argv[1]), 0) }
    catch (error) { if (!fs.existsSync('exit-code')) throw error }
    if (fs.existsSync('exit-code')) {
        drain()
        const code = fs.readFileSync('exit-code', 'utf8').trim()
        process.exit(/^\\d+$/.test(code) ? Number(code) : 1)
    }
    setTimeout(poll, 500)
}
poll()
"""


def execute(ssh, guard, identity, suite, args):
    run_id = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    destination = ROOT / "build/vm-results" / run_id
    destination.mkdir(parents=True)
    print(f"Guest results: {destination}", flush=True)
    with tempfile.TemporaryFile(dir=STATE) as archive:
        snapshot(archive, suite)
        run(*ssh, guard + f"/usr/local/bin/node -e {shlex.quote(PREPARE)} && tar -xf - -C source", stdin=archive)
    launch = f"""#!/bin/bash
cd "$HOME/.nft-player" || exit 1
export NFT_PLAYER_VM_ID={shlex.quote(identity)}
/usr/bin/caffeinate -di /bin/bash source/scripts/vm/guest.sh {shlex.join([suite, *args])} >job.log 2>&1
echo $? > exit-code.tmp
mv exit-code.tmp exit-code
"""
    command = guard + f'''
cat > run.sh
: > job.log
service=gui/$(id -u)/{LABEL}
if ! launchctl print "$service" >/dev/null 2>&1; then
    plist="$HOME/Library/LaunchAgents/{LABEL}.plist"
    cat "$plist" > "$plist.new"
    chmod 644 "$plist.new"
    mv "$plist.new" "$plist"
    launchctl bootstrap gui/$(id -u) "$plist"
fi
pid=$(launchctl kickstart -p "$service")
exec /usr/local/bin/node -e {shlex.quote(MONITOR)} "$pid"
'''
    with (destination / "run.log").open("wb") as log, tempfile.TemporaryFile() as stdin:
        stdin.write(launch.encode())
        stdin.seek(0)
        with subprocess.Popen(ssh + [command], stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
            for line in process.stdout:
                log.write(line)
                log.flush()
                if (suite in ("exec", "setup") or line.startswith((
                        b"NFT Player ", b"Xcode ", b"Build version", b"Building ", b"Booting ", b"Running ",
                        b"Artwork test", b"Collection test", b"Token manifests", b"Installing ", b"Mac Art Blocks ",
                        b"** ", b"Test Suite ", b"\t Executed", b"Testing failed:", b"Failing tests:", "ℹ".encode()))
                        or (b"error:" in line and not line.startswith(b"20"))
                        or b"failed (" in line or b"skipped (" in line):
                    sys.stdout.buffer.write(line)
                    sys.stdout.buffer.flush()
            return process.wait()


def main():
    parser = argparse.ArgumentParser(description="Run NFT Player in its private headless macOS guest.")
    parser.add_argument("suite", nargs="?", default="all",
                        choices=["setup", "status", "all", "macos", "ios", "visionos", "tools", "swift",
                                 "artblocks", "build", "build-for-testing", "exec"])
    parser.add_argument("args", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.suite in ("setup", "all", "status", "tools", "artblocks", "build-for-testing") and args.args:
        parser.error(f"{args.suite} does not take arguments")
    if args.suite == "exec" and not args.args:
        parser.error("exec needs a guest command")
    if args.suite == "build" and args.args and args.args not in (["macos"], ["ios"], ["visionos"], ["tvos"]):
        parser.error("build expects one platform")
    if args.suite == "status":
        if not (STATE / "guest.json").is_file():
            print("NFT Player VM has not been set up.")
            return 1
        try:
            with locked_state():
                print(f"NFT Player VM idle: {VM}")
        except RuntimeError as error:
            print(error)
        return 0
    with locked_state() as lock:
        launcher = build_launcher()
        if args.suite == "setup":
            setup(launcher)
        with boot(lock, args.suite, launcher) as guest:
            return execute(*guest, args.suite, args.args)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        sys.exit(f"NFT Player VM: {error}")
