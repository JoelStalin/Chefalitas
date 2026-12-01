#!/usr/bin/env bash
# Actualiza el conector del tunel (chefalitas-cloudflared-prod, servicio cloudflared de /srv/chefalitas) a la ultima imagen.
# Si en 120 s no registra conexiones con Cloudflare, vuelve a la imagen anterior. Lo ejecuta host-maintenance.yml (G7).
set -euo pipefail
LEGACY_DIR=/srv/chefalitas
NAME=chefalitas-cloudflared-prod
IMAGE=cloudflare/cloudflared:latest

log() { echo "[$(date -u +%FT%TZ)] $*"; }

registered_since() {  # $1 = marca de tiempo RFC3339
  docker logs --since "$1" "$NAME" 2>&1 | grep -c 'Registered tunnel connection' || true
}

wait_registered() {
  local since="$1" n
  for _ in $(seq 1 24); do
    n="$(registered_since "$since")"
    [ "${n:-0}" -ge 1 ] && { log "tunel registrado ($n conexiones)"; return 0; }
    sleep 5
  done
  return 1
}

old_id="$(docker inspect -f '{{.Image}}' "$NAME")"
old_ver="$(docker logs "$NAME" 2>&1 | grep -oE 'Version [0-9.]+' | tail -1 || true)"
log "imagen actual $old_id ($old_ver)"
docker tag "$old_id" cloudflare/cloudflared:rollback

docker pull -q "$IMAGE"
new_id="$(docker image inspect -f '{{.Id}}' "$IMAGE")"
if [ "$new_id" = "$old_id" ]; then log "ya esta en la ultima imagen"; exit 0; fi

cd "$LEGACY_DIR"
since="$(date -u +%FT%TZ)"
docker compose up -d --no-deps cloudflared
if wait_registered "$since"; then
  log "cloudflared actualizado: $(docker logs "$NAME" 2>&1 | grep -oE 'Version [0-9.]+' | tail -1)"
  exit 0
fi

log "el tunel no se registro con la imagen nueva: volviendo a la anterior"
docker tag cloudflare/cloudflared:rollback "$IMAGE"
since="$(date -u +%FT%TZ)"
docker compose up -d --no-deps --force-recreate cloudflared
wait_registered "$since" && log "rollback OK" || log "ATENCION: el tunel sigue sin registrarse tras el rollback"
exit 1
