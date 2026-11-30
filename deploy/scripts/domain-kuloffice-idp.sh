#!/bin/sh
# KulOffice's identity providers to a new Keycloak address (a new domain,
# docs/novo-dominio.md). KulOffice finds a token's provider by its exact
# issuer, and `make init` registers a provider it does not find: if the issuer
# changed without this, the next init would add a second "keycloak" provider
# and every customer would come back as a new person. So the providers' URLs
# move in place, keeping their ids and every identity linked to them.
#
#   sh scripts/domain-kuloffice-idp.sh kulpay.pavulla.com kulpay.alternative.co.mz          # shows
#   APPLY=1 sh scripts/domain-kuloffice-idp.sh kulpay.pavulla.com kulpay.alternative.co.mz  # moves
set -eu
old=${1:?usage: domain-kuloffice-idp.sh OLD_DOMAIN NEW_DOMAIN}
new=${2:?usage: domain-kuloffice-idp.sh OLD_DOMAIN NEW_DOMAIN}
for d in "$old" "$new"; do
  case $d in *[!a-z0-9.-]* | "") echo "not a domain: $d" >&2; exit 2 ;; esac
done
env_file=${ENV_FILE:-.env}
COMPOSE=${COMPOSE:-docker compose --env-file "$env_file"}
ko() { $COMPOSE exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d kuloffice "$@"; }

show() {
  ko -c "SELECT id, name, issuer_url, active FROM oidc_providers WHERE deleted_at IS NULL ORDER BY created_at;"
}

echo "== the providers now"
show
if [ "${APPLY:-}" != "1" ]; then
  echo "Nothing changed. APPLY=1 moves every URL of these providers from $old to $new."
  exit 0
fi

set_list=""
for c in issuer_url provider_url auth_url token_url user_info_url redirect_uris end_session_endpoint \
         jwksuri registration_endpoint introspection_endpoint revocation_endpoint; do
  set_list="$set_list${set_list:+, }$c = replace($c, '$old', '$new')"
done
ko -c "SET ROLE kuloffice; UPDATE oidc_providers SET $set_list, updated_at = now() WHERE deleted_at IS NULL AND issuer_url LIKE '%$old%';"
echo "== after"
show
echo "Restart kuloffice so it reads them (it caches each issuer's discovery document)."
