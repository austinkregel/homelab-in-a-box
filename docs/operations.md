# Operations

- [Upgrades](#upgrades)
- [Locked out](#locked-out)
- [HIAB's own backup](#hiabs-own-backup)
- [The encryption key](#the-encryption-key)
- [Health](#health)
- [Orphans](#orphans)
- [Swarm](#swarm)
- [Starting over](#starting-over)
- [Known damage from earlier versions](#known-damage-from-earlier-versions)

## Upgrades

Set `HOMELAB_IMAGE_TAG` in `.env` to the new release, without the `v`, then:

```bash
docker compose -f docker-compose.prod.yml pull
docker compose -f docker-compose.prod.yml up -d
```

[Back up HIAB](#hiabs-own-backup) first. Every start runs the database migrations. If one fails, HIAB stops and says so in `docker logs homelab`.

If you use `latest`, the same two commands move you to the newest full release. Pre-releases always have to be named.

> **If your compose file is an old copy,** check that the `homelab-iab-secrets` volume has `external: true`. Without it, `docker compose down -v` deletes the encryption key and keeps the database, and every stored password is lost.

### From 0.1.0-rc.7 or earlier

The first start encrypts the environment variables of every app. **There is no way back:** the older version cannot use the database afterwards. Before you upgrade, [back up the app database and the secrets volume](#hiabs-own-backup). To return to the older version, restore both.

- Apps keep running, and get the same environment as before the next time they are deployed.
- If a value cannot be moved, HIAB stops before it changes anything, and names the variable and the app. The usual cause is a password that was encrypted with another key. The message says how to encrypt it again, or remove it.
- The start takes longer than usual, because three tables are written again without the readable values. That needs as much free disk space as those tables take.
- The values of a compose file you imported move from its template to the apps made from it. A template that no app uses loses them, and `docker logs homelab` names their variables.
- Dumps of the database that you made before the upgrade still hold the values as readable text. Keep them as you would keep a password, or delete them. Postgres's write-ahead log holds them too, until Postgres writes over it.
- [The API](using.md#environment-variables) takes `env` in place of `env_overrides`.

## Locked out

When your sign-in provider is down, or there is no certificate yet, sign in with a one-time token instead. On the host:

```bash
docker exec homelab bin/homelab rpc 'IO.puts(Homelab.Auth.BreakGlass.arm!())'
```

Enter the token at `/auth/break-glass`. If the hostname does not work either, use a tunnel:

```bash
ssh -L 4000:127.0.0.1:4000 <host>
```

and open <http://localhost:4000/auth/break-glass>. The whole UI works there.

- Signing in deletes the token, so it works once. A wrong attempt does not use it up.
- Without a token the page does not exist, and answers 404.
- Every attempt is on the Activity page.

## HIAB's own backup

HIAB backs up your apps, not itself. Keep these three things somewhere else:

| What | Why |
|---|---|
| The app database | Every space, app and setting, with the environment variables of the apps |
| The `homelab-iab-secrets` volume, or your own `SECRET_KEY_BASE` | Without it, the passwords and environment variables in the database cannot be read |
| The recovery key, from Settings → Backups | Without it, no app backup can be read |

```bash
docker exec homelab-iab-postgres pg_dump -U homelab homelab_prod | gzip > homelab-$(date +%F).sql.gz

docker run --rm -v homelab-iab-secrets:/secrets:ro -v "$PWD":/out alpine \
  tar czf /out/homelab-secrets-$(date +%F).tar.gz -C /secrets .
```

`pg_dump` warns about circular foreign keys in three TimescaleDB tables. The dump is still written.

The second file holds the keys to everything. Store it like a password.

## The encryption key

HIAB encrypts the passwords and tokens in its database, and every environment variable of every app, with one key, `secret_key_base`. It comes from `SECRET_KEY_BASE`, or from the file of that name in the `homelab-iab-secrets` volume when the variable is unset.

Every start checks the key before it touches the database. HIAB stops, and `docker logs homelab` says why, when:

- `SECRET_KEY_BASE` is set to nothing, or the key file is empty or cannot be read
- the key is not the one the database was encrypted with

Put the right key back and start it again. There is no way to skip the check: anything saved with a wrong key would be lost once the right one is back.

**To change the key,** [back up HIAB](#hiabs-own-backup), stop it, set the new key, and move the database to it before you start HIAB again:

```bash
docker compose -f docker-compose.prod.yml stop
docker compose -f docker-compose.prod.yml run --rm homelab \
  eval 'Homelab.Crypto.Rekey.run("<old secret_key_base>")'
docker compose -f docker-compose.prod.yml up -d
```

It moves every value or none. If it names values that neither key opens, start HIAB with the old key, enter or remove those, and try again.

### If the old key is gone

Restore the secrets volume from your backup. Without one, nobody can read what the key encrypted, and the only way to start HIAB is to delete it:

1. **Save what the running apps still have.** A container keeps its environment as readable text. For each app, keep the output of `docker inspect --format '{{json .Config.Env}}' <container>`. A database password you do not keep here is lost, and its app cannot open its data.
2. Back up the app database, as above.
3. Run the `DELETE` statements that `docker logs homelab` shows, in HIAB's database:

   ```bash
   docker exec -it homelab-iab-postgres psql -U homelab homelab_prod
   ```

4. Start HIAB. Sign in [with a one-time token](#locked-out), because the client secret of your sign-in provider was one of the values.
5. Enter the passwords and tokens in **Settings**, and each app's variables on its **Environment** tab, **before you deploy that app**.

An app with a variable that cannot be read is not deployed. **Production readiness** on its page names the variable, and you can enter it again on the **Environment** tab.

**What encryption covers.** It keeps the values out of the database and its backups. A container gets its environment as readable text, so anyone who can use Docker on the host can read it with `docker inspect`.

## Health

```bash
curl -s https://homelab.example.com/api/v1/health
```

It reports the database, Docker, the Docker event listener, the backup scheduler and the certificate manager, with the version. The answer is `503` when the database cannot be reached. The other checks do not change the status code.

The line at the bottom of the sidebar runs the same checks every 10 seconds, and names what is failing.

`docker logs homelab` has the logs, as JSON.

## Orphans

An orphan is a container that HIAB made but has no record of. Choose what happens to one in **Settings → Infrastructure → Danger → Orphan sweep**:

| Mode | |
|---|---|
| `sever_only` | The default. HIAB closes its public route, tells you, and lists it. You delete it yourself. |
| `armed` | HIAB closes the route, and deletes the container after a grace period. |
| `paused` | HIAB does nothing. |

The grace period starts again when HIAB restarts, and when you turn `armed` on.

## Swarm

On a Swarm manager, HIAB runs apps as Swarm services. It decides that at its first start and does not change it by itself. If you make the host a manager later, switch in **Settings → Infrastructure**.

**The network has to be an overlay.** Swarm cannot use the bridge network that the compose file makes. In `docker-compose.prod.yml`:

```yaml
networks:
  homelab-iab-internal:
    name: homelab-iab-internal
    driver: overlay
    attachable: true
```

**Keep HIAB on one node.** The `homelab-iab-*` volumes exist only on the node where they were made.

**Running HIAB itself as a stack:** `docker stack deploy` ignores `env_file`, so render the file first:

```bash
docker compose -f docker-compose.prod.yml config | docker stack deploy -c - homelab
```

## Starting over

```bash
./build_from_scratch.sh prod
```

> **This deletes your apps' data, not only HIAB's.** It removes HIAB, its databases and its encryption key, every container HIAB manages, and every Docker volume whose name starts with `homelab-`. Only imported apps and their volumes are kept.

It then builds the image from the source you have checked out and starts it. It does not pass on `TRAEFIK_DNS_API_TOKEN`, so HIAB comes up at `127.0.0.1:4000` only until you add a token in Settings. To keep an install, use the compose file.

## Known damage from earlier versions

Some earlier versions stored wrong data. Upgrading stops that, but does not change what is already stored, because HIAB cannot tell damage from a choice you made. Check the ones that apply to you.

### DNS records changed to type A and scope public

The edit window selected nothing for type, scope and zone, so saving any change to a record made it an `A` record with scope `public`, and sent that to the DNS provider. Find the ones it may have happened to:

```sql
SELECT id, name, type, scope FROM dns_records
 WHERE managed = false AND type = 'A' AND scope = 'public'
   AND updated_at > inserted_at;
```

If `provider_record_id` is empty, the provider still has the right version. Otherwise enter the record again.

### UniFi records named after a Cloudflare zone id

For a domain that Cloudflare also holds, HIAB named the UniFi record `app.<zone id>` instead of `app.example.com`, so nothing resolved it. List them on the host:

```bash
docker exec homelab bin/homelab rpc 'IO.inspect(Homelab.Release.MalformedDnsKeys.list(), limit: :infinity)'
```

It only reads. Delete the ones it shows in UniFi. Deploying an app again creates its record under the right name.

### App templates without volume and port details

Deploying from the Catalog page saved your changes to the template that all spaces share, and lost details on the way. A host folder became an empty volume, and a UDP port became TCP. Find them:

```sql
SELECT id, slug FROM app_templates
 WHERE volumes::text LIKE '%container_path%' AND volumes::text NOT LIKE '%"type"%';
```

Apps with a `volumes_override` still have the right values. The others get the wrong ones the next time they are deployed.

### Imported containers that are writable and open on every address

Importing dropped a mount's read-only flag and the address a port was bound to. A `:ro` mount became writable, and a port on `127.0.0.1` opened on every address. Set both again on the app's **Volumes** and **Settings** tabs. The original values can be read only while the original container still exists.

### Backups from before 0.1.0-rc.3 without your data

They hold a folder named after the app, and not its volumes. Most failed with "There is nothing at … to back up". Ones marked `completed` cannot be restored. Back up every app again after upgrading.

### Containers that lost their passwords

Saving a change on an app's page recreated its container without its stored passwords. The passwords themselves are safe. If a database refuses your app, deploy the app again.
