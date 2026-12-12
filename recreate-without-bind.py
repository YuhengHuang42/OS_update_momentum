#!/usr/bin/env python3
"""Clone a stopped container without one host bind, and keep the original.

The original container is renamed to "<name>.with-<bind-basename>". Its
filesystem is committed first, so the new container keeps that writable layer.
Nothing is removed.
"""

import copy
import json
import socket
import sys
from http.client import HTTPConnection
from urllib.parse import quote


class DockerConn(HTTPConnection):
    def __init__(self):
        super().__init__("localhost")

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect("/var/run/docker.sock")


def api(method, path, body=None):
    conn = DockerConn()
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    conn.request(method, path, body=data, headers=headers)
    resp = conn.getresponse()
    raw = resp.read()
    parsed = None
    if raw:
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            parsed = raw.decode(errors="replace")
    return resp.status, parsed


def must(method, path, body=None):
    status, parsed = api(method, path, body)
    if status >= 300:
        detail = parsed if isinstance(parsed, str) else json.dumps(parsed)
        raise SystemExit(f"docker {method} {path} failed ({status}): {detail[:2000]}")
    return parsed


def exists(name):
    status, _ = api("GET", "/containers/" + quote(name, safe="") + "/json")
    if status == 404:
        return False
    if status >= 300:
        raise SystemExit(f"docker inspect {name} failed ({status})")
    return True


def inspect(name):
    return must("GET", "/containers/" + quote(name, safe="") + "/json")


def bind_source(bind):
    return bind.split(":", 1)[0]


def bind_target(bind):
    parts = bind.split(":")
    return parts[1] if len(parts) > 1 else ""


def is_dropped(source, drop):
    source = (source or "").rstrip("/")
    return source == drop or source.startswith(drop + "/")


def main():
    if len(sys.argv) != 3:
        raise SystemExit(f"usage: {sys.argv[0]} CONTAINER BIND_SOURCE")
    name = sys.argv[1]
    drop = sys.argv[2].rstrip("/")
    # The renamed container still has the bind. The new container does not.
    suffix = drop.strip("/").replace("/", "-")
    backup = name + ".with-" + suffix

    if exists(backup) and exists(name):
        raise SystemExit(
            f"{backup} already exists and {name} still exists; not cloning again"
        )
    source = name if exists(name) else backup
    if not exists(source):
        raise SystemExit(f"container {name} does not exist")

    info = inspect(source)
    if info.get("State", {}).get("Running"):
        raise SystemExit(f"{source} is running; not cloning it")

    host = copy.deepcopy(info.get("HostConfig") or {})
    dropped_targets = []
    kept_binds = []
    for bind in host.get("Binds") or []:
        if is_dropped(bind_source(bind), drop):
            dropped_targets.append(bind_target(bind))
            print(f"dropping bind {bind}", flush=True)
        else:
            kept_binds.append(bind)
    host["Binds"] = kept_binds

    mounts = host.get("Mounts")
    if isinstance(mounts, list):
        kept_mounts = []
        for mount in mounts:
            source_path = mount.get("Source") or ""
            if is_dropped(source_path, drop):
                dropped_targets.append(mount.get("Target") or mount.get("Destination") or "")
                print(f"dropping mount {source_path}", flush=True)
                continue
            kept_mounts.append(mount)
        host["Mounts"] = kept_mounts

    if not dropped_targets:
        # Some containers record the bind only on the resolved Mounts list.
        rebuilt = []
        for mount in info.get("Mounts") or []:
            source_path = mount.get("Source") or ""
            target = mount.get("Destination") or mount.get("Target") or ""
            if is_dropped(source_path, drop):
                dropped_targets.append(target)
                print(f"dropping resolved mount {source_path} -> {target}", flush=True)
                continue
            if mount.get("Type") == "bind" and source_path and target:
                mode = mount.get("Mode") or ("ro" if mount.get("RW") is False else "rw")
                rebuilt.append(f"{source_path}:{target}:{mode}" if mode else f"{source_path}:{target}")
        if dropped_targets:
            host["Binds"] = rebuilt
            if not isinstance(host.get("Mounts"), list):
                host["Mounts"] = None
    if not dropped_targets:
        raise SystemExit(f"{source} has no bind for {drop}")

    tag = name + "-without-" + suffix
    print(f"committing {source} to gpu-driver-upgrade:{tag}", flush=True)
    committed = must(
        "POST",
        "/commit?container="
        + quote(source, safe="")
        + "&repo=gpu-driver-upgrade&tag="
        + quote(tag, safe=""),
    )
    image = committed["Id"]

    if source == name:
        print(f"renaming {name} to {backup}", flush=True)
        must("POST", "/containers/" + quote(name, safe="") + "/rename?name=" + quote(backup, safe=""))

    cfg = info.get("Config") or {}
    volumes = dict(cfg.get("Volumes") or {})
    for target in dropped_targets:
        volumes.pop(target, None)
    labels = dict(cfg.get("Labels") or {})
    labels["gpu-driver-upgrade.skipped-bind"] = drop

    body = {
        "Hostname": cfg.get("Hostname") or "",
        "Domainname": cfg.get("Domainname") or "",
        "User": cfg.get("User") or "",
        "AttachStdin": bool(cfg.get("AttachStdin")),
        "AttachStdout": bool(cfg.get("AttachStdout")),
        "AttachStderr": bool(cfg.get("AttachStderr")),
        "Tty": bool(cfg.get("Tty")),
        "OpenStdin": bool(cfg.get("OpenStdin")),
        "StdinOnce": bool(cfg.get("StdinOnce")),
        "Env": cfg.get("Env"),
        "Cmd": cfg.get("Cmd"),
        "Entrypoint": cfg.get("Entrypoint"),
        "Image": image,
        "Labels": labels,
        "WorkingDir": cfg.get("WorkingDir") or "",
        "StopSignal": cfg.get("StopSignal") or "SIGTERM",
        "HostConfig": host,
    }
    if cfg.get("ExposedPorts"):
        body["ExposedPorts"] = cfg["ExposedPorts"]
    if volumes:
        body["Volumes"] = volumes
    if cfg.get("StopTimeout") is not None:
        body["StopTimeout"] = cfg["StopTimeout"]

    network_mode = host.get("NetworkMode") or "default"
    nets = (info.get("NetworkSettings") or {}).get("Networks") or {}
    if network_mode not in ("host", "none") and not str(network_mode).startswith("container:"):
        endpoints = {}
        for net, ep in nets.items():
            item = {}
            aliases = [
                alias
                for alias in (ep.get("Aliases") or [])
                if alias and alias not in (name, backup, source)
            ]
            if aliases:
                item["Aliases"] = aliases
            if ep.get("Links"):
                item["Links"] = ep["Links"]
            if ep.get("DriverOpts"):
                item["DriverOpts"] = ep["DriverOpts"]
            endpoints[net] = item
        if endpoints:
            body["NetworkingConfig"] = {"EndpointsConfig": endpoints}

    print(f"creating {name} from {image} without {drop}", flush=True)
    try:
        must("POST", "/containers/create?name=" + quote(name, safe=""), body)
    except SystemExit as exc:
        if source == name and exists(backup) and not exists(name):
            print(f"create failed; renaming {backup} back to {name}", flush=True)
            must(
                "POST",
                "/containers/" + quote(backup, safe="") + "/rename?name=" + quote(name, safe=""),
            )
        raise exc

    print(f"starting {name}", flush=True)
    must("POST", "/containers/" + quote(name, safe="") + "/start")
    print(f"{name} is running without {drop}. Original container kept as {backup}.", flush=True)


if __name__ == "__main__":
    main()
