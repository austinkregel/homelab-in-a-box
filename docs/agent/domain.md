# Domain playbook — homelab-in-a-box

## Architecture

- **Runtime**: Elixir/OTP supervisors, GenServers, Phoenix PubSub
- **Web**: Phoenix LiveView (`HomelabWeb.*`), Bandit
- **Data**: PostgreSQL + Ecto (migrations run on every boot)
- **Orchestration**: Docker Engine (primary); Docker Swarm behaviour exists
- **Gateway**: Traefik (not Nginx Proxy Manager — that is the separate homelab repo)
- **HTTP client**: Req only — never HTTPoison/Tesla/httpc

## Key modules

| Area | Path |
|------|------|
| Bootstrap / self-provision | `lib/homelab/bootstrap.ex` |
| Docker client | `lib/homelab/docker/` |
| Deployments | `lib/homelab/deployments/` |
| Catalog enrichers | `lib/homelab/catalog/enrichers/` |
| Orchestrators | `lib/homelab/orchestrators/` |
| DNS / registrars | `lib/homelab/networking.ex`, `lib/homelab/networking/`, `lib/homelab/dns_providers/`, `lib/homelab/registrars/` |
| Backups | `lib/homelab/backups.ex`, `lib/homelab/backups/`, `lib/homelab/services/backup_scheduler.ex` |
| HIAB's own backup | `lib/homelab/backups/instance.ex`, `lib/homelab/backups/instance/`, `lib/homelab/release/restore.ex` |
| Storage (ZFS) | `lib/homelab/storage/` |
| Settings | `lib/homelab/settings.ex` |
| Encryption, its key check and re-keying | `lib/homelab/crypto.ex`, `lib/homelab/crypto/` |
| A deployment's environment | `lib/homelab/deployments/environment.ex` |
| Secrets facade | `lib/homelab/storage/secrets.ex` |

## Behaviour injection

Production uses real implementations; tests swap via `config/test.exs` and Mox (`test/support/mocks.ex`). When adding integrations, define a behaviour and fake driver first.

## Docker events

Prefer PubSub / event listeners over polling Docker state in loops.

## Tenants and deployments

- Multi-tenant **spaces** with isolated deployments
- Deploy wizard: `HomelabWeb.DeployWizardLive`
- Spec building: `Homelab.Deployments.SpecBuilder`

## ZFS host agent

The BEAM container talks to ZFS only via `HOMELAB_ZFS_AGENT_SOCKET` on the host — never bundle zfsutils in the image. See `build_from_scratch.sh` for mount wiring.

## Local dev

```bash
docker compose up -d postgres oban-postgres    # Postgres on 5433, Oban on 5434
mix setup && mix phx.server
```

Whole app in Docker: `HOMELAB_BASE_DOMAIN=... docker compose up --build` (the `app` service, from `Dockerfile.dev`; `HOMELAB_DEV_LISTEN_ALL=true` makes it listen on 0.0.0.0). `./build_from_scratch.sh dev` runs it. Only production creates its own Postgres.

Full prod rebuild: `./build_from_scratch.sh prod` (requires `.env` from `.env.example`).
