#!/usr/bin/env bash
set -euo pipefail

# Carga config
CONF="config.file"
[[ -f "$CONF" ]] && . "$CONF"

# Valores por defecto si faltan
: "${IFACE:=eth0}"
: "${SUBNET:=192.168.1.0/24}"
: "${CAMERA_MAC:=}"
: "${CAMERA_HOST:=}"
: "${PORTS_TCP:=8765 554}"
: "${PORTS_UDP:=554}"
: "${CHECK_INTERVAL:=15}"
: "${TAILSCALE_BIND:=}"

LOG_TAG="camcontrol"
STATE_FILE="/run/cam_fwd.state"

log(){ echo "[$LOG_TAG] $*" | systemd-cat -t "$LOG_TAG" || echo "[$LOG_TAG] $*"; }

auto_bind() {
  if [[ -n "$TAILSCALE_BIND" ]]; then
    echo "$TAILSCALE_BIND"
    return
  fi
  if command -v tailscale >/dev/null 2>&1; then
    local ip
    ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
    [[ -n "$ip" ]] && { echo "$ip"; return; }
  fi
  echo "0.0.0.0"
}

BIND_ADDR="$(auto_bind)"
log "Escuchando en: $BIND_ADDR"

find_ip_by_mac() {
  # Dispara ARP en la subred para “poblar” vecinos
  nmap -n -sn -e "$IFACE" "$SUBNET" >/dev/null 2>&1 || true
  # Busca la MAC en la tabla de vecinos
  ip neigh | awk -v mac="$CAMERA_MAC" 'tolower($5)==tolower(mac){print $1; exit}'
}

find_ip_by_host() {
  getent hosts "$CAMERA_HOST" | awk '{print $1}' | head -n1
}

kill_forwarders() {
  pkill -f "socat .*TCP-LISTEN:" 2>/dev/null || true
  pkill -f "socat .*UDP-LISTEN:" 2>/dev/null || true
}

start_forwarders() {
  local target_ip="$1"

  kill_forwarders

  # TCP
  for p in $PORTS_TCP; do
    nohup socat TCP-LISTEN:"$p",bind="$BIND_ADDR",fork,reuseaddr,keepalive \
              TCP:"$target_ip":"$p" \
              >/var/log/${LOG_TAG}_tcp_${p}.log 2>&1 &
  done

  # UDP
  for p in $PORTS_UDP; do
    nohup socat UDP-LISTEN:"$p",bind="$BIND_ADDR",fork,reuseaddr \
              UDP:"$target_ip":"$p" \
              >/var/log/${LOG_TAG}_udp_${p}.log 2>&1 &
  done
}

find_camera_ip() {
  local ip=""
  if [[ -n "$CAMERA_MAC" ]]; then
    log "Por mac"
    ip="$(find_ip_by_mac || true)"
  elif [[ -n "$CAMERA_HOST" ]]; then
    log "Por camera host" 
    ip="$(find_ip_by_host || true)"
  fi
  [[ -n "$ip" ]] && echo "$ip"
}

main() {
  mkdir -p /run
  : > "$STATE_FILE" || true
  local current_ip=""

  while true; do
    local new_ip
    new_ip="$(find_camera_ip || true)"

    if [[ -n "$new_ip" ]]; then
      if [[ "$new_ip" != "$current_ip" ]]; then
        log "Cámara en $new_ip (antes: ${current_ip:-none}). Reiniciando forwards…"
        start_forwarders "$new_ip"
        current_ip="$new_ip"
        echo "$current_ip" > "$STATE_FILE"
      fi
    else
      if [[ -n "$current_ip" ]]; then
        log "Cámara no localizada. Parando forwards."
        kill_forwarders
        current_ip=""
        : > "$STATE_FILE"
      fi
    fi

    sleep "$CHECK_INTERVAL"
  done
}

trap 'kill_forwarders; exit 0' SIGINT SIGTERM
main "$@"



