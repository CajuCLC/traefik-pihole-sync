#!/bin/sh

: "${PIHOLE_URL:?PIHOLE_URL required}"
: "${PIHOLE_PASSWORD:?PIHOLE_PASSWORD required}"
: "${TARGET_IP:?TARGET_IP required}"
: "${DOMAIN_SUFFIX:=local.magebr.com}"
: "${SYNC_INTERVAL:=60}"
: "${SKIP_TLS_VERIFY:=false}"
: "${EXTERNAL_SERVICES_FILE:=/etc/traefik/external-services.yml}"
: "${OUTPUT_FILE:=/etc/traefik/routes.yml}"

CURL_OPTS=""
if [ "$SKIP_TLS_VERIFY" = "true" ]; then
  CURL_OPTS="-k"
fi

SYNCED_FILE="/tmp/synced_domains"
SID=""
: > "$SYNCED_FILE"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1"; }

is_synced() { grep -qxF "$1" "$SYNCED_FILE" 2>/dev/null; }
mark_synced() { echo "$1" >> "$SYNCED_FILE"; }
unmark_synced() { sed -i "/^$(echo "$1" | sed 's/[.[\*^$/]/\\&/g')$/d" "$SYNCED_FILE"; }

auth() {
  response=$(curl -s $CURL_OPTS "${PIHOLE_URL}/api/auth" \
    -X POST -H "Content-Type: application/json" \
    -d "{\"password\":\"${PIHOLE_PASSWORD}\"}" 2>/dev/null)
  SID=$(echo "$response" | sed -n 's/.*"sid":"\([^"]*\)".*/\1/p')
  if [ -z "$SID" ]; then
    log "ERROR: Failed to authenticate. Response: $response"
    return 1
  fi
  log "Authenticated (SID: $(echo $SID | cut -c1-8)...)"
}

get_host_from_label() {
  docker inspect -f '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | grep 'traefik.http.routers.*\.rule=' \
    | sed -n 's/.*Host(`\([^`]*\)`).*/\1/p' \
    | head -1
}

get_router_name_from_label() {
  docker inspect -f '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | grep 'traefik.http.routers.*\.rule=' \
    | sed -n 's/.*traefik\.http\.routers\.\([^.]*\)\.rule=.*/\1/p' \
    | head -1
}

get_domain() {
  container_id="$1"
  explicit=$(docker inspect -f '{{index .Config.Labels "pihole.domain"}}' "$container_id" 2>/dev/null || true)
  if [ -n "$explicit" ] && [ "$explicit" != "<no value>" ]; then
    echo "$explicit"
    return
  fi
  host=$(get_host_from_label "$container_id")
  if [ -n "$host" ]; then
    echo "$host"
    return
  fi
  project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$container_id" 2>/dev/null || true)
  if [ -n "$project" ] && [ "$project" != "<no value>" ]; then
    name=$(echo "$project" | sed 's|^ix-||')
    echo "${name}.${DOMAIN_SUFFIX}"
    return
  fi
  name=$(docker inspect -f '{{.Name}}' "$container_id" | sed 's|^/||; s|^ix-||; s|-[0-9]*$||')
  echo "${name}.${DOMAIN_SUFFIX}"
}

get_published_port() {
  # 1. Check for explicit label
  port=$(docker inspect -f '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | grep 'traefik.http.services.*\.loadbalancer\.server\.port=' \
    | sed -n 's/.*port=\(.*\)/\1/p' \
    | head -1)
  if [ -n "$port" ]; then echo "$port"; return; fi
  # 2. Published port
  docker inspect -f '{{range $p, $conf := .NetworkSettings.Ports}}{{range $conf}}{{.HostPort}}{{"\n"}}{{end}}{{end}}' "$1" 2>/dev/null | head -1
}

get_scheme() {
  scheme=$(docker inspect -f '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | grep 'traefik.http.services.*\.loadbalancer\.server\.scheme=' \
    | sed -n 's/.*scheme=\(.*\)/\1/p' \
    | head -1)
  if [ -n "$scheme" ]; then echo "$scheme"; else echo "http"; fi
}

is_traefik_enabled() {
  val=$(docker inspect -f '{{index .Config.Labels "traefik.enable"}}' "$1" 2>/dev/null || true)
  [ "$val" = "true" ]
}

pihole_add() {
  if is_synced "$1"; then return; fi
  encoded=$(printf '%s' "${TARGET_IP} $1" | sed 's/ /%20/g')
  response=$(curl -s $CURL_OPTS -w '\n%{http_code}' -X PUT \
    "${PIHOLE_URL}/api/config/dns/hosts/${encoded}?sid=${SID}" 2>/dev/null)
  status=$(echo "$response" | tail -1)
  body=$(echo "$response" | sed '$d')
  if [ "$status" = "401" ]; then
    auth && pihole_add "$1" && return
  fi
  if [ "$status" = "201" ]; then
    log "Added DNS: $1 -> ${TARGET_IP}"
  elif echo "$body" | grep -q "already present"; then
    log "Exists DNS: $1"
  else
    log "WARN: DNS HTTP ${status} for $1: ${body}"
    return
  fi
  mark_synced "$1"
}

pihole_delete() {
  domain="$1"
  if [ -z "$domain" ] || [ "$domain" = ".${DOMAIN_SUFFIX}" ]; then return; fi
  encoded=$(printf '%s' "${TARGET_IP} $domain" | sed 's/ /%20/g')
  curl -s $CURL_OPTS -o /dev/null -X DELETE \
    "${PIHOLE_URL}/api/config/dns/hosts/${encoded}?sid=${SID}" 2>/dev/null || true
  unmark_synced "$domain"
  log "Removed DNS: $domain"
}

generate_routes() {
  # Prevent concurrent runs
  if [ -f /tmp/routes.lock ]; then return; fi
  touch /tmp/routes.lock
  tmp_file="${OUTPUT_FILE}.tmp"

  # Start with static routes
  if [ -f "$EXTERNAL_SERVICES_FILE" ]; then
    cat "$EXTERNAL_SERVICES_FILE" > "$tmp_file"
  else
    printf 'http:\n  routers:\n  services:\n' > "$tmp_file"
  fi

  # Append docker routes
  for id in $(docker ps -q); do
    if ! is_traefik_enabled "$id"; then continue; fi

    domain=$(get_domain "$id")
    port=$(get_published_port "$id")
    router_name=$(get_router_name_from_label "$id")
    scheme=$(get_scheme "$id")

    if [ -z "$port" ]; then continue; fi
    if [ -z "$router_name" ]; then
      router_name=$(echo "$domain" | sed 's/\..*//; s/[^a-zA-Z0-9]/-/g')
    fi

    # Append router under routers section
    sed -i "/^  routers:/a\\
    ${router_name}:\\
      rule: Host(\`${domain}\`)\\
      service: ${router_name}\\
      tls:\\
        certResolver: letsencrypt" "$tmp_file"

    # Append service under services section
    echo "    ${router_name}:
      loadBalancer:
        servers:
          - url: \"${scheme}://${TARGET_IP}:${port}\"" >> "$tmp_file"
  done

  if ! cmp -s "$tmp_file" "$OUTPUT_FILE" 2>/dev/null; then
    cat "$tmp_file" > "$OUTPUT_FILE"
    rm -f "$tmp_file"
    log "Updated routes: $OUTPUT_FILE"
  else
    rm -f "$tmp_file"
  fi
  rm -f /tmp/routes.lock
}

sync_all() {
  generate_routes
  for id in $(docker ps -q); do
    if is_traefik_enabled "$id"; then
      domain=$(get_domain "$id")
      pihole_add "$domain"
    fi
  done
}

log "Starting pihole-docker-dns-sync"
log "Pi-hole URL: ${PIHOLE_URL}"
log "Target IP: ${TARGET_IP}"
log "Domain suffix: ${DOMAIN_SUFFIX}"
log "Static file: ${EXTERNAL_SERVICES_FILE}"
log "Output file: ${OUTPUT_FILE}"
auth || { log "Could not authenticate. Exiting."; exit 1; }

log "Initial sync..."
sync_all
log "Initial sync done"

(
  while true; do
    sleep "$SYNC_INTERVAL"
    sync_all
  done
) &

docker events --filter 'type=container' --filter 'event=start' --filter 'event=die' --format '{{.Actor.ID}} {{.Action}}' | while read -r id event; do
  case "$event" in
    start*)
      sleep 2
      if is_traefik_enabled "$id"; then
        domain=$(get_domain "$id")
        pihole_add "$domain"
        generate_routes
      fi
      ;;
    die*)
      if is_traefik_enabled "$id"; then
        domain=$(get_domain "$id")
        pihole_delete "$domain"
        generate_routes
      fi
      ;;
  esac
done
