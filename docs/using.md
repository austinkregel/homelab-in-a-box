# Using it

- [Spaces](#spaces)
- [Deploying an app](#deploying-an-app)
- [Looking after an app](#looking-after-an-app)
- [Backups](#backups)
- [Importing what you already run](#importing-what-you-already-run)
- [Users](#users)
- [Containers and storage](#containers-and-storage)
- [Building your own image](#building-your-own-image)
- [Watching it](#watching-it)
- [Private registries](#private-registries)
- [The API](#the-api)

## Spaces

A space is a group of apps with its own network and volumes. You made one during setup; make more under **Spaces**. The sidebar lists the active ones, and the Spaces page also lists suspended and archived ones.

![A space called Media, with two running apps and how traffic reaches them](images/space.png)

Spaces keep things tidy. They do not keep people apart: everyone who can sign in sees every space.

## Deploying an app

**New Deployment** has five steps: type, application, network, configure and review.

**Pick the app.** Choose one from the catalog, search Docker Hub, GHCR and ECR Public, name any image, or paste a compose file.

![The Application step, with registry search, a custom image and the catalog](images/deploy-2-application.png)

**Choose where it is reached.** Set the space, the hostname, and who can open it. A compose file takes you straight to Configure, so press **Back** to get to this step.

A new app is open to your home network only, unless you choose otherwise here. See [Access modes](networking.md#access-modes).

**Configure it.** Ports, volumes and environment variables, and under advanced settings memory, CPU, GPU, devices, restart policy and more. When an app needs a database, HIAB offers to add one and generates the password. Only the apps in its space can reach it, whatever access the app has.

A new variable is secret: its value is hidden on the page. Turn off **Secret** for one you want to be able to read at a glance. See [Environment](#environment).

**Review and deploy.**

![The Review step, with a summary of the app before it is deployed](images/deploy-5-review.png)

### The catalog

Choose the sources in **Settings → Catalog**. A new install has only *OS bases* turned on.

| Source | What it is |
|---|---|
| Curated | Apps with their settings filled in |
| Awesome-Selfhosted | The community list |
| LinuxServer.io | The `lscr.io` images |
| Hotio | Images for media automation |
| OS bases | Plain operating systems |

**Catalog → Curated** also has [stacks](stacks.md): several apps that HIAB installs and connects in one go.

![The curated catalog, with three stacks and a list of apps](images/catalog.png)

### What happens during a deploy

Every deploy is a **release**: a list of steps that you can follow on the app's **Releases** tab. When a step fails, HIAB undoes the ones before it.

The last step opens the app's address and checks that your app is what answers. When only that step fails, the app stays up, because what it waits for (DNS, the certificate) is outside the deploy.

## Looking after an app

Each app has tabs for its settings, traffic, logs, environment, volumes, backups and releases. **Production readiness** on the overview lists what is still missing, such as a backup.

![The overview of an app called Navidrome](images/app-overview.png)

HIAB compares every app with its container about every 20 seconds, and corrects its status. An app that is stopped, or whose healthcheck fails, cannot be reached at its address until it is up again.

An app without a healthcheck can be reached as soon as its container starts, so a visitor may get an error from it for a moment. With a healthcheck, Traefik waits until it passes.

### When an app stops by itself

The **restart policy**, in the **Settings** tab under **Runtime**, says when Docker starts the container again:

| | After a crash | When it finishes without an error | When Docker or the host restarts |
|---|---|---|---|
| **Unless stopped** (default) | Yes | Yes | Yes, unless it was stopped before |
| **Always** | Yes | Yes | Yes |
| **On failure** | Up to 3 times | No | Not if it stopped without an error, as many databases and web servers do |
| **Never** | No | No | No |

- An app you stop in HIAB stays stopped with every policy.
- An app that keeps crashing is shown as failed, with its exit code, while Docker keeps trying with growing pauses. You get one notification. The app is shown as running again once it has stayed up.
- Choose **Never** or **On failure** for an app that is meant to finish.

### Environment

The **Environment** tab lists the app's variables, and where each value comes from: the catalog, a compose file, HIAB itself, or you.

- **Every value set for the app is stored encrypted**, secret or not. The **Secret** switch only decides whether the page hides it. The catalog's own defaults are not encrypted.
- **Show** reveals a secret. Only administrators have it.
- **A value HIAB set**, such as a database password, can be changed or removed after a warning. The warning names the other apps that use the same password.
- **A variable marked Required** can be changed or left blank, but not removed or renamed, because the app is not deployed without it. Every variable of an imported compose file is required.
- **Saving a value deploys the app again.** Changing only the Secret switch does not.

Encryption covers what HIAB stores. Anyone who can use Docker on the host can still read a running container's environment with `docker inspect`.

## Backups

A backup is one encrypted archive of everything an app keeps in its volumes and host folders. Choose where they go in **Settings → Backups**: a local folder or an S3 bucket. Back up and restore from the **Backups** page or an app's **Backups** tab, by hand or every day.

![The Backups page, with three of four apps protected](images/backups.png)

**Store the recovery key somewhere else.** It is in Settings → Backups. Without it, no backup can be read. If it goes missing from this machine, backups fail until you [put it back](operations.md#hiabs-own-backup).

A local folder has to be mounted into HIAB's container at the same path. The compose file does that for `/srv/homelab/backups`. HIAB refuses any folder that would disappear with its container.

HIAB puts a file `HOMELAB-BACKUPS.txt` in the folder, and writes backups only where that file is. When it is missing, the disk may not be mounted, and backups fail instead of filling the empty folder. Mount the disk and restart HIAB. If it is the right folder, for example on a new disk, press **Use this folder** under **Settings → Backups**.

An S3 key has to be allowed to list, read, write and delete objects in the bucket, and to list and abort multipart uploads. What a backup that fails or is cut off had written is removed. When that does not work, HIAB tries again before the next backup. In a folder, a backup that is not finished has a name ending in `.partial`.

HIAB stops the app while it reads the files, so a database is never copied half-written, and starts it again afterwards along with anything that shares its network.

### What is in a backup

| Mount | |
|---|---|
| Volumes and folders on the host's own disks | Backed up, with owners, permissions and links |
| Network shares (CIFS, SMB3, NFS) | Left out, also inside a folder that is backed up |
| `tmpfs`, sockets and devices | Left out |
| A volume borrowed from another app | Left out: it is in that app's backup |
| Anything you leave out yourself | Left out, until something else is mounted there |
| A filesystem HIAB does not know, such as FUSE | Action needed |
| A folder that used to be a network share or on another disk | Action needed |
| A disk or share that was mounted inside a folder and is gone | Action needed |

**Action needed** means backups of this app fail until you settle it, because the folder may be the empty one that a missing disk left behind. Mount the disk, or answer on the app's **Volumes** tab. That tab also shows what is in a backup, and its ⋯ menu leaves a mount out or puts it back.

An app is **Protected** when everything that should be backed up is in a backup that can be restored, and **Partly protected** when only some of it is.

No app is protected until you have confirmed in **Settings → Backups** that the recovery key is stored somewhere else, because its backups could not be read if this machine were lost. Until then every app with something to back up is **Unprotected** or says what else is wrong, and the pages say what to do about the key. Backups of your apps run all the same, and can be restored on this machine.

HIAB looks every hour whether the backups are still at the destination, and when you open the **Backups** page. One that is not there cannot be restored, and neither can one that is not the size it was written with, or that needs another recovery key than the one in use. Each says so. **Could not be checked** means that the destination did not answer. A backup that was gone or damaged before that still says so, until HIAB finds it whole.

HIAB also lists the backups it finds there and has no record of, under the app they are of. It never deletes those.

If another app writes to the same folder during a backup, and files come or go, the backup fails and names it. On Swarm, an app is backed up only when it runs on the node HIAB talks to.

### How long they are kept

With its daily schedule on, HIAB keeps the newest backup of each of the last 7 days and 4 weeks. You can change both numbers. A backup that HIAB knows it cannot restore takes no place of one it can: then it keeps as many days and weeks of the others too. Backups you make by hand are kept until you delete them.

### Restoring

HIAB reads and checks the whole archive first. It then stops the app, moves the current files aside, writes the ones from the archive, and deletes the old files last. If anything goes wrong, the old files are put back.

A restore puts back everything the archive holds, also a mount that you leave out now. It refuses while another running container can write to one of the folders.

HIAB's spaces, settings and passwords are in none of these. HIAB backs those up itself, and restoring them is a command: see [HIAB's own backup](operations.md#hiabs-own-backup).

## Importing what you already run

**Settings → Import** takes over containers you started yourself, without changing where their data is unless you ask for a copy.

HIAB looks at containers with a folder mount under the **adoption root**, the host folder that holds your homelab. In a container there is no default, so set it first. HIAB also has to be able to read those files, at the same path as on the host.

1. In `.env`, set:

   ```bash
   HOMELAB_ADOPTION_ROOT=/home/alex/homelab    # where your apps' folders are now
   HOMELAB_MANAGED_ROOT=/srv/homelab/managed   # where copied data goes
   HOMELAB_BACKUP_ROOT=/srv/homelab/backups    # where the safety copies go
   ```

   `HOMELAB_BACKUP_ROOT` matters most. Without it the safety copies are written inside HIAB's container, and disappear with it.

2. In `docker-compose.prod.yml`, add the first folder to the `volumes` of the app. The other two are there already.

   ```yaml
   - ${HOMELAB_ADOPTION_ROOT}:${HOMELAB_ADOPTION_ROOT}:ro
   ```

   If an app keeps data in a Docker volume, also add `/var/lib/docker/volumes:/var/lib/docker/volumes:ro`.

3. Run `docker compose -f docker-compose.prod.yml up -d`, and scan in **Settings → Import**.

HIAB shows a plan before it changes anything. It sorts every mount:

| Kind | Meaning |
|---|---|
| `preserve` | Cannot be replaced. It has to have a verified backup before the switch, and HIAB never deletes it. This is the default. |
| `rebuildable` | Fills itself again, such as a cache or search index. No backup needed. |
| `out_of_scope` | Left alone. |

For each app HIAB makes and checks the backup, takes over the passwords it already uses, stops the old container, starts its own on the same data, checks that, and only then removes the old one. Each app is its own release, so one failure does not touch the others. You can run it again.

## Users

HIAB asks your [sign-in provider](sign-in.md) who somebody is, and decides for itself whether to let them in. The provider alone is not enough: a public one, such as Google, signs in anyone.

**The first person to sign in becomes the administrator.** Signing in with break-glass does not count. After that, HIAB lets in a new person only when one of these settings allows it. They have no page in Settings yet, so set them on the host.

Let in certain addresses, or everyone at a domain:

```bash
docker exec homelab bin/homelab rpc 'Homelab.Settings.set("oidc_allowed_emails", "sam@example.com, @example.org")'
```

Let in everyone the provider signs in. Use this only with a private provider:

```bash
docker exec homelab bin/homelab rpc 'Homelab.Settings.set("oidc_auto_provision", "true")'
```

If you set `oidc_allowed_emails` before anyone has signed in, the first person has to be on it too. Anyone else is refused, and the attempt is logged.

| Role | Can |
|---|---|
| `member` | Look: dashboard, catalog, apps, domains, backups, activity and telemetry |
| `admin` | Everything, including settings, deploying, storage and the list of all containers |
| `service` | Use the [API](#the-api) with a machine token |

Change roles in **Settings → Users**.

When HIAB's sign-in moves to another provider, [who keeps their account](sign-in.md#when-hiabs-own-sign-in-moves) depends on their email address there.

If your sign-in provider is down, see [Locked out](operations.md#locked-out).

## Containers and storage

**Containers** lists everything on the Docker host, also what HIAB did not start. HIAB's own containers show as system services, and ones outside the adoption root say why they were skipped.

**Storage** shows disks, Docker volumes and host folders, and which app each belongs to. Volume sizes can take a while to appear, because Docker has to measure every volume. HIAB checks its own records before it lets you delete one, so the data of a stopped app is not taken for rubbish.

HIAB sees only the disks it is given. To chart another one, mount it read-only in `docker-compose.prod.yml`:

```yaml
- /mnt/tank:/mnt/tank:ro
```

## Building your own image

**Workbench** is for making an image: write a Dockerfile, upload files next to it, build it, and try it with volumes and variables. Deploy the result from the Catalog page. Containers you try out here are never cleaned up as orphans.

## Watching it

- **Dashboard**: CPU, memory and disk of the host, and the state of every app
- **Telemetry**: the same over a longer time, and traffic per app
- **Activity**: a record of everything that was done
- **Notifications**: deploys, backups, and routes that HIAB closed

For metrics, logs and alerts of every app, install the [observability stack](stacks.md#observability).

## Private registries

**Settings → Registry** sets up two registries of your own, behind Traefik and its certificate:

| | |
|---|---|
| `registry.<base domain>` | Your own images, with a password. Swarm nodes pull from it. |
| `proxy-registry.<base domain>` | A read-only cache of Docker Hub. The page shows the `daemon.json` setting that makes a node use it. |

If you set them up while certificates were on hold, turn the registry off and on again once they work. The images are kept.

**Settings → Registries** is something else: your credentials for Docker Hub, GHCR and ECR.

## The API

`/api/v1` speaks JSON. Sign in with your browser session, or with a `client_credentials` token from your provider that carries the scope `homelab`.

| | |
|---|---|
| `GET /api/v1/health` | Open to anyone: what is up or down, and the version |
| Reading | Any user or machine token: `/spaces`, `/spaces/:id/deployments`, `/spaces/:id/backups`, `/app-templates` |
| Writing | Administrators only: creating, changing and deleting spaces and deployments, and making and restoring backups |

A refused request answers `403` with JSON. To use another scope:

```bash
docker exec homelab bin/homelab rpc 'Homelab.Settings.set("oidc_machine_scope", "my-scope")'
```

### Environment variables

Creating or changing a deployment takes `env` and `env_remove`. A variable you do not name stays as it is.

```json
{
  "deployment": {
    "env": {
      "DB_PASSWORD": "a new value",
      "REGION": { "value": "eu", "secret": false },
      "API_URL": { "secret": true }
    },
    "env_remove": ["OLD_SETTING"]
  }
}
```

- Give a value, or a map with a `value`, a `secret` mark, or both. A mark alone keeps the value.
- A new variable is secret unless you say otherwise.
- A change to a deployment that exists is used the next time it is deployed.
- Removing a variable that is not set is an error, and so is removing a required one or naming one in both. Nothing of a refused request is done.

In an answer, `env` has the variables set for the app, without the catalog's defaults. A secret one has no value: `{"DB_PASSWORD": {"secret": true}, "REGION": {"secret": false, "value": "eu"}}`. One that cannot be decrypted has `"readable": false`.

> **`env_overrides` is gone.** It replaced every variable at once and was stored as readable text. A request that sends it is answered `422`, so change scripts that use it to `env` when you upgrade.
