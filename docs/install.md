# Install

This takes a host from empty to your first normal sign-in. Check the [requirements](requirements.md) first.

1. [Get the files](#1-get-the-files)
2. [Fill in `.env`](#2-fill-in-env)
3. [Start it](#3-start-it)
4. [Run the setup wizard](#4-run-the-setup-wizard)
5. [Sign in with a one-time token](#5-sign-in-with-a-one-time-token)
6. [Turn on certificates and sign in normally](#6-turn-on-certificates-and-sign-in-normally)
7. [Open it up](#7-open-it-up)

The screenshots use a made-up install at `homelab.example.com`.

## 1. Get the files

```bash
git clone https://github.com/austinkregel/homelab-in-a-box
cd homelab-in-a-box
cp .env.example .env
```

## 2. Fill in `.env`

```bash
# The release to run: a tag from the releases page, without the "v".
HOMELAB_IMAGE_TAG=0.1.0

# The same name in both.
HOMELAB_BASE_DOMAIN=homelab.example.com
PHX_HOST=homelab.example.com

# Cloudflare token with Zone:Read and Zone:DNS:Edit.
TRAEFIK_DNS_API_TOKEN=...
```

The compose file refuses to start without the two names.

Without `HOMELAB_IMAGE_TAG` you get `latest`, the newest full release. Pre-releases have to be named.

**To skip the wizard,** also set `HOMELAB_OIDC_ISSUER`, `HOMELAB_OIDC_CLIENT_ID` and `HOMELAB_OIDC_CLIENT_SECRET` from a provider of your own. HIAB then finishes setup by itself with a space called Development, and you go straight to [step 5](#5-sign-in-with-a-one-time-token). Until setup is finished, HIAB writes them over whatever the wizard saved every time it starts.

**If your home network or a VPN uses `172.16.0.0/16`,** also set `HOMELAB_NETWORK_RANGE`, because HIAB gives the networks of your apps addresses in that range. See [Choosing the range before HIAB starts](networking.md#choosing-the-range-before-hiab-starts).

All variables are in [Configuration](configuration.md#environment-variables).

## 3. Start it

```bash
docker volume create homelab-iab-secrets
docker compose -f docker-compose.prod.yml up -d
docker logs -f homelab
```

The first start downloads the database and proxy images, so it takes as long as your connection does. `docker ps` shows `homelab` as `healthy` when it is ready.

HIAB creates these through the Docker socket:

| | |
|---|---|
| App database | `homelab-iab-postgres`: TimescaleDB on Postgres 17 |
| Job queue database | `homelab-iab-oban-postgres`: Postgres 17 |
| Volumes | `homelab-iab-postgres-data`, `homelab-iab-oban-postgres-data` |
| Network | `homelab-iab-internal` |
| Proxy | `homelab-traefik`, when it has a Cloudflare token |

You create the secrets volume yourself so that `docker compose down -v` cannot remove it. It holds the key that encrypts every password, token and app environment variable in the database. **If you lose it, they cannot be recovered.**

If the start fails, the reason is in `docker logs homelab`. HIAB stops rather than run with a setting it cannot use.

## 4. Run the setup wizard

Open a tunnel to the host from your own computer:

```bash
ssh -L 4000:127.0.0.1:4000 <host>
```

Then open <http://localhost:4000>.

**Instance.** A name for this install, and the base domain.

![The Instance step, with a name and the domain homelab.example.com](images/setup-1-instance.png)

**Infrastructure.** The Docker connection, Docker Engine or Docker Swarm, and the gateway. HIAB has already picked the one your host runs.

![The Infrastructure step, showing the Docker connection](images/setup-2-infrastructure.png)

**Authentication.** Where people sign in, to HIAB and to the apps you protect with SSO. [Sign-in](sign-in.md) compares the choices.

![The Authentication step, with the address, space and email addresses for installing Authentik](images/setup-3-authentication.png)

- **Install Authentik.** HIAB installs it and makes its own client there. This needs the Cloudflare token and the DNS records of the base domain, and waits for the certificate.
- **Link one you run.** Enter the address of your Authentik or aut.hair, and a token or client that may make clients there.
- **Another OIDC provider.** Enter the issuer, client ID and client secret. The top of the form lists what to enter at your provider. When you leave the issuer field, HIAB checks that it can reach the provider.

After you install or link a provider, sign in there once. Setup goes on when you come back.

![The Authentication step after an install, with the button to sign in to Authentik](images/setup-3-sign-in-once.png)

- **If HIAB installed Authentik,** sign in as `akadmin` with the password on the page, and write it down. It is not shown again after you sign in. Only the browser you started the install in shows it. If you lost that browser, [arm break-glass](operations.md#locked-out), sign in with the token and open the page again.
- **If you linked one,** the page says what is still missing for a certificate. Your provider sends you back to `https://homelab.example.com`, so wait until that opens without a warning.
- **The first person to sign in becomes the administrator.** From then on only an administrator can go on with the wizard.

**First space.** A space is a group of apps, such as Media.

![The First space step, with a space called Media](images/setup-4-space.png)

When the last step says **Setup complete**, every page needs a sign-in. If you installed or linked a provider, you are signed in with it already: go on with [step 7](#7-open-it-up).

## 5. Sign in with a one-time token

Steps 5 and 6 are for **Another OIDC provider**, and for an install that skipped the wizard.

Normal sign-in does not work yet. Your provider sends you back to `https://homelab.example.com`, and there is no certificate for it. HIAB calls the way around this *break-glass*.

On the host, make a token:

```bash
docker exec homelab bin/homelab rpc 'IO.puts(Homelab.Auth.BreakGlass.arm!())'
```

With the tunnel still open, enter it at <http://localhost:4000/auth/break-glass>.

![The break-glass page, with one field for the token](images/break-glass.png)

A token works once. A wrong attempt does not use it up.

## 6. Turn on certificates and sign in normally

1. Go to **Settings → DNS & Domains → TLS certificates** and enter an **ACME email**. Let's Encrypt registers the account with it, and HIAB asks for no certificate until it is set.

   ![The TLS certificates settings, with the ACME email field and the DNS-01 credential](images/settings-acme-email.png)

2. If you left the Cloudflare token out of `.env`, enter it on the same page.
3. Wait for the certificate. HIAB checks every five minutes, and the certificate comes after that check. Open `https://homelab.example.com` until the browser accepts it.
4. **Sign in with your provider.** The first person to do so becomes the administrator, so make sure that it is you.

If no certificate arrives, see [Certificates](networking.md#certificates).

## 7. Open it up

**Decide who else may sign in.** After the first person, HIAB turns strangers away, also when your provider lets them in. See [Users](using.md#users).

**Turn on the app catalog.** A new install lists only base operating systems. Enable **Curated**, and any others you want, in **Settings → Catalog**.

![Catalog settings, with OS bases and Curated turned on](images/settings-catalog.png)

**Set up backups.** Choose a destination in **Settings → Backups**, store the recovery key somewhere else and confirm that you did. From then on HIAB backs itself up every day: see [HIAB's own backup](operations.md#hiabs-own-backup). The backups of each app are off until you turn them on.

**Forward ports 80 and 443** if you want to reach it from the internet.

### Checklist

- [ ] `https://homelab.example.com` opens without a certificate warning
- [ ] `curl https://homelab.example.com/api/v1/health` answers `200`
- [ ] You signed in with your provider, and **Settings** opens
- [ ] `docker restart homelab` leaves you signed in
- [ ] The backup recovery key is stored outside this host

Next: [deploy your first app](using.md#deploying-an-app).
