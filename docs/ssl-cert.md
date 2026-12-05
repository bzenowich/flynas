# TLS certificates for FlyNAS

Status: options and recommendation (2026-12-05). Nothing below is built yet.

## 1. The problem

`install.sh` makes a self-signed P-256 certificate (`CN=flynas`, 10 years) in
`/usr/local/flynas/ssl/{cert,key}.pem`, and `conf/nginx.conf` serves it on :443.
Every browser shows a warning, and on phones that costs more than a click:

- A PWA can't be installed from a page with certificate errors. That rules out
  the Drive "Add to Home Screen" install, its service worker and its share
  target (storage-design.md §7).
- iOS Safari keeps warning, and fetch/WebSocket from the app can fail.
- Users learn to click through warnings, which defeats the point of TLS.

The certificate has to be trusted for a name that resolves to a **LAN address**
(the Pi is 192.168.25.194), and ideally without opening any inbound port.

## 2. How other vendors handle it

| Vendor | Approach | Notes |
|---|---|---|
| **Firewalla** | Avoids local HTTPS for management. The mobile app pairs with the box by scanning a QR code and then talks to it over an end-to-end encrypted channel, relayed through Firewalla's cloud when off-LAN. The web version (my.firewalla.com) is a vendor-hosted page with a normal public certificate that reaches the box through the same relay. | Trust comes from the QR pairing, not from X.509. Needs an app and a vendor-run relay. (From memory of the product; not verified against Firewalla docs.) |
| **eero, Google/Nest Wifi** | Same idea: app plus cloud, no local admin web UI. | |
| **Plex** | Each server gets a real public wildcard certificate for `*.<server-hash>.plex.direct`. Plex's public DNS maps `192-168-25-194.<hash>.plex.direct` to `192.168.25.194`, so the browser trusts the certificate while the traffic stays on the LAN. | The cleverest option. Plex runs the DNS zone and a deal with a public CA. Breaks on routers with DNS-rebinding protection, which drop public names that resolve to private IPs. |
| **Synology, QNAP** | Self-signed by default. A built-in Let's Encrypt client for a vendor-run DDNS name (`*.synology.me`, myQNAPcloud), plus a vendor relay for remote access (QuickConnect). | |
| **UniFi OS** | Self-signed on the LAN, remote access through unifi.ui.com, custom certificate import. | |
| **TrueNAS, pfSense, OPNsense** | Self-signed by default, a built-in ACME client using the DNS-01 challenge with provider plugins (Cloudflare, Route 53, ...), certificate import. | Aimed at users who own a domain. |
| **Home Assistant** | Self-signed, or a Let's Encrypt add-on (DuckDNS or own domain), or the paid Nabu Casa cloud remote. | |

Almost nobody asks users to install a private root CA on their phones: it is a
hard sell, and an unconstrained vendor root could impersonate any website.

## 3. Options for FlyNAS

### 3.1 Let's Encrypt via DNS-01 (recommended, primary)

The user enters a name (`nas.example.com`, or a wildcard `*.nas.example.com`)
and a DNS provider API token. FlyNAS proves control of the name by creating a
`_acme-challenge` TXT record, so:

- the NAS needs **no inbound port** and never has to be reachable from the internet;
- renewal is automatic (needed: Let's Encrypt lifetimes are getting shorter, so
  manual renewal stops being practical);
- the LAN name is either a public A record with the private IP
  (`nas.example.com → 192.168.25.194`) or a local override on the router or
  local DNS. With a public record, routers with DNS-rebinding protection need an
  exception for that name.

A wildcard also covers the app VMs as `seafile.nas.example.com` etc. instead of
the `:20001`-style ports, and keeps individual hostnames out of the public
Certificate Transparency logs (every name Let's Encrypt signs is logged; a
wildcard logs only `*.nas.example.com`).

Implementation: **acme.sh** (POSIX shell, runs on DragonFly, ~150 DNS providers)
or lego (single Go binary; would need a cross-built arm64 DragonFly binary).
acme.sh is the better fit: no build, and it is a shell script we can read. Cron
runs it daily; a `--reloadcmd` installs the new pair into `ssl/` and does
`service flynas reload`. Keep a P-256 ECDSA key (as today).

### 3.2 Uploaded certificate (cheap, do alongside 3.1)

An admin page to upload a certificate chain plus key (e.g. a wildcard from
work, or one issued elsewhere). Validate that the key matches the certificate
and that the chain parses before swapping files, keep the previous pair, then
reload nginx. No renewal; show the expiry date on the dashboard and warn
30 days ahead.

### 3.3 Local CA with name constraints (fallback: no domain, or offline)

At install, FlyNAS creates its own CA whose X.509 `nameConstraints` permit only
the NAS's own names and addresses (e.g. `flynas.lan`, `192.168.25.194/32`).
Each device installs the CA once (iOS: profile install, then enable full trust
in Settings → General → About → Certificate Trust Settings; Android: Settings →
Security → install CA certificate). Current iOS and Chrome enforce name
constraints, so a stolen CA key can't impersonate other sites; still, the CA key
stays root-only, and the leaf is re-issued when the IP or name changes.

This is the offline / no-domain path, not the default: per-device setup, and
Android apps ignore user-installed CAs unless they opt in (browsers do accept them).

### 3.4 Vendor-run service, Plex/Firewalla style (not recommended)

A FlyNAS-run `*.<device-id>.flynas.example` zone with per-device certificates,
or an app plus relay. Only worth it for a product with many users who don't own
domains: it means operating DNS, an issuance service and possibly a relay, plus
the DNS-rebinding problem. Revisit if FlyNAS ever ships to non-technical users.

## 4. DNS providers and API tokens

DNS-01 needs a provider with an API the NAS can call. The token sits on the NAS,
so the narrower its scope, the better.

### 4.1 Namecheap (registrar and current DNS host)

Namecheap has a DNS API, but it is a poor fit for a NAS:

- **Eligibility:** API access is gated. A third-party summary says 20+ domains,
  or a $50+ balance, or $50+ spent in the last 2 years; Namecheap's API FAQ has
  the official list.
- **IPv4 allowlist:** every call must come from an allowlisted IPv4 address. A
  home connection with a changing public IP breaks renewals.
- **No scoping:** the API key covers the account (domain management included),
  not just DNS for one zone.
- **Whole-zone writes:** `setHosts` replaces all records of a domain, so each
  renewal rewrites the whole zone.

### 4.2 Free providers with proper tokens

| Provider | Notes |
|---|---|
| **Cloudflare** (free plan) | Very reliable; scoped tokens ("Edit zone DNS", one zone) are standard and well supported by acme.sh (`dns_cf`, `CF_Token`, `CF_Zone_ID`). The whole domain's DNS moves to Cloudflare; the free plan can't take just a subdomain. |
| **deSEC** (desec.io) | Free, Berlin non-profit, DNSSEC by default. Tokens can be restricted (I believe to specific domains and record types; check the docs). Accepts any domain or subdomain, so it can host just a challenge zone. acme.sh, certbot, lego and Caddy support it. Unused tokens can expire; regular renewals keep it alive. |
| **Hurricane Electric** (dns.he.net) | Free, per-record dynamic update keys. Older and plainer. |

### 4.3 Moving DNS to Cloudflare without transferring the domain

Cloudflare's onboarding advertises its own registrar, but a transfer is
optional. Namecheap stays the registrar; only the nameservers change:

1. In Cloudflare, add the domain on the **Free** plan; it scans and imports the
   existing records.
2. Compare the import against Namecheap's Advanced DNS list. The scan can miss
   records; check mail records (MX, SPF/DKIM/DMARC TXT) in particular.
3. Before switching, **turn off DNSSEC at Namecheap** if it is on, and wait;
   otherwise the old DS record won't match Cloudflare's servers and the domain
   stops resolving. Re-enable DNSSEC in Cloudflare afterwards and add its DS
   record at Namecheap.
4. Set every imported record to **DNS only** (grey cloud) to keep current
   behaviour; the orange-cloud proxy breaks non-HTTP services such as SSH. The
   NAS record must be DNS only in any case (private IP).
5. At Namecheap: Domain List → Manage → Nameservers → **Custom DNS**, enter the
   two `*.ns.cloudflare.com` names. Activation takes minutes to hours.
6. Namecheap-only features (free email forwarding, URL Redirect records) stop
   working; replace them with Cloudflare Email Routing or redirect rules.
7. Create the token: My Profile → API Tokens → Create Token → "Edit zone DNS"
   template, limited to that one zone.

Moving a less important domain is a fine way to start.

### 4.4 Keep Namecheap DNS: CNAME the challenge to a delegated zone

Let's Encrypt follows CNAMEs when it looks up `_acme-challenge`. So the real
zone can stay at Namecheap, untouched by the NAS:

1. Once, by hand at Namecheap:
   `_acme-challenge.nas.example.com  CNAME  _acme-challenge.nas.<zone at deSEC>`
   (a free `*.dedyn.io` name or a small zone you create there).
2. FlyNAS holds only the deSEC token for that challenge zone; each renewal
   writes the TXT record there (acme.sh `--challenge-alias`).
3. A leaked token can't change real records; at worst it lets someone issue
   certificates for that one name.

The same CNAME covers the wildcard `*.nas.example.com`.
`nas.example.com → 192.168.25.194` stays a normal record at Namecheap (or a
router override).

## 5. Recommendation

1. Build 3.1 (acme.sh DNS-01) with Cloudflare or deSEC as the first two tested
   providers; support the challenge-alias setup of 4.4 from the start.
2. Add 3.2 (upload) at the same time: small, and covers corporate wildcards.
3. Keep the self-signed certificate as the install default until one of those is
   configured; add 3.3 (constrained local CA) later for no-domain users.
4. Skip 3.4.

For the developer's own setup: one Namecheap domain, either moved to Cloudflare
(4.3) or kept with the deSEC challenge alias (4.4), name `nas.<domain>` or the
wildcard `*.nas.<domain>`.

## 6. Implementation sketch

- `tools/acme/` (or a vendored, pinned, sha256-checked acme.sh like
  `tools/luals/install.sh`) installed to `/usr/local/flynas/acme/`, owned by root.
- Token stored root-only (`/usr/local/flynas/acme/account.conf`, mode 600), never
  logged or returned by the API; the UI shows only "token set".
- Setup and renewal run through the setuid helper (`flynas-helper.c`, new
  `cert-issue` / `cert-renew` verbs), not as `www`.
- New pair written to `ssl/*.new`, verified (`openssl x509 -noout`, key match),
  renamed into place atomically, then `service flynas reload`; the old pair is
  kept as `ssl/*.prev`.
- Daily cron (`/etc/periodic` or root crontab) with jitter; failures raise a
  FlyNAS notification; dashboard shows issuer and expiry.
- Admin UI: Settings → Certificate: provider, token, name(s), wildcard yes/no,
  challenge alias, "Issue now", upload, current status.
- HTTP :80 keeps redirecting to HTTPS; once a real certificate is installed,
  consider HSTS for that name (not for the IP).
- Tests: on h2dev against Let's Encrypt **staging** only (rate limits), with a
  test subdomain; unit-test the swap/rollback without the network.

## Sources

- [Namecheap API documentation](https://www.namecheap.com/support/api/intro/)
- [Namecheap API FAQ](https://www.namecheap.com/support/knowledgebase/article.aspx/9739/63/api-faq/)
- [EasyDMARC: Namecheap DNS integration (eligibility summary)](https://support.easydmarc.com/knowledge-base/namecheap-dns-integration)
- [acme.sh DNS API wiki](https://github.com/acmesh-official/acme.sh/wiki/dnsapi)
- [lego: Cloudflare provider](https://go-acme.github.io/lego/dns/cloudflare)
- [cert-manager: Cloudflare DNS-01](https://cert-manager.io/docs/configuration/acme/dns01/cloudflare/)
- [deSEC certbot plugin](https://github.com/desec-io/certbot-dns-desec)
- [lego: deSEC provider](https://pkg.go.dev/github.com/go-acme/lego/v4/providers/dns/desec)
