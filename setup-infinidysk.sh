#!/usr/bin/env bash
# Standalone InfiniDysk v2 stack. Installs only InfiniDysk, Radarr, Sonarr, Prowlarr and Silo.
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INFINIDYSK_INSTALL_DIR:-${SCRIPT_DIR}/infinidysk-media}"
CONFIG_DIR="${INFINIDYSK_CONFIG_DIR:-${INSTALL_DIR}/configs}"
DATA_DIR="${INFINIDYSK_DATA_DIR:-${INSTALL_DIR}/data}"
WORK_DIR="${INFINIDYSK_WORK_DIR:-${INSTALL_DIR}/silo-work}"
HOST_MOUNT_PARENT="${INFINIDYSK_HOST_MOUNT_PARENT:-/mnt}"
ENV_FILE="${INSTALL_DIR}/.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"

die() { echo "[ERROR] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
secret() { openssl rand -hex 24; }
quote() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//\$/\\\$}
    value=${value//\`/\\\`}
    printf '"%s"' "$value"
}

wait_http() {
    local url="$1" key="$2" attempts=120
    while (( attempts-- > 0 )); do
        curl -sf --connect-timeout 3 -H "X-Api-Key: $key" "$url" -o /dev/null 2>/dev/null && return 0
        sleep 2
    done
    return 1
}

write_env() {
    [[ -f "$ENV_FILE" ]] && return 0
    mkdir -p "$INSTALL_DIR"
    cat >"$ENV_FILE" <<EOF
PUID=$(quote "${INFINIDYSK_PUID:-1000}")
PGID=$(quote "${INFINIDYSK_PGID:-1000}")
TZ=$(quote "${TZ:-Etc/UTC}")
CONFIG_DIR=$(quote "$CONFIG_DIR")
DATA_DIR=$(quote "$DATA_DIR")
WORK_DIR=$(quote "$WORK_DIR")
HOST_MOUNT_PARENT=$(quote "$HOST_MOUNT_PARENT")
RADARR_API_KEY=$(quote "${RADARR_API_KEY:-$(secret)}")
SONARR_API_KEY=$(quote "${SONARR_API_KEY:-$(secret)}")
PROWLARR_API_KEY=$(quote "${PROWLARR_API_KEY:-$(secret)}")
BAZARR_API_KEY=$(quote "${BAZARR_API_KEY:-$(secret)}")
INFINIDYSK_ADMIN_USERNAME=$(quote "${INFINIDYSK_ADMIN_USERNAME:-admin}")
INFINIDYSK_ADMIN_PASSWORD=$(quote "${INFINIDYSK_ADMIN_PASSWORD:-$(secret)}")
INFINIDYSK__AUTH__API_KEY=$(quote "${INFINIDYSK__AUTH__API_KEY:-$(secret)}")
INFINIDYSK__SAB__API_KEY=$(quote "${INFINIDYSK__SAB__API_KEY:-$(secret)}")
INFINIDYSK_IMAGE=$(quote "${INFINIDYSK_IMAGE:-ghcr.io/infinidysk/infinidysk-next:edge}")
INFINIDYSK_PROVIDERS_JSON=$(quote "${INFINIDYSK_PROVIDERS_JSON:-[]}")
SILO_SECRET_KEY=$(quote "${SILO_SECRET_KEY:-$(secret)}")
SILO_ADMIN_USER=$(quote "${SILO_ADMIN_USER:-admin}")
SILO_ADMIN_EMAIL=$(quote "${SILO_ADMIN_EMAIL:-admin@media-server.local}")
SILO_ADMIN_PASS=$(quote "${SILO_ADMIN_PASS:-$(secret)}")
SILO_IMAGE=$(quote "${SILO_IMAGE:-ghcr.io/silo-server/silo-server:latest}")
EOF
    chmod 600 "$ENV_FILE"
}

write_arr_config() {
    local service="$1" port="$2" key="$3" branch="$4"
    mkdir -p "$CONFIG_DIR/$service"
    [[ -f "$CONFIG_DIR/$service/config.xml" ]] && return 0
    cat >"$CONFIG_DIR/$service/config.xml" <<EOF
<Config><LogLevel>info</LogLevel><EnableSsl>False</EnableSsl><Port>${port}</Port><SslPort>9898</SslPort><UrlBase></UrlBase><BindAddress>*</BindAddress><ApiKey>${key}</ApiKey><AuthenticationMethod>Forms</AuthenticationMethod><AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired><Branch>${branch}</Branch><InstanceName>${service^}</InstanceName></Config>
EOF
    chmod 600 "$CONFIG_DIR/$service/config.xml"
}

write_bazarr_config() {
    mkdir -p "$CONFIG_DIR/bazarr"
    [[ -f "$CONFIG_DIR/bazarr/config.yaml" ]] && return 0
    cat >"$CONFIG_DIR/bazarr/config.yaml" <<EOF
general:
  ip: "*"
  port: 6767
  use_sonarr: true
  use_radarr: true
  path_mappings: []
  path_mappings_movie: []
auth:
  apikey: "${BAZARR_API_KEY}"
sonarr:
  ip: "sonarr"
  port: 8989
  base_url: "/"
  ssl: false
  apikey: "${SONARR_API_KEY}"
radarr:
  ip: "radarr"
  port: 7878
  base_url: "/"
  ssl: false
  apikey: "${RADARR_API_KEY}"
EOF
    chmod 600 "$CONFIG_DIR/bazarr/config.yaml"
}

write_compose() {
    cat >"$COMPOSE_FILE" <<'YAML'
networks:
  media-network:
    driver: bridge
services:
  infinidysk:
    image: ${INFINIDYSK_IMAGE}
    container_name: infinidysk
    restart: unless-stopped
    networks: [media-network]
    ports: ["3000:3000"]
    environment:
      PUID: ${PUID}
      PGID: ${PGID}
      TZ: ${TZ}
      INFINIDYSK_ADMIN_USERNAME: ${INFINIDYSK_ADMIN_USERNAME}
      INFINIDYSK_ADMIN_PASSWORD: ${INFINIDYSK_ADMIN_PASSWORD}
      INFINIDYSK__AUTH__API_KEY: ${INFINIDYSK__AUTH__API_KEY}
      INFINIDYSK__SAB__API_KEY: ${INFINIDYSK__SAB__API_KEY}
      INFINIDYSK__MOUNT__DIR: /mnt/infinidysk
      INFINIDYSK__MOUNT__FUSE: "true"
      INFINIDYSK__PROVIDERS: ${INFINIDYSK_PROVIDERS_JSON}
      INFINIDYSK__ARR_INSTANCES: '[{"id":"radarr","name":"Radarr","profile":"radarr","url":"http://radarr:7878","api_key":"${RADARR_API_KEY}","enabled":true},{"id":"sonarr","name":"Sonarr","profile":"sonarr","url":"http://sonarr:8989","api_key":"${SONARR_API_KEY}","enabled":true}]'
    volumes:
      - "${CONFIG_DIR}/infinidysk:/config"
      - "${HOST_MOUNT_PARENT}:/mnt:rshared"
      - "/sys/devices/virtual/bdi:/sys/devices/virtual/bdi:rw"
    devices:
      - "/dev/fuse:/dev/fuse"
    cap_add: [SYS_ADMIN]
    security_opt: [apparmor:unconfined]
  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    container_name: prowlarr
    restart: unless-stopped
    networks: [media-network]
    ports: ["9696:9696"]
    environment:
      PUID: "${PUID}"
      PGID: "${PGID}"
      TZ: "${TZ}"
    volumes:
      - "${CONFIG_DIR}/prowlarr:/config"
  radarr:
    image: lscr.io/linuxserver/radarr:latest
    container_name: radarr
    restart: unless-stopped
    networks: [media-network]
    ports: ["7878:7878"]
    environment:
      PUID: "${PUID}"
      PGID: "${PGID}"
      TZ: "${TZ}"
    volumes:
      - "${CONFIG_DIR}/radarr:/config"
      - "${DATA_DIR}:/data"
      - "${HOST_MOUNT_PARENT}:/mnt:rslave"
  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
    container_name: sonarr
    restart: unless-stopped
    networks: [media-network]
    ports: ["8989:8989"]
    environment:
      PUID: "${PUID}"
      PGID: "${PGID}"
      TZ: "${TZ}"
    volumes:
      - "${CONFIG_DIR}/sonarr:/config"
      - "${DATA_DIR}:/data"
      - "${HOST_MOUNT_PARENT}:/mnt:rslave"
  bazarr:
    image: lscr.io/linuxserver/bazarr:latest
    container_name: bazarr
    restart: unless-stopped
    networks: [media-network]
    ports: ["6767:6767"]
    environment:
      PUID: "${PUID}"
      PGID: "${PGID}"
      TZ: "${TZ}"
    volumes:
      - "${CONFIG_DIR}/bazarr:/config"
      - "${DATA_DIR}:/data"
      - "${HOST_MOUNT_PARENT}:/mnt:rslave"
  silo:
    image: ${SILO_IMAGE}
    container_name: silo
    restart: unless-stopped
    stop_grace_period: 2m
    networks: [media-network]
    cap_add: [NET_ADMIN]
    environment:
      PORT: "8080"
      JF_PORT: "8096"
      ABS_PORT: "13378"
      SECRET_KEY: ${SILO_SECRET_KEY}
      PUID: "911"
      PGID: "911"
      TZ: ${TZ}
      ENABLE_REDIS: "true"
      ENABLE_MEILISEARCH: "false"
      MEDIA_CONTAINER_ROOT: /data/media
    ports: ["8090:8080", "8097:8096", "13379:13378"]
    volumes:
      - "${CONFIG_DIR}/silo:/config"
      - "${DATA_DIR}:/data:ro"
      - "${HOST_MOUNT_PARENT}:/mnt:ro,rslave"
      - "${WORK_DIR}/transcode:/tmp/silo-transcode"
      - "${WORK_DIR}/download-artifacts:/tmp/silo-download-artifacts"
    healthcheck:
      test: [CMD, curl, -fsS, "http://localhost:8080/api/v1/ready"]
      interval: 15s
      timeout: 5s
      start_period: 20m
      retries: 3
YAML
}

configure_bazarr() {
    local elapsed=0
    while (( elapsed < 120 )); do
        curl -sf -H "X-API-KEY: $BAZARR_KEY" "http://127.0.0.1:6767/api/system/status?apikey=$BAZARR_KEY" -o /dev/null 2>/dev/null && break
        sleep 3; elapsed=$((elapsed + 3))
    done
    (( elapsed < 120 )) || die "Bazarr did not become ready."
    curl -sf -X POST -H "X-API-KEY: $BAZARR_KEY" "http://127.0.0.1:6767/api/system/settings?apikey=$BAZARR_KEY" \
        --data-urlencode 'settings-general-use_sonarr=true' \
        --data-urlencode 'settings-general-use_radarr=true' \
        --data-urlencode 'settings-sonarr-ip=sonarr' \
        --data-urlencode 'settings-sonarr-port=8989' \
        --data-urlencode 'settings-sonarr-base_url=/' \
        --data-urlencode 'settings-sonarr-ssl=false' \
        --data-urlencode "settings-sonarr-apikey=$SONARR_KEY" \
        --data-urlencode 'settings-radarr-ip=radarr' \
        --data-urlencode 'settings-radarr-port=7878' \
        --data-urlencode 'settings-radarr-base_url=/' \
        --data-urlencode 'settings-radarr-ssl=false' \
        --data-urlencode "settings-radarr-apikey=$RADARR_KEY" -o /dev/null
}

arr_client() {
    local url="$1" key="$2" field="$3" category="$4" existing payload
    existing="$(curl -sf -H "X-Api-Key: $key" "$url/api/v3/downloadclient" 2>/dev/null || true)"
    echo "$existing" | jq -e '.[] | select(.name == "InfiniDysk")' >/dev/null 2>&1 && return 0
    payload="$(jq -cn --arg field "$field" --arg category "$category" --arg key "$INFINIDYSK_SAB_KEY" '{name:"InfiniDysk",implementation:"Sabnzbd",configContract:"SabnzbdSettings",protocol:"usenet",enable:true,priority:1,removeCompletedDownloads:true,removeFailedDownloads:true,fields:[{name:"host",value:"infinidysk"},{name:"port",value:3000},{name:"useSsl",value:false},{name:"urlBase",value:"/api/v1/sabnzbd"},{name:"apiKey",value:$key},{name:"username",value:""},{name:"password",value:""},{name:$field,value:$category}],tags:[]}')"
    curl -sf -X POST -H 'Content-Type: application/json' -H "X-Api-Key: $key" "$url/api/v3/downloadclient?forceSave=true" -d "$payload" -o /dev/null
}

arr_root_folder() {
    local url="$1" key="$2" path="$3" existing
    existing="$(curl -sf -H "X-Api-Key: $key" "$url/api/v3/rootfolder" 2>/dev/null || true)"
    echo "$existing" | jq -e --arg path "$path" '.[] | select(.path == $path)' >/dev/null 2>&1 && return 0
    curl -sf -X POST -H 'Content-Type: application/json' -H "X-Api-Key: $key" \
        "$url/api/v3/rootfolder" -d "$(jq -cn --arg path "$path" '{path:$path}')" -o /dev/null
}

prowlarr_apps() {
    local key="$1" existing
    existing="$(curl -sf -H "X-Api-Key: $key" http://127.0.0.1:9696/api/v1/applications 2>/dev/null || true)"
    if ! echo "$existing" | jq -e '.[] | select(.name == "Radarr")' >/dev/null 2>&1; then
        curl -sf -X POST -H 'Content-Type: application/json' -H "X-Api-Key: $key" 'http://127.0.0.1:9696/api/v1/applications?forceSave=true' -d "$(jq -cn --arg k "$RADARR_KEY" '{name:"Radarr",implementation:"Radarr",configContract:"RadarrSettings",syncLevel:"fullSync",fields:[{name:"prowlarrUrl",value:"http://prowlarr:9696"},{name:"baseUrl",value:"http://radarr:7878"},{name:"apiKey",value:$k},{name:"syncCategories",value:[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080]}],tags:[]}')" -o /dev/null
    fi
    if ! echo "$existing" | jq -e '.[] | select(.name == "Sonarr")' >/dev/null 2>&1; then
        curl -sf -X POST -H 'Content-Type: application/json' -H "X-Api-Key: $key" 'http://127.0.0.1:9696/api/v1/applications?forceSave=true' -d "$(jq -cn --arg k "$SONARR_KEY" '{name:"Sonarr",implementation:"Sonarr",configContract:"SonarrSettings",syncLevel:"fullSync",fields:[{name:"prowlarrUrl",value:"http://prowlarr:9696"},{name:"baseUrl",value:"http://sonarr:8989"},{name:"apiKey",value:$k},{name:"syncCategories",value:[5000,5010,5020,5030,5040,5045,5050,5060,5070,5080]}],tags:[]}')" -o /dev/null
    fi
}

configure_silo() {
    local base=http://127.0.0.1:8090 status needs token body response code libraries elapsed=0
    while (( elapsed < 1200 )); do
        curl -sf "$base/api/v1/ready" -o /dev/null 2>/dev/null && break
        sleep 3; elapsed=$((elapsed + 3))
    done
    (( elapsed < 1200 )) || die "Silo did not become ready. Check docker compose logs silo."
    status="$(curl -sf "$base/api/v2/system/setup")"
    needs="$(echo "$status" | jq -r '.needs_setup // .needsSetup // false')"
    if [[ "$needs" == true ]]; then
        body="$(jq -cn --arg u "$SILO_USER" --arg e "$SILO_EMAIL" --arg p "$SILO_PASS" '{username:$u,email:$e,password:$p,create_default_profile:true}')"
        response="$(curl -sS -H 'Content-Type: application/json' -X POST "$base/api/v2/auth/setup" -d "$body" -w $'\n%{http_code}')"
        code="${response##*$'\n'}"; token="$(echo "${response%$'\n'*}" | jq -r '.access_token // empty')"
        [[ "$code" == 201 && -n "$token" ]] || die "Silo admin setup failed with HTTP $code"
    else
        body="$(jq -cn --arg u "$SILO_USER" --arg p "$SILO_PASS" '{username:$u,password:$p}')"
        response="$(curl -sS -H 'Content-Type: application/json' -X POST "$base/api/v2/auth/login" -d "$body" -w $'\n%{http_code}')"
        token="$(echo "${response%$'\n'*}" | jq -r '.access_token // empty')"
        [[ -n "$token" ]] || die "Silo login failed. Check the credentials in $ENV_FILE."
    fi
    libraries="$(curl -sf -H "Authorization: Bearer $token" "$base/api/v2/libraries")"
    for entry in 'movies|Movies|/data/media/movies' 'series|TV Shows|/data/media/tv'; do
        IFS='|' read -r type name path <<<"$entry"
        if ! echo "$libraries" | jq -e --arg type "$type" --arg path "$path" '.items[]? | select(.type == $type and ((.paths // []) | index($path) != null))' >/dev/null; then
            curl -sf -X POST -H 'Content-Type: application/json' -H "Authorization: Bearer $token" "$base/api/v2/libraries" -d "$(jq -cn --arg type "$type" --arg name "$name" --arg path "$path" '{paths:[$path],type:$type,name:$name,metadata_language:"en",realtime_monitoring:true}')" -o /dev/null
        fi
    done
}

main() {
    need docker; need curl; need jq; need openssl
    docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."
    mkdir -p "$CONFIG_DIR"/{radarr,sonarr,prowlarr,bazarr,silo,infinidysk} "$DATA_DIR"/{media/{movies,tv},downloads} "$WORK_DIR"/{transcode,download-artifacts}
    write_env
    set -a; source "$ENV_FILE"; set +a
    RADARR_KEY="$RADARR_API_KEY"; SONARR_KEY="$SONARR_API_KEY"; PROWLARR_KEY="$PROWLARR_API_KEY"; INFINIDYSK_SAB_KEY="$INFINIDYSK__SAB__API_KEY"
    SILO_USER="$SILO_ADMIN_USER"; SILO_EMAIL="$SILO_ADMIN_EMAIL"; SILO_PASS="$SILO_ADMIN_PASS"
    write_arr_config radarr 7878 "$RADARR_KEY" master
    write_arr_config sonarr 8989 "$SONARR_KEY" main
    write_arr_config prowlarr 9696 "$PROWLARR_KEY" develop
    write_bazarr_config
    write_compose
    (cd "$INSTALL_DIR" && docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config -q)
    (cd "$INSTALL_DIR" && docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d)
    wait_http http://127.0.0.1:7878/api/v3/system/status "$RADARR_KEY" || die "Radarr did not become ready."
    wait_http http://127.0.0.1:8989/api/v3/system/status "$SONARR_KEY" || die "Sonarr did not become ready."
    wait_http http://127.0.0.1:9696/api/v1/system/status "$PROWLARR_KEY" || die "Prowlarr did not become ready."
    BAZARR_KEY="$BAZARR_API_KEY"
    arr_client http://127.0.0.1:7878 "$RADARR_KEY" movieCategory radarr
    arr_client http://127.0.0.1:8989 "$SONARR_KEY" tvCategory sonarr
    arr_root_folder http://127.0.0.1:7878 "$RADARR_KEY" /data/media/movies
    arr_root_folder http://127.0.0.1:8989 "$SONARR_KEY" /data/media/tv
    prowlarr_apps "$PROWLARR_KEY"
    configure_bazarr
    configure_silo
    echo "Standalone installation complete."
    echo "Radarr http://SERVER-IP:7878 | Sonarr http://SERVER-IP:8989 | Prowlarr http://SERVER-IP:9696"
    echo "InfiniDysk http://SERVER-IP:3000 | Silo http://SERVER-IP:8090"
    echo "Credentials are stored in $ENV_FILE"
}
main "$@"
