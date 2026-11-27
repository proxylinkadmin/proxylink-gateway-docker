# ProxyLink gateway (container)

A small container that connects a network to [ProxyLink](https://proxylink.dev): run it on a
machine that is always on (a TrueNAS SCALE box, a NAS, any host with Docker) and the devices
on that network become reachable through ProxyLink, with nothing installed on them.

You do not configure it by hand. In ProxyLink, choose **Devices, Add device, Docker gateway**,
and copy the Compose file it gives you. That file carries a link that works once, for 30
minutes.

## What it does

1. Makes its own WireGuard key and preshared key, and keeps them in its volume.
2. Sends the **public** key and the preshared key to ProxyLink once, using the link.
3. Brings up a WireGuard tunnel to ProxyLink.
4. Forwards traffic from the tunnel **only** to the network you entered in ProxyLink.

## What it does not do

- It runs no commands sent by ProxyLink or anyone else. There is no agent in this image.
- It does not need, and the Compose file does not give it, access to the host's disks, the
  Docker socket, the host's network namespace, or `privileged`.
- It does not update itself.

## What it needs

- `cap_add: NET_ADMIN` and `sysctls: net.ipv4.ip_forward=1` (both are in the Compose file).
- A host kernel with WireGuard (Linux 5.6 or later; TrueNAS SCALE has it).
- A volume for `/data`.

## Limits

- One network per container.
- No Wake-on-LAN and nothing else that needs a broadcast: the container is on its own Docker
  network, not on your LAN.
- TrueNAS CORE has no Docker. Use your router as the gateway there.

## Removing it

Delete the gateway in ProxyLink, then on the host: `docker compose down -v`.

## Checking what you run

Images are built by the `release` workflow in this repository and signed with
[cosign](https://docs.sigstore.dev/). ProxyLink's Compose file names the image by digest.

```sh
cosign verify ghcr.io/proxylinkadmin/proxylink-gateway@sha256:<digest> \
  --certificate-identity-regexp '^https://github.com/proxylinkadmin/proxylink-gateway-docker/\.github/workflows/release\.yml@refs/tags/v' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Messages

The container says `ProxyLink: OK` when the tunnel is up. If something is wrong that a
restart cannot fix, it says what once, reports itself unhealthy and waits; read it with
`docker logs proxylink-gateway`.
