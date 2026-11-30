"""Moves the realms' clients to a new domain, keeping the old one.

Every client of the KulPay realms (REALMS, default "kulpay workforce testes")
gets, for each address on OLD_DOMAIN, the same address on NEW_DOMAIN:
- redirect URIs, web origins and post-logout redirect URIs: the new one is
  added beside the old (both keep working while apps and links move);
- root, base and admin URLs and the logout URLs (a single value): the new one
  replaces the old.
A realm's frontendUrl moves the same way. Idempotent. Without APPLY=1 it only
prints what it would change.

Run it before switching KEYCLOAK_PUBLIC_URL and the apps' *_PUBLIC_URL, so
sign-ins through the new names are accepted the moment the apps use them.
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

KEYCLOAK = os.environ["KEYCLOAK_URL"].rstrip("/")
OLD = os.environ["OLD_DOMAIN"].strip().lower()
NEW = os.environ["NEW_DOMAIN"].strip().lower()
REALMS = os.environ.get("REALMS", "kulpay workforce testes").split()
APPLY = os.environ.get("APPLY") == "1"
LISTS = ["redirectUris", "webOrigins"]
SINGLE = ["rootUrl", "baseUrl", "adminUrl"]
ATTR_LISTS = ["post.logout.redirect.uris"]          # "##"-separated
ATTR_SINGLE = ["frontchannel.logout.url", "backchannel.logout.url"]


def call(method, path, token=None, body=None, form=None):
    headers, data = {}, None
    if form is not None:
        data, headers["Content-Type"] = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
    elif body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(KEYCLOAK + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read()
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


def moved(value):
    """The value on the new domain, or None when it has no old address."""
    return value.replace(OLD, NEW) if isinstance(value, str) and OLD in value.lower() else None


def add_beside(values):
    out = list(values or [])
    for v in list(out):
        m = moved(v)
        if m and m not in out:
            out.append(m)
    return out


def main():
    if not OLD or not NEW or OLD == NEW:
        sys.exit("set OLD_DOMAIN and NEW_DOMAIN (different)")
    status, tok = call("POST", "/realms/master/protocol/openid-connect/token", form={
        "grant_type": "password", "client_id": "admin-cli",
        "username": os.environ.get("KC_BOOTSTRAP_ADMIN_USERNAME", "admin"),
        "password": os.environ["KC_BOOTSTRAP_ADMIN_PASSWORD"]})
    if status != 200:
        sys.exit(f"Keycloak admin login failed: {status}")
    t = tok["access_token"]
    print(f"{'APPLYING' if APPLY else 'DRY RUN (APPLY=1 to write)'}: {OLD} -> {NEW}")
    for realm in REALMS:
        status, rep = call("GET", f"/admin/realms/{realm}", t)
        if status != 200:
            print(f"  --  no realm '{realm}', skipped")
            continue
        front = (rep.get("attributes") or {}).get("frontendUrl", "")
        if moved(front):
            print(f"  {realm}: frontendUrl {front} -> {moved(front)}")
            if APPLY:
                rep["attributes"]["frontendUrl"] = moved(front)
                s, out = call("PUT", f"/admin/realms/{realm}", t, body={"attributes": rep["attributes"]})
                if s >= 300:
                    sys.exit(f"realm '{realm}': {s} {out}")
        status, clients = call("GET", f"/admin/realms/{realm}/clients", t)
        if status != 200:
            sys.exit(f"realm '{realm}' clients: {status} {clients}")
        for c in clients:
            new, changes = dict(c), []
            for k in LISTS:
                after = add_beside(c.get(k))
                if after != list(c.get(k) or []):
                    changes.append(f"{k} +{len(after) - len(c.get(k) or [])}")
                    new[k] = after
            for k in SINGLE:
                m = moved(c.get(k))
                if m:
                    changes.append(f"{k} -> {m}")
                    new[k] = m
            attrs = dict(c.get("attributes") or {})
            for k in ATTR_LISTS:
                cur = [v for v in (attrs.get(k) or "").split("##") if v]
                after = add_beside(cur)
                if after != cur:
                    changes.append(f"{k} +{len(after) - len(cur)}")
                    attrs[k] = "##".join(after)
            for k in ATTR_SINGLE:
                m = moved(attrs.get(k))
                if m:
                    changes.append(f"{k} -> {m}")
                    attrs[k] = m
            new["attributes"] = attrs
            if not changes:
                continue
            print(f"  {realm}/{c['clientId']}: {'; '.join(changes)}")
            if APPLY:
                s, out = call("PUT", f"/admin/realms/{realm}/clients/{c['id']}", t, body=new)
                if s >= 300:
                    sys.exit(f"{realm}/{c['clientId']}: {s} {out}")
    print("done" if APPLY else "nothing written")


if __name__ == "__main__":
    main()
