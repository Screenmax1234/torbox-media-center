#!/usr/bin/env bash
set -euo pipefail
set -o errtrace
trap 'echo -e "\n\033[0;31m[ERROR] Unexpected error at line $LINENO in command: $BASH_COMMAND\033[0m"' ERR

# ============================================================================
#  TorBox Media Server - All-in-One Setup Script
#  Automated setup for a debrid-powered media server using Docker
#
#  Components: Prowlarr, Byparr, Decypharr, Bazarr, Seerr,
#              Radarr, Sonarr, rclone/FUSE mount, Plex or Jellyfin
#
#  Designed for CachyOS (Arch-based) but works on most Linux distros.
# ============================================================================

VERSION="1.2.0"
DRY_RUN=false
SERVICES_STARTED=false
NON_INTERACTIVE=false
SPINNER_PID=""

# Tracks any temp file created by run_with_spinner so the interrupt handler can clean it up.
SPINNER_TMPFILE=""

# Optional AIOStreams/Usenet settings. These are populated by gather_config and
# written to the private installed .env; they are deliberately not defaults in
# the base Compose file so existing TorBox-only installs stay unchanged.
AIOSTREAMS_ENABLED=false
AIOSTREAMS_USENET_MODE="none"
AIOSTREAMS_FUSE_ENABLED=false
AIOSTREAMS_PORT=3000
AIOSTREAMS_MOUNT_DIR="/mnt/aiostreams"
AIOSTREAMS_HOST_PARENT="/mnt"
AIOSTREAMS_CACHE_BYTES="0"
AIOSTREAMS_BASE_URL=""
AIOSTREAMS_SECRET_KEY=""
AIOSTREAMS_AUTH=""
AIOSTREAMS_AUTH_USER=""
AIOSTREAMS_AUTH_PASS=""
AIOSTREAMS_USENET_PROVIDERS="[]"
AIOSTREAMS_ARR_INSTANCES="[]"
AIOSTREAMS_NEWZNAB_URL=""
AIOSTREAMS_NEWZNAB_API_KEY=""

# Optional native Decypharr Usenet integration. The provider list is JSON so
# multiple primary/backup NNTP providers can be passed through safely.
DECYPHARR_USENET_ENABLED=false
DECYPHARR_USENET_PROVIDERS="[]"
DECYPHARR_USENET_DISK_PATH=""
DECYPHARR_USENET_PRIORITY=0

# Optional NZBHydra2 indexer aggregator. It is kept in its own Compose overlay
# so existing TorBox/Silo installs do not receive another container unless the
# operator explicitly enables it.
NZBHYDRA_ENABLED=false
NZBHYDRA_PORT=5076
NZBHYDRA_IMAGE="lscr.io/linuxserver/nzbhydra2:latest"

# Optional SuggestArr recommendation automation. SuggestArr is configured from
# its own web wizard after startup; no TMDb, media-server, or Seerr secret is
# collected by this installer.
SUGGESTARR_ENABLED=false
SUGGESTARR_PORT=5000
SUGGESTARR_IMAGE="ciuse99/suggestarr:latest"
SUGGESTARR_LOG_LEVEL="INFO"

# Optional Listseerr list-to-Seerr automation. Listseerr credentials and list
# definitions are configured in its own web UI after startup.
LISTSEERR_ENABLED=false
LISTSEERR_PORT=3001
LISTSEERR_IMAGE="ghcr.io/guillevc/listseerr:latest"
LISTSEERR_LOG_LEVEL="info"
LISTSEERR_ENCRYPTION_KEY=""

# Optional Recyclarr Trash Guides synchronizer.
RECYCLARR_ENABLED=false
RECYCLARR_IMAGE="ghcr.io/recyclarr/recyclarr:9"
RECYCLARR_API_KEY=""

trap 'cleanup_on_interrupt' INT TERM

cleanup_on_interrupt() {
    echo ""
    # Kill any background process started by run_with_spinner
    if [[ -n "${SPINNER_PID:-}" ]]; then
        # Try SIGTERM first to allow the background process to clean up, then SIGKILL
        kill -TERM "${SPINNER_PID}" 2>/dev/null || true
        sleep 0.2
        kill -9 "${SPINNER_PID}" 2>/dev/null || true
    fi
    # Remove any leftover spinner temp file from an in-flight background command
    if [[ -n "${SPINNER_TMPFILE:-}" && -e "${SPINNER_TMPFILE}" ]]; then
        rm -f "${SPINNER_TMPFILE}"
    fi
    # If containers were already started, stop them BEFORE deleting files to
    # avoid leaving containers with stale bind mounts pointing at deleted paths.
    if [[ "${SERVICES_STARTED:-}" == "true" && -f "${COMPOSE_FILE:-}" && -f "${ENV_FILE:-}" ]]; then
        log_warn "Stopping containers before cleanup..."
        if [[ ${#COMPOSE_CMD[@]} -eq 0 ]]; then
            detect_compose_cmd
        fi
        (cd "${INSTALL_DIR}" && "${COMPOSE_CMD[@]}" --env-file "${ENV_FILE}" down --remove-orphans) 2>/dev/null || true
    fi
    # Ensure FUSE mount point is unmounted before removing directories
    # to avoid leaving orphaned FUSE mounts in the kernel.
    if [[ -n "${MOUNT_DIR:-}" && -d "${MOUNT_DIR}" ]]; then
        if findmnt -n "${MOUNT_DIR}" &>/dev/null; then
            log_warn "Unmounting FUSE mount at ${MOUNT_DIR}..."
            sudo umount -l "${MOUNT_DIR}" 2>/dev/null || true
            # Wait briefly for kernel to release the mount
            sleep 1
        fi
    fi
    # If setup never completed (.env not written), remove partial installation
    if [[ ! -f "${ENV_FILE:-}" && -d "${INSTALL_DIR:-}" ]]; then
        log_warn "Setup interrupted before completion. Cleaning up partial installation..."
        rm -rf "${INSTALL_DIR:-}"
        log_info "Partial installation removed. Re-run setup.sh to start fresh."
    elif [[ -f "${ENV_FILE:-}" && ! -f "${SETUP_COMPLETE_FILE:-}" ]]; then
        # .env exists but setup_complete doesn't — install was interrupted mid-config
        log_warn "Setup interrupted during configuration. Cleaning up incomplete installation..."
        rm -rf "${INSTALL_DIR:-}"
        log_info "Incomplete installation removed. Re-run setup.sh to start fresh."
    else
        log_warn "Setup interrupted. Re-run to continue where you left off."
    fi
    exit 130
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${TORBOX_INSTALL_DIR:-${SCRIPT_DIR}/torbox-media-server}"
CONFIG_DIR="${INSTALL_DIR}/configs"
DATA_DIR="${INSTALL_DIR}/data"
MOUNT_DIR="/mnt/torbox-media"
ENV_FILE="${INSTALL_DIR}/.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
SETUP_COMPLETE_FILE="${INSTALL_DIR}/.setup_complete"

# Source shared environment parsing library
source "${SCRIPT_DIR}/lib/env.sh"
source "${SCRIPT_DIR}/lib/seerr.sh"
source "${SCRIPT_DIR}/lib/plex.sh"
source "${SCRIPT_DIR}/lib/silo.sh"
source "${SCRIPT_DIR}/lib/bazarr.sh"
source "${SCRIPT_DIR}/lib/nzbhydra.sh"
source "${SCRIPT_DIR}/lib/suggestarr.sh"
source "${SCRIPT_DIR}/lib/listseerr.sh"

# Published images follow upstream latest stable tags by default. Operators can
# set image variables in the installed .env to release tags or digests.

# Generate deterministic-length API keys (32-char hex, matching *arr format)
generate_api_key() {
    local key=""
    # Try each generator, capturing only on success
    if key=$(openssl rand -hex 16 2>/dev/null); then
        :
    elif key=$(xxd -p -l 16 /dev/urandom 2>/dev/null); then
        :
    elif key=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \t\n'); then
        :
    elif key=$(head -c 16 /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \t\n'); then
        :
    else
        echo ""
        return 1
    fi
    # Normalize: lowercase, strip non-hex, take first 32 chars
    key=$(echo "$key" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-f0-9' | head -c 32)
    if [[ ${#key} -ne 32 ]]; then
        echo ""
        return 1
    fi
    echo "$key"
}

# Generate secure random admin passwords (32 chars, ~192 bits entropy)
_gen_admin_pass() {
    local p=""
    if p=$(openssl rand -base64 32 2>/dev/null | tr -d '/+=' | head -c 32); then
        :
    elif p=$(head -c 32 /dev/urandom 2>/dev/null | base64 | tr -d '/+=' | head -c 32); then
        :
    fi
    echo "$p"
}

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

print_banner() {
    echo -e "${CYAN}"
    cat <<'EOF'
  ╔══════════════════════════════════════════════════════════════╗
  ║           TorBox Media Server - All-in-One Setup            ║
  ║                                                             ║
  ║   Prowlarr · Byparr · Decypharr · Bazarr · Seerr            ║
  ║   Radarr · Sonarr · rclone/FUSE · Plex/Jellyfin            ║
  ╚══════════════════════════════════════════════════════════════╝
EOF
    echo -e "${NC}"
}

log_info() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step() { echo -e "${BLUE}[STEP]${NC} ${BOLD}$*${NC}" >&2; }
log_section() {
    echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}" >&2
    echo -e "${CYAN}  $*${NC}" >&2
    echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n" >&2
}
mask_key() {
    local k="$1"
    if [[ ${#k} -gt 4 ]]; then echo "${k:0:4}...${k: -4}"; else echo "$k"; fi
}

# Quote a value for Docker Compose's dotenv parser. Newshosting passwords and
# AIOStreams JSON may contain characters that would otherwise be interpreted as
# comments, interpolation, or quote delimiters.
dotenv_quote() {
    local value="${1:-}"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    printf '"%s"' "$value"
}

# Service port registry (single source of truth for all port/label references)
SVC_ORDER=(decypharr prowlarr byparr radarr sonarr bazarr seerr)
declare -A SVC_PORTS=(
    [decypharr]=8282 [prowlarr]=9696 [byparr]=8191
    [radarr]=7878 [sonarr]=8989 [bazarr]=6767 [seerr]=5055 [suggestarr]=5000 [listseerr]=3001
)
declare -A SVC_LABELS=(
    [decypharr]="Decypharr" [prowlarr]="Prowlarr" [byparr]="Byparr"
    [radarr]="Radarr" [sonarr]="Sonarr" [bazarr]="Bazarr" [seerr]="Seerr" [suggestarr]="SuggestArr" [listseerr]="Listseerr"
)

print_service_urls() {
    local svc
    for svc in "${SVC_ORDER[@]}"; do
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "${SVC_LABELS[$svc]}" "$NC" "${SVC_PORTS[$svc]}"
    done
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "AIOStreams" "$NC" "${AIOSTREAMS_PORT:-3000}"
    elif [[ "$(env_val AIOSTREAMS_ENABLED || true)" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "AIOStreams" "$NC" "$(env_val AIOSTREAMS_PORT || echo 3000)"
    fi
    if [[ "$MEDIA_SERVER" == "plex" ]]; then
        printf "  %b%-14s%b http://localhost:32400/web\n" "$BOLD" "Plex" "$NC"
    elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
        printf "  %b%-14s%b http://localhost:8096\n" "$BOLD" "Jellyfin" "$NC"
    fi
    if [[ "${SUGGESTARR_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "SuggestArr" "$NC" "${SUGGESTARR_PORT:-5000}"
    fi
    if [[ "${LISTSEERR_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "Listseerr" "$NC" "${LISTSEERR_PORT:-3001}"
    fi
    if [[ "${SILO_ENABLED:-false}" == "true" || "$MEDIA_SERVER" == "silo" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "Silo" "$NC" "${SILO_HTTP_PORT:-8090}"
    fi
}

# Run a command in the background with a spinner animation
run_with_spinner() {
    local msg="$1"
    shift
    local spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    local tmpfile
    tmpfile=$(mktemp /tmp/torbox-setup.XXXXXX)
    SPINNER_TMPFILE="$tmpfile" # exposed to cleanup_on_interrupt trap
    "$@" >"$tmpfile" 2>&1 &
    local pid=$! i=0
    SPINNER_PID="$pid"
    while kill -0 "$pid" 2>/dev/null; do
        printf "\r  %s %s" "${spin_chars:i%${#spin_chars}:1}" "$msg"
        i=$((i + 1))
        sleep 0.1
    done
    local rc=0
    wait "$pid" && rc=0 || rc=$?
    printf "\r  %-$((${#msg} + 4))s\r" ""
    if [[ $rc -ne 0 ]]; then cat "$tmpfile" >&2; fi
    rm -f "$tmpfile"
    SPINNER_TMPFILE=""
    SPINNER_PID=""
    return "$rc"
}

# Detect the correct docker compose command and store in COMPOSE_CMD array
COMPOSE_CMD=()
_COMPOSE_SUDO_WARNED=false
detect_compose_cmd() {
    if docker info &>/dev/null; then
        COMPOSE_CMD=(docker compose)
    else
        if [[ "$_COMPOSE_SUDO_WARNED" != "true" ]]; then
            log_warn "Docker socket not accessible in current shell — using sudo."
            _COMPOSE_SUDO_WARNED=true
        fi
        COMPOSE_CMD=(sudo docker compose)
    fi
}

# Run a docker compose command with correct env-file and compose-file
compose_cmd() {
    if [[ ${#COMPOSE_CMD[@]} -eq 0 ]]; then
        detect_compose_cmd
    fi
    # CD into directory so Docker auto-discovers both docker-compose.yml and docker-compose.override.yml
    (cd "${INSTALL_DIR}" && exec "${COMPOSE_CMD[@]}" --env-file "${ENV_FILE}" "$@")
}

# ============================================================================
#  Dependency Checks
# ============================================================================

check_dependencies() {
    log_section "Checking Dependencies"

    local _warn_only="${1:-}"
    local missing=()

    if ! command -v docker &>/dev/null; then
        missing+=("docker")
    fi

    if docker compose version &>/dev/null; then
        log_info "Docker Compose: using v2 plugin (docker compose)."
    else
        missing+=("docker-compose")
    fi

    if ! command -v curl &>/dev/null; then
        missing+=("curl")
    fi

    if ! command -v jq &>/dev/null; then
        missing+=("jq")
    fi

    if ! command -v openssl &>/dev/null; then
        missing+=("openssl")
    fi

    # timedatectl is optional — only used to auto-detect the host's timezone.
    # On non-systemd systems we fall back to TZ=UTC (or the host's $TZ env var).
    if ! command -v timedatectl &>/dev/null; then
        log_warn "timedatectl not found; will default timezone to \${TZ:-UTC}."
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_warn "Missing dependencies: ${missing[*]}"
        echo ""
        if [[ "$_warn_only" == "--warn-only" ]]; then
            # Dry-run mode: do not install anything, just report.
            log_warn "--dry-run mode: dependencies will not be installed automatically."
            log_warn "Re-run without --dry-run to install them."
            return 0
        fi
        local install_deps="y"
        if [[ "$NON_INTERACTIVE" != "true" ]]; then
            read -rp "Install missing dependencies automatically? [Y/n]: " install_deps
        fi
        if [[ "${install_deps,,}" != "n" ]]; then
            install_dependencies "${missing[@]}"
        else
            log_error "Cannot continue without: ${missing[*]}"
            exit 1
        fi
    else
        log_info "All dependencies satisfied."
    fi

    # In dry-run mode, skip the Docker daemon check and group checks — they
    # would start the daemon, modify group membership, or load kernel modules.
    if [[ "$_warn_only" == "--warn-only" ]]; then
        return 0
    fi

    # Ensure docker daemon is running (distinguish permission errors from daemon-down)
    if ! docker info &>/dev/null; then
        if systemctl is-active --quiet docker 2>/dev/null; then
            log_warn "Docker is running but current user lacks permission."
        else
            log_warn "Docker daemon is not running. Starting it..."
            sudo systemctl start docker 2>/dev/null || true
            sudo systemctl enable docker 2>/dev/null || true
            # Wait for Docker daemon to be ready (up to 15 seconds)
            local docker_wait=0
            local spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
            while [[ $docker_wait -lt 15 ]]; do
                if sudo docker info &>/dev/null; then
                    printf "\r  %-50s\r" ""
                    break
                fi
                printf "\r  %s Waiting for Docker daemon... %ds/15s" "${spin_chars:docker_wait%${#spin_chars}:1}" "$docker_wait"
                sleep 1
                docker_wait=$((docker_wait + 1))
            done
            printf "\r  %-50s\r" ""
        fi
        if ! sudo docker info &>/dev/null; then
            log_error "Failed to connect to Docker. Please start Docker manually and re-run."
            exit 1
        fi
    fi

    # Ensure current user is in docker group (skip if running as root)
    if [[ $EUID -ne 0 ]] && ! groups | grep -qw docker; then
        log_warn "Current user is not in the 'docker' group."
        sudo usermod -aG docker "$USER"
        log_warn "Added $USER to docker group. You may need to log out and back in."
        log_warn "For now, commands will use sudo as needed."
    fi

    # Check FUSE support
    if [[ ! -e /dev/fuse ]]; then
        log_warn "/dev/fuse not found. Loading fuse module..."
        sudo modprobe fuse 2>/dev/null || true
        if [[ ! -e /dev/fuse ]]; then
            log_error "/dev/fuse still not available. Please install FUSE for your distro:"
            echo "  Arch/CachyOS: sudo pacman -S fuse3"
            echo "  Debian/Ubuntu: sudo apt install fuse3"
            echo "  Fedora: sudo dnf install fuse3"
            exit 1
        fi
    fi
    log_info "FUSE support available."

}

check_port_conflicts() {
    local ports_to_check=() port_names=() svc
    for svc in "${SVC_ORDER[@]}"; do
        ports_to_check+=("${SVC_PORTS[$svc]}")
        port_names+=("${SVC_LABELS[$svc]}")
    done
    # Add media-server-specific ports if MEDIA_SERVER is already set
    if [[ "${MEDIA_SERVER:-}" == "plex" ]]; then
        ports_to_check+=(32400)
        port_names+=("Plex")
    elif [[ "${MEDIA_SERVER:-}" == "jellyfin" ]]; then
        ports_to_check+=(8096)
        port_names+=("Jellyfin")
    fi
    if [[ "${SILO_ENABLED:-false}" == "true" || "${MEDIA_SERVER:-}" == "silo" ]]; then
        ports_to_check+=("${SILO_HTTP_PORT:-8090}" "${SILO_JF_PORT:-8097}" "${SILO_ABS_PORT:-13379}")
        port_names+=("Silo" "Silo-Jellyfin" "Silo-ABS")
    fi
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        ports_to_check+=("${AIOSTREAMS_PORT:-3000}")
        port_names+=("AIOStreams")
    fi
    if [[ "${NZBHYDRA_ENABLED:-false}" == "true" ]]; then
        ports_to_check+=("${NZBHYDRA_PORT:-5076}")
        port_names+=("NZBHydra2")
    fi
    local conflicts=false
    local network_stats=""
    if command -v ss &>/dev/null; then
        network_stats=$(ss -tlnp 2>/dev/null) || network_stats=""
    elif command -v netstat &>/dev/null; then
        network_stats=$(netstat -tlnp 2>/dev/null) || network_stats=""
    fi

    for i in "${!ports_to_check[@]}"; do
        local port_in_use=false
        # Use explicit word-boundary match to avoid partial port matches (e.g., 828 matching 8282)
        if echo "$network_stats" | grep -qE ":${ports_to_check[$i]}($|[[:space:]])"; then
            port_in_use=true
        fi
        if [[ "$port_in_use" == "true" ]]; then
            log_warn "Port ${ports_to_check[$i]} (${port_names[$i]}) is already in use."
            conflicts=true
        fi
    done
    if [[ "$conflicts" == "true" ]]; then
        log_warn "Some ports are in use. Services using those ports may fail to start."
        log_warn "Stop the conflicting processes or change the ports in docker-compose.yml after setup."
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            log_warn "Non-interactive mode: continuing despite port conflicts."
        else
            read -rp "Continue anyway? [Y/n]: " continue_anyway
            if [[ "${continue_anyway,,}" == "n" ]]; then
                log_error "Setup cancelled. Free the conflicting ports and re-run."
                exit 1
            fi
        fi
    fi
}

install_dependencies() {
    local deps=("$@")
    log_step "Installing: ${deps[*]}"

    # Detect package manager (CachyOS is Arch-based)
    if command -v pacman &>/dev/null; then
        for dep in "${deps[@]}"; do
            case "$dep" in
                docker)
                    sudo pacman -S --noconfirm docker docker-compose-plugin
                    sudo systemctl enable --now docker
                    sudo usermod -aG docker "$USER"
                    ;;
                docker-compose)
                    sudo pacman -S --noconfirm docker-compose-plugin
                    ;;
                curl)
                    sudo pacman -S --noconfirm curl
                    ;;
                jq)
                    sudo pacman -S --noconfirm jq
                    ;;
                openssl)
                    sudo pacman -S --noconfirm openssl
                    ;;
            esac
        done
    elif command -v apt-get &>/dev/null; then
        sudo apt-get update
        for dep in "${deps[@]}"; do
            case "$dep" in
                docker)
                    sudo apt-get install -y docker.io docker-compose-plugin
                    sudo systemctl enable --now docker
                    sudo usermod -aG docker "$USER"
                    ;;
                docker-compose)
                    sudo apt-get install -y docker-compose-plugin
                    ;;
                curl)
                    sudo apt-get install -y curl
                    ;;
                jq)
                    sudo apt-get install -y jq
                    ;;
                openssl)
                    sudo apt-get install -y openssl
                    ;;
            esac
        done
    elif command -v dnf &>/dev/null; then
        for dep in "${deps[@]}"; do
            case "$dep" in
                docker)
                    # Use the Compose v2 plugin — the legacy `docker-compose` (v1, Python) was deprecated July 2023.
                    sudo dnf install -y docker docker-compose-plugin
                    sudo systemctl enable --now docker
                    sudo usermod -aG docker "$USER"
                    ;;
                docker-compose)
                    sudo dnf install -y docker-compose-plugin
                    ;;
                curl)
                    sudo dnf install -y curl
                    ;;
                jq)
                    sudo dnf install -y jq
                    ;;
                openssl)
                    sudo dnf install -y openssl
                    ;;
            esac
        done
    else
        log_error "Unsupported package manager. Please install ${deps[*]} manually."
        exit 1
    fi

    log_info "Dependencies installed."
}

# ============================================================================
#  User Configuration
# ============================================================================

gather_aiostreams_config() {
    local enable="${TORBOX_ENABLE_AIOSTREAMS:-}"
    if [[ -z "$enable" && "${EXISTING_COMPOSE_PROFILES:-}" == *aiostreams* ]]; then
        enable=true
    fi
    if [[ -z "$enable" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            enable=false
        else
            echo -e "${BOLD}AIOStreams / Usenet${NC} (optional)"
            echo "  AIOStreams can stream Usenet directly and can optionally act as"
            echo "  the SABnzbd client for Radarr/Sonarr without storing media locally."
            read -rp "  Enable AIOStreams? [y/N]: " enable_answer
            [[ "${enable_answer,,}" == "y" || "${enable_answer,,}" == "yes" ]] && enable=true || enable=false
        fi
    fi
    case "${enable,,}" in
        1|true|yes|y) AIOSTREAMS_ENABLED=true ;;
        *) AIOSTREAMS_ENABLED=false; return 0 ;;
    esac

    AIOSTREAMS_PORT="${TORBOX_AIOSTREAMS_PORT:-${EXISTING_AIOSTREAMS_PORT:-3000}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_AIOSTREAMS_PORT:-}" ]]; then
        read -rp "  AIOStreams host port [${AIOSTREAMS_PORT}]: " _aio_port
        AIOSTREAMS_PORT="${_aio_port:-$AIOSTREAMS_PORT}"
    fi
    if [[ ! "$AIOSTREAMS_PORT" =~ ^[0-9]+$ ]] || ((AIOSTREAMS_PORT < 1 || AIOSTREAMS_PORT > 65535)); then
        log_warn "Invalid AIOStreams port; using 3000."
        AIOSTREAMS_PORT=3000
    fi

    # Prefer the host's LAN address for generated addon links. A localhost URL
    # works from the server itself but cannot be opened by a TV or phone.
    local _lan_host=""
    if command -v ip &>/dev/null; then
        _lan_host=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}') || true
    fi
    if [[ -z "$_lan_host" ]] && command -v hostname &>/dev/null; then
        _lan_host=$(hostname -I 2>/dev/null | awk '{print $1}') || true
    fi
    [[ "$_lan_host" =~ ^[0-9.]+$ ]] || _lan_host="localhost"
    AIOSTREAMS_BASE_URL="${TORBOX_AIOSTREAMS_BASE_URL:-${EXISTING_AIOSTREAMS_BASE_URL:-http://${_lan_host}:${AIOSTREAMS_PORT}}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_AIOSTREAMS_BASE_URL:-}" ]]; then
        echo "  Base URL is used in generated stream links. For LAN-only use,"
        echo "  you can replace localhost with the server's LAN IP."
        read -rp "  AIOStreams base URL [${AIOSTREAMS_BASE_URL}]: " _aio_base
        AIOSTREAMS_BASE_URL="${_aio_base:-$AIOSTREAMS_BASE_URL}"
    fi
    if [[ ! "$AIOSTREAMS_BASE_URL" =~ ^https?://[^[:space:]]+$ ]]; then
        log_warn "Invalid AIOStreams base URL; using http://${_lan_host}:${AIOSTREAMS_PORT}."
        AIOSTREAMS_BASE_URL="http://${_lan_host}:${AIOSTREAMS_PORT}"
    fi

    AIOSTREAMS_CACHE_BYTES="${TORBOX_AIOSTREAMS_CACHE_BYTES:-${EXISTING_AIOSTREAMS_CACHE_BYTES:-0}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_AIOSTREAMS_CACHE_BYTES:-}" ]]; then
        echo "  Local segment cache (bytes; 0 keeps media off local disk)."
        read -rp "  Cache size [${AIOSTREAMS_CACHE_BYTES}]: " _aio_cache
        AIOSTREAMS_CACHE_BYTES="${_aio_cache:-$AIOSTREAMS_CACHE_BYTES}"
    fi
    if [[ ! "$AIOSTREAMS_CACHE_BYTES" =~ ^[0-9]+$ ]]; then
        log_warn "Invalid AIOStreams disk-cache size; using 0 (no media cache)."
        AIOSTREAMS_CACHE_BYTES=0
    fi

    AIOSTREAMS_USENET_MODE="${TORBOX_AIOSTREAMS_USENET_MODE:-${EXISTING_AIOSTREAMS_USENET_MODE:-}}"
    if [[ -z "$AIOSTREAMS_USENET_MODE" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            AIOSTREAMS_USENET_MODE="both"
        else
            echo "  Usenet workflow"
            echo "    1) Direct AIOStreams streaming + Radarr/Sonarr Usenet client"
            echo "    2) Direct AIOStreams/Stremio streaming only"
            echo "    3) Radarr/Sonarr Usenet client only"
            read -rp "  Choose workflow [1]: " _aio_mode
            case "${_aio_mode:-1}" in
                1) AIOSTREAMS_USENET_MODE="both" ;;
                2) AIOSTREAMS_USENET_MODE="direct" ;;
                3) AIOSTREAMS_USENET_MODE="arr" ;;
                *) log_warn "Invalid workflow; using both."; AIOSTREAMS_USENET_MODE="both" ;;
            esac
        fi
    fi
    case "$AIOSTREAMS_USENET_MODE" in
        direct|arr|both) ;;
        *) log_warn "Invalid AIOStreams workflow; using both."; AIOSTREAMS_USENET_MODE="both" ;;
    esac

    AIOSTREAMS_AUTH_USER="${TORBOX_AIOSTREAMS_USER:-${EXISTING_AIOSTREAMS_AUTH_USER:-aiostreams}}"
    AIOSTREAMS_AUTH_PASS="${TORBOX_AIOSTREAMS_PASS:-${EXISTING_AIOSTREAMS_AUTH_PASS:-}}"
    [[ -n "$AIOSTREAMS_AUTH_PASS" ]] || AIOSTREAMS_AUTH_PASS="$(_gen_admin_pass)"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_AIOSTREAMS_PASS:-}" && -z "${EXISTING_AIOSTREAMS_AUTH_PASS:-}" ]]; then
        read -rsp "  AIOStreams login password [generated if empty]: " _aio_pass
        echo
        [[ -n "$_aio_pass" ]] && AIOSTREAMS_AUTH_PASS="$_aio_pass"
    fi
    if [[ -z "$AIOSTREAMS_AUTH_USER" || -z "$AIOSTREAMS_AUTH_PASS" || "$AIOSTREAMS_AUTH_USER" == *[:,=]* || "$AIOSTREAMS_AUTH_PASS" == *,* ]]; then
        log_error "AIOStreams username/password is invalid. The username cannot contain ':', ',', or '=' and the password cannot contain ','."
        exit 1
    fi
    AIOSTREAMS_AUTH="${AIOSTREAMS_AUTH_USER}:${AIOSTREAMS_AUTH_PASS}"

    AIOSTREAMS_SECRET_KEY="${TORBOX_AIOSTREAMS_SECRET_KEY:-${EXISTING_AIOSTREAMS_SECRET_KEY:-}}"
    [[ -n "$AIOSTREAMS_SECRET_KEY" ]] || AIOSTREAMS_SECRET_KEY="$(openssl rand -hex 32)"
    if [[ ! "$AIOSTREAMS_SECRET_KEY" =~ ^[0-9a-fA-F]{64}$ ]]; then
        log_error "AIOStreams SECRET_KEY must be exactly 64 hexadecimal characters."
        exit 1
    fi

    AIOSTREAMS_FUSE_ENABLED=false
    if [[ "$AIOSTREAMS_USENET_MODE" == "arr" || "$AIOSTREAMS_USENET_MODE" == "both" ]]; then
        AIOSTREAMS_FUSE_ENABLED=true
        AIOSTREAMS_MOUNT_DIR="${TORBOX_AIOSTREAMS_MOUNT_DIR:-${EXISTING_AIOSTREAMS_MOUNT_DIR:-/mnt/aiostreams}}"
        if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_AIOSTREAMS_MOUNT_DIR:-}" ]]; then
            read -rp "  AIOStreams FUSE mount path [${AIOSTREAMS_MOUNT_DIR}]: " _aio_mount
            AIOSTREAMS_MOUNT_DIR="${_aio_mount:-$AIOSTREAMS_MOUNT_DIR}"
        fi
        if [[ "$AIOSTREAMS_MOUNT_DIR" != /mnt/* || "$AIOSTREAMS_MOUNT_DIR" == "$MOUNT_DIR" || "$AIOSTREAMS_MOUNT_DIR" =~ [^a-zA-Z0-9_./-] ]]; then
            log_warn "AIOStreams mount must be a separate safe path under /mnt; using /mnt/aiostreams."
            AIOSTREAMS_MOUNT_DIR="/mnt/aiostreams"
        fi
    else
        # Do not advertise a completed-download mount to AIOStreams when the
        # selected workflow is direct-only and no FUSE consumer is present.
        AIOSTREAMS_MOUNT_DIR=""
    fi

    # Preserve an existing provider JSON on re-runs. On a fresh setup, prompt
    # for Newshosting (or any other NNTP provider) without requiring it.
    AIOSTREAMS_USENET_PROVIDERS="${TORBOX_AIOSTREAMS_USENET_PROVIDERS:-${EXISTING_AIOSTREAMS_USENET_PROVIDERS:-[]}}"
    if [[ -n "${TORBOX_USENET_USER:-}" && -n "${TORBOX_USENET_PASS:-}" ]]; then
        local _env_host="${TORBOX_USENET_HOST:-news.newshosting.com}"
        local _env_port="${TORBOX_USENET_PORT:-563}"
        local _env_connections="${TORBOX_USENET_CONNECTIONS:-20}"
        local _env_tls="${TORBOX_USENET_TLS:-true}"
        case "${_env_tls,,}" in
            true|1|yes|y) _env_tls=true ;;
            false|0|no|n) _env_tls=false ;;
            *) log_warn "TORBOX_USENET_TLS must be true or false; using true."; _env_tls=true ;;
        esac
        if [[ "$_env_port" == "119" ]]; then _env_tls=false; fi
        if [[ "$_env_port" =~ ^[0-9]+$ && "$_env_port" -ge 1 && "$_env_port" -le 65535 &&
            "$_env_connections" =~ ^[0-9]+$ && "$_env_connections" -ge 1 ]]; then
            AIOSTREAMS_USENET_PROVIDERS="$(jq -cn --arg host "$_env_host" --arg user "${TORBOX_USENET_USER}" --arg pass "${TORBOX_USENET_PASS}" --argjson port "$_env_port" --argjson connections "$_env_connections" --argjson tls "$_env_tls" '[{id:"primary",name:"Newshosting",host:$host,port:$port,tls:$tls,username:$user,password:$pass,maxConnections:$connections,priority:1,isBackup:false,enabled:true}]')"
        else
            log_warn "TORBOX_USENET_PORT and TORBOX_USENET_CONNECTIONS must be numeric; provider was not configured."
        fi
    fi
    if [[ -z "${TORBOX_AIOSTREAMS_USENET_PROVIDERS:-}" && "$AIOSTREAMS_USENET_PROVIDERS" == "[]" && "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "  Configure an NNTP provider now (Newshosting default)? [Y/n]: " _provider_now
        if [[ "${_provider_now,,}" != "n" ]]; then
            local _host _port _tls _user _pass _connections
            read -rp "  NNTP host [news.newshosting.com]: " _host
            _host="${_host:-news.newshosting.com}"
            read -rp "  NNTP SSL port [563]: " _port
            _port="${_port:-563}"
            read -rp "  NNTP username: " _user
            read -rsp "  NNTP password: " _pass
            echo
            read -rp "  Maximum connections [20]: " _connections
            _connections="${_connections:-20}"
            _tls=true
            if [[ "$_port" == "119" ]]; then _tls=false; fi
            if [[ "$_port" == "119" ]]; then _tls=false; fi
            if [[ -n "$_user" && -n "$_pass" && "$_port" =~ ^[0-9]+$ && "$_port" -ge 1 && "$_port" -le 65535 &&
                "$_connections" =~ ^[0-9]+$ && "$_connections" -ge 1 ]]; then
                AIOSTREAMS_USENET_PROVIDERS="$(jq -cn --arg host "$_host" --arg user "$_user" --arg pass "$_pass" --argjson port "$_port" --argjson connections "$_connections" --argjson tls "$_tls" '[{id:"primary",name:"Newshosting",host:$host,port:$port,tls:$tls,username:$user,password:$pass,maxConnections:$connections,priority:1,isBackup:false,enabled:true}]')"
            else
                log_warn "Provider details were incomplete; configure Usenet from the AIOStreams dashboard."
            fi
        fi
    fi

    AIOSTREAMS_NEWZNAB_URL="${TORBOX_NEWZNAB_URL:-${EXISTING_AIOSTREAMS_NEWZNAB_URL:-}}"
    AIOSTREAMS_NEWZNAB_API_KEY="${TORBOX_NEWZNAB_API_KEY:-${EXISTING_AIOSTREAMS_NEWZNAB_API_KEY:-}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_NEWZNAB_URL:-}" && -z "${EXISTING_AIOSTREAMS_NEWZNAB_URL:-}" ]]; then
        echo "  Optional Newznab indexer (AltHub or another provider)."
        read -rp "  Newznab API URL (press Enter to configure later): " _newznab_url
        if [[ -n "$_newznab_url" ]]; then
            if [[ ! "$_newznab_url" =~ ^https?://[^[:space:]]+$ ]]; then
                log_warn "Invalid Newznab URL; leaving it unset."
            else
                AIOSTREAMS_NEWZNAB_URL="$_newznab_url"
                read -rsp "  Newznab API key: " AIOSTREAMS_NEWZNAB_API_KEY
                echo
            fi
        fi
    fi
    if [[ -n "$AIOSTREAMS_NEWZNAB_URL" && ! "$AIOSTREAMS_NEWZNAB_URL" =~ ^https?://[^[:space:]]+$ ]]; then
        AIOSTREAMS_NEWZNAB_URL=""
        AIOSTREAMS_NEWZNAB_API_KEY=""
    fi
    if [[ -n "$AIOSTREAMS_USENET_PROVIDERS" ]] && ! jq -e '
        type == "array" and all(.[];
          ((.id | type) == "string" and (.id | length) > 0) and
          ((.host | type) == "string" and (.host | length) > 0) and
          ((.port | type) == "number" and (.port >= 1 and .port <= 65535)) and
          ((.tls | type) == "boolean") and
          ((.maxConnections | type) == "number" and .maxConnections >= 1) and
          ((.priority | type) == "number")
        )
    ' <<<"$AIOSTREAMS_USENET_PROVIDERS" >/dev/null 2>&1; then
        log_warn "AIOStreams NNTP provider JSON is invalid; leaving providers empty so setup can continue."
        AIOSTREAMS_USENET_PROVIDERS="[]"
    fi

    log_info "AIOStreams enabled (${AIOSTREAMS_USENET_MODE} Usenet workflow, port ${AIOSTREAMS_PORT})."
}

# Configure Decypharr's native SABnzbd-compatible Usenet path. This remains
# separate from AIOStreams so an install can use either service, both services,
# or neither while retaining the TorBox qBittorrent path.
gather_decypharr_usenet_config() {
    local enabled="${TORBOX_DECYPHARR_USENET_ENABLED:-${EXISTING_DECYPHARR_USENET_ENABLED:-}}"
    if [[ -z "$enabled" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            enabled=false
        else
            echo -e "${BOLD}Decypharr Usenet${NC} (optional)"
            echo "  Adds Decypharr's SABnzbd-compatible client to Radarr/Sonarr."
            echo "  Torrents continue using TorBox through the qBittorrent client."
            read -rp "  Configure native Decypharr Usenet now? [y/N]: " _dec_usenet_enable
            [[ "${_dec_usenet_enable,,}" == "y" || "${_dec_usenet_enable,,}" == "yes" ]] && enabled=true || enabled=false
        fi
    fi
    case "${enabled,,}" in
        1|true|yes|y) DECYPHARR_USENET_ENABLED=true ;;
        *) DECYPHARR_USENET_ENABLED=false; return 0 ;;
    esac

    DECYPHARR_USENET_DISK_PATH="${TORBOX_DECYPHARR_USENET_DISK_PATH:-${EXISTING_DECYPHARR_USENET_DISK_PATH:-}}"
    # Empty is intentional: Decypharr keeps its bounded streaming window in
    # memory and exposes symlinks/virtual paths instead of storing media files.
    if [[ -n "$DECYPHARR_USENET_DISK_PATH" && "$DECYPHARR_USENET_DISK_PATH" != /* ]]; then
        log_warn "TORBOX_DECYPHARR_USENET_DISK_PATH must be absolute; using empty (zero media storage)."
        DECYPHARR_USENET_DISK_PATH=""
    fi
    DECYPHARR_USENET_PRIORITY="${TORBOX_DECYPHARR_USENET_PRIORITY:-${EXISTING_DECYPHARR_USENET_PRIORITY:-0}}"
    if [[ ! "$DECYPHARR_USENET_PRIORITY" =~ ^[0-9]+$ ]]; then
        log_warn "TORBOX_DECYPHARR_USENET_PRIORITY must be numeric; using 0 (preferred)."
        DECYPHARR_USENET_PRIORITY=0
    fi

    DECYPHARR_USENET_PROVIDERS="${TORBOX_DECYPHARR_USENET_PROVIDERS:-${EXISTING_DECYPHARR_USENET_PROVIDERS:-[]}}"

    # Reuse AIOStreams credentials when that optional service was configured.
    if [[ "$DECYPHARR_USENET_PROVIDERS" == "[]" && "$AIOSTREAMS_USENET_PROVIDERS" != "[]" ]]; then
        DECYPHARR_USENET_PROVIDERS="$(jq -c 'map({host,port,username,password,backbone:(.backbone // ""),ssl:(.ssl // .tls // true),max_connections:(.max_connections // .maxConnections // 20),priority:(.priority // 1),backup:(.backup // .isBackup // false)})' <<<"$AIOSTREAMS_USENET_PROVIDERS")"
    fi

    # Non-interactive installs can reuse the single provider variables used by
    # the AIOStreams setup, without requiring a second credential prompt.
    if [[ "$DECYPHARR_USENET_PROVIDERS" == "[]" && -n "${TORBOX_USENET_USER:-}" && -n "${TORBOX_USENET_PASS:-}" ]]; then
        local _host="${TORBOX_USENET_HOST:-news.newshosting.com}" _port="${TORBOX_USENET_PORT:-563}"
        local _connections="${TORBOX_USENET_CONNECTIONS:-20}" _tls="${TORBOX_USENET_TLS:-true}"
        [[ "$_port" == "119" ]] && _tls=false
        if [[ "$_port" =~ ^[0-9]+$ && "$_port" -ge 1 && "$_port" -le 65535 && "$_connections" =~ ^[0-9]+$ && "$_connections" -ge 1 ]]; then
            DECYPHARR_USENET_PROVIDERS="$(jq -cn --arg host "$_host" --arg user "${TORBOX_USENET_USER}" --arg pass "${TORBOX_USENET_PASS}" --argjson port "$_port" --argjson connections "$_connections" --argjson ssl "$_tls" '[{host:$host,port:$port,username:$user,password:$pass,backbone:"",ssl:$ssl,max_connections:$connections,priority:1,backup:false}]')"
        else
            log_warn "TORBOX_USENET_PORT and TORBOX_USENET_CONNECTIONS are invalid; provider was not configured."
        fi
    fi

    if [[ "$DECYPHARR_USENET_PROVIDERS" == "[]" && "$NON_INTERACTIVE" != "true" ]]; then
        local _host _port _user _pass _connections _backbone _tls
        read -rp "  Primary NNTP host [news.newshosting.com]: " _host
        _host="${_host:-news.newshosting.com}"
        read -rp "  Primary NNTP SSL port [563]: " _port
        _port="${_port:-563}"
        read -rp "  Primary NNTP username: " _user
        read -rsp "  Primary NNTP password: " _pass
        echo
        read -rp "  Provider backbone (optional): " _backbone
        read -rp "  Maximum connections [20]: " _connections
        _connections="${_connections:-20}"
        _tls=true; [[ "$_port" == "119" ]] && _tls=false
        if [[ -n "$_user" && -n "$_pass" && "$_port" =~ ^[0-9]+$ && "$_port" -ge 1 && "$_port" -le 65535 && "$_connections" =~ ^[0-9]+$ && "$_connections" -ge 1 ]]; then
            DECYPHARR_USENET_PROVIDERS="$(jq -cn --arg host "$_host" --arg user "$_user" --arg pass "$_pass" --arg backbone "$_backbone" --argjson port "$_port" --argjson connections "$_connections" --argjson ssl "$_tls" '[{host:$host,port:$port,username:$user,password:$pass,backbone:$backbone,ssl:$ssl,max_connections:$connections,priority:1,backup:false}]')"
            read -rp "  Add an optional backup NNTP provider? [y/N]: " _add_backup
            if [[ "${_add_backup,,}" == "y" || "${_add_backup,,}" == "yes" ]]; then
                local _bhost _bport _buser _bpass _bconnections _bbackbone _bssl
                read -rp "  Backup NNTP host: " _bhost
                read -rp "  Backup NNTP SSL port [563]: " _bport
                _bport="${_bport:-563}"
                read -rp "  Backup NNTP username: " _buser
                read -rsp "  Backup NNTP password: " _bpass
                echo
                read -rp "  Backup provider backbone (optional): " _bbackbone
                read -rp "  Backup maximum connections [10]: " _bconnections
                _bconnections="${_bconnections:-10}"
                _bssl=true; [[ "$_bport" == "119" ]] && _bssl=false
                if [[ -n "$_bhost" && -n "$_buser" && -n "$_bpass" && "$_bport" =~ ^[0-9]+$ && "$_bport" -ge 1 && "$_bport" -le 65535 && "$_bconnections" =~ ^[0-9]+$ && "$_bconnections" -ge 1 ]]; then
                    DECYPHARR_USENET_PROVIDERS="$(jq -c --arg host "$_bhost" --arg user "$_buser" --arg pass "$_bpass" --arg backbone "$_bbackbone" --argjson port "$_bport" --argjson connections "$_bconnections" --argjson ssl "$_bssl" '. + [{host:$host,port:$port,username:$user,password:$pass,backbone:$backbone,ssl:$ssl,max_connections:$connections,priority:2,backup:true}]' <<<"$DECYPHARR_USENET_PROVIDERS")"
                else
                    log_warn "Backup provider details were incomplete; keeping the primary provider only."
                fi
            fi
        else
            log_warn "Primary provider details were incomplete; Decypharr Usenet remains unconfigured."
        fi
    fi

    if ! jq -e 'type == "array" and length > 0 and all(.[]; (.host|type)=="string" and (.host|length)>0 and (.port|type)=="number" and (.port>=1 and .port<=65535) and (.username|type)=="string" and (.password|type)=="string" and (.ssl|type)=="boolean" and (.max_connections|type)=="number" and (.max_connections>=1) and (.priority|type)=="number" and (.backup|type)=="boolean")' <<<"$DECYPHARR_USENET_PROVIDERS" >/dev/null 2>&1; then
        log_warn "Decypharr Usenet provider JSON is invalid or empty; native Usenet will be disabled."
        DECYPHARR_USENET_ENABLED=false
        DECYPHARR_USENET_PROVIDERS="[]"
    fi
    log_info "Decypharr native Usenet ${DECYPHARR_USENET_ENABLED} (Arr priority ${DECYPHARR_USENET_PRIORITY}, media disk path: ${DECYPHARR_USENET_DISK_PATH:-memory})."
}

# Configure the optional NZBHydra2 indexer aggregator. NZBHydra's own indexer
# credentials are intentionally configured in its web UI; the installer only
# provisions the service, persistent config directory and LAN port.
gather_nzbhydra_config() {
    local enabled="${TORBOX_ENABLE_NZBHYDRA:-${EXISTING_NZBHYDRA_ENABLED:-}}"
    if [[ -z "$enabled" && "${EXISTING_COMPOSE_PROFILES:-}" == *nzbhydra* ]]; then
        enabled=true
    fi
    if [[ -z "$enabled" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            enabled=false
        else
            echo -e "${BOLD}NZBHydra2 indexer aggregator${NC} (optional)"
            echo "  Adds a private NZBHydra2 web service for your Usenet indexers."
            read -rp "  Enable NZBHydra2? [y/N]: " _nzb_enable
            [[ "${_nzb_enable,,}" == "y" || "${_nzb_enable,,}" == "yes" ]] && enabled=true || enabled=false
        fi
    fi
    case "${enabled,,}" in
        1|true|yes|y) NZBHYDRA_ENABLED=true ;;
        *) NZBHYDRA_ENABLED=false; return 0 ;;
    esac

    NZBHYDRA_PORT="${TORBOX_NZBHYDRA_PORT:-${EXISTING_NZBHYDRA_PORT:-5076}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_NZBHYDRA_PORT:-}" ]]; then
        read -rp "  NZBHydra2 host port [${NZBHYDRA_PORT}]: " _nzb_port
        NZBHYDRA_PORT="${_nzb_port:-$NZBHYDRA_PORT}"
    fi
    if [[ ! "$NZBHYDRA_PORT" =~ ^[0-9]+$ ]] || ((NZBHYDRA_PORT < 1 || NZBHYDRA_PORT > 65535)); then
        log_warn "Invalid NZBHydra2 port; using 5076."
        NZBHYDRA_PORT=5076
    fi
    NZBHYDRA_IMAGE="${TORBOX_NZBHYDRA_IMAGE:-${EXISTING_NZBHYDRA_IMAGE:-lscr.io/linuxserver/nzbhydra2:latest}}"
    log_info "NZBHydra2 enabled on host port ${NZBHYDRA_PORT}. Configure indexers after startup at http://SERVER-IP:${NZBHYDRA_PORT}."
}

# Configure optional SuggestArr recommendation automation. Credentials and
# watched-user selection intentionally remain in SuggestArr's GUI wizard.
gather_suggestarr_config() {
    local enabled="${TORBOX_ENABLE_SUGGESTARR:-${EXISTING_SUGGESTARR_ENABLED:-}}"
    if [[ -z "$enabled" && "${EXISTING_COMPOSE_PROFILES:-}" == *suggestarr* ]]; then
        enabled=true
    fi
    if [[ -z "$enabled" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            enabled=false
        else
            echo -e "${BOLD}SuggestArr recommendation automation${NC} (optional)"
            echo "  Reads Silo/Jellyfin, Plex, or Emby history and sends recommendations to Seerr."
            read -rp "  Enable SuggestArr? [y/N]: " _suggest_enable
            [[ "${_suggest_enable,,}" == "y" || "${_suggest_enable,,}" == "yes" ]] && enabled=true || enabled=false
        fi
    fi
    case "${enabled,,}" in
        1|true|yes|y) SUGGESTARR_ENABLED=true ;;
        *) SUGGESTARR_ENABLED=false; return 0 ;;
    esac
    SUGGESTARR_PORT="${TORBOX_SUGGESTARR_PORT:-${EXISTING_SUGGESTARR_PORT:-5000}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_SUGGESTARR_PORT:-}" ]]; then
        read -rp "  SuggestArr host port [${SUGGESTARR_PORT}]: " _suggest_port
        SUGGESTARR_PORT="${_suggest_port:-$SUGGESTARR_PORT}"
    fi
    if [[ ! "$SUGGESTARR_PORT" =~ ^[0-9]+$ ]] || ((SUGGESTARR_PORT < 1 || SUGGESTARR_PORT > 65535)); then
        log_warn "Invalid SuggestArr port; using 5000."
        SUGGESTARR_PORT=5000
    fi
    SUGGESTARR_IMAGE="${TORBOX_SUGGESTARR_IMAGE:-${EXISTING_SUGGESTARR_IMAGE:-ciuse99/suggestarr:latest}}"
    SUGGESTARR_LOG_LEVEL="${TORBOX_SUGGESTARR_LOG_LEVEL:-${EXISTING_SUGGESTARR_LOG_LEVEL:-INFO}}"
    log_info "SuggestArr enabled on host port ${SUGGESTARR_PORT}. Configure it after startup at http://SERVER-IP:${SUGGESTARR_PORT}."
}

gather_listseerr_config() {
    local enabled="${TORBOX_ENABLE_LISTSEERR:-${EXISTING_LISTSEERR_ENABLED:-}}"
    if [[ -z "$enabled" && "${EXISTING_COMPOSE_PROFILES:-}" == *listseerr* ]]; then
        enabled=true
    fi
    if [[ -z "$enabled" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            enabled=false
        else
            echo -e "${BOLD}Listseerr list automation${NC} (optional)"
            echo "  Syncs MDBList, Trakt, or StevenLu lists into Seerr requests."
            read -rp "  Enable Listseerr? [y/N]: " _listseerr_enable
            [[ "${_listseerr_enable,,}" == "y" || "${_listseerr_enable,,}" == "yes" ]] && enabled=true || enabled=false
        fi
    fi
    case "${enabled,,}" in
        1|true|yes|y) LISTSEERR_ENABLED=true ;;
        *) LISTSEERR_ENABLED=false; return 0 ;;
    esac
    LISTSEERR_PORT="${TORBOX_LISTSEERR_PORT:-${EXISTING_LISTSEERR_PORT:-3001}}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_LISTSEERR_PORT:-}" ]]; then
        read -rp "  Listseerr host port [${LISTSEERR_PORT}]: " _listseerr_port
        LISTSEERR_PORT="${_listseerr_port:-$LISTSEERR_PORT}"
    fi
    if [[ ! "$LISTSEERR_PORT" =~ ^[0-9]+$ ]] || ((LISTSEERR_PORT < 1 || LISTSEERR_PORT > 65535)); then
        log_warn "Invalid Listseerr port; using 3001."
        LISTSEERR_PORT=3001
    fi
    LISTSEERR_IMAGE="${TORBOX_LISTSEERR_IMAGE:-${EXISTING_LISTSEERR_IMAGE:-ghcr.io/guillevc/listseerr:latest}}"
    LISTSEERR_LOG_LEVEL="${TORBOX_LISTSEERR_LOG_LEVEL:-${EXISTING_LISTSEERR_LOG_LEVEL:-info}}"
    LISTSEERR_ENCRYPTION_KEY="${TORBOX_LISTSEERR_ENCRYPTION_KEY:-${EXISTING_LISTSEERR_ENCRYPTION_KEY:-}}"
    log_info "Listseerr enabled on host port ${LISTSEERR_PORT}. Configure it after startup at http://SERVER-IP:${LISTSEERR_PORT}."
}

# Recyclarr is intentionally opt-in. Its configuration is generated from the
# existing *arr API keys and the container runs as a persistent Recyclarr 9 server.
gather_recyclarr_config() {
    local enabled="${TORBOX_ENABLE_RECYCLARR:-${EXISTING_RECYCLARR_ENABLED:-}}"
    case "${enabled,,}" in
        1|true|yes|y) RECYCLARR_ENABLED=true ;;
        *) RECYCLARR_ENABLED=false ;;
    esac
    RECYCLARR_IMAGE="${TORBOX_RECYCLARR_IMAGE:-${EXISTING_RECYCLARR_IMAGE:-ghcr.io/recyclarr/recyclarr:9}}"
    RECYCLARR_API_KEY="${TORBOX_RECYCLARR_API_KEY:-${EXISTING_RECYCLARR_API_KEY:-}}"
    [[ -n "$RECYCLARR_API_KEY" ]] || RECYCLARR_API_KEY="$(generate_api_key)"
}

gather_config() {
    log_section "Configuration"

    # TorBox API Key
    echo -e "${BOLD}TorBox API Key${NC}"
    echo "  Get your API key from: https://torbox.app/settings"
    echo ""
    if [[ -n "${TORBOX_API_KEY:-}" ]]; then
        # Non-interactive: use env var
        log_info "Using TorBox API key from TORBOX_API_KEY env var."
    elif [[ -n "${EXISTING_TORBOX_API_KEY:-}" ]]; then
        echo -e "  ${GREEN}Previous API key found.${NC} Press Enter to keep it, or paste a new one."
        read -rsp "  TorBox API key [keep existing]: " new_torbox_key
        echo ""
        if [[ -n "$new_torbox_key" ]]; then
            TORBOX_API_KEY="$new_torbox_key"
        else
            TORBOX_API_KEY="$EXISTING_TORBOX_API_KEY"
            log_info "Keeping existing TorBox API key."
        fi
    else
        while true; do
            read -rsp "  Enter your TorBox API key: " TORBOX_API_KEY
            echo ""
            if [[ -n "$TORBOX_API_KEY" ]]; then
                break
            fi
            log_error "API key cannot be empty."
        done
    fi
    TORBOX_API_KEY="${TORBOX_API_KEY:-${EXISTING_TORBOX_API_KEY:-}}"
    # Validate API key with allowlist — only safe characters permitted
    if [[ ! "$TORBOX_API_KEY" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        log_error "API key contains invalid characters. Only alphanumeric characters, dots, hyphens, and underscores are allowed."
        log_error "Please copy it directly from https://torbox.app/settings"
        exit 1
    fi
    log_info "API key received (${#TORBOX_API_KEY} characters, ending in ...${TORBOX_API_KEY: -4})."

    # Best-effort live verification against the TorBox API (non-fatal — works offline too).
    if command -v curl &>/dev/null; then
        local _torbox_check_status
        _torbox_check_status=$(curl -s -o /dev/null -w '%{http_code}' \
            --connect-timeout 5 --max-time 10 \
            -H "Authorization: Bearer ${TORBOX_API_KEY}" \
            "https://api.torbox.app/v1/api/user/me" 2>/dev/null) || _torbox_check_status="000"
        case "$_torbox_check_status" in
            200) log_info "TorBox API key verified against api.torbox.app." ;;
            401 | 403)
                log_error "TorBox API rejected this key (HTTP ${_torbox_check_status}). Double-check it at https://torbox.app/settings."
                if [[ "$NON_INTERACTIVE" != "true" ]]; then
                    read -rp "Continue with this key anyway? [y/N]: " _cont
                    [[ "${_cont,,}" != "y" ]] && exit 1
                else
                    exit 1
                fi
                ;;
            000 | "") log_warn "Could not reach api.torbox.app to verify the key (offline?). Continuing." ;;
            *) log_warn "Unexpected response from TorBox API (HTTP ${_torbox_check_status}). Continuing." ;;
        esac
    fi

    echo ""

    # Media Server Choice
    echo -e "${BOLD}Media Server${NC}"
    if [[ -n "${TORBOX_MEDIA_SERVER:-}" ]]; then
        MEDIA_SERVER="${TORBOX_MEDIA_SERVER}"
        log_info "Using media server from TORBOX_MEDIA_SERVER env var: ${MEDIA_SERVER}"
    elif [[ -n "${EXISTING_COMPOSE_PROFILES:-}" ]]; then
        if [[ "${EXISTING_COMPOSE_PROFILES}" == *plex* ]]; then
            MEDIA_SERVER=plex
        elif [[ "${EXISTING_COMPOSE_PROFILES}" == *jellyfin* ]]; then
            MEDIA_SERVER=jellyfin
        else
            MEDIA_SERVER=silo
        fi
        log_info "Keeping existing media server: ${MEDIA_SERVER}"
    elif [[ "$NON_INTERACTIVE" == "true" ]]; then
        MEDIA_SERVER="plex"
        log_info "Non-interactive mode: defaulting to Plex."
    else
        echo "  1) Plex"
        echo "  2) Jellyfin"
        echo "  3) Silo (Android TV client and request plugin support)"
        echo ""
        while true; do
            read -rp "  Choose your media server [1/2/3]: " media_choice
            case "$media_choice" in
                1)
                    MEDIA_SERVER="plex"
                    break
                    ;;
                2)
                    MEDIA_SERVER="jellyfin"
                    break
                    ;;
                3)
                    MEDIA_SERVER="silo"
                    break
                    ;;
                *) log_error "Please enter 1, 2, or 3." ;;
            esac
        done
    fi

    # Validate media server choice
    if [[ "$MEDIA_SERVER" != "plex" && "$MEDIA_SERVER" != "jellyfin" && "$MEDIA_SERVER" != "silo" ]]; then
        log_warn "Invalid media server '${MEDIA_SERVER}'. Defaulting to plex."
        MEDIA_SERVER="plex"
    fi
    if [[ "${TORBOX_ENABLE_SILO:-}" == "false" && "$MEDIA_SERVER" == "silo" ]]; then
        log_warn "Silo was disabled but no Plex/Jellyfin profile was found; defaulting to Plex."
        MEDIA_SERVER=plex
    fi

    PLEX_CLAIM="${TORBOX_PLEX_CLAIM:-}"
    if [[ "$MEDIA_SERVER" == "plex" && -z "$PLEX_CLAIM" && "$NON_INTERACTIVE" != "true" ]]; then
        echo ""
        echo -e "${BOLD}Plex Claim Token${NC} (optional, for first-time setup)"
        echo "  Get your claim token from: https://www.plex.tv/claim/"
        echo "  Press Enter to skip."
        read -rp "  Plex claim token: " PLEX_CLAIM
        PLEX_CLAIM="${PLEX_CLAIM:-}"
    fi
    if [[ -n "$PLEX_CLAIM" && ! "$PLEX_CLAIM" =~ ^claim-[a-zA-Z0-9._-]+$ ]]; then
        log_error "Invalid Plex claim token format. Tokens start with 'claim-' followed by alphanumeric characters."
        log_error "Please copy it directly from https://www.plex.tv/claim/"
        exit 1
    fi

    SILO_ENABLED=false
    if [[ "$MEDIA_SERVER" == "silo" || "${TORBOX_ENABLE_SILO:-}" == "true" || ("${EXISTING_COMPOSE_PROFILES:-}" == *silo* && "${TORBOX_ENABLE_SILO:-}" != "false") ]]; then
        SILO_ENABLED=true
        SILO_GPU="${TORBOX_SILO_GPU:-${EXISTING_SILO_GPU:-dri}}"
        SILO_HTTP_PORT="${TORBOX_SILO_HTTP_PORT:-${EXISTING_SILO_HTTP_PORT:-8090}}"
        SILO_JF_PORT="${TORBOX_SILO_JF_PORT:-${EXISTING_SILO_JF_PORT:-8097}}"
        SILO_ABS_PORT="${TORBOX_SILO_ABS_PORT:-${EXISTING_SILO_ABS_PORT:-13379}}"
        export TORBOX_SILO_GPU="$SILO_GPU"
        if [[ "$DRY_RUN" != "true" ]]; then
            silo_check_host
        fi
        log_info "Silo enabled with GPU mode: ${SILO_GPU}."
    fi

    echo ""
    gather_aiostreams_config
    gather_decypharr_usenet_config
    gather_nzbhydra_config
    gather_suggestarr_config
    gather_listseerr_config
    gather_recyclarr_config

    echo ""

    # Mount directory — use default silently, allow override via env var
    MOUNT_DIR="${TORBOX_MOUNT_DIR:-/mnt/torbox-media}"
    if [[ "$NON_INTERACTIVE" != "true" && -z "${TORBOX_MOUNT_DIR:-}" ]]; then
        echo -e "${BOLD}Mount Directory${NC} [${MOUNT_DIR}]:"
        read -rp "  Press Enter to accept, or type a custom path: " custom_mount
        MOUNT_DIR="${custom_mount:-$MOUNT_DIR}"
    fi
    if [[ "$MOUNT_DIR" != /* ]]; then
        log_error "Mount path must be an absolute path (start with /). Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi
    # Reject root itself — chowning "/" would corrupt the entire filesystem
    if [[ "$MOUNT_DIR" == "/" ]]; then
        log_error "Mount path cannot be '/'. Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi
    # Block system directory prefixes (expanded to include user-data dirs).
    # Note: /mnt, /media, and /srv are standard user mount points — their
    # subdirectories are allowed, but the exact root path is still blocked.
    for prefix in /etc /usr /var /tmp /proc /sys /dev /boot /sbin /bin /lib /lib64 /run /home /root /opt /lost+found; do
        if [[ "$MOUNT_DIR" == "$prefix" || "$MOUNT_DIR" == "$prefix"/* ]]; then
            log_error "'${MOUNT_DIR}' is under a system directory. Using default."
            MOUNT_DIR="/mnt/torbox-media"
            break
        fi
    done
    # Also block the exact root-level mount points (subdirectories are fine)
    if [[ "$MOUNT_DIR" == "/mnt" || "$MOUNT_DIR" == "/media" || "$MOUNT_DIR" == "/srv" ]]; then
        log_error "Mount path '${MOUNT_DIR}' is a reserved root-level mount point. Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi
    # Reject unsafe characters in mount path
    if [[ "$MOUNT_DIR" =~ [^a-zA-Z0-9_./-] ]]; then
        log_error "Mount path contains unsafe characters. Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi
    # Reject if the path is a symlink — prevents `sudo chown` from following
    # symlinks and chowning an attacker-controlled target directory.
    if [[ -L "$MOUNT_DIR" ]]; then
        log_error "Mount path '${MOUNT_DIR}' is a symlink. Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi
    # Reject mount paths that are inside the installation directory — this would
    # cause recursive shared mounts (Decypharr's FUSE mount would itself be visible
    # under INSTALL_DIR/configs, leading to mount loops and `rm -rf` data loss
    # during uninstall).
    if [[ "$MOUNT_DIR" == "$INSTALL_DIR" || "$MOUNT_DIR" == "$INSTALL_DIR"/* ]]; then
        log_error "Mount path '${MOUNT_DIR}' is inside the install directory '${INSTALL_DIR}'."
        log_error "This would cause recursive mounts and data loss. Using default."
        MOUNT_DIR="/mnt/torbox-media"
    fi

    echo ""

    # User/Group IDs
    PUID="$(id -u)"
    PGID="$(id -g)"
    echo -e "${BOLD}User/Group IDs${NC}"
    echo "  Detected: PUID=${PUID}, PGID=${PGID}"
    if [[ "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "  Use these? [Y/n]: " use_ids
        if [[ "${use_ids,,}" == "n" ]]; then
            while true; do
                read -rp "  PUID: " PUID
                read -rp "  PGID: " PGID
                if [[ "$PUID" =~ ^[0-9]+$ && "$PGID" =~ ^[0-9]+$ ]]; then
                    break
                fi
                log_error "PUID and PGID must be numeric values."
            done
        fi
    fi

    # Timezone — prefer timedatectl, then $TZ, then /etc/timezone, finally UTC.
    if command -v timedatectl &>/dev/null; then
        TZ="$(timedatectl show -p Timezone --value 2>/dev/null || echo '')"
    fi
    if [[ -z "${TZ:-}" && -r /etc/timezone ]]; then
        TZ="$(tr -d '[:space:]' </etc/timezone)"
    fi
    TZ="${TZ:-UTC}"
    echo ""
    echo -e "${BOLD}Timezone${NC}: ${TZ}"
    if [[ "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "  Use this timezone? [Y/n]: " use_tz
        if [[ "${use_tz,,}" == "n" ]]; then
            while true; do
                read -rp "  Enter timezone (e.g., America/New_York): " TZ
                if command -v timedatectl &>/dev/null && timedatectl list-timezones 2>/dev/null | grep -qx "$TZ"; then
                    break
                elif [[ "$TZ" =~ ^[a-zA-Z_/+-]+$ ]]; then
                    log_warn "Could not verify timezone '$TZ' against system list. Using it anyway."
                    break
                else
                    log_error "Invalid timezone format. Use format like 'America/New_York' or 'UTC'."
                fi
            done
        fi
    fi

    # Generate or preserve API keys for the *arr services
    if [[ -n "${EXISTING_RADARR_API_KEY:-}" && -n "${EXISTING_SONARR_API_KEY:-}" && -n "${EXISTING_PROWLARR_API_KEY:-}" ]]; then
        RADARR_API_KEY="$EXISTING_RADARR_API_KEY"
        SONARR_API_KEY="$EXISTING_SONARR_API_KEY"
        PROWLARR_API_KEY="$EXISTING_PROWLARR_API_KEY"
        log_info "Preserved existing API keys from previous installation."
    else
        RADARR_API_KEY="$(generate_api_key)"
        SONARR_API_KEY="$(generate_api_key)"
        PROWLARR_API_KEY="$(generate_api_key)"

        # Validate keys are non-empty and correct length
        for key_name in RADARR_API_KEY SONARR_API_KEY PROWLARR_API_KEY; do
            local key_val="${!key_name}"
            if [[ -z "$key_val" || ${#key_val} -lt 32 ]]; then
                log_error "Failed to generate API key for ${key_name}. Ensure openssl, xxd, or od is installed."
                exit 1
            fi
        done
    fi

    # Bazarr uses its own API key for the post-start connection sync. Preserve
    # it across reruns so existing clients and scripts keep working.
    if [[ -n "${EXISTING_BAZARR_API_KEY:-}" && "${EXISTING_BAZARR_API_KEY}" =~ ^[0-9a-f]{32}$ ]]; then
        BAZARR_API_KEY="${EXISTING_BAZARR_API_KEY}"
    else
        BAZARR_API_KEY="$(generate_api_key)"
    fi
    if [[ -z "${BAZARR_API_KEY}" || ${#BAZARR_API_KEY} -lt 32 ]]; then
        log_error "Failed to generate API key for Bazarr. Ensure openssl, xxd, or od is installed."
        exit 1
    fi

    # Generate or preserve admin credentials for the *arr services
    # Radarr
    if [[ -n "${EXISTING_RADARR_ADMIN_USER:-}" && -n "${EXISTING_RADARR_ADMIN_PASS:-}" ]]; then
        RADARR_ADMIN_USER="$EXISTING_RADARR_ADMIN_USER"
        RADARR_ADMIN_PASS="$EXISTING_RADARR_ADMIN_PASS"
    else
        RADARR_ADMIN_USER="admin"
        RADARR_ADMIN_PASS="$(_gen_admin_pass)"
    fi

    # Sonarr
    if [[ -n "${EXISTING_SONARR_ADMIN_USER:-}" && -n "${EXISTING_SONARR_ADMIN_PASS:-}" ]]; then
        SONARR_ADMIN_USER="$EXISTING_SONARR_ADMIN_USER"
        SONARR_ADMIN_PASS="$EXISTING_SONARR_ADMIN_PASS"
    else
        SONARR_ADMIN_USER="admin"
        SONARR_ADMIN_PASS="$(_gen_admin_pass)"
    fi

    # Prowlarr
    if [[ -n "${EXISTING_PROWLARR_ADMIN_USER:-}" && -n "${EXISTING_PROWLARR_ADMIN_PASS:-}" ]]; then
        PROWLARR_ADMIN_USER="$EXISTING_PROWLARR_ADMIN_USER"
        PROWLARR_ADMIN_PASS="$EXISTING_PROWLARR_ADMIN_PASS"
    else
        PROWLARR_ADMIN_USER="admin"
        PROWLARR_ADMIN_PASS="$(_gen_admin_pass)"
    fi

    # Validate passwords are non-empty
    for key_name in RADARR_ADMIN_PASS SONARR_ADMIN_PASS PROWLARR_ADMIN_PASS; do
        if [[ -z "${!key_name}" ]]; then
            log_error "Failed to generate admin password for ${key_name}. Ensure openssl or /dev/urandom is available."
            exit 1
        fi
    done

    if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
        if [[ -n "${EXISTING_SILO_ADMIN_USER:-}" ]]; then
            SILO_ADMIN_USER="$EXISTING_SILO_ADMIN_USER"
        else
            SILO_ADMIN_USER="${TORBOX_SILO_ADMIN_USER:-admin}"
        fi
        if [[ -n "${EXISTING_SILO_ADMIN_EMAIL:-}" ]]; then
            SILO_ADMIN_EMAIL="$EXISTING_SILO_ADMIN_EMAIL"
        else
            SILO_ADMIN_EMAIL="${TORBOX_SILO_ADMIN_EMAIL:-admin@torbox.local}"
        fi
        if [[ -n "${EXISTING_SILO_ADMIN_PASS:-}" ]]; then
            SILO_ADMIN_PASS="$EXISTING_SILO_ADMIN_PASS"
        elif [[ -n "${TORBOX_SILO_ADMIN_PASS:-}" ]]; then
            SILO_ADMIN_PASS="$TORBOX_SILO_ADMIN_PASS"
        else
            SILO_ADMIN_PASS="$(_gen_admin_pass)"
        fi
        if [[ -z "$SILO_ADMIN_USER" || -z "$SILO_ADMIN_EMAIL" || ${#SILO_ADMIN_PASS} -lt 8 ]]; then
            log_error "Silo admin credentials are incomplete. Set TORBOX_SILO_ADMIN_USER, TORBOX_SILO_ADMIN_EMAIL, and TORBOX_SILO_ADMIN_PASS (8+ characters)."
            exit 1
        fi
        log_info "Silo admin credentials prepared; they are stored in the private .env file."
    fi

    echo ""

    # Hardware Acceleration — auto-detect, then prompt only if ambiguous
    echo -e "${BOLD}Hardware Acceleration${NC}"
    if [[ -n "${TORBOX_HW_ACCEL:-}" ]]; then
        HW_ACCEL="${TORBOX_HW_ACCEL}"
        log_info "Using hardware acceleration from TORBOX_HW_ACCEL env var: ${HW_ACCEL}"
    elif [[ "${MEDIA_SERVER}" == "silo" ]]; then
        # Silo receives its own Intel/AMD device overlay. Do not probe or try
        # to install NVIDIA tooling for a Silo-only deployment; TORBOX_SILO_GPU
        # is the authoritative Silo acceleration setting.
        HW_ACCEL="none"
        log_info "Silo-only deployment: using Silo's GPU setting (${SILO_GPU:-dri})."
    else
        local detected_intel=false detected_amd=false detected_nvidia=false
        # Distinguish Intel vs AMD GPUs by inspecting the render-node driver / PCI vendor.
        # /dev/dri alone is not enough — both vendors expose it.
        if [[ -d /dev/dri ]]; then
            local _gpu_vendors=""
            if command -v lspci &>/dev/null; then
                # Use PCI class codes 0300 (VGA) and 0302 (3D controller) to
                # avoid false positives — a naive text grep on "3d" matches
                # hex IDs like [8086:a33d] in PCIe root port lines.
                _gpu_vendors=$( (
                    lspci -d ::0300 -nn 2>/dev/null
                    lspci -d ::0302 -nn 2>/dev/null
                ) || true)
            fi
            if [[ -n "$_gpu_vendors" ]]; then
                # Vendor IDs: Intel=8086, AMD=1002/1022, NVIDIA=10de
                echo "$_gpu_vendors" | grep -qE '\[8086:' && detected_intel=true
                echo "$_gpu_vendors" | grep -qE '\[1002:|\[1022:' && detected_amd=true
                echo "$_gpu_vendors" | grep -qiE 'nvidia|\[10de:' && detected_nvidia=true
            else
                # lspci not available — fall back to inspecting render-node driver symlinks
                if find /dev/dri/by-path -maxdepth 1 -name '*render*' -ls 2>/dev/null | grep -qiE 'amdgpu|radeon'; then
                    detected_amd=true
                elif find /dev/dri/by-path -maxdepth 1 -name '*render*' -ls 2>/dev/null | grep -qiE 'i915|xe'; then
                    detected_intel=true
                else
                    # No way to disambiguate — assume Intel (most common integrated GPU)
                    # but warn the user so they can override.
                    detected_intel=true
                    log_warn "Could not identify /dev/dri GPU vendor (lspci unavailable). Assuming Intel."
                fi
            fi
        fi
        if command -v nvidia-smi &>/dev/null || [[ -e /dev/nvidia0 ]]; then
            detected_nvidia=true
        fi

        local _gpu_count=0
        [[ "$detected_intel" == "true" ]] && _gpu_count=$((_gpu_count + 1))
        [[ "$detected_amd" == "true" ]] && _gpu_count=$((_gpu_count + 1))
        [[ "$detected_nvidia" == "true" ]] && _gpu_count=$((_gpu_count + 1))

        if [[ $_gpu_count -eq 1 ]]; then
            if [[ "$detected_intel" == "true" ]]; then
                HW_ACCEL="intel"
                log_info "Auto-detected Intel QuickSync (/dev/dri)."
            elif [[ "$detected_amd" == "true" ]]; then
                HW_ACCEL="amd"
                log_info "Auto-detected AMD GPU (VAAPI)."
            else
                HW_ACCEL="nvidia"
                log_info "Auto-detected NVIDIA GPU."
            fi
        elif [[ $_gpu_count -gt 1 ]]; then
            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                # Prefer integrated GPU (power-efficient) when multiple are present
                if [[ "$detected_intel" == "true" ]]; then
                    HW_ACCEL="intel"
                elif [[ "$detected_amd" == "true" ]]; then
                    HW_ACCEL="amd"
                else
                    HW_ACCEL="nvidia"
                fi
                log_info "Multiple GPUs detected. Non-interactive: defaulting to ${HW_ACCEL}."
            else
                echo "  Multiple GPUs detected:"
                [[ "$detected_intel" == "true" ]] && echo "    • Intel  QuickSync"
                [[ "$detected_amd" == "true" ]] && echo "    • AMD    VAAPI"
                [[ "$detected_nvidia" == "true" ]] && echo "    • NVIDIA NVENC (requires nvidia-container-toolkit)"
                echo ""
                local opts=() i=1
                [[ "$detected_intel" == "true" ]] && {
                    echo "  $i) Intel QuickSync"
                    opts+=("intel")
                    i=$((i + 1))
                }
                [[ "$detected_amd" == "true" ]] && {
                    echo "  $i) AMD VAAPI"
                    opts+=("amd")
                    i=$((i + 1))
                }
                [[ "$detected_nvidia" == "true" ]] && {
                    echo "  $i) NVIDIA NVENC"
                    opts+=("nvidia")
                    i=$((i + 1))
                }
                echo ""
                while true; do
                    read -rp "  Choose hardware acceleration [1-$((i - 1))]: " hw_choice
                    if [[ "$hw_choice" =~ ^[0-9]+$ ]] && ((hw_choice >= 1 && hw_choice < i)); then
                        HW_ACCEL="${opts[$((hw_choice - 1))]}"
                        break
                    fi
                    log_error "Please enter a number between 1 and $((i - 1))."
                done
            fi
        else
            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                HW_ACCEL="none"
                log_info "No GPU detected. Non-interactive: using software transcoding."
            else
                echo "  No GPU detected."
                echo "  1) None (software transcoding only)"
                echo "  2) Intel QuickSync (if you have integrated GPU)"
                echo "  3) AMD VAAPI (if you have an AMD GPU)"
                echo "  4) NVIDIA NVENC (if you have discrete NVIDIA GPU)"
                echo ""
                while true; do
                    read -rp "  Choose hardware acceleration [1/2/3/4]: " hw_choice
                    case "$hw_choice" in
                        1)
                            HW_ACCEL="none"
                            break
                            ;;
                        2)
                            HW_ACCEL="intel"
                            break
                            ;;
                        3)
                            HW_ACCEL="amd"
                            break
                            ;;
                        4)
                            HW_ACCEL="nvidia"
                            break
                            ;;
                        *) log_error "Please enter 1, 2, 3, or 4." ;;
                    esac
                done
            fi
        fi
    fi

    # Verify nvidia-container-toolkit is installed if NVIDIA is selected.
    # Try to auto-install it using the detected package manager.
    if [[ "${HW_ACCEL}" == "nvidia" ]]; then
        local _has_nvidia_toolkit=false
        command -v nvidia-container-runtime &>/dev/null && _has_nvidia_toolkit=true
        dpkg -s nvidia-container-toolkit &>/dev/null 2>&1 && _has_nvidia_toolkit=true
        rpm -q nvidia-container-toolkit &>/dev/null 2>&1 && _has_nvidia_toolkit=true
        pacman -Qi nvidia-container-toolkit &>/dev/null 2>&1 && _has_nvidia_toolkit=true

        if [[ "$_has_nvidia_toolkit" == "false" ]]; then
            log_warn "nvidia-container-toolkit is not installed. Attempting to install..."
            local _install_ok=false
            if command -v pacman &>/dev/null; then
                sudo pacman -S --noconfirm nvidia-container-toolkit && _install_ok=true
            elif command -v apt-get &>/dev/null; then
                sudo apt-get update -qq && sudo apt-get install -y nvidia-container-toolkit && _install_ok=true
            elif command -v dnf &>/dev/null; then
                sudo dnf install -y nvidia-container-toolkit && _install_ok=true
            else
                log_error "Could not auto-install nvidia-container-toolkit (unknown package manager)."
            fi

            if [[ "$_install_ok" == "true" ]]; then
                log_info "nvidia-container-toolkit installed successfully."
                # Configure Docker to use the nvidia runtime and restart
                log_step "Configuring Docker for NVIDIA GPU..."
                if sudo nvidia-ctk runtime configure --runtime=docker 2>/dev/null; then
                    sudo systemctl restart docker 2>/dev/null || true
                    # Wait for Docker daemon to be ready
                    local _docker_wait=0
                    while [[ $_docker_wait -lt 15 ]]; do
                        if docker info &>/dev/null; then
                            break
                        fi
                        sleep 1
                        _docker_wait=$((_docker_wait + 1))
                    done
                    if docker info &>/dev/null; then
                        log_info "Docker restarted with NVIDIA runtime."
                    else
                        log_warn "Docker restarted but may not be ready. You may need to restart Docker manually."
                    fi
                else
                    log_warn "nvidia-ctk runtime configure failed. NVIDIA GPU may not work in containers."
                    log_warn "Try: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
                fi
            else
                log_error "nvidia-container-toolkit installation failed."
                log_error "Install it manually, then re-run setup.sh."
                echo ""
                echo "  Arch/CachyOS: sudo pacman -S nvidia-container-toolkit"
                echo "  Debian/Ubuntu: sudo apt install nvidia-container-toolkit"
                echo "  Fedora: sudo dnf install nvidia-container-toolkit"
                echo ""
                log_info "Falling back to software transcoding."
                HW_ACCEL="none"
            fi
        else
            log_info "nvidia-container-toolkit is installed."
        fi
    fi

    echo ""
    log_info "Configuration complete."
    log_info "Generated API keys for Radarr, Sonarr, and Prowlarr."

    # Show confirmation summary
    log_section "Configuration Summary"
    echo -e "  ${BOLD}TorBox API Key:${NC}    ...${TORBOX_API_KEY: -4}"
    echo -e "  ${BOLD}Media Server:${NC}      ${MEDIA_SERVER}"
    echo -e "  ${BOLD}Mount Directory:${NC}   ${MOUNT_DIR}"
    echo -e "  ${BOLD}PUID/PGID:${NC}         ${PUID}:${PGID}"
    echo -e "  ${BOLD}Timezone:${NC}          ${TZ}"
    echo -e "  ${BOLD}HW Acceleration:${NC}   ${HW_ACCEL}"
    echo ""
    if [[ "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "Proceed with these settings? [Y/n]: " confirm_config
        if [[ "${confirm_config,,}" == "n" ]]; then
            log_info "Setup cancelled."
            exit 0
        fi
    fi
}

# ============================================================================
#  Directory Structure
# ============================================================================

create_directories() {
    log_section "Creating Directory Structure"

    # Directories need more permissive permissions for container access
    local saved_umask
    saved_umask="$(umask)"
    umask 022

    mkdir -p "${INSTALL_DIR}"
    mkdir -p "${CONFIG_DIR}"/{prowlarr,radarr,sonarr,bazarr,seerr,decypharr}
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/aiostreams"
    fi
    if [[ "${NZBHYDRA_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/nzbhydra"
    fi
    if [[ "${SUGGESTARR_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/suggestarr"
    fi
    if [[ "${LISTSEERR_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/listseerr"
    fi
    if [[ "${RECYCLARR_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/recyclarr"
    fi
    mkdir -p "${DATA_DIR}"/{media/{movies,tv},downloads/{radarr,sonarr}}
    mkdir -p "${DATA_DIR}/downloads/decypharr-tmp"
    chmod 1777 "${DATA_DIR}/downloads/decypharr-tmp" 2>/dev/null || true

    if [[ "$MEDIA_SERVER" == "plex" ]]; then
        mkdir -p "${CONFIG_DIR}/plex"
    elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
        mkdir -p "${CONFIG_DIR}/jellyfin"
    fi
    if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
        mkdir -p "${CONFIG_DIR}/silo" "${INSTALL_DIR}/silo-work"/{transcode,download-artifacts}
    fi

    # Restore restrictive umask for subsequent file creation
    umask "$saved_umask"

    # Create mount point
    sudo mkdir -p "${MOUNT_DIR}"
    # Use -h to avoid following symlinks (defense-in-depth; the gather_config
    # step already rejects symlinked mount paths, but mkdir -p can re-create a
    # symlink at the path if it was removed between validation and here).
    sudo chown -h "${PUID}:${PGID}" "${MOUNT_DIR}" 2>/dev/null || sudo chown "${PUID}:${PGID}" "${MOUNT_DIR}"

    # Ensure mount point supports shared propagation for rclone FUSE mounts
    log_step "Setting up mount propagation..."
    if ! findmnt -n "${MOUNT_DIR}" &>/dev/null; then
        sudo mount --bind "${MOUNT_DIR}" "${MOUNT_DIR}" 2>/dev/null || true
    fi
    sudo mount --make-shared "${MOUNT_DIR}" 2>/dev/null || true
    if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
        sudo mkdir -p "${AIOSTREAMS_MOUNT_DIR:-/mnt/aiostreams}"
        sudo mount --make-shared /mnt 2>/dev/null || true
    fi
    if findmnt -n -o PROPAGATION "${MOUNT_DIR}" 2>/dev/null | grep -q "shared"; then
        log_info "Mount propagation configured (shared)."
    else
        log_warn "Mount propagation may not be active. Decypharr's FUSE mounts might not be visible to other containers."
        log_warn "If media files aren't visible in Plex/Jellyfin, see the troubleshooting section in README."
    fi

    log_info "Directories created at: ${INSTALL_DIR}"
}

# ============================================================================
#  Generate Decypharr Config
# ============================================================================

generate_decypharr_config() {
    log_step "Generating Decypharr configuration..."

    # Validate user-supplied credentials before interpolating them into JSON —
    # values from DECYPHARR_USER / DECYPHARR_PASS env vars could otherwise
    # break the JSON document (double quotes, backslashes) or inject fields.
    DECYPHARR_USER="${DECYPHARR_USER:-torbox}"
    if [[ ! "$DECYPHARR_USER" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]; then
        log_warn "DECYPHARR_USER contains characters unsafe for JSON. Using default 'torbox'."
        DECYPHARR_USER="torbox"
    fi
    if [[ -n "${DECYPHARR_PASS:-}" && ! "$DECYPHARR_PASS" =~ ^[a-zA-Z0-9_./+=-]+$ ]]; then
        log_warn "DECYPHARR_PASS contains characters unsafe for JSON. Regenerating."
        DECYPHARR_PASS=""
    fi

    # If a config already exists, refresh the TorBox API key (and creds if known)
    # instead of skipping — otherwise rotating TORBOX_API_KEY would silently leave
    # Decypharr using the old key, desynchronizing it from .env and the *arr stack.
    if [[ -f "${CONFIG_DIR}/decypharr/config.json" ]]; then
        if command -v jq &>/dev/null; then
            local _tmp="${CONFIG_DIR}/decypharr/config.json.tmp.$$"
            if jq --arg key "${TORBOX_API_KEY}" \
                --arg user "${DECYPHARR_USER}" \
                --arg pass "${DECYPHARR_PASS:-}" \
                '(.debrids[0] // {}).api_key = $key
                   | if $pass != "" then .password = $pass else . end
                   | .username = $user
                   | (.debrids[]? | select(.name == "torbox" and .rate_limit == "55/hour")).rate_limit = "250/minute"' \
                "${CONFIG_DIR}/decypharr/config.json" >"$_tmp" 2>/dev/null; then
                mv "$_tmp" "${CONFIG_DIR}/decypharr/config.json"
                if [[ "${DECYPHARR_USENET_ENABLED:-false}" == "true" ]]; then
                    local _usenet_tmp="${CONFIG_DIR}/decypharr/config.json.usenet.tmp.$$"
                    if jq --argjson providers "${DECYPHARR_USENET_PROVIDERS:-[]}" --arg disk "${DECYPHARR_USENET_DISK_PATH:-}" '.usenet = {providers: $providers, disk_path: $disk}' \
                        "${CONFIG_DIR}/decypharr/config.json" >"$_usenet_tmp" 2>/dev/null; then
                        mv "$_usenet_tmp" "${CONFIG_DIR}/decypharr/config.json"
                    else
                        rm -f "$_usenet_tmp"
                        log_warn "Could not update existing Decypharr Usenet settings; old provider settings retained."
                    fi
                fi
                chmod 600 "${CONFIG_DIR}/decypharr/config.json"
                log_info "Refreshed TorBox API key in existing Decypharr config (other settings preserved)."
            else
                rm -f "$_tmp"
                log_warn "Could not update existing Decypharr config via jq. Old API key retained."
            fi
        else
            log_warn "jq not available — cannot refresh TorBox API key in existing Decypharr config."
            log_warn "If you rotated your TorBox key, edit ${CONFIG_DIR}/decypharr/config.json manually."
        fi
        return 0
    fi

    if [[ -z "${DECYPHARR_PASS:-}" ]]; then
        DECYPHARR_PASS="$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | head -c 12)"
        if [[ -z "$DECYPHARR_PASS" ]]; then
            DECYPHARR_PASS="$(head -c 12 /dev/urandom | base64 | tr -d '/+=' | head -c 12)"
        fi
    fi
    # Final length sanity check — empty/truncated password would lock the user out.
    if [[ -z "$DECYPHARR_PASS" || ${#DECYPHARR_PASS} -lt 8 ]]; then
        log_error "Failed to generate a sufficient Decypharr password. Ensure openssl or /dev/urandom is available."
        exit 1
    fi

    jq -n \
        --arg key "${TORBOX_API_KEY}" \
        --arg user "${DECYPHARR_USER}" \
        --arg pass "${DECYPHARR_PASS}" \
        --argjson usenet_enabled "${DECYPHARR_USENET_ENABLED:-false}" \
        --argjson usenet_providers "${DECYPHARR_USENET_PROVIDERS:-[]}" \
        --arg usenet_disk "${DECYPHARR_USENET_DISK_PATH:-}" \
        '{debrids:[{name:"torbox",api_key:$key,folder:"/mnt/remote/torbox/__all__",rate_limit:"250/minute",use_webdav:true}],rclone:{enabled:true,mount_path:"/mnt/remote"},qbittorrent:{download_folder:"/data/downloads/",categories:["sonarr","radarr"]},username:$user,password:$pass,port:"8282",log_level:"info"} | if $usenet_enabled then .usenet={providers:$usenet_providers,disk_path:$usenet_disk} else . end' \
        >"${CONFIG_DIR}/decypharr/config.json"

    chmod 600 "${CONFIG_DIR}/decypharr/config.json"
    log_info "Decypharr config written with pre-seeded credentials."
}

# ============================================================================
#  Generate *arr Config XML (Pre-seed API keys & auth)
# ============================================================================

generate_arr_configs() {
    log_step "Pre-seeding Radarr, Sonarr, and Prowlarr configs..."

    # On re-run, only update the ApiKey line to preserve user settings
    local arr_name arr_dir arr_key
    for arr_name in radarr sonarr prowlarr; do
        arr_dir="${CONFIG_DIR}/${arr_name}/config.xml"
        case "$arr_name" in
            radarr) arr_key="${RADARR_API_KEY}" ;;
            sonarr) arr_key="${SONARR_API_KEY}" ;;
            prowlarr) arr_key="${PROWLARR_API_KEY}" ;;
        esac
        if [[ -f "$arr_dir" ]]; then
            # Validate key is pure hex before using in sed replacement
            if [[ ! "$arr_key" =~ ^[0-9a-f]{32}$ ]]; then
                log_warn "  API key for ${arr_name} is not valid hex. Regenerating."
                arr_key="$(generate_api_key)"
            fi
            sed -i "s|<ApiKey>.*</ApiKey>|<ApiKey>${arr_key}</ApiKey>|" "$arr_dir"
            log_info "  Updated API key in existing ${arr_name} config.xml (other settings preserved)."
        fi
    done

    # Only write fresh config.xml if it doesn't already exist
    # NOTE: Start with DisabledForLocalAddresses so the UI is reachable if auto-config
    # has not run yet. configure_arr_auth() switches to Forms+Enabled via the API.
    if [[ ! -f "${CONFIG_DIR}/radarr/config.xml" ]]; then
        # --- Radarr config.xml ---
        cat >"${CONFIG_DIR}/radarr/config.xml" <<RADARR_XML_EOF
<Config>
  <LogLevel>info</LogLevel>
  <EnableSsl>False</EnableSsl>
  <Port>7878</Port>
  <SslPort>9898</SslPort>
  <UrlBase></UrlBase>
  <BindAddress>*</BindAddress>
  <ApiKey>${RADARR_API_KEY}</ApiKey>
  <AuthenticationMethod>Forms</AuthenticationMethod>
  <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
  <Branch>master</Branch>
  <InstanceName>Radarr</InstanceName>
</Config>
RADARR_XML_EOF
        chmod 600 "${CONFIG_DIR}/radarr/config.xml"
    fi

    if [[ ! -f "${CONFIG_DIR}/sonarr/config.xml" ]]; then
        # --- Sonarr config.xml ---
        cat >"${CONFIG_DIR}/sonarr/config.xml" <<SONARR_XML_EOF
<Config>
  <LogLevel>info</LogLevel>
  <EnableSsl>False</EnableSsl>
  <Port>8989</Port>
  <SslPort>9898</SslPort>
  <UrlBase></UrlBase>
  <BindAddress>*</BindAddress>
  <ApiKey>${SONARR_API_KEY}</ApiKey>
  <AuthenticationMethod>Forms</AuthenticationMethod>
  <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
  <Branch>main</Branch>
  <InstanceName>Sonarr</InstanceName>
</Config>
SONARR_XML_EOF
        chmod 600 "${CONFIG_DIR}/sonarr/config.xml"
    fi

    if [[ ! -f "${CONFIG_DIR}/prowlarr/config.xml" ]]; then
        # --- Prowlarr config.xml ---
        cat >"${CONFIG_DIR}/prowlarr/config.xml" <<PROWLARR_XML_EOF
<Config>
  <LogLevel>info</LogLevel>
  <EnableSsl>False</EnableSsl>
  <Port>9696</Port>
  <SslPort>6969</SslPort>
  <UrlBase></UrlBase>
  <BindAddress>*</BindAddress>
  <ApiKey>${PROWLARR_API_KEY}</ApiKey>
  <AuthenticationMethod>Forms</AuthenticationMethod>
  <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
  <Branch>develop</Branch>
  <InstanceName>Prowlarr</InstanceName>
</Config>
PROWLARR_XML_EOF
        chmod 600 "${CONFIG_DIR}/prowlarr/config.xml"
    fi

    log_info "Pre-seeded config.xml for Radarr, Sonarr, and Prowlarr."
    log_info "  Radarr  API key: $(mask_key "${RADARR_API_KEY}")"
    log_info "  Sonarr  API key: $(mask_key "${SONARR_API_KEY}")"
    log_info "  Prowlarr API key: $(mask_key "${PROWLARR_API_KEY}")"
}

# ============================================================================
#  Generate .env File
# ============================================================================

generate_env_file() {
    log_step "Generating environment file..."

    # Set the compose profile based on media server choice
    local compose_profile="${MEDIA_SERVER}"
    if [[ "${SILO_ENABLED:-false}" == "true" && "${compose_profile}" != "silo" ]]; then
        compose_profile+=",silo"
    fi
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" && "${compose_profile}" != *aiostreams* ]]; then
        compose_profile+=",aiostreams"
    fi
    if [[ "${NZBHYDRA_ENABLED:-false}" == "true" && "${compose_profile}" != *nzbhydra* ]]; then
        compose_profile+=",nzbhydra"
    fi
    if [[ "${SUGGESTARR_ENABLED:-false}" == "true" && "${compose_profile}" != *suggestarr* ]]; then
        compose_profile+=",suggestarr"
    fi
    if [[ "${LISTSEERR_ENABLED:-false}" == "true" && "${compose_profile}" != *listseerr* ]]; then
        compose_profile+=",listseerr"
    fi
    if [[ "${RECYCLARR_ENABLED:-false}" == "true" && "${compose_profile}" != *recyclarr* ]]; then
        compose_profile+=",recyclarr"
    fi

    cat >"${ENV_FILE}" <<ENV_EOF
# TorBox Media Server - Environment Configuration
# Generated on $(date)

# User/Group IDs (match your host user)
PUID="${PUID}"
PGID="${PGID}"

# Timezone
TZ="${TZ}"

# TorBox
TORBOX_API_KEY="${TORBOX_API_KEY}"

# Paths
CONFIG_DIR="${CONFIG_DIR}"
DATA_DIR="${DATA_DIR}"
MOUNT_DIR="${MOUNT_DIR}"

# Docker Compose Profile (activates only the selected media server)
COMPOSE_PROFILES="${compose_profile}"

# Plex
PLEX_CLAIM="${PLEX_CLAIM:-}"

# *arr API Keys (pre-seeded)
RADARR_API_KEY="${RADARR_API_KEY}"
SONARR_API_KEY="${SONARR_API_KEY}"
PROWLARR_API_KEY="${PROWLARR_API_KEY}"
BAZARR_API_KEY="${BAZARR_API_KEY}"

# Decypharr credentials (pre-seeded)
DECYPHARR_USER="${DECYPHARR_USER:-torbox}"
DECYPHARR_PASS="${DECYPHARR_PASS:-}"
DECYPHARR_USENET_ENABLED="${DECYPHARR_USENET_ENABLED:-false}"
DECYPHARR_USENET_PROVIDERS=$(dotenv_quote "${DECYPHARR_USENET_PROVIDERS:-[]}")
DECYPHARR_USENET_DISK_PATH=$(dotenv_quote "${DECYPHARR_USENET_DISK_PATH:-}")
DECYPHARR_USENET_PRIORITY="${DECYPHARR_USENET_PRIORITY:-0}"
NZBHYDRA_ENABLED="${NZBHYDRA_ENABLED:-false}"
NZBHYDRA_PORT="${NZBHYDRA_PORT:-5076}"
NZBHYDRA_IMAGE="${NZBHYDRA_IMAGE:-lscr.io/linuxserver/nzbhydra2:latest}"
SUGGESTARR_ENABLED="${SUGGESTARR_ENABLED:-false}"
SUGGESTARR_PORT="${SUGGESTARR_PORT:-5000}"
SUGGESTARR_IMAGE="${SUGGESTARR_IMAGE:-ciuse99/suggestarr:latest}"
SUGGESTARR_LOG_LEVEL="${SUGGESTARR_LOG_LEVEL:-INFO}"
LISTSEERR_ENABLED="${LISTSEERR_ENABLED:-false}"
LISTSEERR_PORT="${LISTSEERR_PORT:-3001}"
LISTSEERR_IMAGE="${LISTSEERR_IMAGE:-ghcr.io/guillevc/listseerr:latest}"
LISTSEERR_LOG_LEVEL="${LISTSEERR_LOG_LEVEL:-info}"
LISTSEERR_ENCRYPTION_KEY="${LISTSEERR_ENCRYPTION_KEY:-}"
RECYCLARR_ENABLED="${RECYCLARR_ENABLED:-false}"
RECYCLARR_IMAGE="${RECYCLARR_IMAGE:-ghcr.io/recyclarr/recyclarr:9}"
RECYCLARR_API_KEY="${RECYCLARR_API_KEY}"
ENV_EOF

    if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
        {
            echo ""
            echo "# Silo (generated once; do not rotate for an existing database)"
            [[ -n "${EXISTING_SILO_SECRET_KEY:-}" ]] && echo "SILO_SECRET_KEY=\"${EXISTING_SILO_SECRET_KEY}\""
            echo "SILO_PUID=\"${EXISTING_SILO_PUID:-}\""
            echo "SILO_PGID=\"${EXISTING_SILO_PGID:-}\""
            echo "SILO_GPU=\"${SILO_GPU:-dri}\""
            echo "SILO_HTTP_PORT=\"${SILO_HTTP_PORT:-8090}\""
            echo "SILO_JF_PORT=\"${SILO_JF_PORT:-8097}\""
            echo "SILO_ABS_PORT=\"${SILO_ABS_PORT:-13379}\""
            echo "SILO_ADMIN_USER=\"${SILO_ADMIN_USER:-admin}\""
            echo "SILO_ADMIN_EMAIL=\"${SILO_ADMIN_EMAIL:-admin@torbox.local}\""
            echo "SILO_ADMIN_PASS=\"${SILO_ADMIN_PASS:-}\""
            [[ -n "${EXISTING_SILO_WORK_DIR:-}" ]] && echo "SILO_WORK_DIR=\"${EXISTING_SILO_WORK_DIR}\""
            [[ -n "${EXISTING_SILO_OMNIBUS_IMAGE:-}" ]] && echo "SILO_OMNIBUS_IMAGE=\"${EXISTING_SILO_OMNIBUS_IMAGE}\""
        } >>"${ENV_FILE}"
    fi

    # Preserve the optional Silo discovery add-on across a normal setup rerun.
    if [[ "${EXISTING_SILO_DISCOVERY_ENABLED:-}" == "true" ]]; then
        {
            echo ""
            echo "# Optional Silo watch-history discovery"
            printf 'SILO_DISCOVERY_ENABLED=%s\n' '"true"'
            printf 'SILO_DISCOVERY_USER=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_USER:-}")"
            printf 'SILO_DISCOVERY_PASS=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_PASS:-}")"
            printf 'SILO_DISCOVERY_JF_URL=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_JF_URL:-http://127.0.0.1:8097}")"
            printf 'SILO_DISCOVERY_RADARR_URL=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_RADARR_URL:-http://127.0.0.1:7878}")"
            printf 'SILO_DISCOVERY_BATCH_SIZE=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_BATCH_SIZE:-8}")"
            printf 'SILO_DISCOVERY_DAILY_LIMIT=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_DAILY_LIMIT:-192}")"
            printf 'SILO_DISCOVERY_LOOKBACK=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_LOOKBACK:-20}")"
            printf 'SILO_DISCOVERY_QUALITY_PROFILE=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_QUALITY_PROFILE:-Any}")"
            printf 'SILO_DISCOVERY_ROOT_FOLDER=%s\n' "$(dotenv_quote "${EXISTING_SILO_DISCOVERY_ROOT_FOLDER:-/data/media/movies}")"
        } >>"${ENV_FILE}"
    fi

    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        # AIOStreams uses these runtime values for its built-in Usenet engine.
        # The indexer URL/key are retained for the dashboard because Newznab
        # addons are user configuration rather than bootstrap environment.
        if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
            AIOSTREAMS_ARR_INSTANCES="$(jq -cn \
                --arg rkey "${RADARR_API_KEY}" --arg skey "${SONARR_API_KEY}" \
                '[{id:"radarr",name:"Radarr",type:"radarr",url:"http://radarr:7878",apiKey:$rkey,enabled:true,categories:["radarr"]},{id:"sonarr",name:"Sonarr",type:"sonarr",url:"http://sonarr:8989",apiKey:$skey,enabled:true,categories:["sonarr"]}]')"
        else
            AIOSTREAMS_ARR_INSTANCES="[]"
        fi
        {
            echo ""
            echo "# AIOStreams (optional; keep this .env private)"
            printf 'AIOSTREAMS_ENABLED=%s\n' "$(dotenv_quote "${AIOSTREAMS_ENABLED}")"
            printf 'AIOSTREAMS_PORT=%s\n' "$(dotenv_quote "${AIOSTREAMS_PORT}")"
            printf 'AIOSTREAMS_BASE_URL=%s\n' "$(dotenv_quote "${AIOSTREAMS_BASE_URL}")"
            printf 'AIOSTREAMS_CACHE_BYTES=%s\n' "$(dotenv_quote "${AIOSTREAMS_CACHE_BYTES}")"
            printf 'AIOSTREAMS_SECRET_KEY=%s\n' "$(dotenv_quote "${AIOSTREAMS_SECRET_KEY}")"
            printf 'AIOSTREAMS_AUTH_USER=%s\n' "$(dotenv_quote "${AIOSTREAMS_AUTH_USER}")"
            printf 'AIOSTREAMS_AUTH_PASS=%s\n' "$(dotenv_quote "${AIOSTREAMS_AUTH_PASS}")"
            printf 'AIOSTREAMS_AUTH=%s\n' "$(dotenv_quote "${AIOSTREAMS_AUTH}")"
            printf 'AIOSTREAMS_AUTH_PERMISSIONS=%s\n' "$(dotenv_quote "${AIOSTREAMS_AUTH_USER}=admin")"
            printf 'AIOSTREAMS_USENET_MODE=%s\n' "$(dotenv_quote "${AIOSTREAMS_USENET_MODE}")"
            printf 'AIOSTREAMS_USENET_PROVIDERS=%s\n' "$(dotenv_quote "${AIOSTREAMS_USENET_PROVIDERS}")"
            printf 'AIOSTREAMS_SABNZBD_API_ENABLED=%s\n' '"true"'
            printf 'AIOSTREAMS_IMPORT_MODE=%s\n' '"symlink"'
            local _aio_recheck_scope="off"
            [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]] && _aio_recheck_scope="sabnzbd"
            printf 'AIOSTREAMS_RECHECK_SCOPE=%s\n' "$(dotenv_quote "${_aio_recheck_scope}")"
            printf 'AIOSTREAMS_ARR_INSTANCES=%s\n' "$(dotenv_quote "${AIOSTREAMS_ARR_INSTANCES}")"
            printf 'AIOSTREAMS_FUSE_ENABLED=%s\n' "$(dotenv_quote "${AIOSTREAMS_FUSE_ENABLED}")"
            printf 'AIOSTREAMS_MOUNT_DIR=%s\n' "$(dotenv_quote "${AIOSTREAMS_MOUNT_DIR}")"
            printf 'AIOSTREAMS_HOST_PARENT=%s\n' '"/mnt"'
            printf 'AIOSTREAMS_NEWZNAB_URL=%s\n' "$(dotenv_quote "${AIOSTREAMS_NEWZNAB_URL}")"
            printf 'AIOSTREAMS_NEWZNAB_API_KEY=%s\n' "$(dotenv_quote "${AIOSTREAMS_NEWZNAB_API_KEY}")"
        } >>"${ENV_FILE}"
    fi

    # Preserve existing admin credentials if this is a re-run, or write newly generated ones on fresh install
    # Check each service independently to avoid losing credentials if only some exist
    {
        echo ""
        echo "# Admin Credentials"
        if [[ -n "${EXISTING_RADARR_ADMIN_USER:-}" && -n "${EXISTING_RADARR_ADMIN_PASS:-}" ]]; then
            echo "RADARR_ADMIN_USER=\"${EXISTING_RADARR_ADMIN_USER}\""
            echo "RADARR_ADMIN_PASS=\"${EXISTING_RADARR_ADMIN_PASS}\""
        else
            echo "RADARR_ADMIN_USER=\"${RADARR_ADMIN_USER}\""
            echo "RADARR_ADMIN_PASS=\"${RADARR_ADMIN_PASS}\""
        fi
        if [[ -n "${EXISTING_SONARR_ADMIN_USER:-}" && -n "${EXISTING_SONARR_ADMIN_PASS:-}" ]]; then
            echo "SONARR_ADMIN_USER=\"${EXISTING_SONARR_ADMIN_USER}\""
            echo "SONARR_ADMIN_PASS=\"${EXISTING_SONARR_ADMIN_PASS}\""
        else
            echo "SONARR_ADMIN_USER=\"${SONARR_ADMIN_USER}\""
            echo "SONARR_ADMIN_PASS=\"${SONARR_ADMIN_PASS}\""
        fi
        if [[ -n "${EXISTING_PROWLARR_ADMIN_USER:-}" && -n "${EXISTING_PROWLARR_ADMIN_PASS:-}" ]]; then
            echo "PROWLARR_ADMIN_USER=\"${EXISTING_PROWLARR_ADMIN_USER}\""
            echo "PROWLARR_ADMIN_PASS=\"${EXISTING_PROWLARR_ADMIN_PASS}\""
        else
            echo "PROWLARR_ADMIN_USER=\"${PROWLARR_ADMIN_USER}\""
            echo "PROWLARR_ADMIN_PASS=\"${PROWLARR_ADMIN_PASS}\""
        fi
    } >>"${ENV_FILE}"

    if [[ -n "${EXISTING_RADARR_ADMIN_USER:-}" && -n "${EXISTING_RADARR_ADMIN_PASS:-}" ]]; then
        log_info "  Preserved existing Radarr admin credentials."
    else
        log_info "  Generated new Radarr admin credentials."
    fi
    if [[ -n "${EXISTING_SONARR_ADMIN_USER:-}" && -n "${EXISTING_SONARR_ADMIN_PASS:-}" ]]; then
        log_info "  Preserved existing Sonarr admin credentials."
    else
        log_info "  Generated new Sonarr admin credentials."
    fi
    if [[ -n "${EXISTING_PROWLARR_ADMIN_USER:-}" && -n "${EXISTING_PROWLARR_ADMIN_PASS:-}" ]]; then
        log_info "  Preserved existing Prowlarr admin credentials."
    else
        log_info "  Generated new Prowlarr admin credentials."
    fi

    chmod 600 "${ENV_FILE}"
    log_info "Environment file written (profile: ${compose_profile})."
}

# Prepare the Recyclarr configuration directory. Recyclarr 9 generates its
# built-in Trash Guides files with `config create`, so the management command
# performs that step on the first sync.
generate_recyclarr_config() {
    [[ "${RECYCLARR_ENABLED:-false}" == "true" ]] || return 0
    local config_file="${CONFIG_DIR}/recyclarr/recyclarr.yml"
    if [[ -f "$config_file" ]] && grep -q 'include:[[:space:]]*$\|template:' "$config_file"; then
        mv "$config_file" "${config_file}.legacy.$(date +%Y%m%d_%H%M%S)"
        log_info "Moved the old Recyclarr template configuration aside."
    fi
    mkdir -p "${CONFIG_DIR}/recyclarr"
    log_info "Recyclarr will generate its Trash Guides profiles on the first sync."
}

# ============================================================================
#  Generate Docker Compose
# ============================================================================

generate_docker_compose() {
    log_step "Setting up Docker Compose..."

    # Copy static compose file and Dockerfile from repo to install directory
    cp "${SCRIPT_DIR}/docker-compose.yml" "${COMPOSE_FILE}"
    cp "${SCRIPT_DIR}/Dockerfile.decypharr" "${INSTALL_DIR}/Dockerfile.decypharr"

    # AIOStreams is kept in small Compose overlays so direct-streaming users do
    # not receive FUSE privileges or extra bind mounts unless they select the
    # Radarr/Sonarr Usenet workflow.
    rm -f "${INSTALL_DIR}/docker-compose.aiostreams.yml" "${INSTALL_DIR}/docker-compose.aiostreams-fuse.yml"
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        cp "${SCRIPT_DIR}/docker-compose.aiostreams.yml" "${INSTALL_DIR}/docker-compose.aiostreams.yml"
        if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
            cp "${SCRIPT_DIR}/docker-compose.aiostreams-fuse.yml" "${INSTALL_DIR}/docker-compose.aiostreams-fuse.yml"
        fi
        local _compose_files="${EXISTING_COMPOSE_FILE:-docker-compose.yml}"
        # Remove stale copies of our optional overlays before appending the
        # current set. Preserve unrelated operator overlays.
        _compose_files=":${_compose_files}:"
        _compose_files="${_compose_files//:docker-compose.aiostreams.yml:/:}"
        _compose_files="${_compose_files//:docker-compose.aiostreams-fuse.yml:/:}"
        _compose_files="${_compose_files#:}"
        _compose_files="${_compose_files%:}"
        _compose_files="${_compose_files}:docker-compose.aiostreams.yml"
        if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
            _compose_files+="::docker-compose.aiostreams-fuse.yml"
            _compose_files="${_compose_files//::/:}"
        fi
        local _env_tmp
        _env_tmp=$(mktemp "${ENV_FILE}.aio.XXXXXX")
        chmod 600 "${_env_tmp}"
        sed -E '/^COMPOSE_FILE=/d' "${ENV_FILE}" >"${_env_tmp}"
        printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "${_compose_files}")" >>"${_env_tmp}"
        mv "${_env_tmp}" "${ENV_FILE}"
        chmod 600 "${ENV_FILE}"
    elif [[ -n "${EXISTING_COMPOSE_FILE:-}" ]]; then
        # A re-run that disables AIOStreams should stop including old overlays.
        local _compose_files="${EXISTING_COMPOSE_FILE}"
        _compose_files=":${_compose_files}:"
        _compose_files="${_compose_files//:docker-compose.aiostreams.yml:/:}"
        _compose_files="${_compose_files//:docker-compose.aiostreams-fuse.yml:/:}"
        _compose_files="${_compose_files#:}"
        _compose_files="${_compose_files%:}"
        local _env_tmp
        _env_tmp=$(mktemp "${ENV_FILE}.aio.XXXXXX")
        chmod 600 "${_env_tmp}"
        sed -E '/^COMPOSE_FILE=/d' "${ENV_FILE}" >"${_env_tmp}"
        [[ -n "${_compose_files}" ]] && printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "${_compose_files}")" >>"${_env_tmp}"
        mv "${_env_tmp}" "${ENV_FILE}"
        chmod 600 "${ENV_FILE}"
    fi

    # Ensure no ghost overrides remain from previous installations
    rm -f "${INSTALL_DIR}/docker-compose.override.yml"

    # Generate hardware acceleration override (only if needed)
    if [[ "${HW_ACCEL}" == "intel" ]]; then
        cat >"${INSTALL_DIR}/docker-compose.override.yml" <<'HW_OVERRIDE'
# Auto-generated: Intel QuickSync hardware acceleration
# Active media server gets /dev/dri passthrough
services:
  plex:
    devices:
      - /dev/dri:/dev/dri
  jellyfin:
    devices:
      - /dev/dri:/dev/dri
HW_OVERRIDE
        log_info "Hardware acceleration override: Intel QuickSync (/dev/dri)."
    elif [[ "${HW_ACCEL}" == "amd" ]]; then
        cat >"${INSTALL_DIR}/docker-compose.override.yml" <<'HW_OVERRIDE'
# Auto-generated: AMD VAAPI hardware acceleration
# Active media server gets /dev/dri passthrough plus video/render groups.
# Jellyfin/Plex use VAAPI (Mesa) for AMD GPUs.
services:
  plex:
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "video"
      - "render"
  jellyfin:
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "video"
      - "render"
HW_OVERRIDE
        log_info "Hardware acceleration override: AMD VAAPI (/dev/dri + video/render groups)."
    elif [[ "${HW_ACCEL}" == "nvidia" ]]; then
        cat >"${INSTALL_DIR}/docker-compose.override.yml" <<'HW_OVERRIDE'
# Auto-generated: NVIDIA GPU hardware acceleration
# Active media server gets GPU passthrough
services:
  plex:
    environment:
      - NVIDIA_VISIBLE_DEVICES=all
      - NVIDIA_DRIVER_CAPABILITIES=compute,video,utility
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: 1
              capabilities: [gpu]
  jellyfin:
    environment:
      - NVIDIA_VISIBLE_DEVICES=all
      - NVIDIA_DRIVER_CAPABILITIES=compute,video,utility
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: 1
              capabilities: [gpu]
HW_OVERRIDE
        log_info "Hardware acceleration override: NVIDIA GPU."
    fi

    if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
        silo_prepare "${INSTALL_DIR}" "${SCRIPT_DIR}"
        cp "${SCRIPT_DIR}/backup-silo.sh" "${INSTALL_DIR}/backup-silo.sh"
        chmod 700 "${INSTALL_DIR}/backup-silo.sh"
    fi

    if [[ "${NZBHYDRA_ENABLED:-false}" == "true" ]]; then
        nzbhydra_prepare "${INSTALL_DIR}" "${SCRIPT_DIR}"
    else
        rm -f "${INSTALL_DIR}/docker-compose.nzbhydra.yml"
        local _nzb_files="$(env_val COMPOSE_FILE "${ENV_FILE}" || true)"
        if [[ -n "$_nzb_files" ]]; then
            _nzb_files=":${_nzb_files}:"
            _nzb_files="${_nzb_files//:docker-compose.nzbhydra.yml:/:}"
            _nzb_files="${_nzb_files//:${INSTALL_DIR}\/docker-compose.nzbhydra.yml:/:}"
            _nzb_files="${_nzb_files#:}"
            _nzb_files="${_nzb_files%:}"
            local _nzb_env_tmp
            _nzb_env_tmp=$(mktemp "${ENV_FILE}.nzb.XXXXXX")
            chmod 600 "${_nzb_env_tmp}"
            sed -E '/^COMPOSE_FILE=/d' "${ENV_FILE}" >"${_nzb_env_tmp}"
            [[ -n "$_nzb_files" ]] && printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "$_nzb_files")" >>"${_nzb_env_tmp}"
            mv "${_nzb_env_tmp}" "${ENV_FILE}"
        fi
    fi

    if [[ "${SUGGESTARR_ENABLED:-false}" == "true" ]]; then
        suggestarr_prepare "${INSTALL_DIR}" "${SCRIPT_DIR}"
    else
        rm -f "${INSTALL_DIR}/docker-compose.suggestarr.yml"
        local _suggest_files="$(env_val COMPOSE_FILE "${ENV_FILE}" || true)"
        if [[ -n "$_suggest_files" ]]; then
            _suggest_files=":${_suggest_files}:"
            _suggest_files="${_suggest_files//:docker-compose.suggestarr.yml:/:}"
            _suggest_files="${_suggest_files//:${INSTALL_DIR}\/docker-compose.suggestarr.yml:/:}"
            _suggest_files="${_suggest_files#:}"
            _suggest_files="${_suggest_files%:}"
            local _suggest_env_tmp
            _suggest_env_tmp=$(mktemp "${ENV_FILE}.suggest.XXXXXX")
            chmod 600 "${_suggest_env_tmp}"
            sed -E '/^COMPOSE_FILE=/d' "${ENV_FILE}" >"${_suggest_env_tmp}"
            [[ -n "$_suggest_files" ]] && printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "$_suggest_files")" >>"${_suggest_env_tmp}"
            mv "${_suggest_env_tmp}" "${ENV_FILE}"
        fi
    fi

    if [[ "${LISTSEERR_ENABLED:-false}" == "true" ]]; then
        listseerr_prepare "${INSTALL_DIR}" "${SCRIPT_DIR}"
    else
        rm -f "${INSTALL_DIR}/docker-compose.listseerr.yml"
        local _list_files="$(env_val COMPOSE_FILE "${ENV_FILE}" || true)"
        if [[ -n "$_list_files" ]]; then
            _list_files=":${_list_files}:"
            _list_files="${_list_files//:docker-compose.listseerr.yml:/:}"
            _list_files="${_list_files//:${INSTALL_DIR}\/docker-compose.listseerr.yml:/:}"
            _list_files="${_list_files#:}"
            _list_files="${_list_files%:}"
            local _list_env_tmp
            _list_env_tmp=$(mktemp "${ENV_FILE}.list.XXXXXX")
            chmod 600 "${_list_env_tmp}"
            sed -E '/^COMPOSE_FILE=/d' "${ENV_FILE}" >"${_list_env_tmp}"
            [[ -n "$_list_files" ]] && printf 'COMPOSE_FILE=%s\n' "$(dotenv_quote "$_list_files")" >>"${_list_env_tmp}"
            mv "${_list_env_tmp}" "${ENV_FILE}"
        fi
    fi

    chmod 600 "${COMPOSE_FILE}"
    log_info "Docker Compose file set up."

    # Validate the Compose file (only if Docker daemon is accessible)
    # Retry up to 3 times with backoff to handle transient daemon readiness issues.
    if docker info &>/dev/null || sudo docker info &>/dev/null; then
        local _retry=0 _max_retry=3 _delay=2 _validated=false
        while [[ $_retry -lt $_max_retry ]]; do
            if run_with_spinner "Validating Docker Compose file..." compose_cmd config -q; then
                _validated=true
                break
            fi
            _retry=$((_retry + 1))
            if [[ $_retry -lt $_max_retry ]]; then
                log_warn "Compose validation failed (attempt $_retry/$_max_retry). Retrying in ${_delay}s..."
                sleep $_delay
                _delay=$((_delay * 2))
            fi
        done
        if [[ "$_validated" == "true" ]]; then
            log_info "Docker Compose file validated successfully."
        else
            log_warn "Docker Compose validation failed after $_max_retry attempts. The generated file may have issues."
        fi
    else
        log_warn "Docker daemon not accessible. Skipping Compose validation. Run 'docker compose config' to validate manually."
    fi
}

# ============================================================================
#  Generate Management Script
# ============================================================================

generate_management_script() {
    log_step "Generating management script..."

    cat >"${INSTALL_DIR}/manage.sh" <<'MANAGE_EOF'
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
ENV_FILE="${SCRIPT_DIR}/.env"
VERSION="__VERSION__"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# Service port registry
SVC_ORDER=(decypharr prowlarr byparr radarr sonarr bazarr seerr)
declare -A SVC_PORTS=(
    [decypharr]=8282 [prowlarr]=9696 [byparr]=8191
    [radarr]=7878 [sonarr]=8989 [bazarr]=6767 [seerr]=5055
)
declare -A SVC_LABELS=(
    [decypharr]="Decypharr" [prowlarr]="Prowlarr" [byparr]="Byparr"
    [radarr]="Radarr" [sonarr]="Sonarr" [bazarr]="Bazarr" [seerr]="Seerr"
)

# Safely read a value from .env without executing shell code.
# Strips inline comments preceded by whitespace (so passwords containing # are preserved),
# surrounding quotes (both single and double), carriage returns, and leading/trailing whitespace.
env_val() {
    local key="$1"
    grep "^${key}=" "${ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- |
        sed 's/[[:space:]]#.*$//' | tr -d '"' | tr -d "'" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

COMPOSE_CMD=()
_COMPOSE_SUDO_WARNED=false
MANAGE_EOF

    # Write shared functions inline instead of using declare -f (avoids hidden dependency on setup.sh signatures)
    cat >>"${INSTALL_DIR}/manage.sh" <<'MANAGE_INLINE'
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }

detect_compose_cmd() {
    if docker info &>/dev/null; then
        COMPOSE_CMD=(docker compose)
    else
        if [[ "$_COMPOSE_SUDO_WARNED" != "true" ]]; then
            log_warn "Docker socket not accessible in current shell — using sudo."
            _COMPOSE_SUDO_WARNED=true
        fi
        COMPOSE_CMD=(sudo docker compose)
    fi
}

compose_cmd() {
    if [[ ${#COMPOSE_CMD[@]} -eq 0 ]]; then
        detect_compose_cmd
    fi
    # CD into directory so Docker auto-discovers both docker-compose.yml and docker-compose.override.yml
    (cd "${SCRIPT_DIR}" && exec "${COMPOSE_CMD[@]}" --env-file "${ENV_FILE}" "$@")
}

recyclarr_import_profiles() (
    local config_dir radarr_key sonarr_key backup pending file owner
    config_dir="$(env_val CONFIG_DIR || true)"
    radarr_key="$(env_val RADARR_API_KEY || true)"
    sonarr_key="$(env_val SONARR_API_KEY || true)"
    if [[ -z "$config_dir" || ! -d "$config_dir/recyclarr" || ! "$radarr_key" =~ ^[[:xdigit:]]{32}$ || ! "$sonarr_key" =~ ^[[:xdigit:]]{32}$ ]]; then
        log_warn 'Check CONFIG_DIR and the Radarr/Sonarr API keys in the installed .env.'
        return 1
    fi
    config_dir+='/recyclarr'
    if ! command -v jq >/dev/null; then
        log_warn 'Importing Recyclarr profiles requires jq.'
        return 1
    fi

    umask 077
    pending=$(mktemp "${config_dir}/.profiles.XXXXXX")
    trap 'rm -f -- "$pending"' EXIT
    # Recyclarr v9 exposes official profile IDs through its authenticated API.
    compose_cmd exec -T recyclarr sh -c 'wget -qO- -T 30 \
        --header="Authorization: Bearer $RECYCLARR_API_KEY" \
        http://127.0.0.1:7982/api/v1/config-templates' |
        RADARR_KEY="$radarr_key" SONARR_KEY="$sonarr_key" jq -er --args '
            def profiles($catalog; $requested):
                if $requested == [] then $catalog
                else [ $requested[] as $id |
                    ($catalog | map(select(.id == $id))) as $matches |
                    if ($matches | length) == 1 then $matches[0]
                    else error("Unknown or ambiguous Recyclarr template: " + $id) end ]
                end;
            def instance($service; $port; $key; $definition):
                [ .[] | select(.service == $service) | .profileTrashId ] | unique |
                select(length > 0) |
                "\($service):\n  \($service):\n    base_url: http://\($service):\($port)\n    api_key: \($key|@json)\n    quality_definition:\n      type: \($definition)\n    quality_profiles:",
                (.[] | "      - trash_id: \(.)");
            profiles(.items; $ARGS.positional) |
            if length == 0 then error("No official Recyclarr templates returned")
            elif all(.[]; (.service == "radarr" or .service == "sonarr") and
                (.profileTrashId | type == "string" and test("^[a-f0-9]{32}$"))) then .
            else error("Invalid profile data in the Recyclarr catalog") end |
            (instance("radarr"; 7878; env.RADARR_KEY; "movie"),
             instance("sonarr"; 8989; env.SONARR_KEY; "series"))
        ' -- "$@" >"$pending"

    local uid gid
    uid="$(env_val PUID || true)"
    gid="$(env_val PGID || true)"
    owner="${uid:-1000}:${gid:-1000}"
    if [[ "$owner" != "$(id -u):$(id -g)" ]]; then
        chown "$owner" "$pending" || sudo chown "$owner" "$pending"
    fi

    backup=$(mktemp -d "${config_dir}/profile-backup.XXXXXX")
    mkdir "$backup/configs"
    echo "Previous Recyclarr files are backed up in $backup"
    for file in "$config_dir"/recyclarr.{yml,yaml} "$config_dir"/configs/*.{yml,yaml}; do
        [[ -f "$file" ]] || continue
        mv -- "$file" "$backup/${file#"$config_dir/"}"
    done
    mv -- "$pending" "$config_dir/recyclarr.yml"
    compose_cmd up -d --no-deps --force-recreate --wait --wait-timeout 300 recyclarr
    compose_cmd exec -T recyclarr recyclarr sync --preview
)
MANAGE_INLINE

    cat >>"${INSTALL_DIR}/manage.sh" <<'MANAGE_EOF'

ensure_mount_propagation() {
    local mount_dir
    mount_dir="$(env_val MOUNT_DIR)"
    if [[ -n "${mount_dir}" ]]; then
        echo -e "${YELLOW}Requesting sudo privileges to re-apply FUSE mounts...${NC}"
        # Guard with findmnt to prevent mount stacking. Pass mount_dir as a positional
        # argument to a sudo bash -c so the path is never interpolated into shell code.
        sudo bash -c 'findmnt -n "$1" >/dev/null 2>&1 || mount --bind "$1" "$1"' _ "${mount_dir}" 2>/dev/null || true
        sudo mount --make-shared "${mount_dir}" 2>/dev/null || true
    fi
    if [[ "$(env_val AIOSTREAMS_FUSE_ENABLED || true)" == "true" ]]; then
        # AIOStreams creates its own FUSE mount under /mnt. The parent must be
        # shared so Radarr/Sonarr and the media server see that mount.
        sudo mount --make-shared /mnt 2>/dev/null || true
    fi
}

pull_remote_images() {
    # Decypharr is built locally from Dockerfile.decypharr.  Never pass it to
    # `docker compose pull`: its old local tag caused Docker to query Docker
    # Hub and fail with "pull access denied for torbox-decypharr".
    local profile
    profile="$(env_val COMPOSE_PROFILES)"
    local services=(prowlarr byparr radarr sonarr bazarr seerr)
    local server
    for server in plex jellyfin silo; do
        case ",${profile}," in *,"$server",*) services+=("$server") ;; esac
    done
    case ",${profile}," in *,aiostreams,*) services+=(aiostreams) ;; esac
    case ",${profile}," in *,nzbhydra,*) services+=(nzbhydra) ;; esac
    case ",${profile}," in *,suggestarr,*) services+=(suggestarr) ;; esac
    case ",${profile}," in *,listseerr,*) services+=(listseerr) ;; esac
    case ",${profile}," in *,recyclarr,*) services+=(recyclarr) ;; esac
    compose_cmd pull "${services[@]}"
}

show_help() {
    echo -e "${CYAN}TorBox Media Server - Management${NC}"
    echo ""
    echo "Usage: ./manage.sh <command>"
    echo ""
    echo "Commands:"
    echo "  start       Start all services"
    echo "  stop        Stop all services"
    echo "  restart     Restart all services"
    echo "  status      Show service status"
    echo "  logs        Show logs (follow mode)"
    echo "  logs <svc>  Show logs for a specific service"
    echo "  pull        Pull published images (Decypharr is built locally)"
    echo "  update      Pull published images, rebuild Decypharr, and restart"
    echo "  recyclarr-sync  Apply Trash Guides profiles and custom formats"
    echo "  recyclarr-import-profiles [template-id ...]  Import selected profiles and preview (default: all)"
    echo "  down        Stop and remove containers"
    echo "  urls        Show all service URLs"
    echo "  keys        Show API keys"
    echo "  reset-auth  Push admin passwords from .env into Radarr/Sonarr/Prowlarr"
    echo "  discovery-once  Run one optional Silo watch-history discovery batch"
    echo "  discovery-status  Show discovery limits, state, and scheduler status"
    echo "  discovery-logs  Show the hourly discovery service log"
    echo "  enable      Enable auto-start on boot"
    echo "  disable     Disable auto-start on boot"
    echo "  backup      Back up configs and .env (briefly stops Silo if enabled)"
    echo "  restore     Restore from a backup (list or specify timestamp)"
    echo "  health      Check health of all services"
    echo "  AIOStreams  Optional Usenet dashboard is shown by 'urls' and 'keys' when enabled"
    echo "  shell <svc> Open a shell in a service container"
    echo "  version     Show version"
    echo "  help        Show this help"
}

show_urls() {
    local media_server svc
    media_server="$(env_val COMPOSE_PROFILES)"
    [[ -z "$media_server" ]] && media_server="$(env_val MEDIA_SERVER)"
    echo -e "\n${CYAN}━━━━ Service URLs ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
    for svc in "${SVC_ORDER[@]}"; do
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "${SVC_LABELS[$svc]}" "$NC" "${SVC_PORTS[$svc]}"
    done
    case ",${media_server}," in
        *,plex,*) printf "  %b%-14s%b http://localhost:32400/web\n" "$BOLD" "Plex" "$NC" ;;
    esac
    case ",${media_server}," in
        *,jellyfin,*) printf "  %b%-14s%b http://localhost:8096\n" "$BOLD" "Jellyfin" "$NC" ;;
    esac
    case ",${media_server}," in
        *,silo,*)
            local silo_port
            silo_port="$(env_val SILO_HTTP_PORT || true)"
            printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "Silo" "$NC" "${silo_port:-8090}"
            ;;
    esac
    if [[ "$(env_val AIOSTREAMS_ENABLED || true)" == "true" ]]; then
        local aio_port
        aio_port="$(env_val AIOSTREAMS_PORT || true)"
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "AIOStreams" "$NC" "${aio_port:-3000}"
    fi
    if [[ "$(env_val NZBHYDRA_ENABLED || true)" == "true" || "${NZBHYDRA_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "NZBHydra" "$NC" "$(env_val NZBHYDRA_PORT || echo "${NZBHYDRA_PORT:-5076}")"
    fi
    if [[ "$(env_val SUGGESTARR_ENABLED || true)" == "true" || "${SUGGESTARR_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "SuggestArr" "$NC" "$(env_val SUGGESTARR_PORT || echo "${SUGGESTARR_PORT:-5000}")"
    fi
    if [[ "$(env_val LISTSEERR_ENABLED || true)" == "true" || "${LISTSEERR_ENABLED:-false}" == "true" ]]; then
        printf "  %b%-14s%b http://localhost:%s\n" "$BOLD" "Listseerr" "$NC" "$(env_val LISTSEERR_PORT || echo "${LISTSEERR_PORT:-3001}")"
    fi
    echo "  From another device, replace localhost with this server's LAN IP."
    echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
}
cmd_keys() {
    local show_secrets=false
    local _radarr_pass _sonarr_pass _prowlarr_pass
    if [[ "${2:-}" == "--show-secrets" ]]; then
        show_secrets=true
    fi

    mask_val() {
        local val="$1"
        if [[ "$show_secrets" == "true" ]]; then
            echo "$val"
        elif [[ ${#val} -gt 8 ]]; then
            echo "${val:0:4}...<hidden>...${val: -4}"
        else
            echo "***<hidden>***"
        fi
    }

    echo -e "\n${CYAN}━━━━ API Keys ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
    if [[ "$show_secrets" == "true" ]]; then
        echo -e "  ${YELLOW}WARNING: Sensitive credentials below. Do not share this output.${NC}\n"
    else
        echo -e "  ${YELLOW}Secrets masked. Use './manage.sh keys --show-secrets' to reveal.${NC}\n"
    fi

    echo -e "  ${BOLD}TorBox${NC}    $(mask_val "$(env_val TORBOX_API_KEY)")"
    echo -e "  ${BOLD}Radarr${NC}    $(mask_val "$(env_val RADARR_API_KEY)")"
    echo -e "  ${BOLD}Sonarr${NC}    $(mask_val "$(env_val SONARR_API_KEY)")"
    echo -e "  ${BOLD}Prowlarr${NC}  $(mask_val "$(env_val PROWLARR_API_KEY)")"
    echo -e "  ${BOLD}Bazarr${NC}    $(mask_val "$(env_val BAZARR_API_KEY)")"
    if [[ "$(env_val AIOSTREAMS_ENABLED || true)" == "true" ]]; then
        echo -e "  ${BOLD}AIOStreams${NC} user: $(env_val AIOSTREAMS_AUTH_USER)  pass: $(mask_val "$(env_val AIOSTREAMS_AUTH_PASS)")"
        if [[ -n "$(env_val AIOSTREAMS_NEWZNAB_API_KEY)" ]]; then
            echo -e "  ${BOLD}Newznab${NC}   $(mask_val "$(env_val AIOSTREAMS_NEWZNAB_API_KEY)")"
        fi
    fi

    _radarr_pass="$(env_val RADARR_ADMIN_PASS)"
    _sonarr_pass="$(env_val SONARR_ADMIN_PASS)"
    _prowlarr_pass="$(env_val PROWLARR_ADMIN_PASS)"
    if [[ -n "$_radarr_pass" ]]; then
        echo ""
        echo -e "  ${BOLD}Admin Credentials:${NC}"
        echo -e "  ${BOLD}Radarr${NC}    user: $(env_val RADARR_ADMIN_USER)  pass: $(mask_val "${_radarr_pass}")"
        echo -e "  ${BOLD}Sonarr${NC}    user: $(env_val SONARR_ADMIN_USER)  pass: $(mask_val "${_sonarr_pass}")"
        echo -e "  ${BOLD}Prowlarr${NC}  user: $(env_val PROWLARR_ADMIN_USER)  pass: $(mask_val "${_prowlarr_pass}")"
    fi
    if [[ -n "$(env_val SILO_ADMIN_PASS)" ]]; then
        echo ""
        echo -e "  ${BOLD}Silo${NC}       user: $(env_val SILO_ADMIN_USER)  email: $(env_val SILO_ADMIN_EMAIL)  pass: $(mask_val "$(env_val SILO_ADMIN_PASS)")"
    fi
    echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
}

sync_arr_auth() {
    local name="$1" port="$2" api_key_var="$3" user_var="$4" pass_var="$5" api_ver="${6:-v3}"
    local api_key user pass url auth_config auth_id updated

    if ! command -v jq &>/dev/null; then
        echo -e "${RED}jq is required. Install jq and retry.${NC}" >&2
        return 1
    fi

    api_key="$(env_val "$api_key_var")"
    user="$(env_val "$user_var")"
    pass="$(env_val "$pass_var")"
    url="http://localhost:${port}"

    if [[ -z "$api_key" || -z "$user" || -z "$pass" ]]; then
        echo -e "${YELLOW}Skipping ${name}: missing API key or admin credentials in .env${NC}"
        return 1
    fi

    auth_config="$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: $api_key" \
        "${url}/api/${api_ver}/config/host" 2>/dev/null)" || true
    if [[ -z "$auth_config" ]]; then
        echo -e "${YELLOW}Skipping ${name}: service not reachable on port ${port}${NC}"
        return 1
    fi

    auth_id="$(echo "$auth_config" | jq -r '.id' 2>/dev/null)" || true
    if [[ -z "$auth_id" || "$auth_id" == "null" ]]; then
        echo -e "${YELLOW}Skipping ${name}: could not read auth config${NC}"
        return 1
    fi

    updated="$(echo "$auth_config" | jq \
        --arg user "$user" \
        --arg pass "$pass" \
        '.authenticationMethod = "Forms" | .authenticationRequired = "Enabled" | .username = $user | .password = $pass | .passwordConfirmation = $pass' 2>/dev/null)" || true
    if [[ -z "$updated" ]]; then
        echo -e "${YELLOW}Skipping ${name}: could not build auth update${NC}"
        return 1
    fi

    if echo "$updated" | curl -sf --connect-timeout 5 --max-time 15 -X PUT \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: $api_key" \
        "${url}/api/${api_ver}/config/host/${auth_id}" \
        -d @- -o /dev/null 2>/dev/null; then
        echo -e "${GREEN}✓${NC} ${name} login synced (user: ${user})"
        return 0
    fi

    if echo "$updated" | curl -sf --connect-timeout 5 --max-time 15 -X PUT \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: $api_key" \
        "${url}/api/${api_ver}/config/host" \
        -d @- -o /dev/null 2>/dev/null; then
        echo -e "${GREEN}✓${NC} ${name} login synced (user: ${user})"
        return 0
    fi

    echo -e "${YELLOW}Failed to sync ${name} login${NC}"
    return 1
}

reset_auth_cmd() {
    echo -e "${CYAN}Syncing admin logins from .env to Radarr, Sonarr, and Prowlarr...${NC}"
    echo ""
    sync_arr_auth "Radarr" 7878 RADARR_API_KEY RADARR_ADMIN_USER RADARR_ADMIN_PASS v3 || true
    sync_arr_auth "Sonarr" 8989 SONARR_API_KEY SONARR_ADMIN_USER SONARR_ADMIN_PASS v3 || true
    sync_arr_auth "Prowlarr" 9696 PROWLARR_API_KEY PROWLARR_ADMIN_USER PROWLARR_ADMIN_PASS v1 || true
    echo ""
    echo -e "Use ${BOLD}./manage.sh keys --show-secrets${NC} to view credentials."
}

discovery_cmd() {
    local cmd="$1"
    local discovery_script="${SCRIPT_DIR}/silo-discovery.sh"
    if [[ ! -x "$discovery_script" ]]; then
        echo -e "${YELLOW}Silo discovery is not installed. Run the repository's setup-fixed.sh --add-silo-discovery ${SCRIPT_DIR}${NC}"
        return 1
    fi
    case "$cmd" in
        once) exec bash "$discovery_script" "${2:-once}" ;;
        status) exec bash "$discovery_script" status ;;
        logs)
            if command -v journalctl &>/dev/null && [[ -f /etc/systemd/system/torbox-silo-discovery.service ]]; then
                exec journalctl -u torbox-silo-discovery.service -n 100 --no-pager
            fi
            echo "No systemd discovery log is available; run ./silo-discovery.sh once directly."
            ;;
    esac
}

case "${1:-help}" in
    start)
        echo -e "${GREEN}Starting all services...${NC}"
        ensure_mount_propagation
        compose_cmd up -d --build --remove-orphans
        show_urls
        ;;
    stop)
        echo -e "${YELLOW}Stopping all services...${NC}"
        compose_cmd stop
        ;;
    restart)
        echo -e "${YELLOW}Restarting all services...${NC}"
        compose_cmd stop
        ensure_mount_propagation
        compose_cmd up -d --build --remove-orphans
        show_urls
        ;;
    status)
        compose_cmd ps
        ;;
    logs)
        if [[ -n "${2:-}" ]]; then
            compose_cmd logs -f "$2"
        else
            compose_cmd logs -f
        fi
        ;;
    pull)
        echo -e "${GREEN}Pulling published images (Decypharr is built locally)...${NC}"
        pull_remote_images
        ;;
    update)
        echo -e "${GREEN}Updating all services...${NC}"
        ensure_mount_propagation
        pull_remote_images
        compose_cmd up -d --build --remove-orphans
        show_urls
        ;;
    recyclarr-sync)
        echo -e "${GREEN}Applying Trash Guides settings to Radarr and Sonarr...${NC}"
        compose_cmd exec -T recyclarr recyclarr sync "${@:2}"
        ;;
    recyclarr-import-profiles)
        recyclarr_import_profiles "${@:2}"
        ;;
    down)
        echo -e "${RED}Stopping and removing containers...${NC}"
        compose_cmd down
        ;;
    urls)
        show_urls
        ;;
    keys)
        cmd_keys "$@"
        ;;
    reset-auth)
        reset_auth_cmd
        ;;
    discovery-once)
        discovery_cmd once "${2:-once}"
        ;;
    discovery-status)
        discovery_cmd status
        ;;
    discovery-logs)
        discovery_cmd logs
        ;;
    enable)
        if command -v systemctl &>/dev/null && [[ -d /run/systemd/system ]]; then
            echo -e "${GREEN}Enabling auto-start on boot...${NC}"
            sudo systemctl enable torbox-media-server 2>/dev/null && \
                echo -e "${GREEN}Auto-start enabled. Services will start automatically on boot.${NC}" || \
                echo -e "${YELLOW}Failed to enable systemd service.${NC}"
        else
            echo -e "${YELLOW}systemd not available on this system.${NC}"
            echo "  Use './manage.sh start' to start services manually."
        fi
        ;;
    disable)
        if command -v systemctl &>/dev/null && [[ -d /run/systemd/system ]]; then
            echo -e "${YELLOW}Disabling auto-start on boot...${NC}"
            sudo systemctl disable torbox-media-server 2>/dev/null && \
                echo -e "${YELLOW}Auto-start disabled. Use './manage.sh start' to start services manually.${NC}" || \
                echo -e "${YELLOW}Systemd service not found.${NC}"
        else
            echo -e "${YELLOW}systemd not available on this system.${NC}"
        fi
        ;;
    backup)
        case ",$(env_val COMPOSE_PROFILES)," in
            *,silo,*) exec bash "${SCRIPT_DIR}/backup-silo.sh" "${SCRIPT_DIR}" ;;
        esac
        backup_dir="$(dirname "${SCRIPT_DIR}")/backups/$(date +%Y%m%d_%H%M%S)"
        mkdir -p "${backup_dir}"
        chmod 700 "${backup_dir}"
        cp -a "${ENV_FILE}" "${backup_dir}/" 2>/dev/null || true
        cp -a "${SCRIPT_DIR}"/docker-compose*.yml "${backup_dir}/" 2>/dev/null || true
        cp -ra "${SCRIPT_DIR}/configs" "${backup_dir}/" 2>/dev/null || true
        echo -e "${GREEN}Backup saved to: ${backup_dir}${NC}"
        ;;
    restore)
        case ",$(env_val COMPOSE_PROFILES)," in
            *,silo,*)
                echo "Silo includes a PostgreSQL database: use the cold restore procedure in docs/SILO.md."
                echo "Automatic legacy restore is disabled to protect its database and encryption key."
                exit 1
                ;;
        esac
        backups_dir="$(dirname "${SCRIPT_DIR}")/backups"
        if [[ ! -d "${backups_dir}" ]]; then
            echo -e "${RED}No backups found. Run 'backup' first to create one.${NC}"
            exit 1
        fi
        target=""
        if [[ -n "${2:-}" ]]; then
            target="${backups_dir}/${2}"
            # Resolve and verify the target is under backups_dir to prevent
            # path traversal (e.g. `./manage.sh restore ../../../etc`).
            target="$(realpath -m "${target}" 2>/dev/null || echo "${target}")"
            case "${target}" in
                "${backups_dir}"/*) ;;
                *)
                    echo -e "${RED}Invalid backup selection.${NC}"
                    exit 1
                    ;;
            esac
        else
            # List available backups and let user choose
            echo -e "${CYAN}Available backups:${NC}"
            i=0
            backup_dirs=()
            for d in "${backups_dir}"/*/; do
                if [[ -d "$d" ]]; then
                    i=$((i + 1))
                    backup_dirs+=("$d")
                    echo "  ${i}) $(basename "$d")"
                fi
            done
            if [[ $i -eq 0 ]]; then
                echo -e "${RED}No backups found.${NC}"
                exit 1
            fi
            read -rp "Select backup number [1-${i}]: " choice
            if [[ ! "$choice" =~ ^[0-9]+$ ]] || [[ $choice -lt 1 ]] || [[ $choice -gt $i ]]; then
                echo -e "${RED}Invalid selection.${NC}"
                exit 1
            fi
            target="${backup_dirs[$((choice - 1))]}"
        fi
        if [[ ! -d "${target}" ]]; then
            echo -e "${RED}Backup not found: ${target}${NC}"
            exit 1
        fi
        if [[ -f "${target}/.env" ]] && grep -Eq '^COMPOSE_PROFILES=.*silo' "${target}/.env"; then
            echo "Use the Silo cold restore procedure in docs/SILO.md."
            exit 1
        fi
        echo -e "${YELLOW}Restoring from: $(basename "${target}")${NC}"
        echo -e "${RED}This will overwrite current configuration. Continue?${NC}"
        read -rp "Type 'yes' to confirm: " confirm
        if [[ "${confirm}" != "yes" ]]; then
            echo "Restore cancelled."
            exit 0
        fi
        echo -e "${GREEN}Stopping containers...${NC}"
        compose_cmd down 2>/dev/null || true
        # Restore files
        [[ -f "${target}/.env" ]] && cp -a "${target}/.env" "${ENV_FILE}" && echo "  Restored .env"
        for compose_backup in "${target}"/docker-compose*.yml; do
            [[ -f "${compose_backup}" ]] || continue
            cp -a "${compose_backup}" "${SCRIPT_DIR}/"
            echo "  Restored $(basename "${compose_backup}")"
        done
        [[ -d "${target}/configs" ]] && cp -ra "${target}/configs" "${SCRIPT_DIR}/" && \
            sudo chown -R "$(env_val PUID):$(env_val PGID)" "${SCRIPT_DIR}/configs" "${SCRIPT_DIR}/data" 2>/dev/null && \
            echo "  Restored configs/"
        echo -e "${GREEN}Starting containers...${NC}"
        compose_cmd up -d --build --remove-orphans
        echo -e "${GREEN}Restore complete.${NC}"
        ;;
    health)
        echo -e "\n${CYAN}━━━━ Service Health ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
        compose_cmd ps
        echo ""
        for svc in "${SVC_ORDER[@]}"; do
            if curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "http://localhost:${SVC_PORTS[$svc]}" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} ${SVC_LABELS[$svc]} (port ${SVC_PORTS[$svc]}) — reachable"
            else
                echo -e "  ${RED}✗${NC} ${SVC_LABELS[$svc]} (port ${SVC_PORTS[$svc]}) — not reachable"
            fi
        done
        if [[ "$(env_val AIOSTREAMS_ENABLED || true)" == "true" ]]; then
            _aio_port="$(env_val AIOSTREAMS_PORT || echo 3000)"
            if curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "http://localhost:${_aio_port}" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} AIOStreams (port ${_aio_port}) — reachable"
            else
                echo -e "  ${RED}✗${NC} AIOStreams (port ${_aio_port}) — not reachable"
            fi
        fi
        if [[ "$(env_val NZBHYDRA_ENABLED || true)" == "true" ]]; then
            _nzb_port="$(env_val NZBHYDRA_PORT || echo 5076)"
            if curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "http://localhost:${_nzb_port}" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} NZBHydra2 (port ${_nzb_port}) — reachable"
            else
                echo -e "  ${RED}✗${NC} NZBHydra2 (port ${_nzb_port}) — not reachable"
            fi
        fi
        if [[ "$(env_val SUGGESTARR_ENABLED || true)" == "true" ]]; then
            _suggest_port="$(env_val SUGGESTARR_PORT || echo 5000)"
            if curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "http://localhost:${_suggest_port}" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} SuggestArr (port ${_suggest_port}) — reachable"
            else
                echo -e "  ${RED}✗${NC} SuggestArr (port ${_suggest_port}) — not reachable"
            fi
        fi
        if [[ "$(env_val LISTSEERR_ENABLED || true)" == "true" ]]; then
            _listseerr_port="$(env_val LISTSEERR_PORT || echo 3001)"
            if curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "http://localhost:${_listseerr_port}" 2>/dev/null; then
                echo -e "  ${GREEN}✓${NC} Listseerr (port ${_listseerr_port}) — reachable"
            else
                echo -e "  ${RED}✗${NC} Listseerr (port ${_listseerr_port}) — not reachable"
            fi
        fi
        echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"
        ;;
    shell)
        if [[ -z "${2:-}" ]]; then
            echo -e "${YELLOW}Usage: ./manage.sh shell <service-name>${NC}"
            echo "  Available: decypharr prowlarr byparr radarr sonarr bazarr seerr suggestarr listseerr nzbhydra aiostreams plex jellyfin silo"
            exit 1
        fi
        compose_cmd exec "$2" /bin/bash 2>/dev/null || compose_cmd exec "$2" /bin/sh
        ;;
    version|--version|-v)
        echo "TorBox Media Server Management v${VERSION}"
        ;;
    help|*)
        show_help
        ;;
esac
MANAGE_EOF

    chmod +x "${INSTALL_DIR}/manage.sh"
    sed -i "s/__VERSION__/${VERSION}/" "${INSTALL_DIR}/manage.sh"
    log_info "Management script created: ${INSTALL_DIR}/manage.sh"
}

# ============================================================================
#  Generate Systemd Service (auto-start on boot)
# ============================================================================

generate_systemd_service() {
    log_step "Setting up auto-start on boot..."

    # Skip on non-systemd systems (check for running systemd, not just the binary)
    if [[ ! -d /run/systemd/system ]] || ! command -v systemctl &>/dev/null; then
        log_warn "systemd not detected. Skipping auto-start service creation."
        log_warn "Use './manage.sh start' to start services manually after reboot."
        HAS_SYSTEMD=false
        return 0
    fi
    HAS_SYSTEMD=true

    local service_name="torbox-media-server"
    local service_file="/etc/systemd/system/${service_name}.service"

    # Resolve absolute path for systemd ExecStart (V2 only — V1 deprecated July 2023)
    local docker_bin compose_args
    docker_bin="$(command -v docker)"
    compose_args="compose"
    if ! docker compose version &>/dev/null && ! sudo docker compose version &>/dev/null; then
        log_warn "Docker Compose v2 not detected. Systemd service may not work."
    fi

    sudo tee "${service_file}" >/dev/null <<SYSTEMD_EOF
[Unit]
Description=TorBox Media Server - Mount Propagation & Services
After=local-fs.target network-online.target docker.service
Requires=docker.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ENV_FILE}

# Step 1: Set up FUSE mount propagation (required for rclone WebDAV in Decypharr)
# Guard with findmnt to prevent mount stacking on repeated restarts
ExecStartPre=/bin/bash -c "findmnt -n '\$MOUNT_DIR' >/dev/null 2>&1 || mount --bind '\$MOUNT_DIR' '\$MOUNT_DIR'"
ExecStartPre=/bin/bash -c "mount --make-shared '\$MOUNT_DIR'"
ExecStartPre=/bin/bash -c "mount --make-shared /mnt || true"

# Step 2: Start all containers (foreground so systemd tracks the process)
ExecStart=${docker_bin} ${compose_args} --env-file "${ENV_FILE}" up --build --remove-orphans

# On stop: bring containers down gracefully
ExecStop=${docker_bin} ${compose_args} --env-file "${ENV_FILE}" stop

# Clean up bind mount left by FUSE propagation
ExecStopPost=-/bin/bash -c "umount -l '\$MOUNT_DIR' || true"

Restart=on-failure
RestartSec=10

WorkingDirectory="${INSTALL_DIR}"
TimeoutStartSec=120
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
SYSTEMD_EOF

    # Reload systemd and enable the service
    sudo systemctl daemon-reload
    sudo systemctl enable "${service_name}.service" 2>/dev/null ||
        log_warn "Could not enable systemd service. Auto-start on boot may not work (non-systemd system?)."

    log_info "Systemd service '${service_name}' created and enabled."
    log_info "Services will auto-start with mount propagation on every boot."
}

# ============================================================================
#  Auto-Configure *arrs via API
#  (download clients, root folders, media management, naming, quality profiles,
#   Prowlarr apps & proxy)
# ============================================================================

configure_decypharr_usenet_download_client() {
    local name="$1" url="$2" api_key="$3" container="$4" arr_port="$5"
    [[ "${DECYPHARR_USENET_ENABLED:-false}" == "true" ]] || return 0
    if [[ "${HAS_JQ:-false}" != "true" ]]; then
        log_warn "  Decypharr Usenet client for ${name} requires jq; add it manually in Download Clients."
        return 1
    fi

    local category_field="movieCategory"
    [[ "$name" == "Sonarr" ]] && category_field="tvCategory"
    local client_name="Decypharr Usenet"
    local existing
    existing=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" \
        "${url}/api/v3/downloadclient" 2>/dev/null) || true

    local dc_json
    dc_json=$(jq -cn \
        --arg name "$client_name" --arg host "decypharr" --arg arr_host "http://${container}:${arr_port}" \
        --arg password "${api_key}" --arg category "$container" --arg category_field "$category_field" \
        --argjson priority "${DECYPHARR_USENET_PRIORITY:-0}" \
        '{name:$name,implementation:"Sabnzbd",configContract:"SabnzbdSettings",protocol:"usenet",enable:true,priority:$priority,removeCompletedDownloads:true,removeFailedDownloads:true,fields:[{name:"host",value:$host},{name:"port",value:8282},{name:"useSsl",value:false},{name:"urlBase",value:"/sabnzbd"},{name:"apiKey",value:""},{name:"username",value:$arr_host},{name:"password",value:$password},{name:$category_field,value:$category},{name:"removeCompletedDownloads",value:true},{name:"removeFailedDownloads",value:true}],tags:[]}')

    if echo "$existing" | jq -e --arg n "$client_name" '.[] | select(.name == $n)' >/dev/null 2>&1; then
        local client_id current updated
        client_id=$(echo "$existing" | jq -r --arg n "$client_name" '.[] | select(.name == $n) | .id' | head -1)
        current=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/downloadclient/${client_id}" 2>/dev/null) || true
        updated=$(echo "$current" | jq --arg password "${api_key}" --arg arr_host "http://${container}:${arr_port}" --argjson priority "${DECYPHARR_USENET_PRIORITY:-0}" '(.fields[] | select(.name == "password")).value = $password | (.fields[] | select(.name == "username")).value = $arr_host | .priority = $priority' 2>/dev/null) || true
        if [[ -n "$updated" ]] && curl -sf --connect-timeout 5 --max-time 15 -X PUT -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" "${url}/api/v3/downloadclient/${client_id}?forceSave=true" -d "$updated" -o /dev/null 2>/dev/null; then
            log_info "  Decypharr Usenet client refreshed for ${name} (priority ${DECYPHARR_USENET_PRIORITY})."
        else
            log_warn "  Failed to refresh Decypharr Usenet client for ${name}."
        fi
    elif curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
        "${url}/api/v3/downloadclient?forceSave=true" -d "$dc_json" -o /dev/null 2>/dev/null; then
        log_info "  Decypharr Usenet client added to ${name} (priority ${DECYPHARR_USENET_PRIORITY})."
    else
        log_warn "  Failed to add Decypharr Usenet client to ${name}; add SABnzbd manually if needed."
        return 1
    fi
}

configure_aiostreams_download_client() {
    local name="$1" url="$2" api_key="$3" container="$4"
    [[ "${AIOSTREAMS_ENABLED:-false}" == "true" && "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]] || return 0
    if [[ "${HAS_JQ:-false}" != "true" ]]; then
        log_warn "  AIOStreams Usenet client for ${name} requires jq; add it manually in Download Clients."
        return 1
    fi

    local category_field="movieCategory"
    [[ "$name" == "Sonarr" ]] && category_field="tvCategory"
    local client_name="AIOStreams Usenet"
    local existing
    existing=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" \
        "${url}/api/v3/downloadclient" 2>/dev/null) || true

    if echo "$existing" | jq -e --arg n "$client_name" '.[] | select(.name == $n)' >/dev/null 2>&1; then
        local client_id current updated
        client_id=$(echo "$existing" | jq -r --arg n "$client_name" '.[] | select(.name == $n) | .id' | head -1)
        current=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" \
            "${url}/api/v3/downloadclient/${client_id}" 2>/dev/null) || true
        if [[ -n "$current" ]]; then
            updated=$(echo "$current" | jq --arg key "${AIOSTREAMS_AUTH}" \
                '(.fields[] | select(.name == "apiKey")).value = $key' 2>/dev/null) || true
            if [[ -n "$updated" ]]; then
                curl -sf --connect-timeout 5 --max-time 15 -X PUT \
                    -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
                    "${url}/api/v3/downloadclient/${client_id}?forceSave=true" \
                    -d "$updated" -o /dev/null 2>/dev/null &&
                    log_info "  AIOStreams Usenet client refreshed for ${name}." ||
                    log_warn "  Failed to refresh AIOStreams Usenet client for ${name}."
            fi
        fi
        return 0
    fi

    local dc_json
    dc_json=$(jq -cn \
        --arg name "$client_name" --arg host "aiostreams" --arg key "${AIOSTREAMS_AUTH}" \
        --arg category "$container" --arg category_field "$category_field" \
        '{name:$name,implementation:"Sabnzbd",configContract:"SabnzbdSettings",protocol:"usenet",enable:true,priority:2,removeCompletedDownloads:true,removeFailedDownloads:true,fields:[{name:"host",value:$host},{name:"port",value:3000},{name:"useSsl",value:false},{name:"urlBase",value:"/api/v1/sabnzbd"},{name:"apiKey",value:$key},{name:"username",value:""},{name:"password",value:""},{name:$category_field,value:$category},{name:"removeCompletedDownloads",value:true},{name:"removeFailedDownloads",value:true}],tags:[]}')
    if curl -sf --connect-timeout 5 --max-time 15 -X POST \
        -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
        "${url}/api/v3/downloadclient?forceSave=true" -d "$dc_json" -o /dev/null 2>/dev/null; then
        log_info "  AIOStreams Usenet client added to ${name}."
    else
        log_warn "  Failed to add AIOStreams Usenet client to ${name}; add SABnzbd manually if needed."
        return 1
    fi
}

# Helper: Configure a Radarr/Sonarr service (download client, root folder, media mgmt, naming, quality)
configure_arr_service() {
    local name="$1" url="$2" api_key="$3" container="$4" port="$5" root_path="$6" naming_updates="$7"
    local internal_url="http://${container}:${port}"
    local cat_field="movieCategory" cat_imported_field="movieImportedCategory"
    local unmonitor_field="autoUnmonitorPreviouslyDownloadedMovies"
    if [[ "$name" == "Sonarr" ]]; then
        cat_field="tvCategory"
        cat_imported_field="tvImportedCategory"
        unmonitor_field="autoUnmonitorPreviouslyDownloadedEpisodes"
    fi

    log_step "Configuring ${name}..."

    # Add download client (Decypharr as qBittorrent mock)
    local existing_dc
    existing_dc=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/downloadclient" 2>/dev/null) || true
    if ! echo "$existing_dc" | grep -q '"name":"Decypharr"' 2>/dev/null && ! echo "$existing_dc" | grep -q '"name": "Decypharr"' 2>/dev/null; then
        local dc_json
        dc_json=$(
            cat <<DCJSON_EOF
{
    "name": "Decypharr",
    "implementation": "QBittorrent",
    "configContract": "QBittorrentSettings",
    "protocol": "torrent",
    "enable": true,
    "priority": 1,
    "removeCompletedDownloads": true,
    "removeFailedDownloads": true,
    "fields": [
        {"name": "host", "value": "decypharr"},
        {"name": "port", "value": 8282},
        {"name": "useSsl", "value": false},
        {"name": "username", "value": "${internal_url}"},
        {"name": "password", "value": "${api_key}"},
        {"name": "${cat_field}", "value": "${container}"},
        {"name": "${cat_imported_field}", "value": ""},
        {"name": "initialState", "value": 0},
        {"name": "sequentialOrder", "value": false},
        {"name": "firstAndLastFirst", "value": false}
    ],
    "tags": []
}
DCJSON_EOF
        )
        curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
            "${url}/api/v3/downloadclient?forceSave=true" \
            -d "$dc_json" -o /dev/null && log_info "  Download client 'Decypharr' added to ${name}." ||
            log_warn "  Failed to add download client to ${name}."
    else
        # Decypharr exists — refresh its password (API key) in case it was rotated on re-run
        local dc_id
        dc_id=$(echo "$existing_dc" | jq '.[] | select(.name == "Decypharr") | .id' 2>/dev/null) || true
        if [[ -n "${dc_id}" ]]; then
            local dc_current
            dc_current=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/downloadclient/${dc_id}" 2>/dev/null) || true
            if [[ -n "${dc_current}" ]]; then
                # Replace the password field value with the current API key
                local dc_updated
                dc_updated=$(echo "$dc_current" | jq --arg key "${api_key}" '(.fields[] | select(.name == "password")).value = $key' 2>/dev/null) || true
                if [[ -n "${dc_updated}" ]]; then
                    curl -sf --connect-timeout 5 --max-time 15 -X PUT -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
                        "${url}/api/v3/downloadclient/${dc_id}?forceSave=true" \
                        -d "$dc_updated" -o /dev/null 2>/dev/null &&
                        log_info "  Decypharr download client password refreshed for ${name}." ||
                        log_warn "  Failed to refresh ${name} download client password."
                fi
            fi
        else
            log_info "  ${name} already has Decypharr download client configured (could not refresh password)."
        fi
    fi

    configure_decypharr_usenet_download_client "$name" "$url" "$api_key" "$container" "$port" || true
    configure_aiostreams_download_client "$name" "$url" "$api_key" "$container" || true

    # Add root folder
    local existing_rf
    existing_rf=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/rootfolder" 2>/dev/null) || true
    if ! echo "$existing_rf" | grep -qF "\"${root_path}\"" 2>/dev/null; then
        curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
            "${url}/api/v3/rootfolder" \
            -d '{"path": "'"${root_path}"'"}' -o /dev/null && log_info "  Root folder '${root_path}' added to ${name}." ||
            log_warn "  Failed to add root folder to ${name}."
    else
        log_info "  ${name} already has root folder '${root_path}' configured."
    fi

    # Advanced configuration (requires jq for JSON manipulation)
    if [[ "${HAS_JQ:-false}" == "true" ]]; then
        update_arr_config "${name}" "$url" "$api_key" "config/mediamanagement" \
            ".copyUsingHardlinks = false | .importExtraFiles = true | .extraFileExtensions = \"srt,sub,idx,ass,ssa,nfo\" | .${unmonitor_field} = false | .recycleBin = \"\" | .recycleBinCleanupDays = 0 | .minimumFreeSpaceWhenImporting = 100" &&
            log_info "  Media management configured (hardlinks disabled for debrid; minimum import floor 100 MB)." ||
            log_warn "  Failed to configure media management."

        update_arr_config "${name}" "$url" "$api_key" "config/naming" "${naming_updates}" &&
            log_info "  Naming conventions configured." ||
            log_warn "  Failed to configure naming."

        configure_quality_profiles "${name}" "$url" "$api_key" &&
            log_info "  Quality profiles updated (upgrades enabled)." ||
            log_warn "  Failed to update quality profiles."
    fi
}

# Helper: GET a *arr config section, modify fields with jq, PUT it back
update_arr_config() {
    local name="$1" url="$2" api_key="$3" endpoint="$4" jq_updates="$5"
    local config config_id updated

    config=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/${endpoint}" 2>/dev/null) || true
    [[ -z "$config" ]] && {
        log_warn "  Could not retrieve ${name} ${endpoint}."
        return 1
    }

    config_id=$(echo "$config" | jq -r '.id' 2>/dev/null) || true
    [[ -z "$config_id" || "$config_id" == "null" ]] && {
        log_warn "  Could not parse ${name} ${endpoint} ID."
        return 1
    }

    updated=$(echo "$config" | jq "$jq_updates" 2>/dev/null) || true
    [[ -z "$updated" ]] && {
        log_warn "  Could not update ${name} ${endpoint}."
        return 1
    }

    curl -sf --connect-timeout 5 --max-time 15 -X PUT -H "Content-Type: application/json" -H "X-Api-Key: ${api_key}" \
        "${url}/api/v3/${endpoint}/${config_id}" -d "$updated" -o /dev/null 2>/dev/null
}

# Helper: Enable quality profile upgrades on all existing profiles
configure_quality_profiles() {
    local name="$1" url="$2" api_key="$3"

    local profiles
    profiles=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/v3/qualityprofile" 2>/dev/null) || true
    [[ -z "$profiles" || "$profiles" == "[]" ]] && return 0

    local updated_profiles
    updated_profiles=$(echo "$profiles" | jq '[.[] | .upgradeAllowed = true]' 2>/dev/null) || true
    [[ -z "$updated_profiles" || "$updated_profiles" == "[]" ]] && return 1

    local ok=0
    local profile_ids=()
    mapfile -t profile_ids < <(echo "$updated_profiles" | jq -r '.[].id' 2>/dev/null)
    for pid in "${profile_ids[@]}"; do
        local profile_data
        profile_data=$(echo "$updated_profiles" | jq --argjson id "$pid" '.[] | select(.id == $id)' 2>/dev/null) || true
        if curl -sf --connect-timeout 5 --max-time 15 -X PUT \
            -H "Content-Type: application/json" \
            -H "X-Api-Key: ${api_key}" \
            "${url}/api/v3/qualityprofile/${pid}" \
            -d "$profile_data" -o /dev/null 2>/dev/null; then
            ok=$((ok + 1))
        fi
    done
    [[ $ok -gt 0 ]] && return 0 || return 1
}

wait_for_service() {
    local name="$1" url="$2" api_key="$3" max_wait="${4:-90}" api_ver="${5:-v3}"
    local elapsed=0 interval=2
    local spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    log_step "Waiting for ${name} to be ready..."
    while [[ $elapsed -lt $max_wait ]]; do
        if curl -sf --connect-timeout 3 --max-time 10 -o /dev/null -H "X-Api-Key: ${api_key}" "${url}/api/${api_ver}/system/status" 2>/dev/null; then
            printf "\r  %-50s\n" ""
            log_info "${name} is ready. (${elapsed}s)"
            return 0
        fi
        local i=0
        for ((i = 0; i < interval; i++)); do
            printf "\r  %s Waiting for %s... %ds/%ds" "${spin_chars:(elapsed + i)%${#spin_chars}:1}" "$name" "$((elapsed + i))" "$max_wait"
            sleep 1
        done
        elapsed=$((elapsed + interval))
    done
    printf "\r  %-50s\n" ""
    log_warn "${name} did not become ready within ${max_wait}s. Skipping auto-config."
    return 1
}

configure_aiostreams() {
    [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]] || return 0
    log_step "Checking AIOStreams..."
    local elapsed=0 max_wait=120
    while [[ $elapsed -lt $max_wait ]]; do
        if curl -sf --connect-timeout 3 --max-time 10 "http://localhost:${AIOSTREAMS_PORT:-3000}" -o /dev/null 2>/dev/null; then
            log_info "  AIOStreams is reachable on port ${AIOSTREAMS_PORT:-3000}."
            if [[ -n "${AIOSTREAMS_NEWZNAB_URL:-}" ]]; then
                log_info "  Newznab details saved for dashboard setup: ${AIOSTREAMS_NEWZNAB_URL}"
            fi
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    log_warn "  AIOStreams did not become reachable within ${max_wait}s. Its dashboard remains available at ${AIOSTREAMS_BASE_URL:-http://localhost:3000}."
    return 1
}

configure_arrs() {
    log_section "Auto-Configuring Services via API"

    # jq is needed for JSON manipulation in advanced config
    HAS_JQ=false
    if command -v jq &>/dev/null; then
        HAS_JQ=true
    else
        log_warn "jq not found. Advanced config (naming, media management, quality profiles) will be skipped."
    fi

    configure_aiostreams || true

    local radarr_url="http://localhost:${SVC_PORTS[radarr]}"
    local sonarr_url="http://localhost:${SVC_PORTS[sonarr]}"
    local prowlarr_url="http://localhost:${SVC_PORTS[prowlarr]}"

    # Wait for all three services (Prowlarr uses API v1, Radarr/Sonarr use v3)
    local radarr_ready=false sonarr_ready=false prowlarr_ready=false
    if wait_for_service "Radarr" "$radarr_url" "$RADARR_API_KEY" 90 "v3"; then
        radarr_ready=true
        sleep 3 # Allow SQLite database to fully initialize after HTTP readiness
    fi
    if wait_for_service "Sonarr" "$sonarr_url" "$SONARR_API_KEY" 90 "v3"; then
        sonarr_ready=true
        sleep 3
    fi
    if wait_for_service "Prowlarr" "$prowlarr_url" "$PROWLARR_API_KEY" 90 "v1"; then
        prowlarr_ready=true
        sleep 3
    fi

    # --- Radarr ---
    if [[ "$radarr_ready" == "true" ]]; then
        local radarr_naming='.renameMovies = true | .replaceIllegalCharacters = true | .colonReplacementFormat = "dash" | .standardMovieFormat = "{Movie CleanTitle} ({Release Year}) [{Quality Full}]" | .movieFolderFormat = "{Movie CleanTitle} ({Release Year}) [imdbid-{ImdbId}]"'
        configure_arr_service "Radarr" "$radarr_url" "$RADARR_API_KEY" "radarr" 7878 "/data/media/movies" "$radarr_naming"
    fi

    # --- Sonarr ---
    if [[ "$sonarr_ready" == "true" ]]; then
        local sonarr_naming='.renameEpisodes = true | .replaceIllegalCharacters = true | .colonReplacementFormat = 4 | .standardEpisodeFormat = "{Series TitleYear} - S{season:00}E{episode:00} - {Episode CleanTitle} [{Quality Full}]" | .dailyEpisodeFormat = "{Series TitleYear} - {Air-Date} - {Episode CleanTitle} [{Quality Full}]" | .animeEpisodeFormat = "{Series TitleYear} - S{season:00}E{episode:00} - {Episode CleanTitle} [{Quality Full}]" | .seasonFolderFormat = "Season {season:00}" | .seriesFolderFormat = "{Series TitleYear}"'
        configure_arr_service "Sonarr" "$sonarr_url" "$SONARR_API_KEY" "sonarr" 8989 "/data/media/tv" "$sonarr_naming"
    fi

    # --- Prowlarr: Add Radarr & Sonarr as apps, add Byparr as FlareSolverr proxy ---
    if [[ "$prowlarr_ready" == "true" ]]; then
        log_step "Configuring Prowlarr..."

        # Add Byparr as FlareSolverr-compatible indexer proxy
        local existing_proxies
        existing_proxies=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${PROWLARR_API_KEY}" "${prowlarr_url}/api/v1/indexerProxy" 2>/dev/null) || true
        if ! echo "$existing_proxies" | grep -q '"name":"Byparr"' 2>/dev/null && ! echo "$existing_proxies" | grep -q '"name": "Byparr"' 2>/dev/null; then
            curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${PROWLARR_API_KEY}" \
                "${prowlarr_url}/api/v1/indexerProxy?forceSave=true" \
                -d '{
                    "name": "Byparr",
                    "implementation": "FlareSolverr",
                    "configContract": "FlareSolverrSettings",
                    "fields": [
                        {"name": "host", "value": "http://byparr:8191"},
                        {"name": "requestTimeout", "value": 60}
                    ],
                    "tags": []
                }' -o /dev/null && log_info "  Byparr proxy added to Prowlarr." ||
                log_warn "  Failed to add Byparr proxy to Prowlarr."
        else
            log_info "  Prowlarr already has Byparr proxy configured."
        fi

        local existing_apps
        existing_apps=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${PROWLARR_API_KEY}" "${prowlarr_url}/api/v1/applications" 2>/dev/null) || true

        # Add Radarr as an application (check independently)
        if ! echo "$existing_apps" | grep -q '"name":"Radarr"' 2>/dev/null && ! echo "$existing_apps" | grep -q '"name": "Radarr"' 2>/dev/null; then
            curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${PROWLARR_API_KEY}" \
                "${prowlarr_url}/api/v1/applications?forceSave=true" \
                -d '{
                    "name": "Radarr",
                    "implementation": "Radarr",
                    "configContract": "RadarrSettings",
                    "syncLevel": "fullSync",
                    "fields": [
                        {"name": "prowlarrUrl", "value": "http://prowlarr:9696"},
                        {"name": "baseUrl", "value": "http://radarr:7878"},
                        {"name": "apiKey", "value": "'"${RADARR_API_KEY}"'"},
                        {"name": "syncCategories", "value": [2000, 2010, 2020, 2030, 2040, 2045, 2050, 2060, 2070, 2080]}
                    ],
                    "tags": []
                }' -o /dev/null && log_info "  Radarr app added to Prowlarr." ||
                log_warn "  Failed to add Radarr app to Prowlarr."
        else
            log_info "  Prowlarr already has Radarr app configured."
        fi

        # Add Sonarr as an application (check independently)
        if ! echo "$existing_apps" | grep -q '"name":"Sonarr"' 2>/dev/null && ! echo "$existing_apps" | grep -q '"name": "Sonarr"' 2>/dev/null; then
            curl -sf --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" -H "X-Api-Key: ${PROWLARR_API_KEY}" \
                "${prowlarr_url}/api/v1/applications?forceSave=true" \
                -d '{
                    "name": "Sonarr",
                    "implementation": "Sonarr",
                    "configContract": "SonarrSettings",
                    "syncLevel": "fullSync",
                    "fields": [
                        {"name": "prowlarrUrl", "value": "http://prowlarr:9696"},
                        {"name": "baseUrl", "value": "http://sonarr:8989"},
                        {"name": "apiKey", "value": "'"${SONARR_API_KEY}"'"},
                        {"name": "syncCategories", "value": [5000, 5010, 5020, 5030, 5040, 5045, 5050, 5060, 5070, 5080]}
                    ],
                    "tags": []
                }' -o /dev/null && log_info "  Sonarr app added to Prowlarr." ||
                log_warn "  Failed to add Sonarr app to Prowlarr."
        else
            log_info "  Prowlarr already has Sonarr app configured."
        fi
    fi

    echo ""
    log_info "Core auto-configuration complete."

    # --- Additional auto-config (each logs its own success/failure) ---
    echo ""
    local _failed=0

    if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
        configure_silo || _failed=$((_failed + 1))
    fi

    configure_bazarr "http://localhost:${SVC_PORTS[bazarr]}" || _failed=$((_failed + 1))

    configure_seerr || _failed=$((_failed + 1))

    # Wait for Plex to be claimed before configuring its import notifications.
    # Re-test and refresh existing connections too, including stale tokens.
    if configure_plex_libraries; then
        if [[ "$MEDIA_SERVER" == plex ]]; then
            if [[ "$radarr_ready" == true ]]; then
                plex_sync_notification Radarr "$radarr_url" "$RADARR_API_KEY" "$CONFIG_DIR" || _failed=$((_failed + 1))
            fi
            if [[ "$sonarr_ready" == true ]]; then
                plex_sync_notification Sonarr "$sonarr_url" "$SONARR_API_KEY" "$CONFIG_DIR" || _failed=$((_failed + 1))
            fi
        fi
    else
        _failed=$((_failed + 1))
    fi

    if [[ "$prowlarr_ready" == "true" ]]; then
        add_default_indexer || _failed=$((_failed + 1))
    fi

    if [[ "$radarr_ready" == "true" ]]; then
        configure_arr_auth "Radarr" "$radarr_url" "$RADARR_API_KEY" || _failed=$((_failed + 1))
    fi
    if [[ "$sonarr_ready" == "true" ]]; then
        configure_arr_auth "Sonarr" "$sonarr_url" "$SONARR_API_KEY" || _failed=$((_failed + 1))
    fi
    if [[ "$prowlarr_ready" == "true" ]]; then
        configure_arr_auth "Prowlarr" "$prowlarr_url" "$PROWLARR_API_KEY" "v1" || _failed=$((_failed + 1))
    fi

    echo ""
    if [[ $_failed -eq 0 ]]; then
        log_info "All auto-configuration steps completed successfully."
    else
        log_warn "${_failed} auto-config step(s) had warnings. Check the output above for details."
        log_warn "You can fix these manually via the web UI, or re-run ./setup.sh to retry."
    fi
}

# ============================================================================
#  Auto-Configure Seerr via API
# ============================================================================

configure_seerr() {
    if [[ "${MEDIA_SERVER}" == "silo" ]]; then
        log_info "Silo selected; configure requests in Silo instead of Seerr's media-server wizard."
        return 0
    fi
    log_step "Auto-configuring Seerr..."
    local attempt
    for ((attempt = 0; attempt < 20; attempt++)); do
        if curl -sf --connect-timeout 3 --max-time 5 \
            "http://localhost:${SVC_PORTS[seerr]}/api/v1/status" -o /dev/null 2>/dev/null; then
            break
        fi
        sleep 3
    done
    if ! seerr_connect "http://localhost:${SVC_PORTS[seerr]}" "$CONFIG_DIR"; then
        log_warn "Seerr setup could not complete. Finish its wizard, then run diagnose-connections.sh --repair."
        return 1
    fi
    local failed=0
    seerr_sync_arr radarr "$RADARR_API_KEY" true || failed=1
    seerr_sync_arr sonarr "$SONARR_API_KEY" true || failed=1
    # The wizard owns Plex/Jellyfin selection, tokens and library choices.
    # Do not overwrite those choices while refreshing *arr credentials.
    return "$failed"
}

# ============================================================================
#  Auto-Configure Plex Libraries via API
# ============================================================================

configure_plex_libraries() {
    if [[ "${MEDIA_SERVER}" != "plex" ]]; then
        return 0
    fi

    log_step "Auto-configuring Plex libraries..."

    local plex_url="http://localhost:32400"
    local max_wait=90 elapsed=0 interval=3
    local spin_chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'

    # Wait for Plex to be claimed and ready
    while [[ $elapsed -lt $max_wait ]]; do
        local plex_identity
        plex_identity=$(curl -sf --connect-timeout 3 --max-time 10 "${plex_url}/identity" 2>/dev/null) || true
        if [[ -n "$plex_identity" ]]; then
            # Check if Plex has been claimed (has a token)
            local plex_prefs="${CONFIG_DIR}/plex/Library/Application Support/Plex Media Server/Preferences.xml"
            if [[ -f "$plex_prefs" ]]; then
                local _plex_token_tmp
                _plex_token_tmp=$(sed -n 's/.*PlexOnlineToken="\([^"][^"]*\)".*/\1/p' "$plex_prefs" 2>/dev/null) || true
                if [[ -n "$_plex_token_tmp" ]]; then
                    printf "\r  %-50s\n" ""
                    break
                fi
            fi
        fi
        printf "\r  %s Waiting for Plex to be claimed... %ds/%ds" "${spin_chars:elapsed/interval%${#spin_chars}:1}" "$elapsed" "$max_wait"
        sleep "$interval"
        elapsed=$((elapsed + interval))
    done
    printf "\r  %-50s\n" ""

    if [[ $elapsed -ge $max_wait ]]; then
        log_warn "Plex was not claimed within ${max_wait}s. Skipping library auto-config."
        log_warn "  Complete the Plex setup wizard, then add libraries manually."
        return 1
    fi

    # Extract Plex token
    local plex_token=""
    local plex_prefs="${CONFIG_DIR}/plex/Library/Application Support/Plex Media Server/Preferences.xml"
    plex_token=$(sed -n 's/.*PlexOnlineToken="\([^"][^"]*\)".*/\1/p' "$plex_prefs" 2>/dev/null) || true

    if [[ -z "$plex_token" ]]; then
        log_warn "  Could not extract Plex token. Skipping library auto-config."
        return 1
    fi

    # Pass Plex token via header directly (avoid writing to /tmp)
    local plex_auth_header="X-Plex-Token: ${plex_token}"

    # Check if libraries already exist
    local existing_libs
    existing_libs=$(curl -sf --connect-timeout 5 --max-time 15 -H "${plex_auth_header}" "${plex_url}/library/sections" 2>/dev/null) || true

    if echo "$existing_libs" | grep -q 'title="Movies"' 2>/dev/null; then
        log_info "  Plex 'Movies' library already exists."
    else
        # Add Movies library
        curl -sf --connect-timeout 5 --max-time 15 -X POST -H "${plex_auth_header}" \
            "${plex_url}/library/sections?name=Movies&type=movie&agent=tv.plex.agents.movie&scanner=Plex%20Movie&language=en&location=%2Fdata%2Fmedia%2Fmovies" \
            -o /dev/null 2>/dev/null && log_info "  Plex 'Movies' library added." ||
            log_warn "  Failed to add Movies library. You can add it manually in Plex."
    fi

    if echo "$existing_libs" | grep -q 'title="TV Shows"' 2>/dev/null; then
        log_info "  Plex 'TV Shows' library already exists."
    else
        # Add TV Shows library
        curl -sf --connect-timeout 5 --max-time 15 -X POST -H "${plex_auth_header}" \
            "${plex_url}/library/sections?name=TV%20Shows&type=show&agent=tv.plex.agents.series&scanner=Plex%20Series&language=en&location=%2Fdata%2Fmedia%2Ftv" \
            -o /dev/null 2>/dev/null && log_info "  Plex 'TV Shows' library added." ||
            log_warn "  Failed to add TV Shows library. You can add it manually in Plex."
    fi

    # Remove expired claim token from .env (token expires in 4 min and is single-use)
    if [[ -f "${ENV_FILE}" ]]; then
        # Use a temp file and explicitly restore 600 perms — the grep+mv pattern
        # would otherwise inherit the default umask (typically 644), leaking
        # every secret in .env (TORBOX_API_KEY, *_ADMIN_PASS, DECYPHARR_PASS).
        grep -v '^PLEX_CLAIM=' "${ENV_FILE}" >"${ENV_FILE}.tmp" 2>/dev/null
        if [[ -s "${ENV_FILE}.tmp" ]]; then
            mv "${ENV_FILE}.tmp" "${ENV_FILE}"
            chmod 600 "${ENV_FILE}"
            log_info "  Plex claim token removed from .env (expired after first use)."
        else
            rm -f "${ENV_FILE}.tmp"
        fi
    fi
}

# ============================================================================
#  Pre-add Default Public Indexer to Prowlarr
# ============================================================================

add_default_indexer() {
    log_step "Adding default indexer to Prowlarr..."

    local prowlarr_url="http://localhost:${SVC_PORTS[prowlarr]}"

    # Check if any indexers already exist
    local existing_indexers
    existing_indexers=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${PROWLARR_API_KEY}" "${prowlarr_url}/api/v1/indexer" 2>/dev/null) || true
    if [[ -n "$existing_indexers" && "$existing_indexers" != "[]" ]]; then
        log_info "  Prowlarr already has indexers configured."
        return 0
    fi

    # Add default public indexer (configurable URL, validated to prevent JSON injection)
    local indexer_url="${TORBOX_INDEXER_URL:-https://1337x.to}"
    if [[ ! "$indexer_url" =~ ^https?://[a-zA-Z0-9._:/-]+$ ]]; then
        log_warn "TORBOX_INDEXER_URL has invalid format (must start with http(s):// and contain only safe chars). Using default."
        indexer_url="https://1337x.to"
    fi
    local _http_code
    _http_code=$(curl -sf --connect-timeout 5 --max-time 15 -X POST \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: ${PROWLARR_API_KEY}" \
        "${prowlarr_url}/api/v1/indexer" \
        -d '{
            "name": "1337x",
            "implementation": "1337x",
            "configContract": "1337xSettings",
            "protocol": "torrent",
            "priority": 25,
            "enableRss": true,
            "enableSearch": true,
            "supportsRss": true,
            "supportsSearch": true,
            "fields": [
                {"name": "torrentBaseUrl", "value": "'"${indexer_url}"'"}
            ],
            "tags": []
        }' \
        -w '%{http_code}' -o /dev/null 2>/dev/null)

    if [[ "$_http_code" == "201" ]]; then
        log_info "  Default indexer '1337x' added to Prowlarr (${indexer_url})."
    else
        log_warn "  Failed to add default indexer (HTTP ${_http_code:-?}). You can add it manually in Prowlarr."
    fi
}

# ============================================================================
#  Auto-Configure Authentication for *arr Services
# ============================================================================

configure_arr_auth() {
    local name="$1" url="$2" api_key="$3" api_ver="${4:-v3}"

    log_step "Configuring ${name} authentication..."

    # Check current auth config
    local auth_config
    auth_config=$(curl -sf --connect-timeout 5 --max-time 15 -H "X-Api-Key: ${api_key}" "${url}/api/${api_ver}/config/host" 2>/dev/null) || true
    [[ -z "$auth_config" ]] && {
        log_warn "  Could not retrieve ${name} auth config."
        return 1
    }

    # Apply credentials from .env regardless of current auth state.
    # The *arr may have AuthenticationRequired=DisabledForLocalAddresses on first boot;
    # even if Forms is already set, the stored username/password may not match .env
    # (e.g. previous setup.sh run that skipped the PUT, or a manual config change).
    # Always push to ensure .env and the service stay in sync.

    # Reuse credentials already generated in gather_config() / read back from .env.
    # Generating NEW credentials here would desynchronize the .env file (which already
    # has the previously-generated pair) from what the *arr service actually accepts.
    local admin_user admin_pass
    case "$name" in
        Radarr)
            admin_user="${RADARR_ADMIN_USER:-admin}"
            admin_pass="${RADARR_ADMIN_PASS:-}"
            ;;
        Sonarr)
            admin_user="${SONARR_ADMIN_USER:-admin}"
            admin_pass="${SONARR_ADMIN_PASS:-}"
            ;;
        Prowlarr)
            admin_user="${PROWLARR_ADMIN_USER:-admin}"
            admin_pass="${PROWLARR_ADMIN_PASS:-}"
            ;;
    esac

    # Fallback: generate fresh credentials if (for any reason) none are set yet.
    if [[ -z "$admin_pass" ]]; then
        admin_pass="$(openssl rand -base64 16 2>/dev/null | tr -d '/+=' | head -c 16)"
        if [[ -z "$admin_pass" ]]; then
            admin_pass="$(head -c 16 /dev/urandom | base64 | tr -d '/+=' | head -c 16)"
        fi
        log_warn "  No pre-generated admin password found for ${name}; generated one on the fly."
        case "$name" in
            Radarr)
                RADARR_ADMIN_USER="$admin_user"
                RADARR_ADMIN_PASS="$admin_pass"
                ;;
            Sonarr)
                SONARR_ADMIN_USER="$admin_user"
                SONARR_ADMIN_PASS="$admin_pass"
                ;;
            Prowlarr)
                PROWLARR_ADMIN_USER="$admin_user"
                PROWLARR_ADMIN_PASS="$admin_pass"
                ;;
        esac
    fi

    # Set auth to Forms with Enabled (always require login)
    local auth_id
    auth_id=$(echo "$auth_config" | jq -r '.id' 2>/dev/null) || true
    [[ -z "$auth_id" || "$auth_id" == "null" ]] && {
        log_warn "  Could not parse ${name} auth config ID."
        return 1
    }

    local updated_auth
    updated_auth=$(echo "$auth_config" | jq \
        --arg user "$admin_user" \
        --arg pass "$admin_pass" \
        '.authenticationMethod = "Forms" | .authenticationRequired = "Enabled" | .username = $user | .password = $pass | .passwordConfirmation = $pass' 2>/dev/null) || true
    [[ -z "$updated_auth" ]] && {
        log_warn "  Could not update ${name} auth config."
        return 1
    }

    if echo "$updated_auth" | curl -sf --connect-timeout 5 --max-time 15 -X PUT \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: ${api_key}" \
        "${url}/api/${api_ver}/config/host/${auth_id}" \
        -d @- -o /dev/null 2>/dev/null; then
        log_info "  ${name} auth set to Forms (Enabled) with auto-generated credentials."
        local env_key_prefix
        case "$name" in
            Radarr) env_key_prefix="RADARR_ADMIN" ;;
            Sonarr) env_key_prefix="SONARR_ADMIN" ;;
            Prowlarr) env_key_prefix="PROWLARR_ADMIN" ;;
        esac

        # Remove old entries and append new ones
        grep -v "^${env_key_prefix}_USER=\|^${env_key_prefix}_PASS=" "${ENV_FILE}" >"${ENV_FILE}.tmp" 2>/dev/null || true
        echo "${env_key_prefix}_USER=\"${admin_user}\"" >>"${ENV_FILE}.tmp"
        echo "${env_key_prefix}_PASS=\"${admin_pass}\"" >>"${ENV_FILE}.tmp"
        mv "${ENV_FILE}.tmp" "${ENV_FILE}"
        chmod 600 "${ENV_FILE}"
    else
        log_warn "  Failed to configure ${name} auth."
    fi
}

# ============================================================================
#  Post-Install Configuration Guide
# ============================================================================

print_post_install() {
    log_section "Setup Complete!"

    echo -e "${GREEN}All files have been generated at:${NC} ${INSTALL_DIR}"
    echo ""

    echo -e "${BOLD}━━━━ Service URLs ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    print_service_urls

    echo ""
    echo -e "${BOLD}━━━━ Pre-Seeded API Keys ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo -e "  ${BOLD}Radarr${NC}    $(mask_key "${RADARR_API_KEY}")"
    echo -e "  ${BOLD}Sonarr${NC}    $(mask_key "${SONARR_API_KEY}")"
    echo -e "  ${BOLD}Prowlarr${NC}  $(mask_key "${PROWLARR_API_KEY}")"
    echo -e "  ${BOLD}Bazarr${NC}    $(mask_key "${BAZARR_API_KEY}")"
    echo -e "  ${YELLOW}View full keys with:${NC} cd ${INSTALL_DIR} && ./manage.sh keys"
    echo ""

    if [[ "$SERVICES_STARTED" == "true" && -n "${RADARR_ADMIN_PASS:-}" ]]; then
        echo -e "${BOLD}━━━━ Auto-Generated Admin Credentials ━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo ""
        echo -e "  ${YELLOW}Save these credentials — you will need them to log in.${NC}"
        echo ""
        echo -e "  ${BOLD}Radarr${NC}    Username: ${RADARR_ADMIN_USER}  Password: ${RADARR_ADMIN_PASS}"
        echo -e "  ${BOLD}Sonarr${NC}    Username: ${SONARR_ADMIN_USER}  Password: ${SONARR_ADMIN_PASS}"
        echo -e "  ${BOLD}Prowlarr${NC}  Username: ${PROWLARR_ADMIN_USER}  Password: ${PROWLARR_ADMIN_PASS}"
        echo ""
    fi

    if [[ "$SERVICES_STARTED" == "true" ]]; then
        echo -e "${BOLD}━━━━ Auto-Configured (already done for you) ━━━━━━━━━━━━━━━${NC}"
        echo ""
        echo -e "  ${GREEN}✓${NC} Decypharr config (TorBox API key, WebDAV, rclone mount)"
        echo -e "  ${GREEN}✓${NC} Radarr/Sonarr/Prowlarr API keys pre-seeded in config.xml"
        echo -e "  ${GREEN}✓${NC} Radarr download client (Decypharr as qBittorrent)"
        echo -e "  ${GREEN}✓${NC} Radarr root folder (/data/media/movies)"
        echo -e "  ${GREEN}✓${NC} Radarr media management (hardlinks disabled for debrid)"
        echo -e "  ${GREEN}✓${NC} Radarr naming conventions (Plex/Jellyfin compatible)"
        echo -e "  ${GREEN}✓${NC} Radarr quality profiles (upgrades enabled)"
        echo -e "  ${GREEN}✓${NC} Sonarr download client (Decypharr as qBittorrent)"
        echo -e "  ${GREEN}✓${NC} Sonarr root folder (/data/media/tv)"
        echo -e "  ${GREEN}✓${NC} Sonarr media management (hardlinks disabled for debrid)"
        echo -e "  ${GREEN}✓${NC} Sonarr naming conventions (Plex/Jellyfin compatible)"
        echo -e "  ${GREEN}✓${NC} Sonarr quality profiles (upgrades enabled)"
        echo -e "  ${GREEN}✓${NC} Prowlarr Byparr proxy (FlareSolverr-compatible)"
        echo -e "  ${GREEN}✓${NC} Prowlarr Radarr app connection"
        echo -e "  ${GREEN}✓${NC} Prowlarr Sonarr app connection"
        echo -e "  ${GREEN}✓${NC} Bazarr Sonarr/Radarr connections (subtitle providers and languages are yours to choose)"
        echo -e "  ${YELLOW}⚠${NC} Seerr Radarr & Sonarr (requires setup wizard completion)"
        if [[ "$MEDIA_SERVER" == "plex" ]]; then
            echo -e "  ${GREEN}✓${NC} Radarr Plex notification (instant library updates)"
            echo -e "  ${GREEN}✓${NC} Sonarr Plex notification (instant library updates)"
            echo -e "  ${GREEN}✓${NC} Plex libraries (Movies + TV Shows)"
            echo -e "  ${YELLOW}⚠${NC} Seerr Plex server (requires setup wizard completion)"
        elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
            echo -e "  ${YELLOW}⚠${NC} Seerr Jellyfin server (requires setup wizard completion)"
        else
            echo -e "  ${GREEN}✓${NC} Silo media server and read-only TorBox libraries"
            echo -e "  ${GREEN}✓${NC} Silo admin account and Movies/TV libraries"
            echo -e "  ${YELLOW}⚠${NC} Silo Requests plugin and Android TV account (configure in Silo admin)"
        fi
        if [[ "${SILO_ENABLED:-false}" == "true" && "$MEDIA_SERVER" != "silo" ]]; then
            echo -e "  ${GREEN}✓${NC} Silo admin account and Movies/TV libraries"
            echo -e "  ${YELLOW}⚠${NC} Silo Requests plugin and Android TV account (configure in Silo admin)"
        fi
        echo ""
    fi

    echo -e "${BOLD}━━━━ Auto-Start on Boot ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    if [[ "${HAS_SYSTEMD:-true}" == "true" ]]; then
        echo -e "  ${GREEN}✓${NC} Systemd service ${BOLD}torbox-media-server${NC} installed and enabled."
        echo "    Mount propagation and all containers start automatically on boot."
        echo "    To disable: sudo systemctl disable torbox-media-server"
        echo "    To re-enable: ./manage.sh enable"
    else
        echo -e "  ${YELLOW}⚠${NC} Systemd not available. Auto-start on boot was not configured."
        echo "    Use './manage.sh start' to start services manually after reboot."
    fi
    echo ""

    echo -e "${BOLD}━━━━ Remaining Manual Steps ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo -e "${CYAN}1. Decypharr (do first)${NC}"
    echo "   • Open http://localhost:8282"
    echo -e "   • ${GREEN}Credentials pre-seeded ✓${NC}"
    echo -e "   •   Username: ${BOLD}${DECYPHARR_USER:-torbox}${NC}"
    echo -e "   •   Password: ${BOLD}${DECYPHARR_PASS:-<see .env>}${NC}"
    echo -e "   • ${GREEN}TorBox API key pre-configured ✓${NC}"
    echo -e "   • ${GREEN}Rclone Folder set to /mnt/remote/torbox/__all__ ✓${NC}"
    echo -e "   • ${GREEN}WebDAV enabled ✓${NC}"
    echo -e "   • ${GREEN}Rclone mount enabled, path /mnt/remote ✓${NC}"
    if [[ "${DECYPHARR_USENET_ENABLED:-false}" == "true" ]]; then
        echo -e "   • ${GREEN}Native Usenet providers configured ✓${NC}"
        echo -e "   • ${GREEN}Radarr/Sonarr SABnzbd client added (priority ${DECYPHARR_USENET_PRIORITY:-0}) ✓${NC}"
        echo "   • Media disk path: ${DECYPHARR_USENET_DISK_PATH:-memory-only}"
    fi
    echo "   • After logging in, verify the above in Debrid & Rclone tabs"
    echo ""
    if [[ "${NZBHYDRA_ENABLED:-false}" == "true" ]]; then
        echo -e "${CYAN}Optional: NZBHydra2${NC}"
        echo "   • Open http://localhost:${NZBHYDRA_PORT:-5076}"
        echo "   • Complete first-run setup and add your Usenet indexers"
        echo "   • Add it to Prowlarr as a Newznab indexer using NZBHydra's API URL/key"
        echo ""
    fi
    echo -e "${CYAN}3. Prowlarr${NC}"
    echo "   • Open http://localhost:9696"
    if [[ "$SERVICES_STARTED" == "true" && -n "${PROWLARR_ADMIN_PASS:-}" ]]; then
        echo -e "   • ${GREEN}Credentials pre-seeded ✓${NC}"
        echo -e "   •   Username: ${BOLD}${PROWLARR_ADMIN_USER}${NC}"
        echo -e "   •   Password: ${BOLD}${PROWLARR_ADMIN_PASS}${NC}"
    else
        echo -e "   • ${YELLOW}Create login credentials (Settings → General → Authentication)${NC}"
    fi
    if [[ "$SERVICES_STARTED" == "true" ]]; then
        echo -e "   • ${GREEN}Byparr proxy already configured ✓${NC}"
        echo -e "   • ${GREEN}Radarr & Sonarr apps already connected ✓${NC}"
        echo -e "   • ${YELLOW}Default indexer (1337x) — add manually in Prowlarr if needed${NC}"
    else
        echo "   • Configure Byparr proxy, Radarr/Sonarr apps, and indexers manually (see README)"
    fi
    echo ""
    echo -e "${CYAN}3. Radarr${NC}"
    echo "   • Open http://localhost:7878"
    if [[ "$SERVICES_STARTED" == "true" && -n "${RADARR_ADMIN_PASS:-}" ]]; then
        echo -e "   • ${GREEN}Credentials pre-seeded ✓${NC}"
        echo -e "   •   Username: ${BOLD}${RADARR_ADMIN_USER}${NC}"
        echo -e "   •   Password: ${BOLD}${RADARR_ADMIN_PASS}${NC}"
    else
        echo -e "   • ${YELLOW}Set up authentication (Settings → General → Authentication)${NC}"
    fi
    if [[ "$SERVICES_STARTED" == "true" ]]; then
        echo -e "   • ${GREEN}Download client (Decypharr) already configured ✓${NC}"
        echo -e "   • ${GREEN}Root folder (/data/media/movies) already configured ✓${NC}"
        echo -e "   • ${GREEN}Media management optimized for debrid ✓${NC}"
        echo -e "   • ${GREEN}Naming conventions configured ✓${NC}"
        echo -e "   • ${GREEN}Quality profiles updated (upgrades enabled) ✓${NC}"
    else
        echo "   • Settings → Download Clients → Add → qBittorrent"
        echo "     - Host: decypharr"
        echo "     - Port: 8282"
        echo "     - Username: http://radarr:7878"
        echo "     - Password: (see ./manage.sh keys)"
        echo "     - Category: radarr"
        echo "   • Settings → Media Management → Root Folder: /data/media/movies"
    fi
    echo ""
    echo -e "${CYAN}4. Sonarr${NC}"
    echo "   • Open http://localhost:8989"
    if [[ "$SERVICES_STARTED" == "true" && -n "${SONARR_ADMIN_PASS:-}" ]]; then
        echo -e "   • ${GREEN}Credentials pre-seeded ✓${NC}"
        echo -e "   •   Username: ${BOLD}${SONARR_ADMIN_USER}${NC}"
        echo -e "   •   Password: ${BOLD}${SONARR_ADMIN_PASS}${NC}"
    else
        echo -e "   • ${YELLOW}Set up authentication (Settings → General → Authentication)${NC}"
    fi
    if [[ "$SERVICES_STARTED" == "true" ]]; then
        echo -e "   • ${GREEN}Download client (Decypharr) already configured ✓${NC}"
        echo -e "   • ${GREEN}Root folder (/data/media/tv) already configured ✓${NC}"
        echo -e "   • ${GREEN}Media management optimized for debrid ✓${NC}"
        echo -e "   • ${GREEN}Naming conventions configured ✓${NC}"
        echo -e "   • ${GREEN}Quality profiles updated (upgrades enabled) ✓${NC}"
    else
        echo "   • Settings → Download Clients → Add → qBittorrent"
        echo "     - Host: decypharr"
        echo "     - Port: 8282"
        echo "     - Username: http://sonarr:8989"
        echo "     - Password: (see ./manage.sh keys)"
        echo "     - Category: sonarr"
        echo "   • Settings → Media Management → Root Folder: /data/media/tv"
    fi
    echo ""

    if [[ "$MEDIA_SERVER" == "plex" ]]; then
        echo -e "${CYAN}5. Plex${NC}"
        echo "   • Open http://localhost:32400/web"
        echo "   • Complete initial setup wizard if not yet done"
        if [[ "$SERVICES_STARTED" == "true" ]]; then
            echo -e "   • ${GREEN}Libraries auto-configured (Movies + TV Shows) ✓${NC}"
            echo "   • If libraries are missing, add them manually:"
            echo "     - Movies: /data/media/movies"
            echo "     - TV Shows: /data/media/tv"
        else
            echo "   • Add libraries:"
            echo "     - Movies: /data/media/movies"
            echo "     - TV Shows: /data/media/tv"
        fi
    elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
        echo -e "${CYAN}5. Jellyfin${NC}"
        echo "   • Open http://localhost:8096"
        echo "   • Complete initial setup wizard"
        echo "   • Add libraries:"
        echo "     - Movies: /data/media/movies"
        echo "     - TV Shows: /data/media/tv"
    else
        echo -e "${CYAN}5. Silo${NC}"
        echo "   • Open http://localhost:${SILO_HTTP_PORT:-8090}"
        if [[ "$SERVICES_STARTED" == "true" && -n "${SILO_ADMIN_PASS:-}" ]]; then
            echo -e "   • ${GREEN}Admin account and Movies/TV libraries auto-configured ✓${NC}"
            echo -e "   •   Username: ${BOLD}${SILO_ADMIN_USER}${NC}"
            echo -e "   •   Password: ${BOLD}${SILO_ADMIN_PASS}${NC}"
        else
            echo "   • Create the Silo admin account and add /data/media/movies and /data/media/tv"
        fi
        echo "   • Set Admin → Playback → Hardware acceleration to Auto"
        echo "   • Install the approved Sonarr/Radarr Requests plugin for discovery"
        echo "   • Install the official Silo Android TV beta and connect it to this URL"
    fi
    if [[ "${SILO_ENABLED:-false}" == "true" && "$MEDIA_SERVER" != "silo" ]]; then
        echo ""
        echo -e "${CYAN}Silo add-on${NC}"
        echo "   • Open http://localhost:${SILO_HTTP_PORT:-8090}"
        if [[ "$SERVICES_STARTED" == "true" && -n "${SILO_ADMIN_PASS:-}" ]]; then
            echo -e "   • ${GREEN}Admin account and Movies/TV libraries auto-configured ✓${NC}"
            echo -e "   •   Username: ${BOLD}${SILO_ADMIN_USER}${NC}"
            echo -e "   •   Password: ${BOLD}${SILO_ADMIN_PASS}${NC}"
        fi
        echo "   • Enable hardware acceleration in Admin → Playback"
        echo "   • Install the approved Requests plugin for Android TV discovery"
    fi

    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        echo ""
        echo -e "${CYAN}AIOStreams / Usenet${NC}"
        echo "   • Open ${AIOSTREAMS_BASE_URL:-http://localhost:${AIOSTREAMS_PORT:-3000}}"
        echo "   • Login: ${AIOSTREAMS_AUTH_USER:-aiostreams} (password: ./manage.sh keys --show-secrets)"
        if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
            echo "   • FUSE library: ${AIOSTREAMS_MOUNT_DIR:-/mnt/aiostreams}"
            echo "   • Radarr/Sonarr SABnzbd client is auto-added when their APIs are ready"
        else
            echo "   • Direct streaming mode is enabled; configure the AIOStreams service in Stremio"
        fi
        if [[ -n "${AIOSTREAMS_NEWZNAB_URL:-}" ]]; then
            echo "   • Newznab URL was saved in .env; add it under AIOStreams → Addons → Newznab"
        else
            echo "   • Add Newznab/AltHub under AIOStreams → Addons → Newznab"
        fi
    fi

    echo ""
    if [[ "$SERVICES_STARTED" == "true" ]]; then
        echo -e "${CYAN}6. Seerr${NC}"
        echo "   • Open http://localhost:5055"
        if [[ "$MEDIA_SERVER" == "plex" ]]; then
            echo "   • Sign in with your Plex account"
            echo -e "   • ${GREEN}Setup wizard needs to be completed first${NC}"
            echo -e "   • ${GREEN}Then Radarr & Sonarr connections will be configured automatically${NC}"
        elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
            echo "   • Sign in and connect to Jellyfin"
            echo -e "   • ${GREEN}Setup wizard needs to be completed first${NC}"
            echo -e "   • ${GREEN}Then Jellyfin server will be configured automatically${NC}"
        else
            echo "   • Silo handles discovery and requests directly; Seerr setup is optional"
            echo "   • See docs/SILO.md for the approved Requests plugin and Android TV app"
        fi
    else
        echo -e "${CYAN}6. Seerr${NC}"
        echo "   • Open http://localhost:5055"
        if [[ "$MEDIA_SERVER" == "plex" ]]; then
            echo "   • Sign in with your Plex account"
            echo -e "   • Connect to Plex using: ${YELLOW}http://plex:32400${NC}"
        elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
            echo "   • Sign in and connect to Jellyfin (http://jellyfin:8096)"
        else
            echo "   • Silo is the selected media server; configure Requests in Silo"
        fi
        echo "   • Add Radarr & Sonarr servers"
        echo "     - Radarr: http://radarr:7878 + API key: $(mask_key "${RADARR_API_KEY}")"
        echo "     - Sonarr: http://sonarr:8989 + API key: $(mask_key "${SONARR_API_KEY}")"
    fi
    echo ""

    echo -e "${BOLD}━━━━ Important Notes ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    if [[ "$SERVICES_STARTED" == "true" && -n "${RADARR_ADMIN_PASS:-}" ]]; then
        echo -e "  ${GREEN}✓  Authentication is enabled on all services.${NC}"
        echo "     Auto-generated credentials were printed above. Change them in each service's"
        echo "     Settings → General → Security after first login."
        echo ""
    else
        echo -e "  ${RED}⚠  Authentication is NOT yet configured on Radarr/Sonarr/Prowlarr.${NC}"
        echo "     Set up credentials in each service's Settings → General → Authentication."
        echo ""
    fi
    echo ""
    if [[ "${HAS_SYSTEMD:-true}" == "true" ]]; then
        echo -e "  ${GREEN}✓  Auto-start on boot is enabled.${NC}"
        echo "     A systemd service (torbox-media-server) handles mount propagation"
        echo "     and starts all containers automatically when your computer boots."
        echo "     To disable: sudo systemctl disable torbox-media-server"
        echo ""
    fi

    echo -e "${BOLD}━━━━ Management ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "  cd ${INSTALL_DIR}"
    echo "  ./manage.sh start    # Start all services"
    echo "  ./manage.sh stop     # Stop all services"
    echo "  ./manage.sh status   # Check status"
    echo "  ./manage.sh logs     # View logs"
    echo "  ./manage.sh update   # Pull latest stable images & restart"
    echo "  ./manage.sh urls     # Show service URLs"
    echo ""

    echo -e "${BOLD}━━━━ Architecture Overview ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "  User → Seerr (request) → Radarr/Sonarr (search & manage)"
    echo "    ↓"
    echo "  Prowlarr (indexers + Byparr) → finds torrents"
    echo "    ↓"
    echo "  Radarr/Sonarr → sends torrent to Decypharr (mock qBittorrent)"
    echo "    ↓"
    echo "  Decypharr → TorBox API (cloud download, instant if cached)"
    echo "    ↓"
    echo "  Decypharr mounts TorBox WebDAV via rclone → symlinks files"
    echo "    ↓"
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        echo "  AIOStreams → optional NNTP/Newshosting streaming and SABnzbd API"
        if [[ "${AIOSTREAMS_FUSE_ENABLED:-false}" == "true" ]]; then
            echo "    ↓"
            echo "  Radarr/Sonarr import Usenet symlinks from ${AIOSTREAMS_MOUNT_DIR:-/mnt/aiostreams}"
        fi
        echo "    ↓"
    fi
    if [[ "$MEDIA_SERVER" == "plex" ]]; then
        echo "  Plex reads symlinked files → streams to your devices"
    elif [[ "$MEDIA_SERVER" == "silo" ]]; then
        echo "  Silo reads symlinked files → streams to your devices"
    else
        echo "  Jellyfin reads symlinked files → streams to your devices"
    fi
    echo ""
    if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
        echo -e "  ${YELLOW}No media is stored locally — playback can stream from TorBox or the optional Usenet provider.${NC}"
    else
        echo -e "  ${YELLOW}No media is stored locally — everything streams from TorBox!${NC}"
    fi
    echo ""
}

# ============================================================================
#  Start Services
# ============================================================================

# SERVICES_STARTED is declared once at the top of the file (line 16).

# Globals for re-run detection (set by check_existing_installation)
EXISTING_RADARR_API_KEY=""
EXISTING_SONARR_API_KEY=""
EXISTING_PROWLARR_API_KEY=""
EXISTING_BAZARR_API_KEY=""
EXISTING_TORBOX_API_KEY=""
EXISTING_RADARR_ADMIN_USER=""
EXISTING_RADARR_ADMIN_PASS=""
EXISTING_SONARR_ADMIN_USER=""
EXISTING_SONARR_ADMIN_PASS=""
EXISTING_PROWLARR_ADMIN_USER=""
EXISTING_PROWLARR_ADMIN_PASS=""
EXISTING_COMPOSE_PROFILES=""
EXISTING_SILO_SECRET_KEY=""
EXISTING_SILO_PUID=""
EXISTING_SILO_PGID=""
EXISTING_SILO_GPU=""
EXISTING_SILO_HTTP_PORT=""
EXISTING_SILO_JF_PORT=""
EXISTING_SILO_ABS_PORT=""
EXISTING_SILO_WORK_DIR=""
EXISTING_SILO_OMNIBUS_IMAGE=""
EXISTING_SILO_ADMIN_USER=""
EXISTING_SILO_ADMIN_EMAIL=""
EXISTING_SILO_ADMIN_PASS=""
EXISTING_SILO_DISCOVERY_ENABLED=""
EXISTING_SILO_DISCOVERY_USER=""
EXISTING_SILO_DISCOVERY_PASS=""
EXISTING_SILO_DISCOVERY_JF_URL=""
EXISTING_SILO_DISCOVERY_RADARR_URL=""
EXISTING_SILO_DISCOVERY_BATCH_SIZE=""
EXISTING_SILO_DISCOVERY_DAILY_LIMIT=""
EXISTING_SILO_DISCOVERY_LOOKBACK=""
EXISTING_SILO_DISCOVERY_QUALITY_PROFILE=""
EXISTING_SILO_DISCOVERY_ROOT_FOLDER=""
EXISTING_COMPOSE_FILE=""
EXISTING_AIOSTREAMS_ENABLED=""
EXISTING_AIOSTREAMS_PORT=""
EXISTING_AIOSTREAMS_BASE_URL=""
EXISTING_AIOSTREAMS_CACHE_BYTES=""
EXISTING_AIOSTREAMS_SECRET_KEY=""
EXISTING_AIOSTREAMS_AUTH_USER=""
EXISTING_AIOSTREAMS_AUTH_PASS=""
EXISTING_AIOSTREAMS_USENET_MODE=""
EXISTING_AIOSTREAMS_USENET_PROVIDERS="[]"
EXISTING_AIOSTREAMS_MOUNT_DIR=""
EXISTING_AIOSTREAMS_NEWZNAB_URL=""
EXISTING_AIOSTREAMS_NEWZNAB_API_KEY=""
EXISTING_DECYPHARR_USENET_ENABLED=""
EXISTING_DECYPHARR_USENET_PROVIDERS="[]"
EXISTING_DECYPHARR_USENET_DISK_PATH=""
EXISTING_DECYPHARR_USENET_PRIORITY=""
EXISTING_NZBHYDRA_ENABLED=""
EXISTING_NZBHYDRA_PORT=""
EXISTING_NZBHYDRA_IMAGE=""
EXISTING_RECYCLARR_ENABLED=""
EXISTING_RECYCLARR_IMAGE=""
EXISTING_RECYCLARR_API_KEY=""
EXISTING_CONFIG_DIR=""
EXISTING_DATA_DIR=""

check_existing_installation() {
    if [[ -f "${SETUP_COMPLETE_FILE}" ]]; then
        log_section "Existing Installation Detected"
        log_warn "A previous installation was found at: ${INSTALL_DIR}"
        echo ""
        echo "  Re-running will regenerate Docker Compose, configs, and systemd service."
        echo "  Your existing API keys will be PRESERVED to avoid breaking integrations."
        echo ""
        local rerun=""
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            rerun="y"
        else
            read -rp "Continue with re-configuration? [y/N]: " rerun
        fi
        if [[ "${rerun,,}" != "y" ]]; then
            log_info "Setup cancelled. Your existing installation is unchanged."
            exit 0
        fi

        # Back up existing generated files before overwriting
        local backup_ts
        backup_ts="$(date +%Y%m%d_%H%M%S)"
        for bf in "${ENV_FILE}" "${COMPOSE_FILE}" "${CONFIG_DIR}/decypharr/config.json"; do
            if [[ -f "$bf" ]]; then
                cp "$bf" "${bf}.bak.${backup_ts}"
            fi
        done
        log_info "Backed up existing config files (.bak.${backup_ts})."

        # Safely extract existing values using env_val() (not source)
        EXISTING_RADARR_API_KEY="$(env_val RADARR_API_KEY)" || true
        EXISTING_SONARR_API_KEY="$(env_val SONARR_API_KEY)" || true
        EXISTING_PROWLARR_API_KEY="$(env_val PROWLARR_API_KEY)" || true
        EXISTING_BAZARR_API_KEY="$(env_val BAZARR_API_KEY)" || true
        EXISTING_TORBOX_API_KEY="$(env_val TORBOX_API_KEY)" || true
        EXISTING_COMPOSE_PROFILES="$(env_val COMPOSE_PROFILES)" || true
        EXISTING_COMPOSE_FILE="$(env_val COMPOSE_FILE)" || true
        EXISTING_AIOSTREAMS_ENABLED="$(env_val AIOSTREAMS_ENABLED)" || true
        EXISTING_AIOSTREAMS_PORT="$(env_val AIOSTREAMS_PORT)" || true
        EXISTING_AIOSTREAMS_BASE_URL="$(env_val AIOSTREAMS_BASE_URL)" || true
        EXISTING_AIOSTREAMS_CACHE_BYTES="$(env_val AIOSTREAMS_CACHE_BYTES)" || true
        EXISTING_AIOSTREAMS_SECRET_KEY="$(env_val AIOSTREAMS_SECRET_KEY)" || true
        EXISTING_AIOSTREAMS_AUTH_USER="$(env_val AIOSTREAMS_AUTH_USER)" || true
        EXISTING_AIOSTREAMS_AUTH_PASS="$(env_val AIOSTREAMS_AUTH_PASS)" || true
        EXISTING_AIOSTREAMS_USENET_MODE="$(env_val AIOSTREAMS_USENET_MODE)" || true
        EXISTING_AIOSTREAMS_USENET_PROVIDERS="$(grep '^AIOSTREAMS_USENET_PROVIDERS=' "${ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- | sed 's/^"//;s/"$//' | sed 's/\\"/"/g;s/\\\\/\\/g;s/\\\$/\$/g;s/\\`/`/g')" || true
        [[ -n "$EXISTING_AIOSTREAMS_USENET_PROVIDERS" ]] || EXISTING_AIOSTREAMS_USENET_PROVIDERS="[]"
        EXISTING_AIOSTREAMS_MOUNT_DIR="$(env_val AIOSTREAMS_MOUNT_DIR)" || true
        EXISTING_AIOSTREAMS_NEWZNAB_URL="$(env_val AIOSTREAMS_NEWZNAB_URL)" || true
        EXISTING_AIOSTREAMS_NEWZNAB_API_KEY="$(env_val AIOSTREAMS_NEWZNAB_API_KEY)" || true
        EXISTING_DECYPHARR_USENET_ENABLED="$(env_val DECYPHARR_USENET_ENABLED)" || true
        EXISTING_DECYPHARR_USENET_PROVIDERS="$(grep '^DECYPHARR_USENET_PROVIDERS=' "${ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- | sed 's/^"//;s/"$//' | sed 's/\\"/"/g;s/\\\\/\\/g')" || true
        [[ -n "$EXISTING_DECYPHARR_USENET_PROVIDERS" ]] || EXISTING_DECYPHARR_USENET_PROVIDERS="[]"
        EXISTING_DECYPHARR_USENET_DISK_PATH="$(env_val DECYPHARR_USENET_DISK_PATH)" || true
        EXISTING_DECYPHARR_USENET_PRIORITY="$(env_val DECYPHARR_USENET_PRIORITY)" || true
        EXISTING_CONFIG_DIR="$(env_val CONFIG_DIR)" || true
        EXISTING_DATA_DIR="$(env_val DATA_DIR)" || true
        EXISTING_NZBHYDRA_ENABLED="$(env_val NZBHYDRA_ENABLED)" || true
        EXISTING_NZBHYDRA_PORT="$(env_val NZBHYDRA_PORT)" || true
        EXISTING_NZBHYDRA_IMAGE="$(env_val NZBHYDRA_IMAGE)" || true
        EXISTING_SUGGESTARR_ENABLED="$(env_val SUGGESTARR_ENABLED)" || true
        EXISTING_SUGGESTARR_PORT="$(env_val SUGGESTARR_PORT)" || true
        EXISTING_SUGGESTARR_IMAGE="$(env_val SUGGESTARR_IMAGE)" || true
        EXISTING_SUGGESTARR_LOG_LEVEL="$(env_val SUGGESTARR_LOG_LEVEL)" || true
        EXISTING_LISTSEERR_ENABLED="$(env_val LISTSEERR_ENABLED)" || true
        EXISTING_LISTSEERR_PORT="$(env_val LISTSEERR_PORT)" || true
        EXISTING_LISTSEERR_IMAGE="$(env_val LISTSEERR_IMAGE)" || true
        EXISTING_LISTSEERR_LOG_LEVEL="$(env_val LISTSEERR_LOG_LEVEL)" || true
        EXISTING_LISTSEERR_ENCRYPTION_KEY="$(env_val LISTSEERR_ENCRYPTION_KEY)" || true
        EXISTING_RECYCLARR_ENABLED="$(env_val RECYCLARR_ENABLED)" || true
        EXISTING_RECYCLARR_IMAGE="$(env_val RECYCLARR_IMAGE)" || true
        EXISTING_RECYCLARR_API_KEY="$(env_val RECYCLARR_API_KEY)" || true
        EXISTING_SILO_SECRET_KEY="$(env_val SILO_SECRET_KEY)" || true
        EXISTING_SILO_PUID="$(env_val SILO_PUID)" || true
        EXISTING_SILO_PGID="$(env_val SILO_PGID)" || true
        EXISTING_SILO_GPU="$(env_val SILO_GPU)" || true
        EXISTING_SILO_HTTP_PORT="$(env_val SILO_HTTP_PORT)" || true
        EXISTING_SILO_JF_PORT="$(env_val SILO_JF_PORT)" || true
        EXISTING_SILO_ABS_PORT="$(env_val SILO_ABS_PORT)" || true
        EXISTING_SILO_WORK_DIR="$(env_val SILO_WORK_DIR)" || true
        EXISTING_SILO_OMNIBUS_IMAGE="$(env_val SILO_OMNIBUS_IMAGE)" || true
        EXISTING_SILO_ADMIN_USER="$(env_val SILO_ADMIN_USER)" || true
        EXISTING_SILO_ADMIN_EMAIL="$(env_val SILO_ADMIN_EMAIL)" || true
        EXISTING_SILO_ADMIN_PASS="$(env_val SILO_ADMIN_PASS)" || true
        EXISTING_SILO_DISCOVERY_ENABLED="$(env_val SILO_DISCOVERY_ENABLED)" || true
        EXISTING_SILO_DISCOVERY_USER="$(env_val SILO_DISCOVERY_USER)" || true
        EXISTING_SILO_DISCOVERY_PASS="$(env_val SILO_DISCOVERY_PASS)" || true
        EXISTING_SILO_DISCOVERY_JF_URL="$(env_val SILO_DISCOVERY_JF_URL)" || true
        EXISTING_SILO_DISCOVERY_RADARR_URL="$(env_val SILO_DISCOVERY_RADARR_URL)" || true
        EXISTING_SILO_DISCOVERY_BATCH_SIZE="$(env_val SILO_DISCOVERY_BATCH_SIZE)" || true
        EXISTING_SILO_DISCOVERY_DAILY_LIMIT="$(env_val SILO_DISCOVERY_DAILY_LIMIT)" || true
        EXISTING_SILO_DISCOVERY_LOOKBACK="$(env_val SILO_DISCOVERY_LOOKBACK)" || true
        EXISTING_SILO_DISCOVERY_QUALITY_PROFILE="$(env_val SILO_DISCOVERY_QUALITY_PROFILE)" || true
        EXISTING_SILO_DISCOVERY_ROOT_FOLDER="$(env_val SILO_DISCOVERY_ROOT_FOLDER)" || true

        # Extract existing admin credentials
        EXISTING_RADARR_ADMIN_USER="$(env_val RADARR_ADMIN_USER)" || true
        EXISTING_RADARR_ADMIN_PASS="$(env_val RADARR_ADMIN_PASS)" || true
        EXISTING_SONARR_ADMIN_USER="$(env_val SONARR_ADMIN_USER)" || true
        EXISTING_SONARR_ADMIN_PASS="$(env_val SONARR_ADMIN_PASS)" || true
        EXISTING_PROWLARR_ADMIN_USER="$(env_val PROWLARR_ADMIN_USER)" || true
        EXISTING_PROWLARR_ADMIN_PASS="$(env_val PROWLARR_ADMIN_PASS)" || true

        # Extract existing Decypharr credentials
        DECYPHARR_USER="$(env_val DECYPHARR_USER)" || true
        DECYPHARR_PASS="$(env_val DECYPHARR_PASS)" || true

        # Validate extracted API keys are valid 32-char hex; regenerate if corrupted
        if [[ -n "$EXISTING_RADARR_API_KEY" && ! "$EXISTING_RADARR_API_KEY" =~ ^[0-9a-f]{32}$ ]]; then
            log_warn "Corrupted API key detected for Radarr. Will regenerate."
            EXISTING_RADARR_API_KEY=""
        fi
        if [[ -n "$EXISTING_SONARR_API_KEY" && ! "$EXISTING_SONARR_API_KEY" =~ ^[0-9a-f]{32}$ ]]; then
            log_warn "Corrupted API key detected for Sonarr. Will regenerate."
            EXISTING_SONARR_API_KEY=""
        fi
        if [[ -n "$EXISTING_PROWLARR_API_KEY" && ! "$EXISTING_PROWLARR_API_KEY" =~ ^[0-9a-f]{32}$ ]]; then
            log_warn "Corrupted API key detected for Prowlarr. Will regenerate."
            EXISTING_PROWLARR_API_KEY=""
        fi

        if [[ -n "$EXISTING_RADARR_API_KEY" ]]; then
            log_info "Existing API keys loaded and will be preserved."
        fi
        echo ""
        [[ -n "${EXISTING_CONFIG_DIR}" ]] && CONFIG_DIR="${EXISTING_CONFIG_DIR}"
        [[ -n "${EXISTING_DATA_DIR}" ]] && DATA_DIR="${EXISTING_DATA_DIR}"
    elif [[ -f "${ENV_FILE}" && ! -f "${SETUP_COMPLETE_FILE}" ]]; then
        # .env exists but .setup_complete doesn't — previous run was interrupted.
        # In interactive mode, ask the user what to do; in non-interactive mode,
        # default to a fresh install (preserves prior behavior).
        log_section "Incomplete Installation Detected"
        log_warn "A previous setup was interrupted before completion."
        local fresh_install="y"
        if [[ "$NON_INTERACTIVE" != "true" ]]; then
            read -rp "Start fresh (deletes partial install)? [Y/n]: " fresh_install
        fi
        if [[ "${fresh_install,,}" != "n" ]]; then
            log_warn "Starting fresh (incomplete state will be cleaned up)."
            rm -rf "${INSTALL_DIR}"
        else
            log_info "Keeping partial install. Re-run will attempt to continue from generated configs."
            # Treat the existing .env as the source of truth so re-generated
            # configs use the same API keys / admin creds as the partial install.
            EXISTING_TORBOX_API_KEY=$(grep '^TORBOX_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RADARR_API_KEY=$(grep '^RADARR_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SONARR_API_KEY=$(grep '^SONARR_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_PROWLARR_API_KEY=$(grep '^PROWLARR_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_BAZARR_API_KEY=$(grep '^BAZARR_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RADARR_ADMIN_USER=$(grep '^RADARR_ADMIN_USER=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RADARR_ADMIN_PASS=$(grep '^RADARR_ADMIN_PASS=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SONARR_ADMIN_USER=$(grep '^SONARR_ADMIN_USER=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SONARR_ADMIN_PASS=$(grep '^SONARR_ADMIN_PASS=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_PROWLARR_ADMIN_USER=$(grep '^PROWLARR_ADMIN_USER=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_PROWLARR_ADMIN_PASS=$(grep '^PROWLARR_ADMIN_PASS=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_COMPOSE_PROFILES=$(grep '^COMPOSE_PROFILES=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_COMPOSE_FILE=$(grep '^COMPOSE_FILE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_ENABLED=$(grep '^AIOSTREAMS_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_PORT=$(grep '^AIOSTREAMS_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_BASE_URL=$(grep '^AIOSTREAMS_BASE_URL=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_CACHE_BYTES=$(grep '^AIOSTREAMS_CACHE_BYTES=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_SECRET_KEY=$(grep '^AIOSTREAMS_SECRET_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_AUTH_USER=$(grep '^AIOSTREAMS_AUTH_USER=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_AUTH_PASS=$(grep '^AIOSTREAMS_AUTH_PASS=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_USENET_MODE=$(grep '^AIOSTREAMS_USENET_MODE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_USENET_PROVIDERS=$(grep '^AIOSTREAMS_USENET_PROVIDERS=' "${ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- | sed 's/^"//;s/"$//' | sed 's/\\"/"/g;s/\\\\/\\/g;s/\\\$/\$/g;s/\\`/`/g' | tr -d '\r') || true
            [[ -n "$EXISTING_AIOSTREAMS_USENET_PROVIDERS" ]] || EXISTING_AIOSTREAMS_USENET_PROVIDERS="[]"
            EXISTING_AIOSTREAMS_MOUNT_DIR=$(grep '^AIOSTREAMS_MOUNT_DIR=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_NEWZNAB_URL=$(grep '^AIOSTREAMS_NEWZNAB_URL=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_AIOSTREAMS_NEWZNAB_API_KEY=$(grep '^AIOSTREAMS_NEWZNAB_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_DECYPHARR_USENET_ENABLED=$(grep '^DECYPHARR_USENET_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_DECYPHARR_USENET_PROVIDERS=$(grep '^DECYPHARR_USENET_PROVIDERS=' "${ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- | sed 's/^"//;s/"$//' | sed 's/\\"/"/g;s/\\\\/\\/g') || true
            [[ -n "$EXISTING_DECYPHARR_USENET_PROVIDERS" ]] || EXISTING_DECYPHARR_USENET_PROVIDERS="[]"
            EXISTING_DECYPHARR_USENET_DISK_PATH=$(grep '^DECYPHARR_USENET_DISK_PATH=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_DECYPHARR_USENET_PRIORITY=$(grep '^DECYPHARR_USENET_PRIORITY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_CONFIG_DIR=$(grep '^CONFIG_DIR=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_DATA_DIR=$(grep '^DATA_DIR=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_NZBHYDRA_ENABLED=$(grep '^NZBHYDRA_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_NZBHYDRA_PORT=$(grep '^NZBHYDRA_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_NZBHYDRA_IMAGE=$(grep '^NZBHYDRA_IMAGE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SUGGESTARR_ENABLED=$(grep '^SUGGESTARR_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SUGGESTARR_PORT=$(grep '^SUGGESTARR_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SUGGESTARR_IMAGE=$(grep '^SUGGESTARR_IMAGE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SUGGESTARR_LOG_LEVEL=$(grep '^SUGGESTARR_LOG_LEVEL=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_LISTSEERR_ENABLED=$(grep '^LISTSEERR_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_LISTSEERR_PORT=$(grep '^LISTSEERR_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_LISTSEERR_IMAGE=$(grep '^LISTSEERR_IMAGE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_LISTSEERR_LOG_LEVEL=$(grep '^LISTSEERR_LOG_LEVEL=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_LISTSEERR_ENCRYPTION_KEY=$(grep '^LISTSEERR_ENCRYPTION_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RECYCLARR_ENABLED=$(grep '^RECYCLARR_ENABLED=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RECYCLARR_IMAGE=$(grep '^RECYCLARR_IMAGE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_RECYCLARR_API_KEY=$(grep '^RECYCLARR_API_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_SECRET_KEY=$(grep '^SILO_SECRET_KEY=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_PUID=$(grep '^SILO_PUID=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_PGID=$(grep '^SILO_PGID=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_GPU=$(grep '^SILO_GPU=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_HTTP_PORT=$(grep '^SILO_HTTP_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_JF_PORT=$(grep '^SILO_JF_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_ABS_PORT=$(grep '^SILO_ABS_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_WORK_DIR=$(grep '^SILO_WORK_DIR=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_OMNIBUS_IMAGE=$(grep '^SILO_OMNIBUS_IMAGE=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_ADMIN_USER=$(grep '^SILO_ADMIN_USER=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_ADMIN_EMAIL=$(grep '^SILO_ADMIN_EMAIL=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            EXISTING_SILO_ADMIN_PASS=$(grep '^SILO_ADMIN_PASS=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"' | tr -d "'") || true
            DECYPHARR_USER=$(grep "^DECYPHARR_USER=" "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d "\"" | tr -d "'") || true
            DECYPHARR_PASS=$(grep "^DECYPHARR_PASS=" "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d "\"" | tr -d "'") || true
            [[ -n "${EXISTING_CONFIG_DIR}" ]] && CONFIG_DIR="${EXISTING_CONFIG_DIR}"
            [[ -n "${EXISTING_DATA_DIR}" ]] && DATA_DIR="${EXISTING_DATA_DIR}"
        fi
        echo ""
    fi
}

start_services() {
    log_section "Starting Services"

    local start_now="y"
    if [[ -n "${TORBOX_START_SERVICES:-}" ]]; then
        if [[ "${TORBOX_START_SERVICES}" == "false" ]]; then
            start_now="n"
        fi
    elif [[ "$NON_INTERACTIVE" != "true" ]]; then
        read -rp "Start all services now? [Y/n]: " start_now
    fi
    if [[ "${start_now,,}" != "n" ]]; then
        log_step "Starting Docker containers (first run downloads ~5-8 GB of images, this may take several minutes)..."
        # Decypharr is a local build.  --build prevents Compose from trying to
        # pull a stale local tag and repairs installs missing its Dockerfile.
        if ! compose_cmd up -d --build --remove-orphans; then
            log_error "Failed to start services. Check your internet connection and disk space."
            log_error "Try running: cd ${INSTALL_DIR} && docker compose --env-file .env -f docker-compose.yml up -d --build"
            # Return non-zero so main() knows services didn't start — configs are
            # already written, so we DO want .setup_complete to be touched (the
            # install is structurally complete), but we should not silently
            # pretend the services are up.
            return 1
        fi
        echo ""
        log_info "All services starting! Give them 30-60 seconds to initialize."
        SERVICES_STARTED=true
    else
        echo ""
        log_info "You can start services later with:"
        echo "  cd ${INSTALL_DIR} && ./manage.sh start"
        log_info "Once started, re-run this script or configure services manually."
        SERVICES_STARTED=false
    fi
}

# ============================================================================
#  Main
# ============================================================================

NON_INTERACTIVE=false

main() {
    # Parse command-line flags (moved to the very beginning)
    for arg in "$@"; do
        case "$arg" in
            --migrate-artwork)
                exec python3 "${SCRIPT_DIR}/lib/migrate_artwork.py" "${INSTALL_DIR}"
                ;;
            --cleanup-artwork)
                exec python3 "${SCRIPT_DIR}/lib/migrate_artwork.py" --cleanup "${INSTALL_DIR}"
                ;;
            --add-silo)
                exec bash "${SCRIPT_DIR}/add-silo.sh" "${INSTALL_DIR}"
                ;;
            --add-nzbhydra)
                exec bash "${SCRIPT_DIR}/add-nzbhydra.sh" "${INSTALL_DIR}"
                ;;
            --add-suggestarr)
                exec bash "${SCRIPT_DIR}/add-suggestarr.sh" "${INSTALL_DIR}"
                ;;
            --add-listseerr)
                exec bash "${SCRIPT_DIR}/add-listseerr.sh" "${INSTALL_DIR}"
                ;;
            --remove-suggestarr)
                exec bash "${SCRIPT_DIR}/remove-suggestarr.sh" "${INSTALL_DIR}"
                ;;
            --add-silo-discovery)
                exec bash "${SCRIPT_DIR}/add-silo-discovery.sh" "${INSTALL_DIR}"
                ;;
            --refresh-management)
                if [[ ! -f "${ENV_FILE}" ]]; then
                    log_error "No existing .env found at ${ENV_FILE}. Run setup first or set TORBOX_INSTALL_DIR."
                    return 1
                fi
                if [[ -f "${INSTALL_DIR}/manage.sh" ]]; then
                    cp -p "${INSTALL_DIR}/manage.sh" "${INSTALL_DIR}/manage.sh.bak"
                fi
                generate_management_script
                return 0
                ;;
            -y | --yes | --non-interactive) NON_INTERACTIVE=true ;;
            -d | --dry-run) DRY_RUN=true ;;
            -h | --help)
                echo "TorBox Media Server Setup v${VERSION}"
                echo "Usage: ./setup.sh [OPTIONS]"
                echo ""
                echo "Options:"
                echo "  --migrate-artwork            Move Silo/Radarr artwork to the HDD; keep databases on SSD"
                echo "  --cleanup-artwork            Remove verified SSD originals after checking the migration"
                echo "  --add-silo                   Add Silo to an existing running stack (/dev/dri by default)"
                echo "  --add-nzbhydra               Add NZBHydra2 to an existing running stack (default port 5076)"
                echo "  --add-suggestarr             Add SuggestArr recommendations to an existing running stack (default port 5000)"
                echo "  --add-listseerr              Add Listseerr list automation to an existing running stack (default port 3001)"
                echo "  --remove-suggestarr          Remove SuggestArr from an existing stack (preserves its config directory)"
                echo "  --add-silo-discovery        Add hourly Silo-watch-history discovery (8/hour, 192/day)"
                echo "  --refresh-management         Refresh manage.sh only (preserves configs and running containers)"
                echo "  -y, --yes, --non-interactive  Use defaults for all prompts"
                echo "  -d, --dry-run                 Preview changes without applying them"
                echo "  -h, --help                    Show this help"
                echo ""
                echo "Environment variables for non-interactive mode:"
                echo "  TORBOX_API_KEY        TorBox API key (required)"
                echo "  TORBOX_MEDIA_SERVER   'plex', 'jellyfin', or 'silo' (default: plex)"
                echo "  TORBOX_ENABLE_SILO    'true' adds Silo alongside Plex/Jellyfin"
                echo "  TORBOX_SILO_GPU       'dri' (default) or 'none' for CPU-only Silo"
                echo "  TORBOX_SILO_ADMIN_USER/EMAIL/PASS  Optional Silo first-admin values (generated if unset)"
                echo "  TORBOX_PLEX_CLAIM     Plex claim token (optional)"
                echo "  TORBOX_MOUNT_DIR      Mount directory (default: /mnt/torbox-media)"
                echo "  TORBOX_HW_ACCEL       'intel', 'nvidia', 'amd', or 'none' (auto-detects if unset)"
                echo "  TORBOX_INSTALL_DIR   Custom install directory (default: ./torbox-media-server)"
                echo "  TORBOX_ENABLE_AIOSTREAMS  'true' enables optional AIOStreams/Usenet support"
                echo "  TORBOX_ENABLE_NZBHYDRA   'true' enables optional NZBHydra2 indexer aggregator"
                echo "  TORBOX_NZBHYDRA_PORT     NZBHydra2 host port (default: 5076)"
                echo "  TORBOX_NZBHYDRA_IMAGE    NZBHydra2 image override (default: LinuxServer latest)"
                echo "  TORBOX_ENABLE_SUGGESTARR 'true' enables optional SuggestArr recommendation automation"
                echo "  TORBOX_SUGGESTARR_PORT   SuggestArr host port (default: 5000)"
                echo "  TORBOX_SUGGESTARR_IMAGE  SuggestArr image override (default: ciuse99/suggestarr:latest)"
                echo "  TORBOX_ENABLE_LISTSEERR  'true' enables optional Listseerr list automation"
                echo "  TORBOX_LISTSEERR_PORT    Listseerr host port (default: 3001)"
                echo "  TORBOX_LISTSEERR_IMAGE   Listseerr image override (default: ghcr.io/guillevc/listseerr:latest)"
                echo "  TORBOX_AIOSTREAMS_USENET_MODE  'both', 'direct', or 'arr' (default: both when enabled)"
                echo "  TORBOX_AIOSTREAMS_BASE_URL/PORT  LAN URL and host port (default: detected LAN IP:3000 / 3000)"
                echo "  TORBOX_AIOSTREAMS_CACHE_BYTES  Disk cache bytes (default: 0; media stays off local disk)"
                echo "  TORBOX_USENET_HOST/USER/PASS  Optional NNTP provider details (Newshosting default host)"
                echo "  TORBOX_DECYPHARR_USENET_ENABLED  'true' adds Decypharr's native SABnzbd client"
                echo "  TORBOX_DECYPHARR_USENET_PROVIDERS  Decypharr provider JSON (priority/backup supported)"
                echo "  TORBOX_DECYPHARR_USENET_PRIORITY  Arr client priority (default: 0, preferred)"
                echo "  TORBOX_DECYPHARR_USENET_DISK_PATH  Empty keeps native Usenet media off local disk"
                echo "  TORBOX_NEWZNAB_URL/API_KEY  Optional indexer details saved for AIOStreams dashboard setup"
                echo "  SILO_DISCOVERY_*            Optional watch-history discovery settings (use --add-silo-discovery)"
                echo "  SYNC_AUTH_ONLY       Set to 'true' to only re-sync admin credentials to running *arrs"
                echo "  TORBOX_START_SERVICES 'true' or 'false' (default: true)"
                exit 0
                ;;
            -v | --version)
                echo "TorBox Media Server Setup v${VERSION}"
                exit 0
                ;;
        esac
    done

    # Warn if running as root (PUID/PGID would default to 0:0, usually undesirable)
    if [[ $EUID -eq 0 ]]; then
        log_warn "Running as root. Container PUID/PGID will default to 0:0."
        log_warn "Consider running as a regular user instead."
        echo ""
        if [[ "$NON_INTERACTIVE" != "true" ]]; then
            read -rp "Continue as root? [y/N]: " run_as_root
            if [[ "${run_as_root,,}" != "y" ]]; then
                log_info "Re-run as a regular user: ./setup.sh"
                exit 0
            fi
        fi
    fi

    print_banner

    # Quick credential-sync mode: skip full setup, just push .env credentials
    # into the running *arr services. Useful after a CasaOS first-boot where
    # the *arrs started before setup.sh could configure auth.
    if [[ "${SYNC_AUTH_ONLY:-false}" == "true" ]]; then
        log_step "SYNC_AUTH_ONLY mode — re-syncing admin credentials from .env"
        load_env_if_present
        configure_arrs
        log_info "Auth sync complete."
        exit 0
    fi

    check_existing_installation
    if [[ "$DRY_RUN" == "true" ]]; then
        check_dependencies --warn-only
    else
        check_dependencies
    fi
    gather_config
    check_port_conflicts

    if [[ "$DRY_RUN" == "true" ]]; then
        log_section "Dry Run — Preview of Actions"
        echo ""
        log_info "The following actions WOULD be taken (no changes made):"
        echo ""
        echo "  1. Create directories:"
        echo "     mkdir -p ${INSTALL_DIR}"
        echo "     mkdir -p ${CONFIG_DIR}/{prowlarr,radarr,sonarr,bazarr,seerr,decypharr}"
        echo "     mkdir -p ${DATA_DIR}/{media/{movies,tv},downloads/{radarr,sonarr}}"
        if [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]]; then
            echo "     mkdir -p ${CONFIG_DIR}/aiostreams"
        fi
        if [[ "$MEDIA_SERVER" == "plex" ]]; then
            echo "     mkdir -p ${CONFIG_DIR}/plex"
        elif [[ "$MEDIA_SERVER" == "jellyfin" ]]; then
            echo "     mkdir -p ${CONFIG_DIR}/jellyfin"
        fi
        if [[ "${SILO_ENABLED:-false}" == "true" ]]; then
            echo "     mkdir -p ${CONFIG_DIR}/silo ${INSTALL_DIR}/silo-work/{transcode,download-artifacts}"
        fi
        echo "     sudo mkdir -p ${MOUNT_DIR}"
        echo ""
        echo "  2. Generate configs:"
        echo "     ${CONFIG_DIR}/decypharr/config.json (TorBox API key, WebDAV, rclone)"
        echo "     ${CONFIG_DIR}/radarr/config.xml (API key: $(mask_key "${RADARR_API_KEY:-pending}"))"
        echo "     ${CONFIG_DIR}/sonarr/config.xml (API key: $(mask_key "${SONARR_API_KEY:-pending}"))"
        echo "     ${CONFIG_DIR}/prowlarr/config.xml (API key: $(mask_key "${PROWLARR_API_KEY:-pending}"))"
        echo "     ${CONFIG_DIR}/bazarr/config.yaml (API key: $(mask_key "${BAZARR_API_KEY:-pending}"))"
        [[ "${RECYCLARR_ENABLED:-false}" == "true" ]] && echo "     ${CONFIG_DIR}/recyclarr/recyclarr.yml (Trash Guides templates)"
        echo ""
        echo "  3. Generate files:"
        echo "     ${ENV_FILE}"
        echo "     ${COMPOSE_FILE}"
        echo "     ${INSTALL_DIR}/manage.sh"
        echo ""
        echo "  4. Set up systemd service: torbox-media-server"
        echo ""
        echo "  5. Start Docker containers:"
        echo "     decypharr, prowlarr, byparr, radarr, sonarr, bazarr, seerr, ${MEDIA_SERVER}"
        [[ "${AIOSTREAMS_ENABLED:-false}" == "true" ]] && echo "     aiostreams (optional Usenet service)"
        [[ "${RECYCLARR_ENABLED:-false}" == "true" ]] && echo "     recyclarr (persistent Trash Guides server)"
        echo ""
        echo "  6. Auto-configure via API (download clients, root folders, naming, etc.)"
        echo ""
        log_info "Re-run without --dry-run to apply these changes."
        exit 0
    fi

    create_directories
    generate_decypharr_config
    generate_arr_configs
    generate_bazarr_config
    generate_env_file
    generate_recyclarr_config
    generate_docker_compose
    generate_management_script
    generate_systemd_service

    # Fix ownership for custom PUID/PGID (after all config files are generated)
    if [[ "${PUID}" != "$(id -u)" || "${PGID}" != "$(id -g)" ]]; then
        log_step "Applying custom PUID/PGID ownership to config and data directories..."
        sudo chown -R "${PUID}:${PGID}" "${CONFIG_DIR}" "${DATA_DIR}"
    fi

    # start_services may fail (e.g. docker daemon down, port conflict). Don't
    # abort the whole setup — configs are already written, so we still mark the
    # install complete and let the user start services manually via manage.sh.
    # However, log a clear warning so the user knows the install is incomplete.
    if ! start_services; then
        log_warn "Services failed to start. Configs are saved — resolve the error above,"
        log_warn "then run: cd ${INSTALL_DIR} && ./manage.sh start"
    fi
    if [[ "$SERVICES_STARTED" == "true" ]]; then
        configure_arrs
    fi
    print_post_install

    # Mark installation as complete for safe re-run detection
    touch "${SETUP_COMPLETE_FILE}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
