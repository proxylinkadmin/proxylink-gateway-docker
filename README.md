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
4. Forwards traffic from the tunnel **only** to the networks it carries. The first is the one
   written in the Compose file as `PROXYLINK_LAN`; ProxyLink's answer is checked against that
   line, and an answer naming another first network is refused.

## The agent (optional, one line)

With `PROXYLINK_AGENT: "on"` in the Compose file you can add more networks later, on the
gateway's page in ProxyLink, without touching the host.

- Once a minute the container asks ProxyLink one question: *which networks do I carry?*
- The answer is a list of network ranges. It is never a command, a script, a path or an
  address to contact: the container has no code that would run one.
- Each network in the answer is checked in the container before a rule is made for it: a
  private range, /20 or smaller, not one of ProxyLink's own ranges, not a Docker network the
  container sits on, not overlapping a network it already carries, at most eight in all.
  One that fails is left out, and the gateway's page in ProxyLink says why.
- Taking a network away also ends the connections already open to it.
- The list is kept in the volume. If ProxyLink cannot be reached, the container goes on with
  the networks it had; it never drops one because a question failed.
- The container proves which gateway it is with a value derived from the preshared key it
  made when it enrolled. The key itself is not sent again.

**What this line changes about trust.** Without it, the one network in the Compose file is
all the container will ever forward to, whatever ProxyLink says, and after enrolling it asks
ProxyLink nothing. With it, ProxyLink (and so anyone who controlled ProxyLink's server) can
name further private networks, up to seven, and the container forwards to those it can route
to through this host. It still cannot be made to run anything. Delete the line and start the
container again to go back: the saved list is then ignored.

## What it does not do

- It runs no commands sent by ProxyLink or anyone else, with the agent or without it.
- It does not need, and the Compose file does not give it, access to the host's disks, the
  Docker socket, the host's network namespace, or `privileged`.
- It does not update itself. A newer release is installed by replacing the `image:` line in
  the Compose file and starting it again; the volume keeps the key, so the gateway stays the
  same one. Its log starts with the version it runs.
- It does not run in the host's network. With `network_mode: host` it would be setting the
  host's own firewall, so it refuses to start there and changes nothing.

## What it needs

- `cap_add: NET_ADMIN` and `NET_RAW` (every other capability is dropped) and
  `sysctls: net.ipv4.ip_forward=1`. All of it is in the Compose file.
- A host kernel with WireGuard (Linux 5.6 or later) and the iptables NETMAP target.
- A volume for `/data`.

## Limits

- One network per container without the agent; up to eight with it, each /20 or smaller.
- No Wake-on-LAN and nothing else that needs a broadcast: the container is on its own Docker
  network, not on your LAN.
- TrueNAS CORE has no Docker. Use your router as the gateway there.
- Through the gateway, ProxyLink can reach every address in that network. That includes the
  Docker host's own LAN address, and so whatever the host serves there: its web interface,
  file shares, and ports published by other containers. Who may open what is decided in
  ProxyLink, per person and per device.
- Devices on your network see those connections as coming from the Docker host. A service
  that trusts "this host" or "local containers" by address therefore also trusts connections
  made through ProxyLink.
- The container's rules do not forward to the Docker network it sits on, or to the internet.
  Other private networks this host can route to (another Docker bridge, a VPN on the host)
  are reachable only if you add them as networks of this gateway in ProxyLink.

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

The container says `ProxyLink: ready` when its firewall and tunnel are set, and
`ProxyLink: OK. Connected to ProxyLink.` after the first answer from ProxyLink. If something is
wrong that a restart cannot fix, it says what once, takes the tunnel down, reports itself
unhealthy and waits; read it with `docker logs proxylink-gateway`.
