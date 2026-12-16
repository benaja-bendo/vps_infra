#!/usr/bin/env bash
# Sauvegarde quotidienne de La Grenaille : bases PostgreSQL + fichiers MinIO,
# chiffrées par restic puis envoyées chez Swiss Backup (Infomaniak, Suisse).
#
# Installé par le rôle Ansible `backup`. Configuration : /etc/lagrenaille-backup.env.
# Ce script ne fait que LIRE la production (pg_dump, docker cp) : il n'écrit ni
# dans la base ni dans MinIO.
set -Eeuo pipefail
umask 077

ENV_FILE="${BACKUP_ENV_FILE:-/etc/lagrenaille-backup.env}"
# shellcheck source=/dev/null
. "$ENV_FILE"

STATE_DIR="${BACKUP_STATE_DIR:-/var/lib/lagrenaille-backup}"
PG_CONTAINER="${PG_CONTAINER:-postgres}"
MINIO_CONTAINER="${MINIO_CONTAINER:-minio}"
MINIO_DATA_PATH="${MINIO_DATA_PATH:-/data}"
KEEP_LOCAL_DUMPS="${KEEP_LOCAL_DUMPS:-3}"
KEEP_DAILY="${KEEP_DAILY:-14}"
KEEP_WEEKLY="${KEEP_WEEKLY:-8}"
KEEP_MONTHLY="${KEEP_MONTHLY:-12}"
RESTIC_HOST="lagrenaille"
STAGING="$STATE_DIR/staging"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY manquant dans $ENV_FILE}"
: "${RESTIC_PASSWORD:?RESTIC_PASSWORD manquant dans $ENV_FILE}"
case "$STATE_DIR" in ""|"/") log "STATE_DIR invalide : « $STATE_DIR »"; exit 2 ;; esac

mkdir -p "$STATE_DIR"
chmod 0755 "$STATE_DIR"

# Une seule sauvegarde à la fois.
if command -v flock >/dev/null 2>&1; then
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || { log "Une sauvegarde est déjà en cours, rien à faire."; exit 0; }
fi

cleanup() { rm -rf "$STAGING"; }
trap cleanup EXIT
trap 'log "ÉCHEC ligne $LINENO (code $?)"' ERR

rm -rf "$STAGING"
mkdir -p "$STAGING/postgres"

# --- 1. PostgreSQL : un dump par base + les rôles ---------------------------
log "PostgreSQL : liste des bases du conteneur $PG_CONTAINER"
databases="$(docker exec -i "$PG_CONTAINER" sh -c 'psql -U "$POSTGRES_USER" -d postgres -At' <<'SQL'
SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY 1;
SQL
)"
if [ -z "$databases" ]; then
  log "Aucune base trouvée : on refuse de produire une sauvegarde vide."
  exit 1
fi

while IFS= read -r db; do
  [ -n "$db" ] || continue
  dump="$STAGING/postgres/$db.dump"
  log "PostgreSQL : dump de « $db »"
  docker exec "$PG_CONTAINER" sh -c 'exec pg_dump -U "$POSTGRES_USER" -Fc "$1"' _ "$db" > "$dump"
  [ -s "$dump" ] || { log "Dump vide pour « $db »"; exit 1; }
  # Un dump illisible ne vaut rien : on vérifie qu'il se lit.
  docker exec -i "$PG_CONTAINER" pg_restore --list < "$dump" > /dev/null
done <<< "$databases"

docker exec "$PG_CONTAINER" sh -c 'exec pg_dumpall -U "$POSTGRES_USER" --globals-only' > "$STAGING/postgres/globals.sql"

# La valeur zéro conserve uniquement les fichiers temporaires du traitement.
if [ "$KEEP_LOCAL_DUMPS" -gt 0 ]; then
  today="$(date +%F)"
  mkdir -p "$STATE_DIR/dumps/$today"
  cp "$STAGING"/postgres/* "$STATE_DIR/dumps/$today/"
  find "$STATE_DIR/dumps" -mindepth 1 -maxdepth 1 -type d -mtime +"$KEEP_LOCAL_DUMPS" -exec rm -rf {} +
fi

# Vérifier le dépôt avant la copie volumineuse. Seul le code 10 de restic
# signale un dépôt absent. Une erreur Swift doit interrompre la sauvegarde.
if restic cat config > /dev/null; then
  log "Dépôt restic accessible"
else
  status=$?
  if [ "$status" -ne 10 ]; then
    log "Accès au dépôt impossible (code $status), initialisation annulée"
    exit "$status"
  fi
  log "Dépôt restic absent : initialisation"
  restic init
fi

# --- 3. MinIO : copie des fichiers téléversés par les clients ---------------
if [ "${SKIP_MINIO:-0}" != "1" ]; then
  log "MinIO : copie de $MINIO_DATA_PATH depuis le conteneur $MINIO_CONTAINER"
  docker inspect "$MINIO_CONTAINER" > /dev/null
  mkdir -p "$STAGING/minio"
  docker cp "$MINIO_CONTAINER:$MINIO_DATA_PATH/." "$STAGING/minio/"
  log "MinIO : $(find "$STAGING/minio" -type f | wc -l | tr -d ' ') fichiers copiés"
fi

# --- 4. Envoi chiffré hors du serveur ---------------------------------------
log "restic : envoi de la sauvegarde"
restic backup "$STAGING" --host "$RESTIC_HOST" --tag daily --ignore-inode --exclude-caches

log "restic : rotation (garde $KEEP_DAILY jours, $KEEP_WEEKLY semaines, $KEEP_MONTHLY mois)"
restic forget --host "$RESTIC_HOST" --group-by host \
  --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" --prune

# Le dimanche, on vérifie l'intégrité du dépôt (structure, pas tout le contenu).
if [ "$(date +%u)" = "7" ]; then
  log "restic : vérification d'intégrité (dimanche)"
  restic check
fi

date -u +%FT%TZ > "$STATE_DIR/last-success"
chmod 0644 "$STATE_DIR/last-success"
log "Sauvegarde terminée."
restic snapshots --host "$RESTIC_HOST" --latest 1 --compact
