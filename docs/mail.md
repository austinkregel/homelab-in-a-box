# Mail, calendars and contacts

**Catalog → Curated → Stalwart** installs a mail server for your own network. Apps on your network can send to it and people can read it with any mail app. It also keeps calendars and contacts.

**No mail leaves your network.** Stalwart refuses a recipient at any other domain while the app is still sending. Its spam filter and its checks of the sender are off, because they look senders up on the internet. It asks no DNS server and downloads nothing.

## Before you start

HIAB checks these first, and creates nothing when one is missing:

- **Docker on one host.** Swarm hides the address a connection comes from, so it is refused there.
- **Certificates.** An ACME email and a Cloudflare token are set, and the base domain resolves. See [Certificates](networking.md#certificates).
- **UniFi as the internal DNS provider,** on Network 10.1 or later. Mail is found by MX and SRV records, and Pi-hole does not take those.
- **A DNS zone** in HIAB for the mail domain.
- **No MX or SRV records for mail** at that domain on your network yet. HIAB names the ones it finds and leaves them alone.
- **An address without a wildcard certificate.** Stalwart gets a certificate for its own name only. Under `*.example.com` choose a name two levels down, such as `server.mail.example.com`.

The ports 25, 465, 587 and 993 have to be free on the host.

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

HIAB knows the passwords it made. If you change the administrator's in the web admin, HIAB cannot list or change the catch-all any more. Mail, the certificate and backups go on.

## Certificate

Traefik orders and renews it. HIAB looks once a day and copies a renewed one to Stalwart, which keeps its connections. A copy that fails is on the Activity page and in **Settings → Mail**.

## DNS records

HIAB publishes one MX and five SRV records on your internal DNS provider, and no public ones. If one is gone, **Settings → Mail** says which, and **Publish again** puts it back.

## Backups

The app is backed up every day at 03:00 UTC. Change that on its Backups tab. The certificate is left out, because HIAB can copy it again. Stalwart stops while it is backed up.

## Removing it

**Settings → Mail → Remove Stalwart** deletes the DNS records first. If the provider refuses, nothing is removed. The mail stays in **Storage**, and a new install in the same space is refused until you delete it there.

HIAB forgets the two passwords. Copy them first if you want to read that mail again.

## What it does not do yet

- Send mail to other domains, or take mail for more than one
- Run on Docker Swarm
- Move to a newer Stalwart
- Sign people in through your identity provider
- POP3 and ManageSieve
