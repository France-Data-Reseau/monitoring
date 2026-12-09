#!/bin/sh
# Crée ou met à jour les organisations Grafana et leur datasource Loki à partir
# de perimetres.conf. Idempotent. Lancé par le service compose grafana-init :
#   docker compose run --rm grafana-init
set -eu

GRAFANA_URL="${GRAFANA_URL:-http://grafana:8000}"
PERIMETRES_CONF="${PERIMETRES_CONF:-/config/perimetres.conf}"
: "${GRAFANA_ADMIN_USER:?GRAFANA_ADMIN_USER manquant}"
: "${GRAFANA_ADMIN_PASSWORD:?GRAFANA_ADMIN_PASSWORD manquant}"
: "${GRAFANA_ORG_MAPPING:?GRAFANA_ORG_MAPPING manquant}"

DS_UID="loki"
DS_NAME="Loki"
LOKI_URL="http://loki:3100"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REPONSE="$TMP/reponse.json"

log() { printf '%s\n' "$*"; }
erreur() { printf 'ERREUR : %s\n' "$*" >&2; exit 1; }

trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

# api METHODE CHEMIN [CORPS_JSON] [ID_ORGANISATION] -> affiche le code HTTP,
# corps de la réponse dans $REPONSE.
api() {
  methode="$1"; chemin="$2"; corps="${3:-}"; org="${4:-}"
  set -- -sS -o "$REPONSE" -w '%{http_code}' -X "$methode" \
    -u "$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD" \
    -H 'Accept: application/json'
  [ -n "$org" ] && set -- "$@" -H "X-Grafana-Org-Id: $org"
  [ -n "$corps" ] && set -- "$@" -H 'Content-Type: application/json' --data "$corps"
  curl "$@" "$GRAFANA_URL$chemin" || printf '000'
}

# --- 1. Lecture et validation de perimetres.conf ---------------------------

[ -r "$PERIMETRES_CONF" ] || erreur "fichier $PERIMETRES_CONF illisible"

LIGNES="$TMP/lignes"
MAPPING_ATTENDU="$TMP/mapping_attendu"
: > "$LIGNES"; : > "$MAPPING_ATTENDU"

num=0
while IFS= read -r ligne || [ -n "$ligne" ]; do
  num=$((num + 1))
  ligne="$(trim "$ligne")"
  case "$ligne" in ''|'#'*) continue ;; esac

  nb_champs="$(printf '%s' "$ligne" | awk -F'|' '{print NF}')"
  [ "$nb_champs" -eq 4 ] || erreur "ligne $num : 4 champs attendus séparés par « | »"

  org="$(trim "$(printf '%s' "$ligne" | cut -d'|' -f1)")"
  groupes="$(trim "$(printf '%s' "$ligne" | cut -d'|' -f2)")"
  role="$(trim "$(printf '%s' "$ligne" | cut -d'|' -f3)")"
  tenants="$(trim "$(printf '%s' "$ligne" | cut -d'|' -f4)")"

  printf '%s' "$org" | grep -Eq '^[A-Za-z0-9._-]+$' \
    || erreur "ligne $num : organisation « $org » invalide ([A-Za-z0-9._-] uniquement)"
  case "$role" in Viewer|Editor|Admin) ;; *) erreur "ligne $num : rôle « $role » invalide (Viewer, Editor ou Admin)" ;; esac

  [ -n "$groupes" ] || erreur "ligne $num : aucun groupe Keycloak"
  for groupe in $(printf '%s' "$groupes" | tr ',' ' '); do
    printf '%s' "$groupe" | grep -Eq '^[^:[:space:],"]+$' \
      || erreur "ligne $num : groupe « $groupe » invalide (ni espace, ni « : », ni guillemet)"
    printf '%s:%s:%s\n' "$groupe" "$org" "$role" >> "$MAPPING_ATTENDU"
  done

  [ -n "$tenants" ] || erreur "ligne $num : aucun tenant Loki"
  en_tete=""
  for tenant in $(printf '%s' "$tenants" | tr ',' ' '); do
    printf '%s' "$tenant" | grep -Eq "^[A-Za-z0-9_.!*'()-]{1,150}\$" \
      || erreur "ligne $num : tenant « $tenant » invalide"
    case "$tenant" in .|..) erreur "ligne $num : tenant « $tenant » interdit" ;; esac
    en_tete="${en_tete:+$en_tete|}$tenant"
  done

  printf '%s\t%s\n' "$org" "$en_tete" >> "$LIGNES"
done < "$PERIMETRES_CONF"

[ -s "$LIGNES" ] || erreur "aucun périmètre dans $PERIMETRES_CONF"
doublons="$(cut -f1 "$LIGNES" | sort | uniq -d)"
[ -z "$doublons" ] || erreur "organisation(s) en double : $doublons"

# --- 2. Cohérence avec GRAFANA_ORG_MAPPING ------------------------------------
# Grafana ignore tout le mapping si une organisation est introuvable
# (role_attribute_strict) : le .env doit refléter exactement ce fichier.

printf '%s\n' "$GRAFANA_ORG_MAPPING" | tr ',' ' ' | tr -s ' ' '\n' | sed '/^$/d' | sort -u > "$TMP/mapping_env"
sort -u "$MAPPING_ATTENDU" -o "$MAPPING_ATTENDU"
if ! cmp -s "$MAPPING_ATTENDU" "$TMP/mapping_env"; then
  log "GRAFANA_ORG_MAPPING (.env) ne correspond pas à perimetres.conf."
  log "Valeur attendue :"
  log "GRAFANA_ORG_MAPPING=\"$(tr '\n' ' ' < "$MAPPING_ATTENDU" | sed 's/ $//')\""
  erreur "corriger le .env puis relancer"
fi

# --- 3. Attente de Grafana ---------------------------------------------------

essai=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$GRAFANA_URL/api/health" || true)" = "200" ]; do
  essai=$((essai + 1))
  [ "$essai" -lt 60 ] || erreur "Grafana injoignable sur $GRAFANA_URL"
  sleep 2
done

code="$(api GET /api/user)"
[ "$code" = "200" ] || erreur "authentification administrateur refusée (HTTP $code)"

# --- 4. Organisations et datasources -----------------------------------------

orgs_creees=0
while IFS="$(printf '\t')" read -r org en_tete; do
  case "$org" in
    *[!0-9]*)
      code="$(api GET "/api/orgs/name/$org")"
      if [ "$code" = "404" ]; then
        code="$(api POST /api/orgs "{\"name\":\"$org\"}")"
        [ "$code" = "200" ] || erreur "création de l'organisation $org (HTTP $code) : $(cat "$REPONSE")"
        org_id="$(sed -n 's/.*"orgId":\([0-9][0-9]*\).*/\1/p' "$REPONSE")"
        orgs_creees=$((orgs_creees + 1))
        log "Organisation $org créée (id $org_id)"
      elif [ "$code" = "200" ]; then
        org_id="$(sed -n 's/^{"id":\([0-9][0-9]*\).*/\1/p' "$REPONSE")"
      else
        erreur "lecture de l'organisation $org (HTTP $code) : $(cat "$REPONSE")"
      fi
      ;;
    *)
      code="$(api GET "/api/orgs/$org")"
      [ "$code" = "200" ] || erreur "organisation d'id $org introuvable (HTTP $code)"
      org_id="$org"
      ;;
  esac
  [ -n "$org_id" ] || erreur "identifiant de l'organisation $org illisible"

  # L'administrateur local doit être membre de l'organisation pour y gérer la
  # datasource (409 : déjà membre).
  code="$(api POST "/api/orgs/$org_id/users" "{\"loginOrEmail\":\"$GRAFANA_ADMIN_USER\",\"role\":\"Admin\"}")"
  case "$code" in 200|409) ;; *) erreur "ajout de l'administrateur à l'organisation $org (HTTP $code) : $(cat "$REPONSE")" ;; esac

  corps="{\"name\":\"$DS_NAME\",\"uid\":\"$DS_UID\",\"type\":\"loki\",\"access\":\"proxy\",\"url\":\"$LOKI_URL\",\"isDefault\":true,\"jsonData\":{\"maxLines\":5000,\"httpHeaderName1\":\"X-Scope-OrgID\"},\"secureJsonData\":{\"httpHeaderValue1\":\"$en_tete\"}}"

  code="$(api GET "/api/datasources/uid/$DS_UID" "" "$org_id")"
  if [ "$code" = "404" ]; then
    code="$(api POST /api/datasources "$corps" "$org_id")"
    action="créée"
  elif [ "$code" = "200" ]; then
    code="$(api PUT "/api/datasources/uid/$DS_UID" "$corps" "$org_id")"
    action="mise à jour"
  fi
  [ "$code" = "200" ] || erreur "datasource de l'organisation $org (HTTP $code) : $(cat "$REPONSE")"
  log "Organisation $org (id $org_id) : datasource $DS_NAME $action, tenants $en_tete"
done < "$LIGNES"

log ""
log "Terminé. Grafana ne relit org_mapping qu'au démarrage : redémarrer Grafana"
log "pour prendre en compte les organisations$( [ "$orgs_creees" -gt 0 ] && printf ' créées (%s)' "$orgs_creees")."
log "  docker compose up -d --force-recreate grafana"
