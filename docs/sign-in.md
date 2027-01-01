# Sign-in

HIAB has no passwords of its own. A sign-in provider says who somebody is, for HIAB itself and for every app you set to **SSO**.

- [Installing Authentik](#installing-authentik)
- [Linking an Authentik you run](#linking-an-authentik-you-run)
- [Linking an aut.hair you run](#linking-an-authair-you-run)
- [Another OIDC provider](#another-oidc-provider)
- [When HIAB's own sign-in moves](#when-hiabs-own-sign-in-moves)
- [Apps on SSO](#apps-on-sso)
- [Unlinking](#unlinking)

| | HIAB's own sign-in | Apps on SSO |
|---|---|---|
| **Authentik**, installed by HIAB or linked | Yes, with a client that HIAB makes | Yes |
| **aut.hair**, linked | Yes, with a client that HIAB makes | Yes |
| **Another OIDC provider** | Yes, with a client that you make | Only with a forward-auth service of your own |

You choose one in the setup wizard, or later in **Settings → Authentication**. HIAB uses one provider at a time.

## Installing Authentik

Press **Install a provider**. HIAB asks for an address under the base domain, a space, and the email address of Authentik's first administrator. It then installs Authentik 2026.11.1 with its own PostgreSQL, and sets it up:

- an account for HIAB in Authentik, called `hiab`, [with only the rights it needs](#the-rights-of-the-token)
- a client for signing in to HIAB, called `homelab-hiab`
- a provider that checks every app on SSO under the base domain, on Authentik's embedded outpost

The install needs a certificate, because nobody can sign in at Authentik without one. So HIAB needs its [Cloudflare token](requirements.md#a-cloudflare-api-token) and the base domain in DNS, and asks for the email address certificates are registered with if it has none. The install waits up to ten minutes for the certificate.

**When it is done,** the page shows the first password of Authentik's administrator `akadmin`. Write it down: HIAB forgets it once somebody has signed in to HIAB there.

**If the install fails,** HIAB removes the apps, their volumes, the address and the space it made, and says why. Nothing else has changed.

Authentik is made of three apps in its space, which are backed up like any other. Back up **Authentik** and **Authentik database** both: one has the files, the other has everything else. HIAB does not update Authentik. Do not delete it while HIAB signs people in there.

## Linking an Authentik you run

Press **Link one you run** and enter the address and an API token. **Test** tries what the token may do, and names each right it lacks. For that it makes one property mapping, two providers and one application called `HIAB access check`, and deletes them again.

Then choose the flows people sign in and out with, and the key that signs HIAB's clients, and press **Link Authentik**. HIAB makes the same three things there as for an Authentik it installs, without the account. It never changes or deletes anything it did not make, with one exception: it adds its provider to the embedded outpost, and takes only that out again.

**When apps are on SSO already,** HIAB deploys each of them again so that they ask Authentik from then on. They restart once.

### The rights of the token

Make a service account in Authentik, give a role these permissions, and create an API token for the account:

| | Permissions |
|---|---|
| OAuth2 providers, proxy providers, applications | View, add, change, delete |
| Scope mappings | View, add, delete |
| Outposts | View, change |
| Flows, certificate-key pairs | View |
| System settings | View |

### Email addresses

Authentik does not tell its clients whether an email address is verified. HIAB's client says that it is, as long as people can't change their own address in Authentik (**System → Settings → Allow users to change email**). HIAB looks at that setting and changes its own client to match.

## Linking an aut.hair you run

Press **Link one you run**, choose **aut.hair**, and enter the address with the client ID and secret of a client that has the scope `client-registration`. HIAB registers a client of its own with it.

aut.hair answers about a visitor to any app at `/outpost.goauthentik.io/auth/nginx`, and does not check who asks. When your aut.hair is an app of this HIAB, HIAB closes that path on its public address, and only Traefik can still reach it. If it runs anywhere else, close it there yourself.

## Another OIDC provider

Any OpenID Connect provider with a discovery document can sign people in to HIAB, such as Keycloak, Pocket ID or Zitadel. [Make a client](requirements.md#a-sign-in-provider) for it and enter the issuer, client ID and client secret.

For apps on **SSO** you then need a forward-auth service of your own, such as oauth2-proxy or Authelia. Enter its address under **Settings → Authentication → Forward auth**.

## When HIAB's own sign-in moves

A provider you install or link does not take over at once. HIAB goes on signing people in as before, and so does [break-glass](operations.md#locked-out), until an administrator has pressed **Sign in to …** and signed in there. If that fails, nothing has changed.

From then on everybody signs in at the new provider. People keep their account in HIAB when they sign in with the same email address and the provider says that it is verified. Somebody whose address is not verified is refused, rather than given a second account.

The address HIAB is opened at is part of its client. If you change it, **Settings → Authentication** shows **Register it** next to the redirect URI.

## Apps on SSO

Set an app's **Authentication** to **SSO** when you deploy it or on its **Settings** tab. Traefik then asks the provider about every request, and passes the visitor's name, groups and email address on to the app in the `X-authentik-…` headers.

HIAB refuses the choice, and says why:

- **when there is no provider** and no forward-auth address
- **when Authentik does not cover the app's domain.** It checks apps under the base domain only, because its cookie does not reach any other.

An app that was on SSO before its provider went away keeps the setting, and can't be opened until there is one.

> **Do not let an app trust these headers as a login yet.** Traefik replaces the ones a visitor sends under the exact names, but lets through variants with underscores, such as `X_authentik_username`. Some servers read both as the same header.

## Unlinking

**Settings → Authentication → Unlink** stops using the provider. The provider keeps running, also one that HIAB installed: delete its apps if you no longer want it.

- **Apps on SSO** can't be opened until there is another provider. With aut.hair, that is from their next deploy on.
- **HIAB's own sign-in** stays at the provider if it had moved there, with the same client. Link or install another one to move it. If it had not moved, HIAB deletes its client.
- **If the provider does not answer,** the dialog offers **Go on and leave it there**. What HIAB made then stays at the provider.

To change the base domain with Authentik linked, unlink it, change the domain, and link it again.
