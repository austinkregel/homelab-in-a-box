# Networking

How a hostname reaches an app, where certificates come from, and what to check when either does not work.

- [Access modes](#access-modes)
- [What an app can reach](#what-an-app-can-reach)
- [Domains and DNS](#domains-and-dns)
- [Certificates](#certificates)
- [Holding pages](#holding-pages)

HIAB runs its own Traefik on ports 80 and 443. It adds the routes for itself and for every app, so there is no proxy configuration to maintain. Traefik is checked every five minutes, and recreated when its settings have changed or it is missing one of its two ports. Certificates survive that.

## Access modes

You choose one for each app when you deploy it, and can change it on the app's **Settings** tab.

| Mode | How the app is reached |
|---|---|
| **Reverse proxy** | Through Traefik, at a domain |
| **Host ports** | On ports of the host, never through Traefik |
| **Host network** | It shares the host's network, so there is nothing to map or proxy |
| **Internal only** | Not from outside |

An app behind the reverse proxy also has an **Authentication** setting:

| Setting | Who gets in |
|---|---|
| **None** | Anyone who can reach the domain |
| **SSO** | People your [sign-in provider](sign-in.md) lets in |
| **LAN only** | Addresses in `10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16` |

![The Network step of a new deployment, with access modes and authentication](images/deploy-3-network.png)

**LAN only** is selected for a new app. To open an app to the internet, choose **SSO** or **None**. An app that you deploy from a compose file starts on **None**.

> **SSO needs a sign-in provider that can check apps.** Install or link one in **Settings → Authentication**, or enter the address of a forward-auth service of your own there. HIAB [refuses SSO](sign-in.md#apps-on-sso) while there is neither. Traefik asks the provider about every request. While nothing answers there, the app returns an error page (500 or 502) instead of opening. An app on SSO that you deploy after its provider is gone refuses everybody (403).

An app behind the proxy can still publish other ports on the host. A git server can serve its web page through Traefik and take `git push` on port 22. The exception is an app with SSO or LAN only: the ports Traefik forwards to are never published, because that would bypass the check.

An app can also have extra routes: another path to a second port, or a second hostname.

A container gets its check when it is deployed. If you change an app to **SSO** or **LAN only** and that deployment fails, or the change was saved without one (through the API, for example), the old container keeps running without the check. HIAB then closes the app at its next check, and sends you a notification: every address of the app answers `503` until a deployment succeeds. The same goes for the old route of an app you change to **Internal only**. Another app that has a path on the same hostname goes on as before.

HIAB checks about every 20 seconds. It takes longer while a check is still busy, for example because Docker answers slowly. Nothing is closed or opened while HIAB is not running or Docker does not answer it.

A deployment that adds the check opens the app again as soon as the new container is up. Until then, the app answers `503` during that deployment too.

Behind a VPN container, this takes away the route of every app that uses its network, because Traefik reaches them all through that one container.

Two things are not closed:

- **TCP routes.** SSO and LAN only do not apply to those. A TCP route you remove or change stays as it was until the app is deployed again. If the app has a domain too, and that is closed, its TCP routes stop working until then as well.
- **An app behind a VPN container that an earlier version deployed**, if you changed its hostname or port as well, or removed its hostname. HIAB cannot tell then that the old route belongs to that app, and it stays open without the check. Deploy the VPN container once to solve that.

### Two apps with the same address

Give each app its own address. HIAB does not refuse one that another app has, but when the two have different authentication, Traefik serves neither and answers `404`.

This also happens when you move an address from one app to another, and the first one was not deployed after you took the address away. Its old container still has the route. While that container runs, the address answers `503`, and the page of the second app says **Address closed** and names the first. Deploy, stop or delete the first app to solve it.

When that container is down, the second app is served. If the first one had an extra route for a path of the address, that path alone keeps answering `503`, because Docker can start the container again before HIAB notices. The page of the second app says so too. Deploy or delete the first app to solve it.

## What an app can reach

| Docker network | Who is on it |
|---|---|
| `homelab_tenant_<space>` | The apps and databases of one space, which reach each other by name |
| `homelab_route_<number>` | One app that has a domain or a TCP route, and Traefik |
| `homelab-iab-internal` | HIAB, its own two databases, its registries and Traefik. No apps. |

So an app reaches the other apps in its space, and nothing in another space except through that app's public address. It cannot connect to HIAB's databases. An app that shares another container's network, such as one behind a VPN container, uses that container's route network.

HIAB and Traefik join a space's network too when one of HIAB's own settings names an app there by its container's name, such as `http://homelab_network_pihole` as the Pi-hole URL. That happens at HIAB's next check after you save the setting, usually within 20 seconds.

| Setting | Who joins |
|---|---|
| Pi-hole and UniFi addresses, the OIDC issuer, the S3 endpoint for backups | HIAB |
| The [`OTEL_EXPORTER_OTLP_…`](configuration.md#hiabs-own-metrics-logs-and-traces) addresses | HIAB |
| The forward-auth address | Traefik |

Traefik is on one more space's network: that of the [Observability](stacks.md#observability) stack, which reads Traefik's metrics.

This does not hold for an app on **Host network**, which is on none of these. Neither does it hold for ports published on the host: any app can reach those at the host's address.

Two things stay open to other apps:

- **Traefik's own API**, on port 8080, to every app that shares a network with Traefik. Those are the apps that have a route, and every app in a space whose network Traefik is on, with a route or without: the space of the forward-auth app and that of the Observability stack. Whoever gets into such an app can read which domains and apps there are. The API changes nothing, and is not published on the host.
- **Apps on LAN only**, to every app. A request that comes from another container has a private address, so Traefik takes it for one from your home network and lets it in.

HIAB deletes an app's route network when it deletes the app or the app no longer has a route.

### Apps from an earlier version

Before route networks, every app with a domain was on `homelab-iab-internal`, together with the apps of other spaces and HIAB's databases. So was an app without a domain, if an early version deployed it and it was not deployed again since. After an update HIAB moves those apps by itself, one at a time. It starts right away, so [choose the range for their networks](#choosing-the-range-before-hiab-starts) before the update if the default does not suit your network. **Each one restarts once.** An app and the VPN container it runs behind move together. An app that is stopped stays stopped, and moves when you start or deploy it again. An app without a domain gets no network of its own: it is on its space's network only.

A move deploys the app with its settings as they are now. One you saved and did not deploy yet takes effect with it. The container is a new one, so files the app wrote outside its volumes are gone, as after any deploy.

While an app moves, HIAB refuses to deploy, stop, restart or delete it, and the same goes for every app that moves with it. A setting you save is kept: deploy the app when the move is done. If HIAB itself stops during a move, it finishes the move when it is back.

Before it stops anything, HIAB checks which of the app's addresses answer. It counts the app as moved once those answer through Traefik on the new network, and waits up to five minutes for that, so an app that starts slowly has time. An address that opened a page before and gives an error (400 or higher) at the end of that time does not count, although it answers. If one does not answer as it did, HIAB starts the previous container again, on the network it was on, and watches whether it stays up. The notification has the reason, and says so if the app is down now. HIAB does not try that app again by itself. An app that did not work before the move is moved without waiting for it to work, and the release says so.

A setting you saved and did not deploy can be what changes the answer: with a login switched on, a page that opened answers 401. HIAB cannot tell that from a fault, so that move fails too. Deploy the app to move it. When you deploy an app yourself, HIAB does not compare the answers.

**Settings → Infrastructure → App networks** lists the apps that have not moved with what each one waits for, the ones that failed and why, and the ones that moved in the last seven days. An app that is down moves when you press **Start** on its page, and an unhealthy one once it is healthy. When you have solved the cause of a failed move, press **Move again**, or deploy the app. No app with a domain or a TCP route moves while Traefik has to be replaced and that fails, for example because another program has port 443. The list says so with Docker's reason, and the moves go on by themselves afterwards. The list is gone when there is nothing left to move.

#### Containers and networks that are not HIAB's

A container of your own on `homelab-iab-internal` can no longer reach an app once it has moved, by name or by address. Give it the app's public address, or connect it to `homelab_tenant_<space>`.

HIAB does not move an app by itself while its container is on a network that HIAB did not put it on, because the new container would not be on it. That is a network you connected by hand, or the old network of a space whose slug was changed. The list names the network. Disconnect the app from it, or deploy the app if it can do without.

#### Apps that use an app in another space

An app that reached one in another space by its container's name can no longer do so after either has moved. Neither can one that used HIAB itself or HIAB's databases by name.

When the environment variables or the command of an app have such a name in them, HIAB moves neither it nor the app it names by itself. That holds whatever state either is in: running, stopped, crashed or without a container. The list shows them as **Not moved**, or as **Down** with what to change first.

They move once the name is gone from the settings. Use one of these in its place:

- **The other app's public address.** An app that speaks HTTP gets one from a domain. With **SSO** in front of it, another app is sent to the sign-in page instead.
- **A TCP route**, for a database or anything else that does not speak HTTP. It takes connections on port 443 with TLS and the server name of the route, so whatever connects has to support that. For Postgres that is `sslmode=require` and port 443.
- **The other app installed again in the same space.** HIAB cannot put an installed app in another space, and does not take its data along.

HIAB's databases are not meant for apps, and nothing takes the place of their names.

Deploying one of the two by hand, or pressing **Start** on it, moves it too, and the name stops working then. If the app does not come up without it, the error says which name that is.

HIAB cannot see a name in a file inside a volume, so no message says which app such a name belongs to. An app that needs the other one to start then fails its move:

- If the other app has moved before it, the previous container cannot start again either. The notification says that the app is down. Look in its log for the name, change the address in that file, then press **Start**.
- If the other app has not moved yet, the previous container runs again. The other app moves after it, and the failed one runs only until it is next stopped. Change the address in that file before you press **Move again**.

An app that runs on its previous container can also go down later, when Docker or the host restarts and the other app has moved in the meantime. HIAB then reports that its container keeps exiting, and says that such a name may be the cause.

### Network addresses

HIAB gives each space and each app with a domain or a TCP route a Docker network of its own. Those networks get their addresses from one range, `172.16.0.0/16`, in two halves:

| For | Addresses | Each network gets | Room for |
|---|---|---|---|
| Apps (`homelab_route_<number>`) | `172.16.0.0/17` | 64 | 512 apps |
| Spaces (`homelab_tenant_<space>`) | `172.16.128.0/17` | 256 | 128 spaces |

With its own settings, Docker takes addresses from `172.17.0.0` up, so it does not use this range by itself. It can when `default-address-pools` in `/etc/docker/daemon.json` includes it. Many apps trust a proxy in `172.16.0.0/12`, where Docker's networks usually are, and this range is in it. So [those apps](#apps-that-ask-for-a-trusted-proxy) keep working.

You can change the range in **Settings → Infrastructure → Network addresses**, which shows both halves, or [before HIAB starts](#choosing-the-range-before-hiab-starts).

This matters because the host sends everything for a Docker network's addresses to that network. If your home network or VPN used the same addresses, the host could not answer your devices there.

Before HIAB makes a network, it reads the networks and the routes of the host, including those of a VPN that runs on the host, and skips what is taken. A VPN that is connected on the host is seen that way. HIAB cannot see everything:

- **Networks behind your router**, such as another VLAN or a VPN that runs on the router. The host has no route for those.
- **A VPN on the host that is not connected**, or that you connect later.

If one of those uses addresses in `172.16.0.0/16`, choose another range. It has to be a private one (inside `10.0.0.0/8`, `172.16.0.0/12` or `192.168.0.0/16`), a `/20` or larger, and may not overlap a network or route of the host. A `/20` has room for 32 apps and 8 spaces. For a range outside `172.16.0.0/12`, first check which proxies [your apps trust](#apps-that-ask-for-a-trusted-proxy).

A new range is for networks made from then on:

- **A space keeps its network** and the addresses it has. Only spaces that get their first app after the change are in the new range. The same goes for spaces from before HIAB had a range: they keep the addresses Docker chose.
- **An app keeps its addresses**, also when you deploy it again. To give it addresses in the new range, **stop the app and start it again**. For an app behind a VPN container, stop and start the VPN container.

When a half has no free addresses, or HIAB cannot read the routes, a deploy that needs a new network fails and says what is in the way. The app that was running keeps running. Another app in a space that has its network needs none for the space. While this lasts, no app with a domain or a TCP route [moves](#apps-from-an-earlier-version): each stays on the network it was on. The moves go on by themselves once there are free addresses, for example because you chose another range. **Look again now** under **App networks** does not wait for that.

HIAB reads the routes with a small container on the host's network, `alpine:3.20`, which it removes at once. It keeps what it read for five minutes, and gives up after half a minute without an answer. After a read that failed it waits a minute before the next one, unless you deploy an app.

On Docker Swarm these are overlay networks, which add no route to the host. Docker chooses their addresses, and the setting is not shown.

#### Choosing the range before HIAB starts

After an upgrade HIAB [moves apps from an earlier version](#apps-from-an-earlier-version) before you can open Settings. To choose the range before that, set it in `.env` before the upgrade. On a new install you can do the same before the first start:

```bash
HOMELAB_NETWORK_RANGE=10.60.0.0/16
```

Do this when one of these uses addresses in `172.16.0.0/16`:

- **A VLAN or VPN behind your router**, or a VPN on the host that is not connected at that moment. HIAB cannot see those.
- **A route on the host for all of the range, or for a whole half of it.** To see them, run `ip route` on the host. Each line starts with the addresses it is for. HIAB skips one for a smaller part, such as `172.16.4.0/24`, without this. One such as `172.16.0.0/12` leaves nothing to skip to. If it takes the half for apps (`172.16.0.0/17`), no app moves, and deploying one that needs a network of its own fails. If it takes the half for spaces (`172.16.128.0/17`), the first app in a new space cannot be deployed.

**A range outside `172.16.0.0/12`, such as `10.60.0.0/16`, can open an app to everyone without a password.** Before you upgrade, [check which proxies your apps trust](#apps-that-ask-for-a-trusted-proxy).

HIAB checks the range against the networks and routes of the host, as it does in Settings, and then saves it there. Once setup is finished, the range that is saved counts, and the variable no longer does: change it in Settings from then on.

When the range cannot be used, or overlaps something the host has, HIAB makes no network for an app or a space and moves no app. Your apps keep running on the network they were on, and deploying one with a domain or a TCP route fails with the reason. **Settings → Infrastructure → Network addresses** and `docker logs homelab` say what is wrong. Correct it in `.env` and run `docker compose -f docker-compose.prod.yml up -d` again, or save a range in Settings. If the range only overlapped something that is gone by now, the moves start by themselves after a few minutes.

#### Apps that ask for a trusted proxy

Some apps use the visitor's address or name that Traefik passes on only when they are told which addresses to trust. Traefik reaches an app from the app's own network. So trust:

- **On plain Docker**, the half of the range for apps: `172.16.0.0/17`, unless you changed the range. Settings shows it next to **For apps**, and **New Deployment** suggests it for settings such as `TRUSTED_PROXIES` and `REAL_IP_FROM`.
- **On Docker Swarm**, the subnet of the app's own network. `docker network inspect homelab_route_<number>` shows it.

Don't trust the whole range. Other containers in the app's space reach it from the other half, and could then pass themselves off as Traefik.

If Docker was given address pools of its own that start at `172.16.0.0`, a space from before HIAB had a range can be in the half for apps. Settings then says so next to **For apps**, and **New Deployment** suggests nothing, because every container in that space could pass itself off as Traefik. The apps work as before. To have a half you can trust, choose another range and [give the app an address in it](#network-addresses).

HIAB does not change what an app already has. An app that trusts `172.16.0.0/12`, which **New Deployment** suggested for some apps in an earlier version, keeps working in the default range. To keep other containers in its space from passing as Traefik, change the value to the half for apps and deploy the app.

**With a range outside `172.16.0.0/12`,** such an app no longer trusts Traefik, and takes it for the visitor. An app that asks no password of visitors from a private address then asks none of anybody. So before you choose such a range, look at what your apps trust, and add the half for apps there. HIAB cannot see it when an app keeps that in its own settings, as qBittorrent does. qBittorrent separates two ranges with a semicolon, as in `172.16.0.0/12;10.60.0.0/17`. With a comma it trusts neither.

### When Docker runs out of network addresses

Every other network takes a range of addresses out of a fixed supply of Docker's: HIAB's own, those of spaces that [keep the addresses they had](#network-addresses), and networks that are not HIAB's. With Docker's own settings that is enough for about 30 networks. New spaces and apps do not count, except on Docker Swarm. When there is none left, Docker makes no more of those networks and says:

```
all predefined address pools have been fully subnetted
```

To make room, delete networks you no longer need with `docker network rm`, or give Docker smaller ranges and more of them, in `/etc/docker/daemon.json` on the host:

```json
{
  "default-address-pools": [
    { "base": "10.200.0.0/16", "size": 24 }
  ]
}
```

This allows 256 networks. Choose a `base` that nothing else on your home network or VPN uses, and that is not HIAB's range for networks. If the file already has settings, add this one to them.

Restart Docker to apply it, with `sudo systemctl restart docker` on most systems. **That stops every running container on the host.** Your apps start again by themselves, except one that you gave [a restart policy](using.md#when-an-app-stops-by-itself) of **Never** or **On failure**. Networks that exist keep their addresses. HIAB never changes this file itself.

On Docker Swarm, spaces and apps use overlay networks. Those have a supply of their own, which is set when the swarm is made, with [`docker swarm init --default-addr-pool`](https://docs.docker.com/reference/cli/docker/swarm/init/).

## Domains and DNS

**Domains** has three tabs: zones, domains and records.

![The Domains tab, listing five apps with their hostname, certificate and authentication](images/domains.png)

Connect your providers in **Settings → DNS & Domains**:

| | Providers | What HIAB does with it |
|---|---|---|
| **Registrar** | Cloudflare, Namecheap | Keeps your list of domains in sync |
| **Public DNS** | Cloudflare | Creates records for public apps |
| **Internal DNS** | UniFi, Pi-hole | Creates records that point devices at home to the host's own address |

HIAB creates an app's records as part of deploying it, once the app is healthy. Without a provider, use the wildcard record from [Requirements](requirements.md#a-domain).

When you delete an app, HIAB deletes its records at the provider before it stops anything. A name that another app also answers on stays. If the provider refuses, or cannot be reached, HIAB keeps the app and its data and shows the provider's reason. To delete the app anyway, set that provider to **None** first. Its records then stay where they are, and the Activity page names each one.

On the **DNS Records** tab you can add records of your own. Each provider takes these types:

| Provider | Record types |
|---|---|
| Cloudflare | A, AAAA, CNAME, TXT, NS |
| UniFi | A, AAAA, CNAME, TXT, and SRV and MX on Network 10.1 or later |
| Pi-hole | A, CNAME |

UniFi keeps no TTL for TXT, SRV and MX records. A record of another type is saved in HIAB and marked **Not published**. Deleting a record on this tab does not delete it at the provider.

Some records are kept in step by HIAB itself. They show what they belong to, and cannot be edited or deleted by hand.

**Record address**, in **Settings → DNS & Domains**, is the host address that records point to. HIAB detects it. Pick another one if the host has several networks and the detected one is wrong.

## Certificates

Traefik gets one certificate for the base domain and everything one level below it, from Let's Encrypt. The challenge is a DNS record at **Cloudflare**; there is no HTTP challenge.

HIAB uses the first Cloudflare token it finds:

1. `TRAEFIK_DNS_API_TOKEN` in the environment
2. **ACME DNS API token** in Settings → DNS & Domains
3. **Cloudflare API token**, on the same page

You need the second one only when the third cannot edit DNS records. The page shows which one is in use.

### No certificate yet

Work down this list. Once Traefik runs, plain HTTP works without a certificate.

| What you see | What to do |
|---|---|
| Port 80 does not answer at all | HIAB has no Cloudflare token, so there is no Traefik. Add one. |
| **Domains** says certificates are on hold | Set the ACME email in Settings → DNS & Domains → TLS certificates. |
| The base domain does not resolve | Add its DNS record. HIAB waits for it, because Let's Encrypt allows only five failed attempts an hour for a hostname. |
| All of those are done | Look in `docker logs homelab-traefik`. If it is waiting for the DNS record to spread, see the `TRAEFIK_DNS_*` [variables](configuration.md#certificates). |
| HTTPS works for HIAB, but not for one app | The app was deployed while certificates were on hold. Deploy it again. The same goes for the [private registry](using.md#private-registries). |

HIAB checks only that the base domain resolves, not where to. Behind a home router the public record is never the host's own address.

### HTTPS is turned on for good

As soon as HIAB sees a valid certificate on the base domain, it redirects HTTP to HTTPS. It does not go back by itself. A certificate that later expires or fails to renew raises an alarm, and the redirect stays.

To undo it, turn off **Settings → General → HTTPS → Enforce HTTPS**.

### How certificates are watched

Traefik orders and renews them. Every six hours, and when you press **Re-check TLS** on the Domains page, HIAB connects to each domain and records what it is served.

| Status | Meaning |
|---|---|
| Pending | It has never served a valid certificate |
| Active | It serves a valid one; the page shows when it expires |
| Failed | It served a valid one before, and does not now |

A failure is logged and shown on the Activity page at every check until it is solved.

### Changing the ACME email

Let's Encrypt keeps the account under the address it was first registered with. A later change does not move that account.

An install from before this setting existed takes over the address of the account it already has. If the stored account cannot be read, HIAB leaves the running Traefik alone, and the Domains page shows an `acme_account_…` error. Setting the ACME email solves it.

### Other wildcard domains

**Settings → General → Additional wildcard certificates** adds more, such as `*.lab.example.com`. The Cloudflare token needs access to each zone.

## Holding pages

When an app is stopped, starting or being updated, its hostname shows a holding page that reloads when the app is back. The page does not name the app or say what went wrong, because anyone who can resolve the hostname can see it.

By default Traefik also shows one for errors 502 and 504. An app's own error pages are left alone.
