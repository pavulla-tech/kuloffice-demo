# Moving the dev stack to kulpay.alternative.co.mz (2026-11-30)

The stack moves from `*.kulpay.pavulla.com` to `*.kulpay.alternative.co.mz`. The old names
stay, for good:

- **API names keep serving, never redirected:** `core.` (KulOffice), `auth.` (Keycloak),
  `gateway.`, `mgnt.` and `qr.` (printed codes, app links). Installed apps, POS terminals,
  partners and links already sent call them; a redirect breaks API calls.
- **Page names redirect permanently** to the same path on the new domain: `app.`, `portal.`,
  `testes.`, `panel.`, `console.qr.`, `sim.`, and `site.` (to the new root).

| Old | New |
| --- | --- |
| app.kulpay.pavulla.com | app.kulpay.alternative.co.mz |
| auth.kulpay.pavulla.com | auth.kulpay.alternative.co.mz |
| core.kulpay.pavulla.com | core.kulpay.alternative.co.mz |
| portal.kulpay.pavulla.com | portal.kulpay.alternative.co.mz |
| qr.kulpay.pavulla.com | qr.kulpay.alternative.co.mz |
| console.qr.kulpay.pavulla.com | console.qr.kulpay.alternative.co.mz |
| panel.kulpay.pavulla.com | panel.kulpay.alternative.co.mz |
| sim.kulpay.pavulla.com | sim.kulpay.alternative.co.mz |
| testes.kulpay.pavulla.com | testes.kulpay.alternative.co.mz |
| gateway.kulpay.pavulla.com | gateway.kulpay.alternative.co.mz |
| mgnt.kulpay.pavulla.com | mgnt.kulpay.alternative.co.mz |
| site.kulpay.pavulla.com | kulpay.alternative.co.mz (site.kulpay.alternative.co.mz redirects there) |

E-mail stays as it is (`KULPAY_SMTP_FROM`): the sender is tied to the old domain's mail records.

## What changes at the switch

- Keycloak's address, so the tokens' issuer: every session ends and everyone signs in again.
- KulOffice's identity providers move to the new issuer **in place** (same ids, same
  identities). `make init` registers a provider it does not find by its exact issuer: run
  `scripts/domain-kuloffice-idp.sh` **before** anything restarts with the new address, or
  every customer would come back as a new person.
- Links, QR codes, SMS, e-mails and checkout pages are made with the new names from then on.

## Steps (on the server, in the kit's folder)

Each step is checked before the next. Steps 1–3 change nothing for users.

### 0. Look first

```sh
cd ~/kuloffice/deploy && git -C .. pull --ff-only && apachectl -S 2>/dev/null | grep -i kulpay
cd ~/kuloffice/deploy && grep -h '^authenticator' /etc/letsencrypt/renewal/*kulpay.pavulla.com.conf | sort | uniq -c
cd ~/kuloffice/deploy && for h in app auth core portal qr console.qr panel sim testes gateway mgnt site; do printf '%-14s %s\n' $h "$(getent hosts $h.kulpay.alternative.co.mz | cut -d' ' -f1)"; done; getent hosts kulpay.alternative.co.mz
```

Every new name must resolve to this server. Note which Apache file serves
`gateway.kulpay.pavulla.com` (and `kulpay.pavulla.com`, if one does): the kit had no file for the
gateway before `apache/gateway.conf`; compare the live one with it before replacing it.

### 1. Certificates for the new names

With the `apache` authenticator (what step 0 printed):

```sh
cd ~/kuloffice/deploy && for h in app auth core portal qr console.qr panel sim testes gateway mgnt; do certbot certonly --apache -n --keep -d $h.kulpay.alternative.co.mz || break; done
cd ~/kuloffice/deploy && certbot certonly --apache -n --keep -d kulpay.alternative.co.mz -d site.kulpay.alternative.co.mz
```

With `webroot`, use `--webroot -w <the path in the renewal file>` instead of `--apache`.
They renew with the others.

### 2. Apache: both names

```sh
cd ~/kuloffice/deploy && cp apache/*.conf /etc/apache2/sites-available/ && a2enmod rewrite && a2ensite gateway website && apachectl configtest
cd ~/kuloffice/deploy && systemctl reload apache2
```

(Keep the live gateway file instead of `gateway.conf` if it had more than the kit's, and add the
new name to it.) Check every new name answers:

```sh
cd ~/kuloffice/deploy && for h in app auth core portal qr console.qr panel sim testes gateway mgnt; do printf '%-14s %s\n' $h "$(curl -s -o /dev/null -w '%{http_code}' https://$h.kulpay.alternative.co.mz/)"; done
```

### 3. Keycloak: the new addresses beside the old ones

```sh
cd ~/kuloffice/deploy && make realm-domain OLD=kulpay.pavulla.com NEW=kulpay.alternative.co.mz
cd ~/kuloffice/deploy && make realm-domain OLD=kulpay.pavulla.com NEW=kulpay.alternative.co.mz APPLY=1
```

The first only prints; read it, then apply.

### 4. The switch (testers sign in again afterwards)

```sh
cd ~/kuloffice/deploy && cp .env .env.before-alternative
cd ~/kuloffice/deploy && sh scripts/domain-kuloffice-idp.sh kulpay.pavulla.com kulpay.alternative.co.mz
cd ~/kuloffice/deploy && APPLY=1 sh scripts/domain-kuloffice-idp.sh kulpay.pavulla.com kulpay.alternative.co.mz
cd ~/kuloffice/deploy && sed -i -E '/^(KEYCLOAK|KULOFFICE|WEB|SOLANGE|SOLANGE_CONSOLE|PANEL|KULPORTAL|SIMULATOR|GATEWAY|GATEWAY_MGMT|TESTES)_PUBLIC_URL=|^KULOFFICE_PUBLIC_HOST=/ s/kulpay\.pavulla\.com/kulpay.alternative.co.mz/' .env && sed -i -E 's#^WEBSITE_PUBLIC_URL=.*#WEBSITE_PUBLIC_URL=https://kulpay.alternative.co.mz#' .env && grep -q '^KULOFFICE_PREVIOUS_PUBLIC_HOST=' .env || echo 'KULOFFICE_PREVIOUS_PUBLIC_HOST=core.kulpay.pavulla.com' >> .env
cd ~/kuloffice/deploy && for v in KEYCLOAK KULOFFICE WEB SOLANGE SOLANGE_CONSOLE PANEL KULPORTAL WEBSITE SIMULATOR GATEWAY GATEWAY_MGMT TESTES; do printf '%-16s %s\n' $v "$(grep "^${v}_PUBLIC_URL=" .env | cut -d= -f2-)"; done; grep '^KULOFFICE_P' .env
```

Every line must show the new domain; a variable that prints nothing is missing from `.env` (add
it, or that unit keeps the old default). Then recreate the units so they read it:

```sh
cd ~/kuloffice/deploy && docker compose --env-file .env up -d
cd ~/kuloffice/deploy && make website
```

### 5. Check

- Sign in on app., portal., testes., the gateway dashboard (mgnt./admin/) and console.qr., all on
  the new names; the old page names land on the new ones.
- An old QR code (`qr.kulpay.pavulla.com/k/…`) still opens; a new one carries the new name.
- KulOffice through the old name still answers:
  `curl -s -o /dev/null -w '%{http_code}\n' https://core.kulpay.pavulla.com/health`.
- The KulPay app and the POS terminals (old builds) still sign in and pay.

### Back

```sh
cd ~/kuloffice/deploy && cp .env.before-alternative .env && APPLY=1 sh scripts/domain-kuloffice-idp.sh kulpay.alternative.co.mz kulpay.pavulla.com && docker compose --env-file .env up -d
```

Keycloak's clients keep both domains, so nothing else needs undoing.

## After the switch, without hurry

- **Builds with the new names:** the MF919 agent app (`kul-agent-pos`, `kulpay.productionUrl`),
  the POS Mini (`kulpay-pos-mini`, `KUL_HOST`), the website (`kulpay-website` config) and the
  KulPay mobile app (its KulOffice, Keycloak issuer
  `https://auth.kulpay.alternative.co.mz/realms/kulpay`, and its app-link domain
  `qr.kulpay.alternative.co.mz`, which serves the same `/.well-known/` files).
- **CI secrets** of the POS repos (`KULOFFICE_URL`, `KULOFFICE_TOKEN_URL`): the old ones keep
  working; move them when convenient.
- **Partners** of the gateway: the new base URL; the old one keeps answering.
- When nothing calls the old API names any more, decide whether to retire them.
