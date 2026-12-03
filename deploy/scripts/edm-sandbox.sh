#!/bin/sh
# EDM's simulator as a biller on the dev Gateway: Credelec (prepaid
# electricity) bought end to end from KulOffice (web, app, agent POS S5)
# against the Gateway image's supply stub. Dev only: the stub delivers
# nothing and moves no real money. Run from the kit (cd ~/kuloffice/deploy):
#
#   sh scripts/edm-sandbox.sh        (or: make edm-sandbox)
#
# 1. starts the stub (compose service supply-stub, profile supply-stub: the
#    stack's own Gateway image and tag, network alias supply-stub);
# 2. registers two EDM supply connectors on http://supply-stub:8095/edm:
#    edm-sandbox-live (live: KulOffice's Gateway key is live, and routing
#    takes only connectors in the payment's mode) and edm-sandbox (test, the
#    playground's name);
# 3. biller EDM_SANDBOX (electricity, no organisation: a supply biller) and
#    product CREDELEC (metered_prepaid, 20 to 50 000 MZN, 11-digit meter,
#    lookup required, routable so a typed meter finds it), on both connectors;
# 4. activates the biller: the operator key requests, the checker approves;
# 5. probes the live connector and looks a test meter up with KulOffice's key.
#
# Idempotent: what exists is kept (a product missing the live connector or
# routing is updated). Keys come from .env and are never printed. The stub's
# EDM credentials below are its fixed fakes, not secrets.
#
# Test meters: 01123456782 (plain), 01123456781 (debt 250 MZN, 20% of each
# purchase), 01123456783 (blocked), 01123456784 (answer lost: the Gateway
# must query it); any other number is not found.
set -eu

env_file=${ENV_FILE:-.env}
COMPOSE=${COMPOSE:-docker compose --env-file "$env_file"}
[ -f "$env_file" ] || { echo "no $env_file here: run from ~/kuloffice/deploy" >&2; exit 1; }

env_value() { grep "^$1=" "$env_file" | tail -n 1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"; }

port=$(env_value GATEWAY_MGMT_PORT)
GATEWAY_ADMIN_KEY=$(env_value GATEWAY_ADMIN_KEY)
GATEWAY_CHECKER_KEY=$(env_value GATEWAY_CHECKER_KEY)
GATEWAY_API_KEY=$(env_value GATEWAY_API_KEY)
for k in GATEWAY_ADMIN_KEY GATEWAY_CHECKER_KEY GATEWAY_API_KEY; do
  eval "v=\${$k}"
  [ -n "$v" ] || { echo "$k is empty in $env_file" >&2; exit 1; }
done

echo "== 1. supply stub"
$COMPOSE --profile supply-stub up -d supply-stub
$COMPOSE --profile supply-stub ps supply-stub

echo "== 2-5. Gateway registration (management API on 127.0.0.1:${port:-9981})"
GATEWAY_MGMT_URL="http://127.0.0.1:${port:-9981}/v1" \
GATEWAY_ADMIN_KEY="$GATEWAY_ADMIN_KEY" GATEWAY_CHECKER_KEY="$GATEWAY_CHECKER_KEY" GATEWAY_API_KEY="$GATEWAY_API_KEY" \
python3 - <<'PY'
import json, os, sys, time, urllib.error, urllib.parse, urllib.request

BASE = os.environ["GATEWAY_MGMT_URL"]
MAKER, CHECKER, KULOFFICE = os.environ["GATEWAY_ADMIN_KEY"], os.environ["GATEWAY_CHECKER_KEY"], os.environ["GATEWAY_API_KEY"]
STUB = "http://supply-stub:8095/edm"
EDM = {"base_url": STUB, "consumer_key": "key", "consumer_secret": "secret", "username": "kulpay",
       "password": "pass", "vendor_id": "12345", "user_code": "kulpay01"}
CONNECTORS = [("edm-sandbox-live", "live"), ("edm-sandbox", "test")]
BILLER = {"code": "EDM_SANDBOX", "name": "EDM (sandbox)", "category": "electricity", "country": "MZ"}
PRODUCT = {"code": "CREDELEC", "name": "Credelec", "shape": "metered_prepaid", "currency": "MZN",
           "amount_rule": "range", "min_minor": 2000, "max_minor": 5000000, "purchase_modes": ["variable_amount"],
           "reference_label": "Número do contador", "reference_pattern": "^\\d{11}$", "reference_example": "01123456782",
           "lookup_required": True, "routable": True, "connectors": [n for n, _ in CONNECTORS],
           "model": "principal", "fee_bearer": "biller", "discount_bps": 300, "enabled": True}
REASON = "EDM simulator on dev (kit scripts/edm-sandbox.sh)"


def call(method, path, key, body=None, ok404=False):
    req = urllib.request.Request(BASE + path, method=method, data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Authorization", "Bearer " + key)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")
        if ok404 and e.code == 404:
            return 404, None
        sys.exit(f"  FAIL {method} {path}: {e.code} {detail[:400]}")
    except urllib.error.URLError as e:
        sys.exit(f"  FAIL {method} {path}: {e.reason} (is the gateway up?)")


def rows(body):
    return (body or {}).get("data") or []


# Connectors
_, listed = call("GET", "/admin/supply-connectors", MAKER)
have = {c.get("name"): c for c in rows(listed)}
for name, mode in CONNECTORS:
    c = have.get(name)
    if c is None:
        call("POST", "/admin/supply-connectors", MAKER, {"name": name, "driver": "edm", "mode": mode, "config": EDM})
        print(f"  ok   connector {name} ({mode}) created -> {STUB}")
    elif c.get("mode") != mode or c.get("driver") != "edm":
        sys.exit(f"  FAIL connector {name} exists as {c.get('driver')}/{c.get('mode')}, expected edm/{mode}: rename or remove it")
    else:
        if not c.get("enabled"):
            call("PATCH", f"/admin/supply-connectors/{name}", MAKER, {"enabled": True, "config": EDM})
            print(f"  ok   connector {name} ({mode}) enabled")
        else:
            print(f"  skip connector {name} ({mode}) exists")

# Biller and product
code, product = BILLER["code"], PRODUCT["code"]
status, got = call("GET", f"/admin/billers/{code}", MAKER, ok404=True)
if status == 404:
    _, biller = call("POST", "/admin/billers", MAKER, BILLER)
    products = []
    print(f"  ok   biller {code} created (draft)")
else:
    biller, products = got.get("biller") or got, got.get("products") or []
    print(f"  skip biller {code} exists ({biller.get('status')})")
_, listed = call("GET", "/admin/supply-connectors", MAKER)
ids = {c.get("name"): c.get("id") for c in rows(listed)}
want = {ids.get(n) for n, _ in CONNECTORS}
current = next((p for p in products if p.get("code") == product), None)
if current is None:
    call("POST", f"/admin/billers/{code}/products", MAKER, PRODUCT)
    print(f"  ok   product {product} created (live + test connectors, routable)")
elif not want <= set(current.get("connectors") or []) or not current.get("routable") or not current.get("enabled"):
    call("PATCH", f"/admin/billers/{code}/products/{product}", MAKER,
         {"connectors": PRODUCT["connectors"], "routable": True, "enabled": True,
          "reference_pattern": PRODUCT["reference_pattern"]})
    print(f"  ok   product {product} updated (live + test connectors, routable, enabled)")
else:
    print(f"  skip product {product} exists")

# Activation: maker requests, checker approves
if biller.get("status") == "active":
    print(f"  skip biller {code} already active")
elif biller.get("status") == "retired":
    sys.exit(f"  FAIL biller {code} is retired: it cannot be activated again")
else:
    q = urllib.parse.urlencode({"subject_id": biller["id"], "pending": "1"})
    _, pending = call("GET", "/admin/approvals?" + q, MAKER)
    row = next((r for r in rows(pending) if r.get("kind") == "bill.biller_status"), None)
    approval = row.get("id") if row else ""
    if not approval:
        _, prepared = call("POST", f"/admin/billers/{code}/status", MAKER, {"status": "active", "reason": REASON})
        approval = ((prepared or {}).get("approval") or {}).get("id", "")
        if not approval:
            sys.exit(f"  FAIL the Gateway returned no approval for activating {code}")
        print(f"  ok   activation requested ({approval})")
    call("POST", f"/admin/approvals/{approval}/decide", CHECKER, {"approve": True, "reason": REASON})
    _, after = call("GET", f"/admin/billers/{code}", MAKER)
    print(f"  ok   checker approved: biller {code} is {(after.get('biller') or after).get('status')}")

# Probe the live connector (the stub may take a few seconds to listen)
for attempt in range(10):
    _, probed = call("POST", "/admin/supply-connectors/edm-sandbox-live/probe", MAKER, {})
    if probed.get("health") == "healthy":
        break
    time.sleep(3)
float_minor = probed.get("float_minor")
print(f"  {'ok  ' if probed.get('health') == 'healthy' else 'WARN'} probe edm-sandbox-live: {probed.get('health')}"
      + (f" ({probed.get('health_reason')})" if probed.get("health_reason") else "")
      + (f", float {float_minor / 100:.2f} MZN" if isinstance(float_minor, int) else ""))
call("POST", "/admin/supply-connectors/edm-sandbox/probe", MAKER, {})

# What KulOffice will see: a live lookup with its own key (moves no money)
req = urllib.request.Request(BASE + "/bill-payments/lookups", method="POST",
                             data=json.dumps({"biller": code, "product": product, "customer_reference": "01123456782"}).encode())
req.add_header("Authorization", "Bearer " + KULOFFICE)
req.add_header("Content-Type", "application/json")
try:
    with urllib.request.urlopen(req, timeout=60) as r:
        body = json.loads(r.read() or b"{}")
        print("  ok   live lookup of meter 01123456782 with KulOffice's key: "
              + json.dumps(body, ensure_ascii=False)[:300])
except urllib.error.HTTPError as e:
    print(f"  WARN live lookup with KulOffice's key: {e.code} {e.read().decode(errors='replace')[:300]}")
PY

echo "Done. Next, in the back office (Pagamentos → Contas e serviços): an external_supply"
echo "offering on EDM_SANDBOX / CREDELEC, then Editar apresentação and Publicar."
