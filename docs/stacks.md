# Stacks

A stack is a set of apps that HIAB installs and connects in one go. Find them under **Catalog → Curated**.

- [Observability](#observability): metrics, logs, traces and alerts
- [Pluteus](#pluteus): a media library
- [compute-agent-server](#compute-agent-server): a dashboard for machines that run compute-agent

If an install fails, HIAB removes the apps, the volumes it made and the space it made. The reason is in the notification and on the Activity page.

## Observability

Installs VictoriaMetrics, VictoriaLogs, VictoriaTraces, vmagent, vmalert, vmauth, vlagent, cAdvisor, Alertmanager and Grafana in one space.

- **HIAB sends its own metrics, logs and traces** to the stack from its next start. **Settings → Observability** has a button to restart it, shows what is arriving, and can turn the stack off.
- **Every container is measured** by cAdvisor. vlagent reads the logs of every container that logs to `json-file`, also ones HIAB did not make. An app's log lines carry its name and space from its next deploy.
- **Sign in to Grafana** as `admin`, with the `GF_SECURITY_ADMIN_PASSWORD` from its Environment tab. The three stores are set up as data sources.
- **Alerts** show in Alertmanager, and are sent nowhere else. The rules are in [priv/vmalert](../priv/vmalert/README.md).
- **Do not edit the stack's configuration.** HIAB writes it again every time it starts.

cAdvisor gets the Docker socket, Docker's data folder, `/sys` and `/proc`. vlagent gets the folder with container logs. All of them are read-only.

### Using apps you already run

**Settings → Observability → link the apps you already run** builds the stack from the apps in one space. HIAB asks about each app, and adds what is missing. **Change stack** on the same page asks again later.

**Keep** leaves the app, its data and its settings.

- HIAB sends to a kept VictoriaMetrics, VictoriaLogs, VictoriaTraces or Alertmanager as it is.
- A kept Grafana is deployed again once, to add HIAB's data sources and the VictoriaMetrics and VictoriaLogs plugins. Its data has to be on a volume, or in a database elsewhere. It has to be version 11.6.11, 12.0.10, 12.1.7, 12.2.5 or newer.
- A VictoriaLogs kept beside a Grafana has to be version 1.54.0 or newer.
- HIAB's own vmagent, vmalert, vmauth, vlagent and cAdvisor run beside the ones you keep.

**Replace** deploys HIAB's app, which starts empty and answers at the old one's name in the space.

> Once the new app runs, HIAB **deletes the old one and the volumes only it uses**, and it cannot restore the backups of a deleted app. Files in a host folder stay. The dialog lists every app and volume, with its size and last backup, before anything happens.

If the release fails before the new app runs, nothing is deleted. HIAB checks every kept app before it changes anything, and names the ones it cannot use.

### Sending to a stack of your own

HIAB can send over OpenTelemetry (OTLP/HTTP) to anything that accepts it. For VictoriaMetrics, set in `.env`:

```bash
OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=http://victoria-traces:10428/insert/opentelemetry/v1/traces
OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=http://victoria-metrics:8428/opentelemetry/v1/metrics
OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=http://victoria-logs:9428/insert/opentelemetry/v1/logs
```

Each signal is sent only when it has an address. When any is set, HIAB sends nothing to the stack it installed. HIAB's container has to reach those names: add their network to it in `docker-compose.prod.yml`, where a commented example shows how.

After a restart, `docker logs homelab` shows `OpenTelemetry export:` with each address.

| Signal | What is sent |
|---|---|
| Traces | HTTP requests, LiveView events, background jobs and release steps, with the database queries and Docker calls inside them. Background polling has none. |
| Metrics | Every 15 seconds, cumulative. |
| Logs | Warnings and errors. `docker logs` still has everything. |

With VictoriaMetrics' default settings the metric names keep their dots. The main ones are `homelab.release.finished{status}`, `homelab.backup.finished{status}`, `homelab.deployments{status}`, `phoenix.endpoint.stop.duration_bucket`, `phoenix.router_dispatch.stop.duration_bucket{route}`, `homelab.repo.query.total_time_bucket`, `vm.memory.total` and `vm.total_run_queue_lengths.total`. All carry `service.name="homelab-in-a-box"`.

When sending starts to fail, HIAB logs one error with the signal and address, and one warning when it works again.

Alert rules for your own vmalert are in [priv/vmalert](../priv/vmalert/README.md).

## Pluteus

Installs Pluteus, its audio analysis and two Postgres databases in one space. Only Pluteus has an address, and none of them opens a port on the host.

**Before you start,** make a client for it at your sign-in provider. The dialog shows the two addresses to allow:

- `https://<address>/auth/callback` after signing in
- `https://<address>/auth/signed-out` after signing out

The container has to be able to reach the issuer. A name that resolves to `127.0.0.1` there is the container itself.

**Media folders** are folders on the host. They are mounted read-only and never backed up. User 1000 has to be able to read them, and Pluteus reads a folder only while this file is in it:

```bash
mkdir -p /srv/music/.pluteus && touch /srv/music/.pluteus/mount-check
```

**The first administrator** is whoever signs in and enters the one-time secret at `/onboarding`. It is in Pluteus's log, on the line that starts with `No Administrator exists`.

**Backups** hold the catalogue database, Pluteus's storage and its inbox. The work database and downloaded reference data are left out. Pluteus stops while its database is backed up, and starts again by itself.

**Removing it** leaves its volumes. Its databases keep a password that HIAB no longer has, so a new install in the same space is refused until you delete them in **Storage**.

### Replacing the client secret

The client secret, the database passwords and Pluteus's keys are stored encrypted, and the Environment tab does not show them. To replace the client secret, take the number of the app **Pluteus** from its address, `/deployments/<number>`:

```bash
docker exec homelab bin/homelab rpc '{:ok, _} = Homelab.Deployments.Releases.put_secret(<number>, "OIDC_CLIENT_SECRET", "<new secret>")'
```

Then deploy the app again. The new secret stays in your shell's history.

Do not replace a database password this way. Postgres keeps the one it first started with.

## compute-agent-server

Installs the dashboard that watches and controls the machines running compute-agent. It is one app with an address, and opens no port on the host. All its settings are environment variables.

**Before you start,** make a client for it at your sign-in provider, and allow `https://<address>/auth/callback`. The container has to be able to reach the issuer.

**Administrators can open a shell on every machine.** They are the people with the permission you enter, at that client. The server asks for permissions at `<issuer>/api/client-permissions`, which aut.hair provides, and people who may not use the client cannot sign in. With another provider, set `OIDC_ADMIN_GROUP` in the Environment tab to a group from its `groups` claim.

**Machines** connect to `wss://<address>` with the `AUTH_TOKEN` from the Environment tab. To keep the machines of an earlier server, enter its token in the dialog. This token is not encrypted.

**Backups** hold everything the server writes: its database and the key to it, the audit log, the command allowlist, device reports and its own log.

**Removing it** leaves its volumes. A new install in the same space is refused until you delete them in **Storage**.

**The client secret** is stored encrypted. Replace it [as for Pluteus](#replacing-the-client-secret), with the number of the app **compute-agent-server**. Everyone has to sign in again after that.
