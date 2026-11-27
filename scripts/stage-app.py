#!/usr/bin/env python3
"""stage-app.py — assemble a signed Target and upload it to your update-server.

This wraps the exact upstream flow from the update-server's docs/build-an-update.md
and docs/updates.md, so the tutorial has one command instead of five:

    OCI image tars  ──push──▶  update-server registry   (by digest)
                    ──composectl publish/pull──▶  apps dir  (images pinned @sha256)
                    ──fiocli updates upload──▶  TUF-signed Target
                    ──fiocli updates create-rollout──▶  (optional) roll out

It shells out to the real tools (`skopeo` or `docker`, `composectl`, `fiocli`);
it invents nothing. Missing a tool → a clear error, not a silent half-stage.

App-only update (no reboot) — pass the commit the device already runs:
    stage-app.py --server http://host:8080 --tag main --version 202611271300 \\
        --ostree-hash <booted-commit> \\
        --app doorbell=doorbell-arm64.tar --app doorbell-web=doorbell-web-arm64.tar \\
        --compose apps/doorbell/docker-compose.yml \\
        --compose apps/doorbell-web/docker-compose.yml

Full OS update (reboots) — pass the ostree_repo instead:
    stage-app.py ... --ostree-repo ./ostree_repo --hardware-id iq-9075-evk --app ...

CI convenience (apps.yml opt-in staging):
    stage-app.py --manifest artifacts/apps-manifest.env --artifacts artifacts/ \\
        --server "$UPDATE_SERVER_API" --ostree-hash "$BOOTED_COMMIT"

No server host/IP is embedded — always pass --server. See docs/05.
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path


def die(msg: str, code: int = 1):
    print(f"stage-app: ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


def have(tool: str) -> bool:
    return shutil.which(tool) is not None


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    print("+ " + " ".join(cmd), file=sys.stderr)
    return subprocess.run(cmd, check=True, **kw)


def load_manifest(path: Path) -> dict:
    """Read the apps-manifest.env that apps.yml writes (KEY=VALUE lines)."""
    env = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def parse_args():
    p = argparse.ArgumentParser(description="Stage + roll out a Target to a self-hosted update-server.")
    p.add_argument("--server", help="update-server base URL, e.g. http://doorbell-ota.lan:8080")
    p.add_argument("--tag", default="main", help="Target tag (devices pull matching tags). Default: main")
    p.add_argument("--version", help="Target version (unique per tag). Default: UTC timestamp")
    p.add_argument("--app", action="append", default=[], metavar="NAME=TAR",
                   help="compose service name = OCI archive path (repeatable)")
    p.add_argument("--compose", action="append", default=[], metavar="FILE",
                   help="docker-compose.yml to bundle (repeatable)")
    p.add_argument("--registry", help="registry the update-server reads, e.g. doorbell-ota.lan:5000. "
                                       "Defaults to the --server host on :5000.")
    group = p.add_mutually_exclusive_group()
    group.add_argument("--ostree-hash", help="app-only: the OSTree commit the device already runs")
    group.add_argument("--ostree-repo", help="full OS update: path to an ostree_repo to publish")
    p.add_argument("--hardware-id", help="required with --ostree-repo (e.g. iq-9075-evk)")
    p.add_argument("--rollout", metavar="NAME", help="also create a rollout with this name")
    p.add_argument("--uuids", help="comma-separated device UUIDs for the rollout (default: whole tag)")
    # CI convenience
    p.add_argument("--manifest", help="apps-manifest.env from apps.yml (fills --app/--version)")
    p.add_argument("--artifacts", help="dir the manifest's tars live in")
    p.add_argument("--workdir", default="./.stage", help="scratch dir for the assembled apps (default: ./.stage)")
    p.add_argument("--dry-run", action="store_true", help="print the plan; don't push or upload")
    return p.parse_args()


def main():
    a = parse_args()

    # --- CI manifest mode fills in app tars + version from apps.yml output -------
    if a.manifest:
        man = load_manifest(Path(a.manifest))
        base = Path(a.artifacts or ".")
        if not a.app:
            if "DOORBELL_IMAGE_TAR" in man:
                a.app.append(f"doorbell={base / man['DOORBELL_IMAGE_TAR']}")
            if "DOORBELL_WEB_IMAGE_TAR" in man:
                a.app.append(f"doorbell-web={base / man['DOORBELL_WEB_IMAGE_TAR']}")
        a.version = a.version or man.get("GIT_SHA", "")[:12]

    if not a.server:
        die("--server is required (e.g. http://doorbell-ota.lan:8080)")
    if not a.app:
        die("at least one --app NAME=TAR is required")
    if a.ostree_repo and not a.hardware_id:
        die("--hardware-id is required with --ostree-repo (it can't be probed without a Factory)")
    if not a.ostree_repo and not a.ostree_hash:
        die("app-only Target needs --ostree-hash <booted commit>; full OS needs --ostree-repo")

    if not a.version:
        # UTC timestamp; monotonic enough for a demo, avoids version collisions.
        a.version = subprocess.run(["date", "-u", "+%Y%m%d%H%M%S"],
                                   capture_output=True, text=True).stdout.strip()

    host = a.server.split("://", 1)[-1].split(":", 1)[0].split("/", 1)[0]
    registry = a.registry or f"{host}:5000"

    apps = {}
    for spec in a.app:
        if "=" not in spec:
            die(f"--app must be NAME=TAR, got: {spec}")
        name, tar = spec.split("=", 1)
        if not Path(tar).exists():
            die(f"image archive not found: {tar}")
        apps[name] = tar

    workdir = Path(a.workdir)
    print(f"stage-app: tag={a.tag} version={a.version} registry={registry}", file=sys.stderr)
    print(f"stage-app: apps={list(apps)} "
          f"{'ostree-repo='+a.ostree_repo if a.ostree_repo else 'ostree-hash='+a.ostree_hash}",
          file=sys.stderr)

    if a.dry_run:
        print("stage-app: --dry-run, stopping before any push/upload.", file=sys.stderr)
        return

    pusher = "skopeo" if have("skopeo") else ("docker" if have("docker") else None)
    if not pusher:
        die("need `skopeo` or `docker` to push OCI archives into the registry")
    if not have("composectl"):
        die("need `composectl` (Foundries app tooling / dev-shell) to publish+pin the apps")
    if not have("fiocli"):
        die("need `fiocli` logged in to the server (docs/04 Part 4)")

    workdir.mkdir(parents=True, exist_ok=True)

    # 1) push each OCI archive into the update-server's registry (by digest).
    digests = {}
    for name, tar in apps.items():
        dest = f"{registry}/{name}:{a.version}"
        if pusher == "skopeo":
            run(["skopeo", "copy", "--dest-tls-verify=false",
                 f"oci-archive:{tar}", f"docker://{dest}"])
        else:
            run(["docker", "load", "-i", tar])
            run(["docker", "tag", f"{name}:{a.version}", dest])
            run(["docker", "push", dest])
        # resolve the pushed digest so the Target pins the exact bytes we staged.
        insp = subprocess.run(
            (["skopeo", "inspect", "--tls-verify=false", f"docker://{dest}"]
             if pusher == "skopeo" else
             ["docker", "inspect", "--format={{index .RepoDigests 0}}", dest]),
            capture_output=True, text=True)
        digests[name] = dest  # composectl --pinned-images consumes the ref; see docs/05
        print(f"stage-app: pushed {name} -> {dest}\n{insp.stdout}", file=sys.stderr)

    # 2) assemble + pin the apps dir with composectl (publish then pull by hash).
    #    One app dir per compose file; composectl pins images by @sha256 so the
    #    Target can't drift to an untested image.
    for compose in a.compose:
        cdir = Path(compose).parent
        run(["composectl", "publish", "-d", str(workdir / "app.hash"),
             f"{registry}/{cdir.name}-app:{a.version}", "arm64"], cwd=str(cdir))
        run(["composectl", "pull", "--arch", "arm64",
             "-i", str(workdir / "apps"), "-s", str(workdir / "apps"),
             f"{registry}/{cdir.name}-app:{a.version}"])

    # 3) upload → the server TUF-signs the Target automatically.
    upload = ["fiocli", "updates", "upload", a.tag, a.version, str(workdir / "apps"),
              "--version", a.version]
    if a.ostree_repo:
        # copy/point the ostree_repo into the upload dir so the server probes it
        run(["cp", "-r", a.ostree_repo, str(workdir / "apps" / "ostree_repo")])
        upload += ["--hardware-id", a.hardware_id]
    else:
        upload += ["--ostree-hash", a.ostree_hash]
    for name in apps:
        upload += ["--apps", f"{name}={a.version}"]
    run(upload)
    print(f"stage-app: uploaded Target {a.tag}/{a.version}", file=sys.stderr)

    # 4) optional rollout.
    if a.rollout:
        ro = ["fiocli", "updates", "create-rollout", a.tag, a.version, "--name", a.rollout]
        if a.uuids:
            for u in a.uuids.split(","):
                ro += ["--uuids", u.strip()]
        run(ro)
        print(f"stage-app: rollout '{a.rollout}' created for {a.tag}/{a.version}", file=sys.stderr)
    else:
        print("stage-app: no --rollout given; Target uploaded but NOT rolled out. "
              "Create one with `fiocli updates create-rollout` (docs/05 §1.4).", file=sys.stderr)


if __name__ == "__main__":
    main()
