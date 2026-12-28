# Docker images

The 64-bit Linux VMs (squeak.cog.spur) for x86_64 and ARM64:

```bash
docker run --rm \
    -v "$PWD":/work \
    ghcr.io/opensmalltalk/opensmalltalk-vm \
    Squeak.image script.st
```

| Tag | What it is |
|---|---|
| `latest` | The latest build of the Cog branch |
| `YYYYMMDDHHMM` | Each release |

## Building an image on top of it

```dockerfile
FROM ghcr.io/opensmalltalk/opensmalltalk-vm:latest

COPY Squeak.image Squeak.changes SqueakV60.sources /opt/myapp/

ENTRYPOINT ["vm", "/opt/myapp/Squeak.image"]
```

## Heartbeat thread priority

The VM warns on startup that it could not raise the priority of its heartbeat
thread. To allow it, run the container with `--cap-add SYS_NICE`.

## Why the VM runs under tini

The VM has no SIGTERM handler, so as PID 1 it would ignore `docker stop`. `tini`
runs as PID 1 instead, forwards signals to the VM and reaps orphaned processes. With
`-s` it also reaps them when it is not PID 1 (see
[Subreaping](https://github.com/krallin/tini/blob/de40ad007797e0dcd8b7126f27bb87401d224240/README.md#subreaping)).

## Publishing

The [Build Docker image](../../.github/workflows/docker.yml) workflow publishes the
images.
