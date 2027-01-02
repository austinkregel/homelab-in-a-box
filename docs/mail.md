# Mail, calendars and contacts

**Catalog → Curated → Stalwart** installs a mail server for your own network. Apps on your network can send to it and people can read it with any mail app. It also keeps calendars and contacts.

**No mail leaves your network.** Stalwart refuses a recipient at any other domain while the app is still sending. Its spam filter and its checks of the sender are off, because they look senders up on the internet. It downloads nothing, and no account can have it send notices of new mail to an address on the internet.

That is how HIAB sets it up. An administrator can still have it connect elsewhere in the web admin, for example with a webhook.

## Before you start

HIAB checks these first, and creates nothing when one is missing:

- **Docker on one host.** Swarm hides the address a connection comes from, so it is refused there.
- **Certificates.** An ACME email and a Cloudflare token are set, and the base domain resolves. See [Certificates](networking.md#certificates).
- **UniFi as the internal DNS provider,** on Network 10.1 or later. Mail is found by MX and SRV records, and Pi-hole does not take those.
- **A DNS zone** in HIAB for the mail domain.
- **No MX or SRV records for mail** at that domain on your network yet, and **no A, AAAA or CNAME record** at the server's address. HIAB names the ones it finds and leaves them alone.
- **An address without a wildcard certificate.** Stalwart gets a certificate for its own name only. Under `*.example.com` choose a name two levels down, such as `server.mail.example.com`.

The ports 25, 465, 587 and 993 have to be free on the host.

If the install fails, HIAB takes everything back. When it cannot, **Settings → Mail** says so and offers **Remove**. A redeploy of the app goes on with the install, and starts Stalwart only once it has HIAB's settings.

## What it changes on your network

All mail for the domain is delivered to Stalwart by devices that use your network's DNS, even if the domain has a mail provider elsewhere. Its public records are not changed, so mail from the internet still goes to that provider.

The **catch-all inbox** gets mail to every address that has no account of its own.

## Connecting an app

**Settings → Mail** has the addresses and the password. Apps that look settings up themselves need only the email address and the password.

| | Server | Port | Security |
|---|---|---|---|
| Incoming mail (IMAP) | the address you chose | 993 | TLS |
| Outgoing mail (SMTP) | the same | 465, or 587 | TLS, or STARTTLS |
| Calendars and contacts | `https://` and the address | | |

An app that only sends can also use port 25 without signing in, for recipients at the mail domain.

## Accounts

HIAB makes two accounts: the catch-all inbox, and `admin` for the web admin at the server's address. Add more in the web admin. Choose which account is the catch-all in **Settings → Mail**.

**Settings → Mail** shows the passwords HIAB made. If you change one in the web admin, it still shows the old one.

HIAB itself signs in with an API key, called HIAB in the web admin. It can read no mail and change no account. Without it HIAB cannot list or change the catch-all, give Stalwart a new certificate for another address, or keep it from blocking the apps on this machine.

## Blocked addresses

Stalwart blocks an address for an hour after about 100 wrong passwords or 35 refused recipients in a day.

It sees all apps on the machine that runs Docker at one address, so HIAB keeps that one from being blocked. HIAB looks every minute whether it has changed. A device that connects over IPv6 is seen at the same address when Docker's networks have only IPv4. HIAB's DNS record for Stalwart is an IPv4 one.

The apps also share a limit of five new SMTP connections a second. Stalwart hangs up on the ones above it, and takes them again a second later.

Stalwart's web port, 8080, is not published. Without Traefik it is reached only by the apps in the same space, and by what runs on the Docker host itself or on its network (`network_mode: host`). Apps in other spaces and devices on your network do not reach it. What does can pretend to be any address there, and so have a device blocked for an hour. In a space of its own, Stalwart has no such app beside it.

## Certificate

Traefik orders and renews it. HIAB looks once a day and copies a renewed one to Stalwart, which keeps its connections. Traefik renews a certificate 30 days before it expires. When it is a day late, or a copy fails, that is on the Activity page and in **Settings → Mail**.

## Another address

Change the address on the app's **Settings** tab. HIAB checks the new one as it does for an install, and refuses it with the reason. The release then gets a certificate for it, and moves the DNS records. Mail apps that have the old address have to be given the new one.

## DNS records

HIAB publishes one MX and five SRV records on your internal DNS provider, and no public ones. If one is gone, **Settings → Mail** says which, and **Publish again** puts it back.

## Backups

The app is backed up every day at 03:00 UTC. Change that on its Backups tab. The certificate is left out, because HIAB can copy it again. Stalwart stops while it is backed up.

Its mail, its accounts and its settings are in the volume at `/var/lib/stalwart`. If you stop Stalwart, delete that volume in **Storage** and start it again, HIAB sets it up as new, with the same two accounts and passwords and no mail.

After you [restore HIAB on a new machine](operations.md#restoring-hiab-on-a-new-machine), Stalwart has no settings and takes no mail until you restore its backup too. HIAB gives it its certificate within a day, or a minute after you restart HIAB.

## Removing it

**Settings → Mail → Remove Stalwart** deletes the DNS records first. If the provider refuses, nothing is removed. The mail stays in **Storage**, and a new install in the same space is refused until you delete it there.

HIAB forgets the two passwords. Copy them first if you want to read that mail again.

## What it does not do yet

- Send mail to other domains, or take mail for more than one
- Run on Docker Swarm
- Move to a newer Stalwart
- Sign people in through your identity provider
- POP3 and ManageSieve
