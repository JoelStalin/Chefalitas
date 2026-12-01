#!/usr/bin/env bash
# Retira (stop) o reactiva (start) el Odoo 18 legado de /srv/chefalitas en el servidor de produccion (DESKTOP-3RD2JRI).
# Lo ejecuta el workflow host-maintenance.yml; nunca a mano (G7).
#
# stop:  respalda la base Odoo 18 completa, apaga odoo/nginx/db/origin-bridge del stack viejo y evita que vuelvan al
#        arrancar WSL (boot.sh solo levanta cloudflared; se deshabilita chefalitas-compose.service).
#        No borra datos: /srv/chefalitas/db_data y /srv/chefalitas/data quedan intactos.
#        El tunel (chefalitas-cloudflared-prod) sigue vivo: es el que publica Odoo 20.
# start: deshace todo lo anterior (restaura boot.sh desde su respaldo y levanta el stack viejo).
set -euo pipefail

ACTION="${1:?uso: odoo18-legacy.sh stop|start}"
LEGACY_DIR=/srv/chefalitas
BOOT="$LEGACY_DIR/boot.sh"
BOOT_BAK="$LEGACY_DIR/boot.sh.bak-before-odoo18-retire"
UNIT=chefalitas-compose.service
CONTAINERS=(chefalitas-nginx-prod chefalitas-origin-bridge chefalitas-odoo-prod chefalitas-db-prod)
TUNNEL=chefalitas-cloudflared-prod
ODOO20_URL=http://127.0.0.1:18080/web/login

log() { echo "[$(date -u +%FT%TZ)] $*"; }

check_odoo20() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 20 "$ODOO20_URL" || true)"
  log "Odoo 20 $ODOO20_URL -> HTTP $code"
  [ "$code" = 200 ]
}

case "$ACTION" in
  stop)
    check_odoo20 || { log "Odoo 20 no responde: no se toca el legado"; exit 1; }
    docker inspect -f '{{.State.Running}}' "$TUNNEL" | grep -q true || { log "$TUNNEL no esta corriendo: abortado"; exit 1; }

    # 1) respaldo final de la base Odoo 18 (si su contenedor sigue arriba)
    if docker inspect -f '{{.State.Running}}' chefalitas-db-prod 2>/dev/null | grep -q true; then
      out="$LEGACY_DIR/backups/odoo18-final-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
      log "respaldando Odoo 18 en $out"
      docker exec chefalitas-db-prod pg_dumpall -U odoo | gzip -6 | sudo tee "$out" >/dev/null
      sudo gzip -t "$out"
      size="$(sudo stat -c %s "$out")"
      [ "$size" -gt 1048576 ] || { log "respaldo sospechoso ($size bytes): abortado"; exit 1; }
      sudo chmod 600 "$out"
      log "respaldo OK ($size bytes)"
    else
      log "chefalitas-db-prod ya estaba apagado: sin respaldo nuevo"
    fi

    # 2) que no vuelva al arrancar WSL
    if [ ! -f "$BOOT_BAK" ]; then sudo cp -p "$BOOT" "$BOOT_BAK"; fi
    sudo sed -i -E 's#^docker compose up -d$#docker compose up -d cloudflared#' "$BOOT"
    sudo sed -i -E 's#service: http://127\.0\.0\.1:8080$#service: http://127.0.0.1:18080#' "$BOOT"
    sudo bash -n "$BOOT"
    grep -qx 'docker compose up -d cloudflared' "$BOOT" || { log "no se pudo ajustar boot.sh"; sudo cp -p "$BOOT_BAK" "$BOOT"; exit 1; }
    sudo systemctl disable "$UNIT" 2>&1 || true
    sudo systemctl reset-failed "$UNIT" 2>/dev/null || true

    # 3) apagar (sin borrar contenedores ni volumenes)
    for c in "${CONTAINERS[@]}"; do
      if docker inspect "$c" >/dev/null 2>&1; then
        docker update --restart=no "$c" >/dev/null
        docker stop -t 30 "$c" >/dev/null
        log "apagado $c"
      fi
    done

    check_odoo20 || { log "Odoo 20 dejo de responder tras apagar el legado"; exit 1; }
    docker inspect -f '{{.State.Running}}' "$TUNNEL" | grep -q true || { log "$TUNNEL se detuvo"; exit 1; }
    log "Odoo 18 retirado. Revertir: workflow host-maintenance.yml con odoo18=start"
    ;;
  start)
    if [ -f "$BOOT_BAK" ]; then sudo cp -p "$BOOT_BAK" "$BOOT"; log "boot.sh restaurado"; fi
    sudo systemctl enable "$UNIT" 2>&1 || true
    for c in chefalitas-db-prod chefalitas-odoo-prod chefalitas-nginx-prod chefalitas-origin-bridge; do
      if docker inspect "$c" >/dev/null 2>&1; then
        docker update --restart=always "$c" >/dev/null
        docker start "$c" >/dev/null
        log "encendido $c"
      fi
    done
    ;;
  *) echo "accion desconocida: $ACTION" >&2; exit 2 ;;
esac
