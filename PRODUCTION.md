# Production Deployment

This guide covers running homelab-in-a-box in production. It assumes a single
Docker host to start, with a path to Docker Swarm later.

## How it provisions itself

When `DATABASE_URL` is unset (the default for the release image), the app uses the
mounted Docker socket to create and manage its **own** Postgres. Set `DATABASE_URL`
and `OBAN_DATABASE_URL` to use databases you manage instead; nothing else decides
it. The old `BOOTSTRAP` variable is gone, and an install that still sets it refuses
to boot.

| Resource        | Name                       | Notes                                        |
| --------------- | -------------------------- | -------------------------------------------- |
| DB container    | `homelab-iab-postgres`     | `postgres:17-alpine`, user `homelab`         |
| DB data volume  | `homelab-iab-postgres-data`| Survives restarts                            |
| Secrets volume  | `homelab-iab-secrets`      | Holds the pg password + `secret_key_base`    |
| Network         | `homelab-iab-internal`         | Shared with app containers it manages         |

These are namespaced `homelab-iab-*` specifically so they never collide with a
shared `homelab-postgres` that may already exist on the host (e.g. your main
compose stack's database). Migrations run on every boot; a migration that fails
stops the boot with the failure in `docker logs homelab`.

## 1. Secrets and config

Copy the example file and fill it in (it is gitignored):

```bash
cp .env.example .env
```

Required:

- `HOMELAB_OIDC_CLIENT_SECRET` — **rotate this in your IdP.** The previous value
  was committed to git history and must be considered compromised.
- `HOMELAB_BASE_DOMAIN` / `PHX_HOST` — the public hostname (e.g.
  `homelab.example.com`). This is what fixes generated URLs/redirects;
  without it the app refuses to boot in prod (no more silent `localhost:4000`).
  `HOMELAB_BASE_DOMAIN` is the base domain only until one is saved in
  Settings › General (the setup wizard saves one); a saved base domain wins,
  except that while setup is unfinished, `HOMELAB_SEED_SETUP=true` writes this
  variable over it on every boot.
  It must be a hostname with at least two labels: a set value that is not one
  (empty, `lab`, `https://`) stops the boot with an error naming it. With
  neither this variable nor a saved base domain, the app does not start, and
  its log says how to set `HOMELAB_BASE_DOMAIN`.

Optional but recommended:

- `SECRET_KEY_BASE` — if unset, a stable value is generated once and persisted
  to the `homelab-iab-secrets` volume. **Do not let it change**: it also
  encrypts every credential stored in the database, so rotating it makes
  existing encrypted settings unreadable. Set it explicitly only if you intend
  to manage it as a Docker/Swarm secret.
- `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT`,
  `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT` — where the app sends its own traces,
  metrics and logs. See [Observability](#5-observability).

## 2. Deploy (single node)

Either path builds `homelab-in-a-box:latest` and runs it detached with a
restart policy, resource limits, healthcheck, and the durable secrets volume.

**Quick / from-scratch (rebuilds, wipes the iab volumes):**

```bash
./build_from_scratch.sh prod
docker logs -f homelab
```

**Compose (recommended for ongoing operation; preserves data across restarts):**

```bash
docker compose -f docker-compose.prod.yml up -d
docker compose -f docker-compose.prod.yml logs -f
```

> `build_from_scratch.sh` is destructive by design — it tears down and removes
> the `homelab-iab-*` containers/volumes each run. Use it for the initial build
> or a clean reset; use the compose file for restarts and upgrades.

## 3. Reverse proxy (nginx-proxy-manager)

The app listens on port 4000. In NPM add a Proxy Host:

- Domain: your `PHX_HOST`
- Scheme: `http`, Forward host/port: the app at `4000` (host IP if you publish
  the port, or the container name if NPM shares a network with it)
- Enable SSL (Let's Encrypt) and "Websockets Support" (required for LiveView)

TLS terminates at NPM; the app is told its public URL is `https://$PHX_HOST:443`
via `PHX_SCHEME`/`PHX_PORT`, so generated links and the OIDC redirect URI are
correct.

## 4. OIDC

After setting `PHX_HOST`, register this redirect URI in your identity provider:

```
https://<PHX_HOST>/auth/oidc/callback
```

(Previously it would have been `http://localhost:4000/auth/oidc/callback`.)
A mismatch here is the most common post-deploy login failure.

## 5. Observability

- **Health:** `GET /api/v1/health` returns 200 when the DB is reachable, 503
  otherwise. The container `HEALTHCHECK` uses it.
- **Logs:** structured JSON on stdout in prod (`docker logs homelab`).
- **The observability stack:** HIAB can install one, under **Catalog → Curated →
  Observability**: VictoriaMetrics, VictoriaLogs, VictoriaTraces, vmagent,
  vmalert, vmauth, vlagent, cAdvisor, Alertmanager and Grafana, in one space.
  - HIAB sends its own traces, metrics and logs to it from its next start.
    **Settings → Observability** has the button that restarts it, what is
    arriving, and the switch to stop using the stack.
  - cAdvisor measures every container. vlagent reads the log of every container
    that logs to `json-file`, including ones HIAB did not create. An app's lines
    carry its space and name from its next deploy.
  - cAdvisor is given the Docker socket, Docker's data folder, `/sys` and `/proc`;
    vlagent is given the folder of container logs. All are mounted read-only.
  - The alert rules in `priv/vmalert/` are installed in vmalert while HIAB sends
    to the stack. Alertmanager shows the alerts and sends them nowhere.
  - Grafana has the three stores as data sources. Sign in as `admin` with the
    `GF_SECURITY_ADMIN_PASSWORD` in its environment.
  - HIAB writes the stack's configuration again each time it starts, so edits to
    it are lost.
- **A stack made of apps you already run:** **Settings → Observability → link the
  apps you already run** takes one space, and asks what happens to each app in it
  that plays a part in the stack. HIAB adds the parts that are missing.
  - *Keep* leaves the app, its data and its settings. HIAB sends to a kept
    VictoriaMetrics, VictoriaLogs, VictoriaTraces or Alertmanager as it is. A kept
    Grafana is deployed again once, with HIAB's data sources beside its own and
    the VictoriaMetrics and VictoriaLogs plugins; its data has to be on a volume
    or in a database elsewhere. HIAB's own vmagent, vmalert, vmauth, vlagent and
    cAdvisor run beside the ones that are kept.
  - *Replace* deploys HIAB's app, and deletes the old one with the volumes only it
    uses once the new one is running. A release that fails before then deletes nothing. The
    new app starts empty, and answers at the old one's name in the space. Files in
    a host folder stay, also when a volume points at the folder. The dialog lists
    every app and volume, with its size and last backup, before anything happens;
    HIAB has no way to restore the backups of an app that was deleted.
  - Grafana has to be 11.6.11, 12.0.10, 12.1.7, 12.2.5 or newer to be kept, and
    VictoriaLogs 1.54.0 or newer to be kept beside a Grafana. HIAB asks every kept
    app before it changes anything, and names the ones it cannot use.
  - **Change stack** on the same page opens the same choices for the stack that is
    there.
- **Traces, metrics and logs to a stack of your own, over OpenTelemetry
  (OTLP/HTTP):** set the endpoints below. When any of them is set, HIAB sends only
  where they say, and not to the stack it installed. Each signal is sent only when
  it has an endpoint; with no endpoint and no stack, nothing is exported and the
  OpenTelemetry SDK is not started. For the VictoriaMetrics stack:

  ```bash
  OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=http://victoria-traces:10428/insert/opentelemetry/v1/traces
  OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=http://victoria-metrics:8428/opentelemetry/v1/metrics
  OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=http://victoria-logs:9428/insert/opentelemetry/v1/logs
  ```

  The app must reach those hosts: attach it to the stack's network (see the
  commented "stack-internal" block in `docker-compose.prod.yml`). A changed
  endpoint takes effect on restart.

  - *Traces:* HTTP requests, LiveView events, Oban jobs, one span per release
    step, and the Ecto queries and Docker API calls made inside those. A query
    or Docker call outside any of them (the background polling loops) starts no
    trace.
  - *Metrics:* sent every 15 s with cumulative temporality. With
    VictoriaMetrics' default flags the names keep their dots:
    `homelab.release.finished{status}`, `homelab.backup.finished{status}`,
    `homelab.deployments{status}`, `phoenix.endpoint.stop.duration_bucket`,
    `phoenix.router_dispatch.stop.duration_bucket{route}`,
    `homelab.repo.query.total_time_bucket`, `vm.memory.total`,
    `vm.total_run_queue_lengths.total`. Every series carries
    `service.name="homelab-in-a-box"`.
  - *Logs:* warning and above. Stdout logging is unchanged. Metadata is sent as
    readable strings (`mfa` as `Module.fun/arity`, file names as text).
  - *Export failures:* when a signal's export starts failing, the app logs one
    error naming the signal and URL, and one warning when it succeeds again.
- **Alerts:** `priv/vmalert/` has vmalert rules for these signals:
  failed releases and backups, deployments left failed, the app going silent,
  and error logs. The stack HIAB installs has them already; for your own, see its
  README.

## 5b. Pluteus

**Catalog → Curated → Pluteus** installs the media library Pluteus as four apps in one
space: Pluteus, its audio analysis, and two Postgres databases. Only Pluteus has an
address, and none of them publishes a port.

- **At your identity provider,** make a client for Pluteus first. The dialog shows the
  two addresses the client has to allow: `https://<address>/auth/callback` after signing in
  and `https://<address>/auth/signed-out` after signing out. The issuer has to be reachable
  from the container, where a name that resolves to `127.0.0.1` is the container itself.
- **Media folders** are folders of the Docker host. They are mounted read-only and never
  backed up. User 1000 has to be able to read them, and Pluteus reads a folder only while
  it holds a file at `.pluteus/mount-check`:

  ```bash
  mkdir -p /srv/music/.pluteus && touch /srv/music/.pluteus/mount-check
  ```

- **The first administrator** is whoever signs in and enters the one-time secret at
  `/onboarding`. It is in Pluteus's log, on the line that starts `No Administrator exists`.
- **Backups** hold the catalogue database, Pluteus's storage and its inbox. The work
  database and the downloaded reference data are left out. Pluteus stops while its database
  is backed up and starts again by itself.
- **An install that fails** removes its apps, the volumes it created and the space it made.
  The reason is in the notification and on the Activity page.
- **Removing Pluteus** leaves its volumes. Its databases keep a password HIAB no longer has,
  so a new install in the same space is refused until you delete them in **Storage**.

The client secret, the database passwords and Pluteus's keys are stored encrypted, and
the Environment tab does not show them. To replace the client secret, take the number of
the app **Pluteus** from its address, `/deployments/<number>`, and then redeploy it:

```bash
docker exec homelab bin/homelab rpc '{:ok, _} = Homelab.Deployments.Releases.put_secret(<number>, "OIDC_CLIENT_SECRET", "<new secret>")'
```

The new secret stays in your shell's history. Do not replace a database password this way:
Postgres keeps the one it was first started with.

## 5c. compute-agent-server

**Catalog → Curated → compute-agent-server** installs the dashboard that watches and
controls the machines running compute-agent. It is one app with an address and no published
port, and all its settings are environment variables.

- **At your identity provider,** make a client for it first, and allow the redirect address
  the dialog shows: `https://<address>/auth/callback`. The issuer has to be reachable from
  the container, where a name that resolves to `127.0.0.1` is the container itself.
- **Administrators** are the people who have the permission you enter at that client. They
  can open a shell on every machine. The server asks for the permissions at
  `<issuer>/api/client-permissions`, which is where aut.hair has them, and people who may not
  use the client cannot sign in. With another provider, set `OIDC_ADMIN_GROUP` to a group in
  its `groups` claim in the Environment tab.
- **Machines** connect to `wss://<address>` with the token in `AUTH_TOKEN`, which the
  Environment tab shows. Enter the token of an earlier server in the dialog to keep its
  machines connected without changing them.
- **Backups** hold everything the server writes: its database and the key to it, the audit
  log, the command allowlist, the device reports and its own log.
- **An install that fails** removes the app, the volumes it created and the space it made.
- **Removing it** leaves its volumes, and a new install in the same space is refused until
  you delete them in **Storage**.

The client secret is stored encrypted, and the Environment tab does not show it. Replace it
as [Pluteus's](#5b-pluteus), with the number of the app **compute-agent-server**. Everyone
has to sign in again after that. The agents' token is not encrypted.

## 6. Backups

Apps are backed up by HIAB, under **Settings → Backups** and the **Backups** page;
the readme's [Backups](readme.md#backups) section says what is in one. HIAB's own
database and secrets are not, and are yours to back up.

The database lives in the `homelab-iab-postgres-data` volume. Back it up with a
logical dump:

```bash
docker exec homelab-iab-postgres pg_dump -U homelab homelab_prod | gzip > homelab-$(date +%F).sql.gz
```

Also preserve `homelab-iab-secrets` (or your explicit `SECRET_KEY_BASE`):
without the same `secret_key_base`, encrypted settings in a restored DB cannot
be decrypted.

## 7. Upgrades

```bash
docker compose -f docker-compose.prod.yml pull
docker compose -f docker-compose.prod.yml up -d
```

Migrations run on every boot. The data and secrets volumes persist.

> **`docker compose down -v` used to destroy your encryption key and keep your
> database.** Only `homelab-iab-secrets` was declared in the compose file; the
> Postgres volume is created through the Docker API by the app itself and was
> invisible to compose. So `down -v` removed the key and left every encrypted row
> — generated database passwords, adopted credentials, OIDC and registry secrets —
> as ciphertext that can never be decrypted again. The volume is now `external:`
> so compose cannot remove it. To genuinely start over, use
> `build_from_scratch.sh`, which removes the key and the data together.

> **`:latest` was never published.** The release workflow gated the `latest` tag on
> a GitHub event that this workflow does not receive, so it was never applied —
> while `docker-compose.prod.yml` defaults to `${HOMELAB_IMAGE_TAG:-latest}`. If
> your install has not moved in a while, that is why. Pin a known version with
> `HOMELAB_IMAGE_TAG=v1.2.3` if you want to be explicit.

## 7b. Known damage from earlier versions

Several bugs wrote incorrect data before they were fixed. The fixes stop the
bleeding; they deliberately do **not** rewrite your existing rows, because in most
of these cases the platform cannot tell damage from a deliberate choice. Check the
ones that apply to you.

**DNS records may have had their type and scope reset.** The edit modal's Type,
Scope and Zone selects rendered with nothing pre-selected, so the browser submitted
the first option. Opening any record to change its TTL turned it into an `A` record
with scope `public` — and the change was then pushed to the provider, overwriting
its copy. Find suspects with:

```sql
SELECT id, name, type, scope FROM dns_records
 WHERE managed = false AND type = 'A' AND scope = 'public'
   AND updated_at > inserted_at;
```

Records where `provider_record_id` is NULL are still correct at the provider —
compare against your zone there. Records where it is set had both copies
overwritten and must be re-entered by hand.

**Shared app templates may have lost volume and port detail.** Deploying from the
Catalog page wrote the operator's edited ports, volumes and exposure back onto the
`app_templates` row that every space shares, and its parsers dropped volume
`type`/`source` and port `protocol` on the way. A template that nominated a host
folder became a managed (empty) volume, and a UDP port became TCP. Find suspects:

```sql
SELECT id, slug FROM app_templates
 WHERE volumes::text LIKE '%container_path%' AND volumes::text NOT LIKE '%"type"%';
```

Deployments with a non-nil `volumes_override` still hold the true values and are
running correctly; the degradation only bites on the next converge of a deployment
that inherits from the template.

**Adopted containers are mounted read-write and on all interfaces.** Adoption
captured a mount's read-only flag and a port's bound interface and then discarded
both, so a `:ro` mount became writable and a `127.0.0.1:` port was republished on
`0.0.0.0`. Existing adopted deployments keep that behaviour until you set it on the
deployment's Volumes and Settings tabs, which can now express both. The original
values are only recoverable while the *original* container still exists.

**Backups made before v0.1.0-rc.3 do not hold your app's data.** They archived a
folder named after the app under the managed root, seen from inside HIAB's own
container, and never the app's volumes or folders. Most failed with "There is
nothing at … to back up". One that says `completed` holds whatever was in that
folder, and cannot be restored from the app. The app shows as Unprotected or Never
succeeded until it has a new one, so make a new backup of every app after upgrading.

**A config save used to strip a container's credentials.** Saving anything on a
deployment's page recreated its container without the generated or adopted secrets.
The secret rows themselves were never touched, so the fix is self-healing: the next
deploy restores them. If a datastore is refusing your app's login, redeploy it.

## 8. Path to Swarm

When you convert the node to a manager and join others:

- Render the stack with env baked in, since `docker stack deploy` ignores
  `env_file:`:

  ```bash
  docker compose -f docker-compose.prod.yml config | docker stack deploy -c - homelab
  ```

  Or migrate secrets to `docker secret` and reference them.
- Caveats to plan for:
  - The `homelab-iab-*` volumes are **node-local**. Pin the app (and its
    self-provisioned Postgres) to one node, or move to networked storage.
  - Your existing `socket-proxy` is configured with `SWARM=0`; swarm-level
    management through it is blocked. The app's container provisioning uses the
    plain container API, which the proxy does allow.
  - The orchestrator recorded at first boot does not change when the node
    becomes a manager. Switch it to Docker Swarm in Settings › Infrastructure.
    `HOMELAB_ORCHESTRATOR` is written only while setup is unfinished, and a first
    boot with it unset already records Docker Swarm on a manager. The one
    exception: a recorded orchestrator that names no driver stops the boot, and a
    set `HOMELAB_ORCHESTRATOR` that names one (`docker_engine`, `docker_swarm`)
    replaces it at the next boot, whether or not setup is finished.

## Verification checklist

- [ ] `.env` has a rotated `HOMELAB_OIDC_CLIENT_SECRET` and `PHX_HOST`
- [ ] `docker logs homelab` shows the server booting, and "Bootstrap: infrastructure ready" before it when `DATABASE_URL` is unset
- [ ] `curl -fsS http://<host>:4000/api/v1/health` returns 200
- [ ] OIDC login round-trips (redirect URI registered)
- [ ] App URL has no `localhost:4000` anywhere
- [ ] Restarting the container keeps you logged in (stable `secret_key_base`)
- [ ] If the observability stack is installed or OTLP endpoints are set: `docker logs homelab` shows `OpenTelemetry export:` with each signal's URL, and no `export to … is failing` error
