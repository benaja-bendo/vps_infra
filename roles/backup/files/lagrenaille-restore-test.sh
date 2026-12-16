#!/usr/bin/env bash
# Test de restauration : rejoue la DERNIÈRE sauvegarde hors du serveur dans une
# base jetable et compare avec la production. À lancer à la main après
# l'installation, puis de temps en temps. Une sauvegarde qu'on n'a jamais
# restaurée n'est pas une sauvegarde.
#
# Ne modifie rien en production : la base de test est un conteneur éphémère,
# MinIO n'est que lu.
set -Eeuo pipefail
umask 077

ENV_FILE="${BACKUP_ENV_FILE:-/etc/lagrenaille-backup.env}"
# shellcheck source=/dev/null
. "$ENV_FILE"

STATE_DIR="${BACKUP_STATE_DIR:-/var/lib/lagrenaille-backup}"
PG_CONTAINER="${PG_CONTAINER:-postgres}"
MINIO_CONTAINER="${MINIO_CONTAINER:-minio}"
MINIO_DATA_PATH="${MINIO_DATA_PATH:-/data}"
TEST_PG="lagrenaille-restore-test-pg-$$"
RESTIC_HOST="lagrenaille"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
case "$STATE_DIR" in ""|"/") log "STATE_DIR invalide"; exit 2 ;; esac

mkdir -p "$STATE_DIR"
WORK="$(mktemp -d "$STATE_DIR/restore-test.XXXXXX")"
cleanup() {
  docker rm -fv "$TEST_PG" > /dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

log "Restauration de la dernière sauvegarde depuis le dépôt restic"
restic restore latest --host "$RESTIC_HOST" --tag daily --target "$WORK/restored" > /dev/null

dumps_dir="$(find "$WORK/restored" -type d -path '*/staging/postgres' | head -1)"
[ -n "$dumps_dir" ] || { log "ÉCHEC : aucun dump PostgreSQL dans la sauvegarde"; exit 1; }

image="$(docker inspect "$PG_CONTAINER" --format '{{.Config.Image}}')"
docker run -d --network none --memory 384m --cpus 0.5 --name "$TEST_PG" -e POSTGRES_USER=restoretest -e POSTGRES_PASSWORD=restoretest "$image" > /dev/null
# Le serveur temporaire d’initialisation écoute uniquement sur le socket Unix.
for _ in $(seq 1 60); do
  docker exec "$TEST_PG" pg_isready -h 127.0.0.1 -U restoretest > /dev/null 2>&1 && break
  sleep 1
done
docker exec "$TEST_PG" pg_isready -h 127.0.0.1 -U restoretest > /dev/null 2>&1 || { log "ÉCHEC : la base de test ne démarre pas"; exit 1; }

problems=0
shopt -s nullglob
for dump in "$dumps_dir"/*.dump; do
  db="$(basename "$dump" .dump)"
  log "Base « $db » : restauration dans la base jetable"
  docker exec "$TEST_PG" createdb -U restoretest "$db"
  docker exec -i "$TEST_PG" pg_restore --exit-on-error -U restoretest --no-owner --no-privileges -d "$db" < "$dump"

  tables="$(docker exec "$PG_CONTAINER" sh -c 'psql -U "$POSTGRES_USER" -d "$1" -At -c "SELECT tablename FROM pg_tables WHERE schemaname = '"'"'public'"'"' ORDER BY 1"' _ "$db")"
  printf '  %-34s %12s %12s\n' "table" "sauvegarde" "production"
  while IFS= read -r table; do
    [ -n "$table" ] || continue
    live="$(docker exec "$PG_CONTAINER" sh -c 'psql -U "$POSTGRES_USER" -d "$1" -At -c "SELECT count(*) FROM \"$2\""' _ "$db" "$table")"
    restored="$(docker exec "$TEST_PG" psql -U restoretest -d "$db" -At -c "SELECT count(*) FROM \"$table\"" 2> /dev/null || echo MANQUANTE)"
    flag=""
    if [ "$restored" = "MANQUANTE" ]; then flag="  <-- table absente de la sauvegarde"; problems=$((problems + 1))
    elif [ "$restored" = "0" ] && [ "$live" != "0" ]; then flag="  <-- vide alors que la production ne l'est pas"; problems=$((problems + 1)); fi
    printf '  %-34s %12s %12s%s\n' "$table" "$restored" "$live" "$flag"
  done <<< "$tables"
done

if [ "${SKIP_MINIO:-0}" != "1" ]; then
  restored_files="$(find "$WORK/restored" -type d -path '*/staging/minio' -exec find {} -type f \; | wc -l | tr -d ' ')"
  live_dir="$WORK/live-minio"
  mkdir -p "$live_dir"
  docker cp "$MINIO_CONTAINER:$MINIO_DATA_PATH/." "$live_dir/"
  live_files="$(find "$live_dir" -type f | wc -l | tr -d ' ')"
  log "MinIO : $restored_files fichiers restaurés, $live_files en production"
  if [ "$restored_files" = "0" ] && [ "$live_files" != "0" ]; then
    log "ÉCHEC : la sauvegarde ne contient aucun fichier MinIO alors que la production en a"
    problems=$((problems + 1))
  fi
fi

if [ "$problems" -eq 0 ]; then
  log "TEST DE RESTAURATION RÉUSSI"
else
  log "TEST DE RESTAURATION EN ÉCHEC : $problems problème(s)"
  exit 1
fi
