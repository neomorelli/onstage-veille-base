# Veille de la base ONSTAGE
Vérifie toutes les 5 minutes que la base répond. Sinon, SMS et mail.

## Pièges
- 26/12 : une boucle lancée par `workflow_dispatch` tourne sur le commit du moment où elle a été PROGRAMMÉE, pas de son démarrage. La boucle suivante est programmée au début de la précédente : un changement de `veille.sh` ne tourne donc qu'après ~6 h, voire ~12 h. Pour le prendre tout de suite : `gh workflow run veille.yml -f mode=boucle` (la nouvelle demande en attente remplace l'ancienne, la boucle en cours continue). Preuve immédiate sans attendre : `-f mode=sites`.
- Le journal d'une boucle n'est lisible qu'à sa fin (5 h 45) : prouver avec un run `mode=sites` sur le même commit.
