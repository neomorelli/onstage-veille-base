#!/usr/bin/env bash
# Veille externe de la base ONSTAGE (28/11/2026). Ne dépend pas de la base pour prévenir.
# usage : veille.sh une | boucle | test
#   une    : un contrôle (3 essais), alerte si panne, sort en erreur si panne
#   boucle : contrôle chaque minute pendant 345 min ; alerte panne (1 par heure), retour, lenteur
#   test   : envoie un SMS et un mail marqués TEST par le même chemin
set -u
MODE="${1:-une}"
URL="${URL_TEST:-https://kcbneihvfhtmjvvhhaff.supabase.co/rest/v1/rpc/veille_base_ping}"
PAUSE="${PAUSE_TEST:-60}"; ATTENTE="${ATTENTE_TEST:-20}"; DUREE_BOUCLE="${MIN_TEST:-345}"
PONT="https://kcbneihvfhtmjvvhhaff.supabase.co/functions/v1/claude-admin-sql"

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
  for f in sms.json mail.json; do
    for essai in 1 2 3; do
      r=$(curl -s -m 20 -X POST "$PONT" -H "x-claude-token: $TOK" -H "Content-Type: application/json" --data-binary @"$f")
      echo "envoi $f essai $essai : $(echo "$r" | jq -c '{ok,status}' 2>/dev/null || echo "$r" | head -c 200)"
      echo "$r" | jq -e '.ok == true' >/dev/null 2>&1 && break
      sleep 10
    done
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
      sleep "$PAUSE"
    done
    ;;
esac
