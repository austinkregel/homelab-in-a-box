# vmalert rules for HIAB

Alerts on HIAB itself, for vmalert with VictoriaMetrics and VictoriaLogs. The
observability stack HIAB installs from its catalog has them already. The rest of this
page is for a vmalert of your own.

They read the metrics and logs HIAB exports once its OTLP endpoints are set (see
[Observability](../../docs/stacks.md#sending-to-a-stack-of-your-own)). They select on
`service.name="homelab-in-a-box"`, so change that if you set `OTEL_SERVICE_NAME`.

| File | Evaluated against | Alerts |
|---|---|---|
| `hiab.rules.yml` | VictoriaMetrics | `HIABDown`, `HIABReleaseFailed`, `HIABRollbackFailed`, `HIABDeploymentsFailed`, `HIABBackupFailed` |
| `hiab-logs.rules.yml` | VictoriaLogs (`type: vlogs`) | `HIABErrorLogs` |

`HIABDown` fires whenever HIAB's metrics stop arriving, so leave `hiab.rules.yml` out
if you do not export metrics.

## One vmalert for both files

vmalert reads from one `-datasource.url`. Point it at a vmauth that sends log queries
to VictoriaLogs and everything else to VictoriaMetrics:

```yaml
# vmauth -auth.config
unauthorized_user:
  url_map:
    - src_paths: ["/select/logsql/.*"]
      url_prefix: "http://victoria-logs:9428"
  url_prefix: "http://victoria-metrics:8428"
```

```bash
vmalert -rule='/rules/*.rules.yml' -datasource.url=http://vmauth:8427 \
  -notifier.url=http://alertmanager:9093
```

With two vmalerts instead, give each one its own file and data source.

Check the files after changing them:

```bash
docker run --rm -v "$PWD/priv/vmalert:/rules:ro" \
  victoriametrics/vmalert:v1.151.0 '-rule=/rules/*.rules.yml' -dryRun
```
