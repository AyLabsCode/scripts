#!/bin/sh
# Le script doit être placé dans /volume1/@GlacierBackup/etc/
set -eu
LC_ALL=C; export LC_ALL

# Récupération du fichier de database
script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
DB="$script_dir/Data backup.mapping.db"

[ -f "$DB" ] || { echo "ERREUR: fichier introuvable -> $(ls -la "$script_dir")" >&2; exit 1; }

# Requête: calcule les Gio par part, puis renvoie 3 colonnes (HA, Proxmox, homes)
SQL='
WITH agg AS (
  SELECT shareName,
         SUM(fileSize)/(1024.0*1024*1024) AS Gio
  FROM file_info_tb
  WHERE current = 1
    AND shareName IN ("Home Assistant","Proxmox","homes")
  GROUP BY shareName
)
SELECT
  printf("%.2f", IFNULL((SELECT Gio FROM agg WHERE shareName="Home Assistant"), 0)) AS home_assistant,
  printf("%.2f", IFNULL((SELECT Gio FROM agg WHERE shareName="Proxmox"), 0))        AS proxmox,
  printf("%.2f", IFNULL((SELECT Gio FROM agg WHERE shareName="homes"), 0))          AS homes
;'

# Exécution et lecture des 3 valeurs CSV dans 3 variables
line="$(sqlite3 -readonly -noheader -csv "$DB" "$SQL")"
IFS=, read -r HOME_ASSISTANT PROXMOX HOMES <<EOF
$line
EOF

# Vérification du statut de la dernière sauvegarde
BKP_STATUS_SQL="SELECT b.value FROM backup_info_tb b WHERE b.key='bkpStatus' LIMIT 1;"
BKP_STATUS="$(sqlite3 -readonly -noheader -csv "$DB" "$BKP_STATUS_SQL" 2>/dev/null | tr -d '\r')"


if [ "${BKP_STATUS:-}" = "0" ]; then
  STATUS_PREFIX=":white_check_mark: Sauvegarde OK"
  COLOR="#4CAF50"
else
  STATUS_PREFIX=":x: @channel Sauvegarde en erreur (code: ${BKP_STATUS:-inconnu})"
  COLOR="#F44336"
fi

# Récupération de la date
BKP_TIME_SQL="SELECT b.value FROM backup_info_tb b WHERE b.key='lastBkpTime' ORDER BY rowid DESC LIMIT 1;"
LAST_BKP_EPOCH="$(sqlite3 -readonly -noheader -csv "$DB" "$BKP_TIME_SQL" 2>/dev/null | tr -d '\r')"

# Normalisation s/ms
if [ -n "${LAST_BKP_EPOCH:-}" ]; then
  if [ "${#LAST_BKP_EPOCH}" -ge 13 ]; then
    LAST_BKP_SEC="${LAST_BKP_EPOCH%???}"    # coupe en ms -> s
  else
    LAST_BKP_SEC="$LAST_BKP_EPOCH"
  fi
  LAST_BKP_LOCAL="$(sqlite3 :memory: "SELECT datetime($LAST_BKP_SEC,'unixepoch','localtime');")"
else
  LAST_BKP_LOCAL="inconnue"
fi

# Mattermost
WEBHOOK_URL="https://webhook"
CHANNEL="channel"

# Datetime pour l'entête
NOW="$(date '+%Y-%m-%d %H:%M')"

# Total
TOTAL="$(awk -v a="$HOME_ASSISTANT" -v b="$PROXMOX" -v c="$HOMES" 'BEGIN{printf "%.2f", a+b+c}')"

# Construction du message
PRETEXT_RAW="$STATUS_PREFIX
:clock1: $LAST_BKP_LOCAL"
PRETEXT_JSON="$(printf '%s' "$PRETEXT_RAW" | awk 'BEGIN{RS=""; ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\r/,""); gsub(/\n/,"\\n"); print}')"

# Payload JSON (Slack-compatible attachments, supporté par Mattermost)
payload="$(cat <<EOF
{
  "channel": "$CHANNEL",
  "username": "Glacier Backup",
  "icon_emoji": ":ice_cube:",
  "attachments": [
    {
      "pretext": "$PRETEXT_JSON",
      "color": "$COLOR",
      "fields": [
        { "title": ":house: Home Assistant", "value": "$HOME_ASSISTANT Gio", "short": false },
        { "title": ":computer: Proxmox",        "value": "$PROXMOX Gio",        "short": false },
        { "title": ":file_folder: homes",          "value": "$HOMES Gio",          "short": false },
        { "title": ":arrow_forward: Total",          "value": "**$TOTAL Gio**",        "short": false }
      ]
    }
  ]
}
EOF
)"

# Envoi
curl -sS -X POST -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" || {
  echo "Echec envoi Mattermost" >&2
}
