# Homelab-in-a-Box

One container that stands up the rest of your homelab.

Give it the Docker socket and a domain. It provisions its own Postgres, brings up Traefik with a wildcard certificate, and hands you a web UI for deploying apps, routing hostnames at them, backing them up, and watching everything else already running on the host.

No agent to install, no compose files to hand-write, no YAML to keep in sync.

![The dashboard: host CPU, memory and disk, five running apps, and two spaces](docs/images/dashboard.png)

## What you need

- A Linux amd64 host with Docker and the Compose plugin, and ports 80 and 443 free
- A domain whose DNS is on Cloudflare, and an API token that can edit it
- Nothing for sign-in: HIAB can install Authentik. It also links an Authentik or aut.hair you run, and takes any other OpenID Connect provider

[Requirements](docs/requirements.md) has the details, and what works without a public address.

## Quick start

```bash
git clone https://github.com/austinkregel/homelab-in-a-box
cd homelab-in-a-box
cp .env.example .env      # fill in the domain and the Cloudflare token
docker volume create homelab-iab-secrets
docker compose -f docker-compose.prod.yml up -d
```

Then follow [Install](docs/install.md) from step 4. Keep the ports closed to the internet until setup is finished.

## Documentation

| | |
|---|---|
| [Requirements](docs/requirements.md) | Software, domain, Cloudflare token, sign-in provider, ports |
| [Install](docs/install.md) | From an empty host to your first sign-in, with screenshots |
| [Sign-in](docs/sign-in.md) | Installing Authentik, linking a provider, apps on SSO |
| [Networking](docs/networking.md) | DNS, certificates, and how apps become reachable |
| [Using it](docs/using.md) | Spaces, deploying, importing, backups, users, the API |
| [Configuration](docs/configuration.md) | Every settings page and environment variable |
| [Operations](docs/operations.md) | Upgrades, lockouts, HIAB's own backup, Swarm, starting over |
| [Stacks](docs/stacks.md) | Observability, Pluteus and compute-agent-server |
| [Mail](docs/mail.md) | Stalwart: mail, calendars and contacts inside your network |
| [Development](docs/development.md) | Running from source and the tests |

## Built with

Elixir · Phoenix 1.8 · LiveView · Ecto · Oban · TimescaleDB · Bandit · Tailwind CSS v4 · Req · Traefik · the Docker Engine API

## License

MIT
