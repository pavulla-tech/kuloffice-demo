#!/bin/sh
# The safeguarding check by hand (test BOF-111, step 2): adds up, in BLNK's own
# database, the balances KulOffice owes its customers and compares them, line
# by line, with the latest safeguarding figure (Operações › Reconciliação ›
# Salvaguarda). It reads only: nothing is written anywhere.
#
# Which balance is which line is KulOffice's (internal/safeguarding):
# - every product not closed, by its definition and account (Contas
#   Pagamento pessoais, Lite, de empresas, cobranças, floats, comissões…);
# - the internal balances by their bootstrap indicator
#   (@KulPay_<env>_ClaimSendsHold_MZN, _OrientuCustody_, _DeviceDeposits_,
#   _VaquinhaHold_, _SupplyClearing_, _GatewayBills_, _MerchantDisputes_);
# - the chart's accounts (FIS-IVA, FIS-SEL, FIS-RET; the P&L and LEG-FEE /
#   LEG-TIP, each account's positive part; ACT-FLT shown apart, not owed);
# - two lines from KulOffice's tables, not BLNK: payouts in flight and card
#   refunds owed.
# The amounts are BLNK's posted balances (column balance, centavos), read
# straight from BLNK's database, not through KulOffice.
#
# Usage, in the kit's folder on the server, right after «Calcular agora»:
#   sh scripts/conferir-salvaguarda.sh
set -eu

env_file=${ENV_FILE:-.env}
COMPOSE=${COMPOSE:-docker compose --env-file "$env_file"}
ko() { $COMPOSE exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d kuloffice -tA -F '|' "$@"; }
bl() { $COMPOSE exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d blnk -tA -F '|' "$@"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. KulOffice: each balance id and its line.
ko -c "
SELECT CASE d.code
         WHEN 'merchant_collections' THEN 'merchant_collection_accounts'
         WHEN 'merchant_obligation'  THEN 'merchant_associated_accounts'
         WHEN 'agent_float'          THEN 'agent_floats'
         WHEN 'agent_commissions'    THEN 'agent_commissions'
         WHEN 'conta_pagamento' THEN CASE WHEN a.kyc_status = 'lite' THEN 'lite_wallets'
                                          WHEN a.type = 'personal' THEN 'personal_wallets'
                                          ELSE 'business_payment_accounts' END
         ELSE 'other_customer_products' END,
       p.external_reference
  FROM products p
  JOIN product_definitions d ON d.id = p.definition_id
  LEFT JOIN accounts a ON a.id = p.account_id
 WHERE p.deleted_at IS NULL AND p.lifecycle <> 'closed' AND p.provider = 'blnk' AND p.external_reference <> ''
UNION ALL
(SELECT DISTINCT ON (balance_id) kind, balance_id FROM (
  SELECT CASE WHEN f.code = 'FIS-IVA' THEN 'tax_iva'
              WHEN f.code = 'FIS-SEL' THEN 'tax_selo'
              WHEN f.code = 'FIS-RET' THEN 'tax_withheld'
              WHEN f.class = 'pnl' OR f.code IN ('LEG-FEE', 'LEG-TIP') THEN 'pnl:' || f.code
              WHEN f.code = 'ACT-FLT' THEN 'supplier_float' END AS kind,
         b.balance_id, b.n
    FROM (SELECT code, blnk_balance_id AS balance_id, 0 AS n FROM fin_accounts WHERE blnk_balance_id <> ''
          UNION ALL SELECT account_code, balance_id, 1 FROM fin_account_shards) b
    JOIN fin_accounts f ON f.code = b.code
) c WHERE kind IS NOT NULL
 ORDER BY balance_id, n);" > "$tmp/ids"

# 2. BLNK: those balances, and the internal ones by indicator, summed by line.
{
  echo "CREATE TEMP TABLE k (kind text, id text);"
  echo "COPY k FROM STDIN WITH (FORMAT text, DELIMITER '|');"
  cat "$tmp/ids"
  printf '%s\n' '\.'
  cat <<'SQL'
WITH ind(kind, suffix) AS (VALUES
  ('claim_sends_held', '_ClaimSendsHold_MZN'), ('orientu_custody', '_OrientuCustody_MZN'),
  ('device_deposits', '_DeviceDeposits_MZN'), ('vaquinha_custody', '_VaquinhaHold_MZN'),
  ('supply_clearing', '_SupplyClearing_MZN'), ('gateway_bills', '_GatewayBills_MZN'),
  ('merchant_disputes', '_MerchantDisputes_MZN')),
ids AS (
  SELECT kind, id FROM k
  UNION ALL
  SELECT ind.kind, b.balance_id FROM ind
    JOIN blnk.balances b ON b.indicator LIKE '@KulPay\_%' AND right(b.indicator, length(ind.suffix)) = ind.suffix)
SELECT i.kind,
       COALESCE(SUM(b.balance) FILTER (WHERE b.currency = 'MZN'), 0)::bigint,
       COUNT(*),
       COUNT(*) FILTER (WHERE b.balance_id IS NULL),
       COUNT(*) FILTER (WHERE b.balance_id IS NOT NULL AND b.currency <> 'MZN')
  FROM ids i LEFT JOIN blnk.balances b ON b.balance_id = i.id
 GROUP BY i.kind ORDER BY i.kind;
SQL
} | bl > "$tmp/blnk"

# 3. The two lines that are KulOffice's tables, not BLNK.
ko -c "
SELECT 'merchant_payouts_in_flight', COALESCE(SUM(amount_minor), 0), COUNT(*), 0, 0 FROM merchant_collection_clearing_orders
 WHERE deleted_at IS NULL AND kind = 'external' AND status IN ('processing', 'payout_sent', 'returning') AND currency = 'MZN'
UNION ALL
SELECT 'merchant_card_refunds_owed', COALESCE(SUM(amount_minor), 0), COUNT(*), 0, 0 FROM merchant_refunds
 WHERE deleted_at IS NULL AND status = 'applied' AND card_status IN ('waiting', 'sent', 'failed');" >> "$tmp/blnk"

# 4. The latest figure KulOffice kept, and its lines.
ko -c "SELECT 'head', date, to_char(as_of AT TIME ZONE 'Africa/Maputo', 'YYYY-MM-DD HH24:MI:SS'), owed_minor, source
         FROM safeguarding_snapshots WHERE currency = 'MZN' ORDER BY date DESC, updated_at DESC LIMIT 1;" > "$tmp/calc"
[ -s "$tmp/calc" ] || { echo "Ainda não há nenhum cálculo da salvaguarda: carregue em «Calcular agora» e volte a correr." >&2; exit 1; }
ko -c "SELECT 'line', l.v->>'kind', l.v->>'minor', l.v->>'label'
         FROM (SELECT lines FROM safeguarding_snapshots WHERE currency = 'MZN' ORDER BY date DESC, updated_at DESC LIMIT 1) s,
              json_array_elements(s.lines::json) WITH ORDINALITY AS l(v, i)
        ORDER BY l.i;" > "$tmp/lines"

# 5. Side by side.
awk -F'|' -v now="$(date '+%Y-%m-%d %H:%M:%S')" '
function mt(m,   s, a) { s = (m < 0) ? "-" : ""; a = (m < 0) ? -m : m; return sprintf("%s%d,%02d", s, int(a / 100), a % 100) }
FILENAME == ARGV[1] {   # BLNK and the two tables
  if ($1 ~ /^pnl:/) { pnl[$1] += $2; nb += $3; miss += $4; cur += $5; next }
  if ($1 == "supplier_float") { flt += $2; next }
  blnk[$1] += $2; nb += $3; miss += $4; cur += $5; next
}
FILENAME == ARGV[2] { date = $2; asof = $3; owed = $4; src = $5; next }
FILENAME == ARGV[3] { order[++n] = $2; calc[$2] = $3; label[$2] = $4; next }
END {
  for (p in pnl) if (pnl[p] > 0) blnk["own_revenue_in_custody"] += pnl[p]
  printf "Último cálculo: %s, lido em %s (Maputo), origem %s. Agora: %s.\n\n", date, asof, src, now
  printf "%-48s %16s %16s %14s\n", "Linha", "BLNK (MT)", "Cálculo (MT)", "Diferença"
  for (i = 1; i <= n; i++) {
    k = order[i]; d = blnk[k] - calc[k]; tb += blnk[k]; tc += calc[k]; done[k] = 1
    printf "%-48s %16s %16s %14s%s\n", substr(label[k], 1, 48), mt(blnk[k]), mt(calc[k]), mt(d), (d != 0 ? "  <-" : "")
  }
  for (k in blnk) if (!(k in done) && blnk[k] != 0) { printf "%-48s %16s %16s %14s  <- linha que o cálculo não tem\n", k, mt(blnk[k]), "-", mt(blnk[k]); tb += blnk[k] }
  printf "%-48s %16s %16s %14s\n", "TOTAL", mt(tb), mt(tc), mt(tb - tc)
  printf "\n«Total devido» guardado: %s MT. Saldos lidos no BLNK: %d", mt(owed), nb
  if (miss) printf "; %d que a KulOffice indica e o BLNK não tem", miss
  if (cur) printf "; %d noutra moeda (deixados de fora)", cur
  printf ".\n"
  if (flt) printf "Float dos fornecedores (ACT-FLT, não entra no devido): %s MT.\n", mt(flt < 0 ? -flt : flt)
  if (tb == tc && tc == owed && !miss) print "\nResultado: coincide (diferença 0)."
  else print "\nResultado: há diferença. Se houve movimentos depois do cálculo, carregue em «Calcular agora» e corra outra vez."
}' "$tmp/blnk" "$tmp/calc" "$tmp/lines"
