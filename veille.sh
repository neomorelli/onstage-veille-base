#!/usr/bin/env bash
# Veille externe de la base ONSTAGE (28/11/2026). Ne dépend pas de la base pour prévenir.
# usage : veille.sh une | boucle | test
#   une    : un contrôle (3 essais), alerte si panne, sort en erreur si panne
#   boucle : contrôle chaque minute pendant 345 min ; alerte panne (1 par heure), retour, lenteur
#   test   : envoie un SMS et un mail marqués TEST par le même chemin
set -u
MODE="${1:-une}"
URL="${URL_TEST:-https://etwjwbbpznisurwhxvfs.supabase.co/rest/v1/rpc/veille_base_ping}"
PAUSE="${PAUSE_TEST:-60}"; ATTENTE="${ATTENTE_TEST:-20}"; DUREE_BOUCLE="${MIN_TEST:-345}"
PONT="https://etwjwbbpznisurwhxvfs.supabase.co/functions/v1/claude-admin-sql"

ping1() {
  curl -s -o /dev/null -m 20 -w '%{http_code} %{time_total}' -X POST "$URL" \
    -H "apikey: $ANON" -H "Authorization: Bearer $ANON" -H "Content-Type: application/json" -d '{}'
}

# Prévient Neo par SMS et par mail sur contact@ (passe par l'action « brevo » du pont, sans la base)
envoyer() {
  local sujet="$1" texte="$2"
  if [ "${DRY:-0}" = 1 ]; then echo "ALERTE_SIMULEE : $sujet"; return 0; fi
  jq -n --arg n "$NUM" --arg c "$texte" '{action:"brevo",method:"POST",path:"/v3/transactionalSMS/send",payload:{sender:"ONSTAGE",recipient:$n,content:$c,type:"transactional",tag:"veille_base_externe"}}' > sms.json
  jq -n --arg s "$sujet" --arg c "$texte" '{action:"brevo",method:"POST",path:"/v3/smtp/email",payload:{sender:{name:"ONSTAGE",email:"administration@onstageartist.com"},to:[{email:"contact@onstageartist.com"}],subject:$s,htmlContent:("<p><b>"+$c+"</b></p>")}}' > mail.json
  local fichiers="sms.json mail.json"; [ "${MAIL_SEUL:-0}" = 1 ] && fichiers="mail.json"
  for f in $fichiers; do
    local parti=0
    for essai in 1 2 3; do
      r=$(curl -s -m 20 -X POST "$PONT" -H "x-claude-token: $TOK" -H "Content-Type: application/json" --data-binary @"$f")
      echo "envoi $f essai $essai : $(echo "$r" | jq -c '{ok,status}' 2>/dev/null || echo "$r" | head -c 200)"
      echo "$r" | jq -e '.ok == true' >/dev/null 2>&1 && { parti=1; break; }
      sleep 10
    done
    # 26/12 (sortie de Lovable) : si la base est tombée, son pont l'est souvent aussi. Secours : Brevo en direct,
    # sans passer par la base (clé BREVO_CLE dans les secrets du dépôt).
    if [ "$parti" = 0 ] && [ -n "${BREVO:-}" ]; then
      local chemin payload
      chemin=$(jq -r .path "$f"); jq -c .payload "$f" > direct.json
      code=$(curl -s -o direct-rep.json -w '%{http_code}' -m 20 -X POST "https://api.brevo.com$chemin" \
        -H "api-key: $BREVO" -H "Content-Type: application/json" -H "accept: application/json" --data-binary @direct.json)
      echo "secours Brevo direct $f : http $code"
    fi
  done
}

# 26/12 : les autres sites (Neo Morelli, Edge) n'avaient aucune veille. Mail seul (pas une urgence au sens SMS),
# panne = 3 essais ratés sur ~1 min, et le réseau GitHub qui marche. Un mail par site et par 6 h au plus.
declare -A DER_SITE
sites_controle() {
  local s code ok i
  for s in ${SITES:-https://neomorelli.com/ https://www.edge-affiliation.com/}; do
    ok=0
    for i in 1 2 3; do
      code=$(curl -s -o /dev/null -L -m 30 -w '%{http_code}' "$s")
      case "$code" in 2*|3*) ok=1; break;; esac
      sleep 20
    done
    echo "$(date -u +%H:%M:%S) site $s : $code"
    if [ "$ok" = 0 ] && reseau_ok && [ $(( $(date +%s) - ${DER_SITE[$s]:-0} )) -gt 21600 ]; then
      MAIL_SEUL=1 envoyer "Site en panne : $s" "ONSTAGE (veille externe) : le site $s ne repond plus (code $code, 3 essais). Ouvre-le ; si c est confirme, dis a Claude : site en panne $s."
      DER_SITE[$s]=$(date +%s)
    fi
  done
}

# 26/12 : certificats HTTPS (renouvelés seuls par Cloudflare ou l'hébergeur ; on vérifie qu'ils l'ont bien été).
# Alerte mail si un certificat expire dans moins de 14 jours (le renouvellement normal se fait 30 jours avant).
# Appelé au 1er tour de chaque boucle ; mail seulement entre 0 h et 6 h UTC, donc 1 ou 2 mails par jour au plus.
certificats_controle() {
  local d fin jours
  for d in ${CERTS:-onstageartist.com www.onstageartist.com neomorelli.com www.edge-affiliation.com}; do
    fin=$(echo | timeout 20 openssl s_client -servername "$d" -connect "$d:443" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
    if [ -z "$fin" ]; then echo "$(date -u +%H:%M:%S) certificat $d : illisible"; continue; fi
    jours=$(( ( $(date -d "$fin" +%s) - $(date +%s) ) / 86400 ))
    echo "$(date -u +%H:%M:%S) certificat $d : expire le $fin (dans $jours j)"
    if [ "$jours" -lt "${SEUIL_CERT:-14}" ] && { [ "$(date -u +%H)" -lt 6 ] || [ "${CERT_FORCER:-0}" = 1 ]; }; then
      MAIL_SEUL=1 envoyer "Certificat HTTPS : $d expire dans $jours j" "Veille externe : le certificat HTTPS de $d expire dans $jours jours ($fin) et n a pas ete renouvele. Sans lui, le site affiche une page d erreur. Dis a Claude : certificat $d a renouveler."
    fi
  done
}

# 29/11 (Neo : « aucun faux SMS ») : avant toute alerte, on vérifie que le RÉSEAU du serveur GitHub marche.
# Si deux sites témoins sont injoignables aussi, c'est GitHub qui a un souci, pas notre base : aucune alerte.
reseau_ok() {
  local c
  c=$(curl -s -o /dev/null -m 10 -w '%{http_code}' ${TEMOIN1_TEST:-https://www.google.com/generate_204}); [ "$c" = "204" ] && return 0
  c=$(curl -s -o /dev/null -m 10 -w '%{http_code}' ${TEMOIN2_TEST:-https://api.github.com/zen}); [ "$c" = "200" ] && return 0
  echo "$(date -u +%H:%M:%S) réseau du serveur GitHub en panne : aucune alerte"; return 1
}

# temps de réponse des sites témoins (pour ne pas crier « base lente » quand c'est le réseau qui est lent)
reseau_rapide() {
  local t
  t=$(curl -s -o /dev/null -m 10 -w '%{time_total}' ${TEMOIN1_TEST:-https://www.google.com/generate_204})
  awk "BEGIN{exit !($t < 3)}"
}

DUREE=0
base_ok() {
  local r code
  for i in 1 2 3; do
    r=$(ping1); code="${r%% *}"; DUREE="${r##* }"
    echo "$(date -u +%H:%M:%S) essai $i : code $code en ${DUREE}s"
    [ "$code" = "200" ] && return 0
    sleep "$ATTENTE"
  done
  return 1
}

PANNE="URGENT ONSTAGE : la base ne repond plus. Reservations, paiements et connexion des membres sont coupes. Ouvre Claude Code et dis : base en panne."
LENTE="URGENT ONSTAGE : la base repond tres lentement depuis 3 minutes (plus de 8 s). Le site peut tomber. Ouvre Claude Code et dis : base lente."
RETOUR="ONSTAGE : la base repond de nouveau normalement. Ouvre Claude Code et dis : base revenue, verifie."

case "$MODE" in
  test)
    envoyer "TEST : veille externe de la base ONSTAGE" "TEST ONSTAGE (pas de panne) : la veille externe de la base marche. Si la base ne repond plus, tu recevras ce SMS et ce mail."
    ;;
  une)
    # panne = 2 contrôles rates de suite (environ 3 min) ET réseau GitHub qui marche
    if base_ok; then exit 0; fi
    sleep "$PAUSE"
    if base_ok; then exit 0; fi
    reseau_ok || exit 0
    [ "${ALERTER:-oui}" = "oui" ] && envoyer "URGENT : la base ONSTAGE ne répond plus" "$PANNE"
    exit 1
    ;;
  boucle)
    # panne : 2 contrôles rates de suite (≈ 3 min) + réseau GitHub qui marche
    # lente : 3 minutes de suite au-dessus de 8 s + réseau GitHub rapide
    # retour : seulement si un SMS de panne est vraiment parti
    fin=$(( $(date +%s) + DUREE_BOUCLE*60 )); der_panne=0; der_lente=0; alerte_envoyee=0; rates=0; lents=0
    while [ "$(date +%s)" -lt "$fin" ]; do
      if base_ok; then
        rates=0
        if [ "$alerte_envoyee" = 1 ]; then envoyer "Base ONSTAGE revenue" "$RETOUR"; alerte_envoyee=0; fi
        if awk "BEGIN{exit !($DUREE > 8)}" && reseau_rapide; then lents=$((lents+1)); else lents=0; fi
        if [ "$lents" -ge 3 ] && [ $(( $(date +%s) - der_lente )) -gt 3600 ]; then
          envoyer "URGENT : la base ONSTAGE est très lente" "$LENTE"; der_lente=$(date +%s); lents=0
        fi
      else
        lents=0
        if reseau_ok; then rates=$((rates+1)); fi
        if [ "$rates" -ge 2 ] && [ $(( $(date +%s) - der_panne )) -gt 3600 ]; then
          envoyer "URGENT : la base ONSTAGE ne répond plus" "$PANNE"; der_panne=$(date +%s); alerte_envoyee=1
        fi
      fi
      tour=$(( ${tour:-0} + 1 )); [ $(( tour % 10 )) = 1 ] && sites_controle
      [ "$tour" = 1 ] && certificats_controle
      sleep "$PAUSE"
    done
    ;;
  sites)
    sites_controle
    certificats_controle
    ;;
esac
