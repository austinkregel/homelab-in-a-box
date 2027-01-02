# Requirements

Have these ready before you [install](install.md).

- [The host](#the-host)
- [A domain](#a-domain)
- [A Cloudflare API token](#a-cloudflare-api-token)
- [A sign-in provider](#a-sign-in-provider)
- [Ports and public access](#ports-and-public-access)

## The host

| | |
|---|---|
| **Operating system** | Linux on amd64. There is no arm64 image. |
| **Docker** | Docker Engine 26 or newer, with the Compose plugin (`docker compose version` prints a version). Older engines are untested. On Docker 26, 27 and 28, the `0.1.0-rc.7` image cannot serve HTTPS; use a newer one. |
| **Docker socket** | `/var/run/docker.sock`, mounted into the container. |
| **Disk** | About 2.2 GB for HIAB's own images, plus your apps. |
| **Memory** | About 750 MB for HIAB, its two databases and Traefik when idle, plus your apps. |
| **Free ports** | 80 and 443. HIAB's Traefik binds both. |
| **Outbound access** | Docker Hub and GHCR for images, Cloudflare and Let's Encrypt for certificates, and your sign-in provider. |

HIAB runs as root and controls the Docker daemon. Anyone who can administer HIAB can do anything on the host, the same as with Portainer.

Another reverse proxy on the host, such as nginx-proxy-manager, has to give up ports 80 and 443. HIAB does not run behind it: HIAB's own Traefik serves the UI and every app.

On a Docker Swarm manager HIAB runs apps as Swarm services. See [Swarm](operations.md#swarm).

## A domain

Pick one hostname for HIAB, such as `homelab.example.com`. It is called the **base domain**:

- The UI answers at `homelab.example.com`.
- Apps get names under it, such as `music.homelab.example.com`.
- One certificate covers `homelab.example.com` and `*.homelab.example.com`.

It needs at least two labels, so `lab` on its own is refused. Set `PHX_HOST` and `HOMELAB_BASE_DOMAIN` to the same name.

Create two DNS records, both pointing at the host:

```
homelab.example.com.    A  <address of the host>
*.homelab.example.com.  A  <address of the host>
```

The address can be public or private. The base domain has to resolve before HIAB asks for a certificate.

## A Cloudflare API token

HIAB proves that you own the domain by writing a DNS record (Let's Encrypt's DNS-01 challenge), and it can do that **only at Cloudflare**. The domain can be registered anywhere, but its DNS has to be hosted there.

Create a token at Cloudflare with these permissions for the zone:

- `Zone` → `Zone` → `Read`
- `Zone` → `DNS` → `Edit`

Without a token HIAB does not start Traefik. The UI is then only at `127.0.0.1:4000` on the host, and no app gets a hostname. You can add the token later in **Settings → DNS & Domains**.

## A sign-in provider

HIAB has no passwords of its own. A [sign-in provider](sign-in.md) signs people in, and you choose it during setup:

- **Authentik, installed by HIAB.** Have nothing ready but the Cloudflare token and the DNS records. It takes about 570 MB of memory when idle.
- **An Authentik or aut.hair you run.** Have an [API token](sign-in.md#the-rights-of-the-token) or a [registration client](sign-in.md#linking-an-authair-you-run) ready.
- **Any other OpenID Connect provider** with a discovery document (`/.well-known/openid-configuration`), such as Keycloak, Pocket ID or Zitadel.

For the last one, make a client for HIAB at the provider and note:

- the **issuer URL**, such as `https://id.example.com`. The provider's discovery document has to be at this address, followed by `/.well-known/openid-configuration`. HIAB does not follow it to another address.
- the **client ID** and **client secret**

Set the client up like this, with your own hostname:

| | |
|---|---|
| Redirect URL | `https://homelab.example.com/auth/oidc/callback` |
| Sign-out URL | `https://homelab.example.com` |
| Scopes | `openid`, `email`, `profile` |
| Grant type | Authorization code |
| Client type | Confidential, with a client secret |

A redirect URL that differs from this in any way makes sign-in fail.

HIAB's container has to be able to reach the issuer. A name that resolves to `127.0.0.1` there is the container itself.

**If such a provider is going to run on this same host,** install HIAB first and sign in with [break-glass](operations.md#locked-out). Deploying or importing the provider is then your first task.

## Ports and public access

HIAB works without being reachable from the internet. Certificates need no inbound port, because the challenge is a DNS record.

| | Reachable from the internet | Home network only |
|---|---|---|
| **DNS records** | Your public address | The host's private address |
| **Router** | Forward 80 and 443 to the host | Nothing to forward |
| **Certificates** | Yes | Yes, with the same Cloudflare token |

> **Forward ports only after [setup is finished](install.md#7-open-it-up).** Until then, anyone who can reach port 80 can complete the setup wizard.

Port 4000 is bound to `127.0.0.1` on the host. It is the way in when Traefik or the certificate is not working.
