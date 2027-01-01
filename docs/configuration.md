# Configuration

- [Settings](#settings)
- [Settings without a page](#settings-without-a-page)
- [Environment variables](#environment-variables)
- [Your own databases](#your-own-databases)

## Settings

`/settings`, for administrators only.

| Page | What is there |
|---|---|
| **General** | Instance name, base domain, other wildcard certificates, HTTPS, exporting the settings, running the setup wizard again |
| **Authentication** | The [sign-in provider](sign-in.md). For a provider of your own: issuer, client ID and secret, forward-auth address |
| **Infrastructure** | Docker connection, [range for the networks of apps and spaces](networking.md#network-addresses), orchestrator, adoption and managed roots, orphan sweep, facts about the Docker host |
| **DNS & Domains** | Registrar, public and internal DNS, record address, ACME email, the token used for certificates |
| **Mail** | The [mail server](mail.md): its state, what to enter in an app, passwords, DNS records |
| **Registry** | Your own registry and the Docker Hub cache |
| **Registries** | Credentials for Docker Hub, GHCR and ECR |
| **Catalog** | Which catalog sources are on |
| **Backups** | HIAB's own backup, destination, how many are kept, recovery key |
| **Import** | Taking over containers you already run |
| **Observability** | Where HIAB's own metrics, logs and traces go |
| **Users** | Roles |

Passwords and tokens are stored encrypted, and so are the environment variables of your apps. The export leaves the passwords and tokens out, and holds nothing about apps.

**Run the setup wizard again** closes every other page until the wizard is finished. Only an administrator can use the wizard then: somebody who signed in before, or came in with [break-glass](operations.md#locked-out). Your apps keep running.

## Settings without a page

| Setting | Default | |
|---|---|---|
| `oidc_allowed_emails` | Empty | Who may sign in: addresses, or a domain written `@example.com`, separated by commas or new lines |
| `oidc_auto_provision` | Off | `true` lets in everyone the provider signs in |
| `oidc_machine_scope` | `homelab` | The scope a machine token needs |

Set, read or remove one on the host:

```bash
docker exec homelab bin/homelab rpc 'Homelab.Settings.set("oidc_allowed_emails", "@example.com")'
docker exec homelab bin/homelab rpc 'IO.inspect(Homelab.Settings.get("oidc_allowed_emails"))'
docker exec homelab bin/homelab rpc 'Homelab.Settings.delete("oidc_allowed_emails")'
```

## Environment variables

Set these in `.env`, then run `docker compose -f docker-compose.prod.yml up -d`.

### Required

| Variable | |
|---|---|
| `HOMELAB_BASE_DOMAIN` | The base domain, with at least two labels. Once setup is finished, the one in **Settings → General** counts. Without either, HIAB does not start. |
| `PHX_HOST` | The hostname of the UI. Use the same name as the base domain. Links and the sign-in redirect are built from it. |

### First start

While setup is unfinished, HIAB writes each of these into its settings **every time it starts**, over what the wizard saved. The same goes for the base domain above. A variable that is unset or blank is not written. The three for OIDC are not read any more once HIAB signs in at a provider it installed or linked.

| Variable | Default | |
|---|---|---|
| `HOMELAB_SEED_SETUP` | `true` in the compose file | Turns this on. Setup is finished without the wizard once the issuer, client ID and client secret are all set. If one is missing, the log says so and setup stays open. |
| `HOMELAB_INSTANCE_NAME` | None | |
| `HOMELAB_OIDC_ISSUER` | None | |
| `HOMELAB_OIDC_CLIENT_ID` | None | |
| `HOMELAB_OIDC_CLIENT_SECRET` | None | |
| `HOMELAB_ORCHESTRATOR` | What the host runs | `docker_engine` or `docker_swarm`; anything else stops the start. It also replaces a stored value that names neither, after setup too. |
| `HOMELAB_GATEWAY` | `traefik` | |
| `HOMELAB_NETWORK_RANGE` | `172.16.0.0/16` | The [range for the networks of apps and spaces](networking.md#network-addresses). After setup too, it counts for as long as no range is saved in Settings. HIAB checks it against the host and then saves it there. While it cannot be used, HIAB makes no network for an app or a space and moves no app. Not used on Docker Swarm. |

### Certificates

| Variable | |
|---|---|
| `TRAEFIK_DNS_API_TOKEN` | Cloudflare token. It wins over [the ones in Settings](networking.md#certificates). |
| `TRAEFIK_DNS_RESOLVERS` | DNS servers that Traefik asks whether the challenge record is there. `1.1.1.1:53` by default. If certificates stall on a zone with DNSSEC, use the zone's own Cloudflare nameservers. |
| `TRAEFIK_DNS_DISABLE_PROPAGATION_CHECK` | `true` skips that question. Useful when a Pi-hole or `systemd-resolved` on the host gives old answers. Let's Encrypt still checks for itself. |
| `TRAEFIK_DNS_DELAY_BEFORE_CHECK` | How long to wait instead. `30s` by default when the check is off. |

The ACME email has no variable. Set it in **Settings → DNS & Domains → TLS certificates**.

### Running

| Variable | Default | |
|---|---|---|
| `HOMELAB_IMAGE_TAG` | `latest` | The release to run, without the `v`. `latest` is the newest full release, never a pre-release. |
| `HOMELAB_MEMORY_LIMIT` | `1g` | |
| `HOMELAB_CPU_LIMIT` | `2` | |
| `PHX_SCHEME`, `PHX_PORT` | `https`, `443` | The public address. |
| `PORT` | `4000` | The port inside the container. |
| `PHX_SERVER` | `true` | |
| `DOCKER_SOCKET` | `/var/run/docker.sock` | The path inside the container. A blank value stops the start. |
| `SECRET_KEY_BASE` | Made once and kept in the secrets volume | It encrypts every password, token and app environment variable in the database, and HIAB does not start with a different one. To change it, see [The encryption key](operations.md#the-encryption-key). Set it only to manage it as a Docker or Swarm secret. A blank value stops the start. |
| `HOMELAB_SECRETS_DIR` | `/run/secrets` | |

### Storage and importing

These matter for [importing](using.md#importing-what-you-already-run). Each folder has to be mounted into the container at the same path as on the host.

| Variable | Default | |
|---|---|---|
| `HOMELAB_ADOPTION_ROOT` | None | The host folder that holds the apps to import. |
| `HOMELAB_MANAGED_ROOT` | None | Where data goes when an import copies it. The compose file mounts `/srv/homelab/managed`. |
| `HOMELAB_BACKUP_ROOT` | The container's temporary folder | Where an import writes its safety copies. The compose file mounts `/srv/homelab/backups`. |

An adoption or managed root saved in **Settings → Infrastructure** wins over its variable.

`HOMELAB_BACKUP_ROOT` does not set where app backups go. That is **Backup root** in Settings → Backups.

### Break-glass

| Variable | Default |
|---|---|
| `HOMELAB_BREAKGLASS_TOKEN_FILE` | `breakglass_token` in the secrets folder |
| `HOMELAB_BREAKGLASS_USER` | `breakglass` |

The token itself is never a variable.

### HIAB's own metrics, logs and traces

| Variable | |
|---|---|
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`<br>`OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`<br>`OTEL_EXPORTER_OTLP_LOGS_ENDPOINT` | The full address each signal is sent to. A value that is not an `http://` or `https://` address stops the start. |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | The base address for every signal without its own. `/v1/traces`, `/v1/metrics` or `/v1/logs` is added. |
| `OTEL_SERVICE_NAME` | `homelab-in-a-box` by default. The alert rules look for this name. |

With none of these set, HIAB sends to its [observability stack](stacks.md#observability) if you installed it, and nowhere otherwise. With any of them set, it sends nothing to that stack.

## Your own databases

HIAB runs its own Postgres unless you set `DATABASE_URL`.

- With `DATABASE_URL` you also need `OBAN_DATABASE_URL`, for the job queue.
- `POOL_SIZE`, `OBAN_POOL_SIZE` and `ECTO_IPV6` are optional.
- Only one of the two, or a blank one, stops the start.

HIAB stores its metrics in a TimescaleDB table when the app database has that extension, and in an ordinary one otherwise. Migrations run on every start.

`BOOTSTRAP` is no longer used, and HIAB does not start while it is set. Remove it. If you ran with `BOOTSTRAP=false`, set `DATABASE_URL`.
