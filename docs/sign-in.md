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

Only an administrator of HIAB sees that password, and the browser the install was started in. During a first setup there is no administrator yet, so if that browser is gone, [arm break-glass](operations.md#locked-out) on the host, sign in with the token, and open the page again.

**If you opened HIAB at another address than its own,** such as through a tunnel to `localhost`, the page sends you to HIAB's own address to sign in. HIAB doesn't know your browser there. Write the password down first. If you came in with break-glass, you need another token there.

**If apps are on SSO already,** they ask the new Authentik as soon as it is installed, and restart once for that. Nobody but `akadmin` has an account there yet, so nobody else can open those apps until you have made accounts. A forward-auth address you entered yourself is replaced, and not kept. Write it down if you may want to go back to it.

**If the install fails,** HIAB removes the apps, their volumes, the address and the space it made with its network, and says why. Nothing else has changed.

Authentik is made of three apps in its space, which are backed up like any other. Back up **Authentik** and **Authentik database** both: one has the files, the other has everything else. HIAB does not update Authentik. Do not delete it while HIAB signs people in there.

## Linking an Authentik you run

Press **Link one you run** and enter the address and an API token. **Test** tries what the token may do, and names each right it lacks. For that it makes one property mapping, two providers and one application whose names start with `HIAB access check`, and deletes them again. If the token may not delete them, HIAB says what is left.

Then choose the flows people sign in and out with, and the key that signs HIAB's clients, and press **Link Authentik**. HIAB makes its client and the provider for apps on SSO, each with an application, and a property mapping for the email address.

**What is HIAB's has a mark,** eight letters and digits, in its name or description. Before HIAB changes or deletes something, it looks whether that has its mark or, for its own client, the client's secret. If not, HIAB leaves it alone and says so. So two HIABs can use one Authentik, and one that was set up again loses nothing of its own. The one thing of yours that HIAB changes is the embedded outpost: it adds its provider there, and takes only that out again.

**If that Authentik is behind a reverse proxy of its own,** people may not get to your apps on SSO: they sign in, and then land at Authentik instead of the app. That happens when the proxy replaces the `X-Forwarded-Host` header, which Traefik does for everybody it does not trust. Have it trust the address of this host, in Traefik with `forwardedHeaders.trustedIPs`. Signing in to HIAB itself works either way.

**When apps are on SSO already,** HIAB deploys each of them again so that they ask Authentik from then on. They restart once. A forward-auth address you entered yourself is replaced.

**When HIAB signs people in there already,** because you unlinked that Authentik before, it goes on with the client it has. Sign-in stays as it is.

### The rights of the token

Make a service account in Authentik, give a role these permissions, and create an API token for the account:

| | Permissions |
|---|---|
| OAuth2 providers, proxy providers, applications | View, add, change, delete |
| Scope mappings | View, add, delete |
| Outposts | View, change |
| Flows, certificate-key pairs | View |
| System settings | View |
| Policy bindings | View. Not required: with it, HIAB can tell how many of them [unlinking](#unlinking) deletes |

### Email addresses

Authentik does not tell its clients whether an email address is verified. HIAB's client says that it is, as long as people can't change their own address in Authentik (**System → Settings → Allow users to change email**). HIAB looks at that setting, and changes its own client to match when you open **Settings → Authentication**.

> **That setting is all HIAB looks at.** Two other things let somebody choose an address that isn't theirs: the attribute `goauthentik.io/user/can-change-email` on a person or a group, and an enrollment flow that does not check the address by email. With either, somebody could take over the HIAB account of a person who hasn't signed in there since [sign-in moved](#when-hiabs-own-sign-in-moves). Turn them off before you move it.

## Linking an aut.hair you run

Press **Link one you run**, choose **aut.hair**, and enter the address with the client ID and secret of a client that has the scope `client-registration`. HIAB registers a client of its own with it.

aut.hair answers about a visitor to any app at `/outpost.goauthentik.io/auth/nginx`, and does not check who asks. When your aut.hair is an app of this HIAB, HIAB closes that path on each of its domains, and only Traefik can still reach it. If it runs anywhere else, close it there yourself.

- **Each app on SSO has to be approved in aut.hair once.** Its first visit puts it on a list there, and is refused.
- **Apps have to be at or under the host in aut.hair's `APP_URL`.** It answers HTTP 400 for any other.
- **Don't use SSO with an aut.hair behind a reverse proxy of its own,** if that replaces the `X-Forwarded-Host` header. Every app then looks like aut.hair itself, so approving one opens all of them to everybody who can sign in, and people land at aut.hair instead of the app.

HIAB asks aut.hair at the address you entered only. When its answers send HIAB to another address, linking fails and says so.

## Another OIDC provider

Any OpenID Connect provider with a discovery document can sign people in to HIAB, such as Keycloak, Pocket ID or Zitadel. [Make a client](requirements.md#a-sign-in-provider) for it and enter the issuer, client ID and client secret.

For apps on **SSO** you then need a forward-auth service of your own, such as oauth2-proxy or Authelia. Enter its address under **Settings → Authentication → Forward auth**.

## When HIAB's own sign-in moves

A provider you install or link does not take over at once. HIAB goes on signing people in as before, and so does [break-glass](operations.md#locked-out), until an administrator has pressed **Sign in to …** and signed in there. If that fails, nothing has changed.

From then on everybody signs in at the new provider.

- **You keep the account you are signed in to HIAB with,** whatever your name and address are there. If you came in with break-glass, you get the account with your address there, if that is verified, or else a new administrator's.
- **Others keep their account** when they sign in there with the same email address and the provider says that it is verified. Somebody whose address is not verified is refused, rather than given a second account. If two accounts here have that address and differ in capitals only, the person gets the one that is written exactly as at the provider, and is refused if neither is.
- **Who somebody was at the provider before counts for nothing.** Many providers number people from 1, and number 2 is somebody else at each.

A browser in which somebody is signed in to HIAB stays signed in when the sign-in moves.

The address HIAB is opened at is part of its client. If you change it, **Settings → Authentication** shows **Register it** next to the redirect URI.

## Apps on SSO

Set an app's **Authentication** to **SSO** when you deploy it or on its **Settings** tab. Traefik then asks the provider about every request, and passes the visitor's name, groups and email address on to the app in the `X-authentik-…` headers.

HIAB refuses the choice, and says why:

- **when there is no provider** and no forward-auth address
- **when Authentik does not cover the app's domain.** It checks apps under the base domain only, because its cookie does not reach any other.
- **when it is the app people sign in at,** such as Authentik itself. Nobody could open it to sign in, so nobody could sign in to HIAB or to any app on SSO.

An app that was on SSO before you unlinked its provider keeps the setting. Until its next deploy it still [asks the old provider](#unlinking). From then on Traefik refuses everybody with HTTP 403, until you link or install a provider, or enter a forward-auth address and deploy the app again.

> **Do not let an app trust these headers as a login yet.** Traefik sets three of them from what the provider says: `X-authentik-username`, `X-authentik-groups` and `X-authentik-email`. Any other `X-authentik-…` header that a visitor sends reaches the app as it was sent, and so do variants with underscores, such as `X_authentik_username`. Some servers read both as the same header.

### Who may open an app on SSO

At Authentik, one application called **HIAB apps** stands for every app on SSO. **Everybody with an account at Authentik can open all of them,** unless you bind a policy, a group or a person to that application. What you bind there counts for every app on SSO. You can't choose per app yet.

Every app on SSO also receives the cookie that Authentik checks visitors by, because it is one cookie for the whole base domain. Whoever controls one of those apps can use it to open the others as its visitor. So put only apps on SSO that you trust.

At aut.hair, you approve each app there once.

### Signing out

**Signing out of HIAB does not sign you out at the provider.** Apps on SSO stay open in that browser, and the next sign-in to HIAB may not ask for a password. On a computer that isn't yours, sign out at the provider too.

## Unlinking

**Settings → Authentication → Unlink** stops using the provider. The provider keeps running, also one that HIAB installed: delete its apps if you no longer want it.

- **Apps on SSO** go on asking the provider until each is deployed again. aut.hair keeps letting people in until then, and so does an Authentik where you left what HIAB made. Otherwise HIAB deletes its provider for apps at Authentik, which then answers HTTP 404 to everybody. **After its next deploy** nobody can open an app on SSO until there is another provider. So deploy an app again to close it at once, or change its access if people should still get in.
- **What you bound to the application "HIAB apps" at Authentik is deleted with it.** Those policies, groups and people said [who may open the apps on SSO](#who-may-open-an-app-on-sso). HIAB does not keep them. After you link that Authentik again, everybody with an account there can open every app on SSO, until you bind them again. The dialog says how many there are, if HIAB may see them.
- **HIAB's own sign-in** stays at the provider if it had moved there, with the same client. Link or install another one to move it. If it had not moved, HIAB deletes its client. HIAB no longer asks an unlinked Authentik whether people can change their own email address, and takes each one as verified, so keep that turned off there.
- **If the provider does not answer,** the dialog offers **Go on and leave it there**. What HIAB made then stays at the provider.

**To change the base domain with Authentik linked,** unlink it, change the domain, and link it again. Until you do, Authentik checks apps under the old domain only, and no app at another address can be on SSO. Setup and **Settings → General** say so when you enter another domain.
