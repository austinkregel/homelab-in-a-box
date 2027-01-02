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

> **Before the first update to a release that gives each app a network of its own,** check that nothing of yours uses `172.16.0.0/16`. HIAB starts moving your apps onto networks in that range at the first start, before you can change it in Settings. Run `ip route` on the host: what is listed there, such as a VPN that is connected, HIAB sees and skips. It cannot skip a route for all of the range or for a whole half of it, such as `172.16.0.0/12` or `172.16.0.0/17`. And it cannot see a VLAN or a VPN behind your router, or a VPN on the host that is not connected at that moment. In each of these cases, [set another range in `.env`](networking.md#choosing-the-range-before-hiab-starts) first. **If that range is outside `172.16.0.0/12`, check your apps first:** one that [trusts `172.16.0.0/12` as a proxy](networking.md#apps-that-ask-for-a-trusted-proxy), such as qBittorrent, can open to everyone without a password. Without another range, a route for the half for apps stops the moves: your apps keep running where they were, and deploying one with a domain or a TCP route fails.

First press **Back up now** under **Settings → Backups → Homelab data**: [HIAB's own backup](#hiabs-own-backup) is the way back. If you have 0.1.0-rc.7 or earlier, [copy it by hand](#from-010-rc7-or-earlier).

Then set `HOMELAB_IMAGE_TAG` in `.env` to the new release, without the `v`, and run:

```bash
docker compose -f docker-compose.prod.yml pull
docker compose -f docker-compose.prod.yml up -d
```

Every start runs the database migrations. If one fails, HIAB stops and says so in `docker logs homelab`.

If you use `latest`, the same two commands move you to the newest full release. Pre-releases always have to be named.

The first update to a release that gives each app a network of its own restarts every app with a domain or a TCP route once, one after another. See [Apps from an earlier version](networking.md#apps-from-an-earlier-version).

> **If your compose file is an old copy,** check that the `homelab-iab-secrets` volume has `external: true`. Without it, `docker compose down -v` deletes the encryption key and keeps the database, and every stored password is lost.

### From 0.1.0-rc.7 or earlier

The first start encrypts the environment variables of every app. **There is no way back:** the older version cannot use the database afterwards. Those versions do not back themselves up, so copy the app database and the secrets volume by hand before you upgrade. To return to the older version, restore both. Apps that had [moved to a network of their own](networking.md#apps-from-an-earlier-version) keep running then, but show as failed with `Container not found`. Press **Start** on each, or deploy it.

```bash
docker exec homelab-iab-postgres pg_dump -U homelab homelab_prod | gzip > homelab-$(date +%F).sql.gz

docker run --rm -v homelab-iab-secrets:/secrets:ro -v "$PWD":/out alpine \
  tar czf /out/homelab-secrets-$(date +%F).tar.gz -C /secrets .
```

`pg_dump` warns about circular foreign keys in three TimescaleDB tables. The dump is still written. The second file holds the keys to everything. Store it like a password.

After you return to the older version, an address that the newer one had [closed for lack of a check](networking.md#access-modes) still answers `503`, because the older version does not know the file that closes it. Deploy the app with the access it is to have, then delete the file:

```bash
docker exec homelab-traefik rm -f /dynamic/closed.yml
```

What to expect from the upgrade:

- Apps keep running, and get the same environment as before the next time they are deployed.
- If a value cannot be moved, HIAB stops before it changes anything, and names the variable and the app. The usual cause is a password that was encrypted with another key. The message says how to encrypt it again, or remove it.
- The start takes longer than usual, because three tables are written again without the readable values. That needs as much free disk space as those tables take.
- The values of a compose file you imported move from its template to the apps made from it. A template that no app uses loses them, and `docker logs homelab` names their variables.
- Dumps of the database that you made before the upgrade still hold the values as readable text. Keep them as you would keep a password, or delete them. Postgres's write-ahead log holds them too, until Postgres writes over it.
- [The API](using.md#environment-variables) takes `env` in place of `env_overrides`.
- **If you had confirmed the recovery key, confirm it once more** under **Settings → Backups**. These versions made a new key when the old one was missing, so the one on the machine can be another than you stored. Reveal it there and compare the two. The backups of your apps go on meanwhile, but every app shows as **Unprotected** until you have confirmed. HIAB's own start when you have confirmed. Administrators get one notification about this.
- **If your backups are in a folder, have its disk mounted at the first start.** HIAB marks the folder as the right one when the newest two backups of each app are in it. When one of them is not, HIAB says that the disk may not be mounted and backs nothing up. If it is the right folder, press **Use this folder** under **Settings → Backups**.

Apps now [come back when Docker or the host restarts](using.md#when-an-app-stops-by-itself), because the default restart policy is **Unless stopped** instead of **On failure**. A running app gets it within a minute, without a restart. An app that is stopped gets it the next time you start it.

- **If you set an app to On failure yourself, set it again** in its **Settings** tab, under **Runtime**. HIAB could not tell your choice from the old default, so it cleared both. On failure is kept for an imported container that already had it, and for a compose file with `restart: on-failure` if you never changed the app's settings, environment or volumes. The other policies are kept.
- **Set an app that is meant to finish,** such as a one-time job, to **Never** or **On failure**. Docker now starts it again each time it finishes, and HIAB shows it as failed.
- On Swarm, an app gets the new default the next time you deploy it.

HIAB now takes an app off Traefik when its container [lacks the check its access asks for](networking.md#access-modes).

- **An SSO or LAN only app with an extra route to a second port,** last deployed by v0.0.24 to v0.0.34, is open on that path. After the update it is taken off Traefik, and you get a notification. Its [move to a network of its own](networking.md#apps-from-an-earlier-version) adds the check and brings it back. If HIAB doesn't move it, deploy it again.
- **Apps that share the network of another app,** such as a VPN container, are only fully checked once that container was deployed by the new version. Until then, a route that was open before you renamed an app, changed its port or made it internal can stay open if that change was never deployed. Deploy the container once to close it.

HIAB can now [install or link a sign-in provider](sign-in.md). An install that already signs people in needs nothing done.

- **HIAB's own sign-in and the forward-auth address stay as they are,** and apps on SSO keep working.
- **If apps are on SSO and you never set a forward-auth address,** HIAB writes down the one it used so far, which names an Authentik proxy called `authentik-proxy`.
- **Without a forward-auth address and without apps on SSO,** SSO is refused until you install or link a provider, or enter an address.
- **HIAB writes down which issuer your provider names** in its discovery document, at the first sign-in after the update. It does not have to be the address in Settings. From then on HIAB refuses to sign anybody in when the document [names another one](#when-the-provider-names-another-issuer).
- **The issuer in Settings has to be the address the document is at.** HIAB no longer follows a provider that sends it on to another address, for example from `http://` to `https://`. If nobody can sign in after the update for that reason, the page names the address it is sent to: [use a one-time token](#locked-out) and enter that one.
- **If you go back to the version before,** sign-in and your other apps work. The pages of the three Authentik apps that HIAB installed show an error there. While an Authentik install is under way, that version does not start: wait until the install is finished or has failed.
- **If you moved HIAB's sign-in to another provider and then go back,** only people who have signed in there since the move can sign in. That version knows people by their number at the provider and not by their address, so it refuses everybody else. With `oidc_allowed_emails` set, they see "email has already been taken". They get in again after you update.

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

### When the provider names another issuer

Nobody can sign in, and the page names two issuers: the one in the provider's discovery document now, and the one HIAB knows. HIAB knows each person by their ID at that issuer, so it does not take another one for it by itself. If you did not change your provider, find out why it changed first. If you did, for example its address or Authentik's **Issuer mode**, sign in with a one-time token and go to **Settings → Authentication**:

- **With an issuer you entered yourself,** press **Test discovery**, compare the two and press **Use this issuer**.
- **With a provider HIAB is linked to,** [unlink it](sign-in.md#unlinking) and link it again. For an Authentik that HIAB installed you need an [API token](sign-in.md#the-rights-of-the-token) too.

## HIAB's own backup

HIAB backs itself up every day, once it has [a destination](using.md#backups) and you have confirmed that the recovery key is stored somewhere else. **Settings → Backups → Homelab data** says whether it is protected, and is where you change the time, turn it off, or back up now. When a backup fails you get a notification. A scheduled backup of HIAB waits for the backups of apps that are due, so that it knows about them, for six hours at most. When an app that was added since has its first backup, HIAB backs itself up once more, or a restored HIAB would not know the app.

**Protected** means that the last backup worked, is whole at the destination you have now, opens with the recovery key you confirmed, and is at most 48 hours old, and that the daily backup is on. When one of these is not so, the page says which. HIAB looks at the destination every hour, and when you open the page. **Could not be checked** means that it got no answer there, for example because a disk is not mounted, or none within half an hour. After a folder has not answered for that long, HIAB leaves it alone until it does.

It works the same with the database HIAB runs and with one [you run yourself](configuration.md#your-own-databases). HIAB keeps running while it is backed up.

| In the backup | Not in it |
|---|---|
| Every space, app, setting and user | What your apps keep: that is in [their own backups](using.md#backups) |
| The passwords and tokens HIAB stores, and the environment variables of your apps | The metric history behind the charts |
| The [key](#the-encryption-key) that opens those (`secret_key_base`) | The recovery key |
| | The job queue, and a break-glass token |

The archive is encrypted with the recovery key, like the backups of your apps. **Without the recovery key, none of them can be read.** Keep it somewhere else, with a copy of your `.env`.

HIAB remembers which key you confirmed. When that key goes missing or its file is damaged, every backup fails and says so, and HIAB does not make itself another. Put the key back:

```bash
docker exec -i homelab sh -c 'cat > /run/secrets/recovery_key' <<< 'ABCD-EFGH-…'
```

If you no longer have it, use **Generate a new key** in **Settings → Backups**, then store and confirm that one. Backups made with the old key cannot be read without the old key.

Scheduled backups are deleted by the same [two numbers](using.md#how-long-they-are-kept) as those of your apps. The destination has them under `_homelab/`.

A folder on a disk of this machine is lost with the machine. Use an S3 bucket, or copy the folder somewhere else. HIAB cannot tell a folder on this machine from a share of another one.

The backup folder can be a symbolic link. HIAB follows none inside it, so a backup that you moved away and linked to is missing to HIAB.

Beside every archive, HIAB's and your apps', is a `.manifest`. **An archive cannot be opened without it,** so keep the two together when you copy them. A manifest is not encrypted. It names the app, its space and the paths of its volumes, and says when the backup was made and which recovery key opens it. No passwords are in it.

A manifest is signed with the recovery key, and HIAB uses none that is not. So someone who can write to the destination and does not have the key cannot change what a restore does. One that was edited, or moved to another archive, is damaged to HIAB.

HIAB has a copy of the manifests of its own backups and of your apps' in its database. When one at the destination is missing or damaged, HIAB writes it again. That is also how backups made with 0.1.0-rc.7 or earlier get theirs, which had none. It needs the recovery key they were made with, and does it only at the destination you have now. A backup without its manifest can only be opened with HIAB's database, or with a backup of HIAB that still lists it.

Every hour HIAB compares the size of each archive and manifest with what it wrote, and reads the newest manifest of each app and of itself. **It does not read the archives,** so it does not notice one that was damaged and kept its size. A restore does, before it changes anything.

### Restoring HIAB on a new machine

You need the recovery key, your `.env`, and the backups: the bucket, or a copy of the folder.

1. Follow the first two steps of [the install guide](install.md#1-get-the-files), with the `.env` you had. Then create the secrets volume, and **do not start HIAB**:

   ```bash
   docker volume create homelab-iab-secrets
   ```

   Leave `SECRET_KEY_BASE` out unless you had set it: the backup has the key.
2. If the backups are in a folder, put it where it was, at `/srv/homelab/backups` unless you had changed it.
3. Restore:

   ```bash
   docker compose -f docker-compose.prod.yml run --rm homelab eval 'Homelab.Release.Restore.run()'
   ```

   It asks for the recovery key and where the backups are, lists them, and restores the one you pick. Both the recovery key and the S3 secret are shown as you type them. Nothing is changed until the whole backup has been read and checked. If the restore fails or is cut off after that, the database is empty: [run it again](#when-a-restore-was-cut-off).
4. Start HIAB, and sign in as before:

   ```bash
   docker compose -f docker-compose.prod.yml up -d
   ```

What is next depends on whether your apps are still on this machine. `docker ps --all` lists their containers when they are.

**Your apps are still there,** because only HIAB's database or its key was lost. Their data is there too, and newer than any backup.

1. **Do not restore them, and do not deploy them again for this.** A restore would put their data back to the day of the backup.
2. Look at the settings of each app. What you changed since the backup of HIAB was made is gone from them. An app you added since is an [orphan](#orphans) to HIAB.
3. Turn their daily backups on again.

**None of them is there,** because it is a new machine. HIAB knows your apps, and none of them runs. For each app:

1. If it uses folders of the host, create them, or mount the disk they are on.
2. **Deploy it again.** That makes its volumes, empty.
3. Restore its newest backup, from the **Backups** page. HIAB finds the backups that were made after its own, and lists them under the app they are of. When HIAB asks about a folder that used to be on another disk, answer on the app's **Volumes** tab.
4. Turn its daily backups on again.

A restore changes three things from how they were:

- **The daily backups of every app are off,** so that empty volumes are not backed up over the good backups. The command lists the apps. HIAB's own schedule stays as it was.
- Deploys, backups and restores that were going when the backup was made are marked as failed.
- An [orphan sweep](#orphans) set to `armed` goes back to `sever_only`. Containers made after the backup are orphans to the restored HIAB, and `armed` would remove them.

A backup that belongs to none of the apps HIAB knows is under **Repository** on the Backups page, with the names of the app and the space it was made from. You cannot restore it there. The app was added after the backup of HIAB was made, so a newer backup of HIAB may know it.

**Needs another key** there means that a backup was made under another recovery key than the one in use. HIAB does not say which app it is of, because it cannot check what the manifest says without that key.

**Backups from before the restore are never deleted.** The restored HIAB only deletes backups it has made itself. The older ones of HIAB stay at the destination, and the restore command still lists them. The older ones of your apps stay on their pages, so you can restore them. When you no longer want them, delete them at the destination.

**A backup that the old machine was writing when it died can leave a part at the destination.** The restored HIAB does not know of it, and cannot tell it from one that another HIAB is still writing, so it leaves it alone. In a folder, it is one whose name ends in `.partial`, which you can delete. In a bucket it is an unfinished multipart upload, which does not show among the objects and still counts as storage. Give the bucket a lifecycle rule that aborts multipart uploads that are not finished after 7 days, if your storage has such rules.

#### If the old HIAB still runs

A restored HIAB has the settings of the one it is a copy of. Do not let both work on the same machine, DNS zones or proxy. To try a restore while the old one keeps running:

- Restore on another machine.
- Before you turn on any backups there, give it a destination of its own under **Settings → Backups**: another bucket, prefix or folder. HIAB's own daily backup is on from the start.
- Take the DNS and proxy credentials out of its settings before you deploy an app on it.

The two do not overwrite or delete each other's backups in a shared destination, but there you cannot tell whose is whose.

### When a restore was cut off

A restore that was killed, or that failed after it had emptied the database, leaves a database that is not usable. HIAB does not start on it, and `docker logs homelab` says that a restore was not finished.

Run the same command again. It ends what is left of the first one and starts from the beginning, with the same backup or another. To give up and start with an empty HIAB instead, [empty the database](#when-it-refuses).

While a restore is still running, a second one and a start of HIAB both refuse. A restore that was only just cut off can count as running for up to a minute.

### When it refuses

The command says why, and has changed nothing unless it had said "Restoring it…".

| It says | |
|---|---|
| The recovery key you typed is not the one these backups were made under | Type the key that was in use when they were made. |
| The storage refused to give the archive, or the destination stopped giving it | Check the access key, and that the storage answers. Then run the command again. |
| HIAB's database stopped answering | Check that it is running, with `docker ps`. Then run the command again. |
| This HIAB is in use | It only restores into an empty database. See below. |
| There is more in the database than HIAB's own tables | Something else uses it too, in any schema. Give HIAB a database of its own. A backup of HIAB from a database it shared has only HIAB's tables in it. |
| Something else is connected to HIAB's database | Stop HIAB: `docker compose -f docker-compose.prod.yml stop` |
| HIAB's database did not answer | The password of the database HIAB runs is in the secrets volume. If you lost that volume, empty the database, as below. With your own database, check `DATABASE_URL`. |
| Another restore of HIAB into this database is running | Wait for it, or stop its container, which `docker ps` shows with `homelab-run` in its name. |
| `SECRET_KEY_BASE` is set, and is not the key this backup's passwords need | Take it out of `.env`, or set it to the one you had. |
| The backup was made by a newer HIAB | Set `HOMELAB_IMAGE_TAG` to the release that made it, or a newer one. |
| The backup is from a newer PostgreSQL | Only with your own database. Use the same major version or a newer one. |
| This database server cannot take the backup | Only with your own database. The line below it is what PostgreSQL said. |

**To empty the database HIAB runs,** which deletes every space, app and setting in it:

```bash
docker compose -f docker-compose.prod.yml down
docker rm -f homelab-iab-postgres homelab-iab-oban-postgres
docker volume rm homelab-iab-postgres-data homelab-iab-oban-postgres-data
```

With your own database, make a new empty one and put it in `DATABASE_URL`.

A key that is already in the secrets volume is not lost: the restore renames it to `secret_key_base.before-restore-…` or `recovery_key.before-restore-…`.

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

HIAB's own backup has the key. [Empty the database](#when-it-refuses), then [restore the backup](#restoring-hiab-on-a-new-machine) from step 3 on, and HIAB is as it was when the backup was made. Your apps are still on this machine, so **do not restore them**. A copy of the secrets volume that you made yourself works too, and keeps what changed since.

Without either, nobody can read what the key encrypted, and the only way to start HIAB is to delete it:

1. **Save what the running apps still have.** A container keeps its environment as readable text. For each app, keep the output of `docker inspect --format '{{json .Config.Env}}' <container>`. A database password you do not keep here is lost, and its app cannot open its data.
2. Copy the app database, [as before an upgrade](#from-010-rc7-or-earlier).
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
