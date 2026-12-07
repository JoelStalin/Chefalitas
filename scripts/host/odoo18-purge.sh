#!/usr/bin/env bash
# Retiro definitivo del Odoo 18 legado en el servidor de produccion (DESKTOP-3RD2JRI). Solo por host-maintenance.yml (G7).
#
# export          Empaqueta TODO lo del Odoo 18 en un .tar.gz con su sha256, para descargarlo fuera del servidor:
#                 /srv/chefalitas (base Postgres en frio, filestore, addons, config, respaldos), /srv/chefalitas-migration-stage,
#                 los volumenes anonimos de chefalitas-db-prod y metadatos (docker inspect, unidad systemd, wsl.conf).
#                 Exige que los contenedores del legado esten apagados (copia en frio = consistente).
# purge <sha256>  Solo si el sha256 coincide con el paquete exportado (prueba de que ya se descargo y verifico):
#                 deja /srv/chefalitas solo con el tunel, borra contenedores, volumenes, red, imagenes, cache de build,
#                 datos y el propio paquete. Odoo 20 (chefalitas-odoo20) y el tunel no se tocan salvo recrear cloudflared.
set -euo pipefail

ACTION="${1:?uso: odoo18-purge.sh export | purge <sha256>}"
LEGACY_DIR=/srv/chefalitas
STAGE_DIR=/srv/chefalitas-migration-stage
EXPORT_DIR=/srv/chefalitas-odoo18-export
CONTAINERS=(chefalitas-nginx-prod chefalitas-origin-bridge chefalitas-odoo-prod chefalitas-db-prod)
IMAGES=(chefalitas-odoo-custom:18.0 alpine/socat:latest cloudflare/cloudflared:rollback)
NETWORK=chefalitas_default
UNIT=chefalitas-compose.service
TUNNEL=chefalitas-cloudflared-prod
ODOO20_URL=http://127.0.0.1:18080/web/login
HERE="$(cd "$(dirname "$0")" && pwd)"
# lo unico que se queda en /srv/chefalitas: el tunel y su arranque
KEEP=(compose.yaml config.yml 36e3796f-53c5-4046-9252-09ac17d395ac.json secrets boot.sh boot.log)

log() { echo "[$(date -u +%FT%TZ)] $*"; }
die() { log "ERROR: $*"; exit 1; }

check_odoo20() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 20 "$ODOO20_URL" || true)"
  log "Odoo 20 $ODOO20_URL -> HTTP $code"
  [ "$code" = 200 ]
}
tunnel_running() { docker inspect -f '{{.State.Running}}' "$TUNNEL" 2>/dev/null | grep -q true; }

# volumenes anonimos montados por chefalitas-db-prod (y huerfanos creados por el stack viejo)
legacy_volumes() {
  if docker inspect chefalitas-db-prod >/dev/null 2>&1; then
    docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' chefalitas-db-prod | grep -E '^[0-9a-f]{64}$' || true
  fi
  # huerfanos: anonimos (64 hex) sin ningun contenedor
  for v in $(docker volume ls -q --filter dangling=true); do
    [[ "$v" =~ ^[0-9a-f]{64}$ ]] && echo "$v"
  done
}

latest_export() { sudo sh -c "ls -1 $EXPORT_DIR/chefalitas-odoo18-full-*.tar.gz 2>/dev/null" | tail -1; }

do_export() {
  for c in "${CONTAINERS[@]}"; do
    if docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null | grep -q true; then
      die "$c esta corriendo: apaga el legado antes (copia en frio)"
    fi
  done
  local ts out meta vols=() paths=()
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  out="$EXPORT_DIR/chefalitas-odoo18-full-$ts.tar.gz"
  sudo mkdir -p "$EXPORT_DIR"
  sudo chown "$(id -un):$(id -gn)" "$EXPORT_DIR"
  chmod 700 "$EXPORT_DIR"

  meta="$(mktemp -d)"
  mkdir "$meta/odoo18-meta"
  docker inspect "${CONTAINERS[@]}" > "$meta/odoo18-meta/containers.json" 2>/dev/null || true
  docker image inspect chefalitas-odoo-custom:18.0 > "$meta/odoo18-meta/image-chefalitas-odoo-custom-18.0.json" 2>/dev/null || true
  sudo cat "/etc/systemd/system/$UNIT" > "$meta/odoo18-meta/$UNIT" 2>/dev/null || true
  cat /etc/wsl.conf > "$meta/odoo18-meta/wsl.conf" 2>/dev/null || true
  docker volume ls > "$meta/odoo18-meta/volumes.txt"
  docker images > "$meta/odoo18-meta/images.txt"

  paths+=(srv/chefalitas)
  sudo test -d "$STAGE_DIR" && paths+=(srv/chefalitas-migration-stage)
  mapfile -t vols < <(legacy_volumes | grep -v '^$' | sort -u)
  for v in "${vols[@]}"; do
    sudo test -d "/var/lib/docker/volumes/$v" && paths+=("var/lib/docker/volumes/$v")
  done
  printf '%s\n' "${vols[@]}" > "$meta/odoo18-meta/legacy-volumes.txt"
  log "empaquetando: ${paths[*]} + metadatos"

  sudo tar --numeric-owner -czf "$out" -C / "${paths[@]}" -C "$meta" odoo18-meta
  rm -rf "$meta"
  sudo chown "$(id -un):$(id -gn)" "$out"
  chmod 600 "$out"

  gzip -t "$out" || die "el gzip no pasa la prueba"
  tar -tzf "$out" > "$EXPORT_DIR/listing.txt"
  grep -q '^srv/chefalitas/db_data/PG_VERSION$' "$EXPORT_DIR/listing.txt" || die "falta la base Postgres en el paquete"
  grep -q '^srv/chefalitas/data/' "$EXPORT_DIR/listing.txt" || die "falta el filestore en el paquete"
  rm -f "$EXPORT_DIR/listing.txt"

  (cd "$EXPORT_DIR" && sha256sum "$(basename "$out")" > "$(basename "$out").sha256")
  chmod 600 "$out.sha256"
  log "paquete: $out ($(stat -c %s "$out") bytes)"
  log "sha256: $(cut -d' ' -f1 "$out.sha256")"
}

wait_tunnel_registered() {
  local since="$1" started
  started="$(docker inspect -f '{{.State.StartedAt}}' "$TUNNEL")"
  if [[ "$started" < "$since" ]]; then log "cloudflared no se recreo (sigue el mismo contenedor)"; return 0; fi
  for _ in $(seq 1 24); do
    docker logs --since "$since" "$TUNNEL" 2>&1 | grep -q 'Registered tunnel connection' && return 0
    sleep 5
  done
  return 1
}

do_purge() {
  local want="${1:?falta el sha256 del paquete descargado}" out have rb since
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "sha256 invalido"
  out="$(latest_export)"
  [ -n "$out" ] || die "no hay paquete exportado en $EXPORT_DIR"
  have="$(sudo sha256sum "$out" | cut -d' ' -f1)"
  [ "$have" = "$want" ] || die "el sha256 no coincide con $out: no se borra nada"
  log "sha256 confirmado para $(basename "$out")"
  check_odoo20 || die "Odoo 20 no responde: no se toca nada"
  tunnel_running || die "$TUNNEL no esta corriendo: no se toca nada"

  # 1) /srv/chefalitas pasa a tener solo el tunel (el override viejo hacia depender cloudflared de odoo:
  #    al reiniciar WSL, boot.sh habria vuelto a levantar Odoo 18 y su base)
  rb="$(mktemp -d)"
  sudo cp -p "$LEGACY_DIR/compose.yaml" "$rb/" 2>/dev/null || true
  sudo cp -p "$LEGACY_DIR/compose.override.yaml" "$rb/" 2>/dev/null || true
  sudo install -m 644 "$HERE/tunnel-compose.yaml" "$LEGACY_DIR/compose.yaml"
  sudo rm -f "$LEGACY_DIR/compose.override.yaml"
  since="$(date -u +%FT%TZ)"
  if ! (cd "$LEGACY_DIR" && docker compose up -d cloudflared) || ! wait_tunnel_registered "$since"; then
    log "el tunel no volvio a registrarse: restaurando compose anterior"
    sudo cp -p "$rb"/compose*.yaml "$LEGACY_DIR/"
    (cd "$LEGACY_DIR" && docker compose up -d --no-deps cloudflared) || true
    die "tunel restaurado con la configuracion anterior; no se borro nada"
  fi
  sudo rm -rf "$rb"
  log "tunel registrado con el compose nuevo (solo cloudflared)"
  check_odoo20 || die "Odoo 20 dejo de responder tras recrear el tunel"

  # 2) contenedores, volumenes y red del legado
  local vols=()
  mapfile -t vols < <(legacy_volumes | grep -v '^$' | sort -u)
  for c in "${CONTAINERS[@]}"; do
    docker inspect "$c" >/dev/null 2>&1 && docker rm -f "$c" >/dev/null && log "contenedor borrado: $c"
  done
  for v in "${vols[@]}"; do
    docker volume rm "$v" >/dev/null 2>&1 && log "volumen borrado: $v" || log "volumen no borrado (en uso o inexistente): $v"
  done
  docker network inspect "$NETWORK" >/dev/null 2>&1 && docker network rm "$NETWORK" >/dev/null && log "red borrada: $NETWORK"

  # 3) imagenes y residuos de Docker (Odoo 20 usa odoo:20.0, postgres:16-alpine y nginx:alpine: se quedan)
  for i in "${IMAGES[@]}"; do
    docker image inspect "$i" >/dev/null 2>&1 && { docker rmi "$i" >/dev/null && log "imagen borrada: $i" || log "imagen en uso, se deja: $i"; }
  done
  docker image prune -f >/dev/null
  docker builder prune -af >/dev/null
  log "imagenes colgantes y cache de build borradas"

  # 4) unidad systemd del stack viejo
  if [ -f "/etc/systemd/system/$UNIT" ]; then
    sudo systemctl disable "$UNIT" >/dev/null 2>&1 || true
    sudo rm -f "/etc/systemd/system/$UNIT"
    sudo systemctl daemon-reload
    sudo systemctl reset-failed "$UNIT" 2>/dev/null || true
    log "unidad borrada: $UNIT"
  fi

  # 5) archivos del Odoo 18 (todo menos lo del tunel) y la zona de migracion
  local keep_re entry
  keep_re="^($(IFS='|'; echo "${KEEP[*]}" | sed 's/\./\\./g'))$"
  while IFS= read -r entry; do
    [[ "$entry" =~ $keep_re ]] && continue
    sudo rm -rf -- "$LEGACY_DIR/$entry"
    log "borrado: $LEGACY_DIR/$entry"
  done < <(sudo ls -A "$LEGACY_DIR")
  sudo rm -rf -- "$STAGE_DIR" && log "borrado: $STAGE_DIR"

  # 6) el paquete exportado (ya esta fuera del servidor, verificado por sha256)
  sudo rm -rf -- "$EXPORT_DIR"
  log "borrado: $EXPORT_DIR"

  check_odoo20 || die "Odoo 20 no responde al final"
  tunnel_running || die "$TUNNEL no esta corriendo al final"
  log "Odoo 18 eliminado del servidor. Queda: Odoo 20 + tunel."
}

case "$ACTION" in
  export) do_export ;;
  purge) do_purge "${2:-}" ;;
  *) echo "accion desconocida: $ACTION" >&2; exit 2 ;;
esac
