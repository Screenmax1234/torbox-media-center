#!/usr/bin/env bash
# Install the existing TorBox/*arr/Silo stack and add InfiniDysk 2.x.
# Provider credentials are supplied through INFINIDYSK_PROVIDERS_JSON or entered
# in the InfiniDysk UI after the first start.
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${TORBOX_INSTALL_DIR:-${SCRIPT_DIR}/torbox-media-server}"
COMPOSE_OVERLAY="${INSTALL_DIR}/docker-compose.infinidysk.yml"
ENV_FILE="${INSTALL_DIR}/.env"

die() { echo "[ERROR] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

random_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 24
    else
        od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

dotenv_quote() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '"%s"' "$value"
}

append_env() {
    local key="$1" value="$2"
    if grep -qE "^${key}=" "$ENV_FILE" 2>/dev/null; then
        return 0
    fi
    printf '%s=%s\n' "$key" "$(dotenv_quote "$value")" >>"$ENV_FILE"
}

write_overlay() {
    cat >"$COMPOSE_OVERLAY" <<'YAML'
services:
  infinidysk:
    image: ${INFINIDYSK_IMAGE:-ghcr.io/infinidysk/infinidysk-next:edge}
    container_name: infinidysk
    restart: unless-stopped
    networks: [media-network]
    ports:
      - "${INFINIDYSK_PORT:-3000}:3000"
    environment:
      PUID: ${PUID:-1000}
      PGID: ${PGID:-1000}
      TZ: ${TZ:-Etc/UTC}
      INFINIDYSK_ADMIN_USERNAME: ${INFINIDYSK_ADMIN_USERNAME:-admin}
      INFINIDYSK_ADMIN_PASSWORD: ${INFINIDYSK_ADMIN_PASSWORD:?Set INFINIDYSK_ADMIN_PASSWORD}
      INFINIDYSK__AUTH__API_KEY: ${INFINIDYSK__AUTH__API_KEY:?Set INFINIDYSK__AUTH__API_KEY}
      INFINIDYSK__SAB__API_KEY: ${INFINIDYSK__SAB__API_KEY:?Set INFINIDYSK__SAB__API_KEY}
      INFINIDYSK__MOUNT__DIR: /mnt/infinidysk
      INFINIDYSK__MOUNT__FUSE: "true"
      INFINIDYSK__PROVIDERS: ${INFINIDYSK__PROVIDERS:-[]}
      INFINIDYSK__ARR_INSTANCES: ${INFINIDYSK__ARR_INSTANCES:-[]}
    volumes:
      - "${CONFIG_DIR}/infinidysk:/config"
      - "${INFINIDYSK_HOST_MOUNT_PARENT:-/mnt}:/mnt:rshared"
      - "/sys/devices/virtual/bdi:/sys/devices/virtual/bdi:rw"
    devices:
      - /dev/fuse:/dev/fuse
    cap_add:
      - SYS_ADMIN
    security_opt:
      - apparmor:unconfined
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://localhost:3000/api/v1/health >/dev/null || curl -fsS http://localhost:3000/api/v1/health >/dev/null"]
      interval: 30s
      timeout: 10s
      retries: 10
      start_period: 60s
    depends_on:
      decypharr:
        condition: service_started
YAML
}

add_compose_file() {
    local current separator
    current="$(grep '^COMPOSE_FILE=' "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
    current="${current:-docker-compose.yml}"
    case ":$current:" in
        *":docker-compose.infinidysk.yml:"*) return 0 ;;
    esac
    separator=':'
    if grep -q '^COMPOSE_PATH_SEPARATOR=' "$ENV_FILE"; then
        separator="$(grep '^COMPOSE_PATH_SEPARATOR=' "$ENV_FILE" | cut -d= -f2- | tr -d '"' | tr -d "'")"
    fi
    current="${current}${separator}docker-compose.infinidysk.yml"
    sed -i '/^COMPOSE_FILE=/d' "$ENV_FILE"
    printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "$current")" >>"$ENV_FILE"
}

configure_arr_client() {
    local name="$1" url="$2" key="$3" category_field="$4" category="$5"
    local existing payload
    existing="$(curl -sf --connect-timeout 5 -H "X-Api-Key: $key" "$url/api/v3/downloadclient" 2>/dev/null || true)"
    if echo "$existing" | jq -e '.[] | select(.name == "InfiniDysk")' >/dev/null 2>&1; then
        info "$name already has the InfiniDysk download client."
        return 0
    fi
    payload="$(jq -cn --arg category_field "$category_field" --arg category "$category" --arg key "$INFINIDYSK__SAB__API_KEY" \
        '{name:"InfiniDysk",implementation:"Sabnzbd",configContract:"SabnzbdSettings",protocol:"usenet",enable:true,priority:1,removeCompletedDownloads:true,removeFailedDownloads:true,fields:[{name:"host",value:"infinidysk"},{name:"port",value:3000},{name:"useSsl",value:false},{name:"urlBase",value:"/api/v1/sabnzbd"},{name:"apiKey",value:$key},{name:"username",value:""},{name:"password",value:""},{name:$category_field,value:$category},{name:"removeCompletedDownloads",value:true},{name:"removeFailedDownloads",value:true}],tags:[]}')"
    curl -sf --connect-timeout 5 -X POST -H 'Content-Type: application/json' -H "X-Api-Key: $key" \
        "$url/api/v3/downloadclient?forceSave=true" -d "$payload" -o /dev/null ||
        die "Could not add InfiniDysk to $name. Check its API and container health."
    info "Added InfiniDysk to $name."
}

main() {
    need docker
    need curl
    need jq
    docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."

    if [[ ! -f "$ENV_FILE" ]]; then
        [[ -n "${TORBOX_API_KEY:-}" ]] || die "Set TORBOX_API_KEY before creating a fresh installation."
        info "Creating the base Radarr, Sonarr, Prowlarr and Silo installation."
        TORBOX_MEDIA_SERVER=silo TORBOX_ENABLE_SILO=true TORBOX_SILO_GPU="${TORBOX_SILO_GPU:-dri}" \
            bash "$SCRIPT_DIR/setup-fixed.sh" --yes
    fi
    [[ -f "$ENV_FILE" ]] || die "No installed .env found at $ENV_FILE."
    INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"
    ENV_FILE="$INSTALL_DIR/.env"
    COMPOSE_OVERLAY="$INSTALL_DIR/docker-compose.infinidysk.yml"

    mkdir -p "$INSTALL_DIR/configs/infinidysk"
    append_env INFINIDYSK_ADMIN_USERNAME "${INFINIDYSK_ADMIN_USERNAME:-admin}"
    append_env INFINIDYSK_ADMIN_PASSWORD "${INFINIDYSK_ADMIN_PASSWORD:-$(random_secret)}"
    append_env INFINIDYSK__AUTH__API_KEY "${INFINIDYSK__AUTH__API_KEY:-$(random_secret)}"
    append_env INFINIDYSK__SAB__API_KEY "${INFINIDYSK__SAB__API_KEY:-$(random_secret)}"
    append_env INFINIDYSK_HOST_MOUNT_PARENT "${INFINIDYSK_HOST_MOUNT_PARENT:-/mnt}"
    if [[ -n "${INFINIDYSK_PROVIDERS_JSON:-}" ]]; then
        printf '%s' "$INFINIDYSK_PROVIDERS_JSON" | jq -e 'type == "array"' >/dev/null || die "INFINIDYSK_PROVIDERS_JSON must be a JSON array."
        append_env INFINIDYSK__PROVIDERS "$INFINIDYSK_PROVIDERS_JSON"
    fi
    local radarr_key sonarr_key arr_instances
    radarr_key="$(grep '^RADARR_API_KEY=' "$ENV_FILE" | cut -d= -f2- | tr -d '"' | tr -d "'")"
    sonarr_key="$(grep '^SONARR_API_KEY=' "$ENV_FILE" | cut -d= -f2- | tr -d '"' | tr -d "'")"
    arr_instances="$(jq -cn --arg rkey "$radarr_key" --arg skey "$sonarr_key" \
        '[{id:"radarr",name:"Radarr",profile:"radarr",url:"http://radarr:7878",api_key:$rkey,enabled:true},{id:"sonarr",name:"Sonarr",profile:"sonarr",url:"http://sonarr:8989",api_key:$skey,enabled:true}]')"
    append_env INFINIDYSK__ARR_INSTANCES "$arr_instances"
    # Read the generated values back from the private .env before using them
    # for the Arr API calls. This also preserves values from an earlier run.
    INFINIDYSK__SAB__API_KEY="$(grep '^INFINIDYSK__SAB__API_KEY=' "$ENV_FILE" | cut -d= -f2- | tr -d '"')"
    write_overlay
    add_compose_file

    info "Validating and starting the complete stack."
    (cd "$INSTALL_DIR" && docker compose --env-file "$ENV_FILE" config -q)
    (cd "$INSTALL_DIR" && docker compose --env-file "$ENV_FILE" up -d --build)
    info "Waiting for InfiniDysk."
    (cd "$INSTALL_DIR" && docker compose --env-file "$ENV_FILE" up -d --wait infinidysk) || true

    [[ -n "$radarr_key" ]] && configure_arr_client Radarr http://127.0.0.1:7878 "$radarr_key" movieCategory radarr || true
    [[ -n "$sonarr_key" ]] && configure_arr_client Sonarr http://127.0.0.1:8989 "$sonarr_key" tvCategory sonarr || true

    echo ""
    echo "InfiniDysk installation complete."
    echo "UI: http://SERVER-IP:${INFINIDYSK_PORT:-3000}"
    echo "InfiniDysk config: $INSTALL_DIR/configs/infinidysk"
    if [[ -z "${INFINIDYSK_PROVIDERS_JSON:-}" ]]; then
        echo "Add your Usenet providers in the InfiniDysk UI before testing downloads."
    fi
}

main "$@"
