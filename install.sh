#!/usr/bin/env bash

set -Eeuo pipefail

# =====================================================
# WGCF + WireProxy Installer
# =====================================================
#
# Optional non-interactive overrides:
#   SOCKS_PORT=40000
#   ACTION=install|uninstall        (also accepts 1, 2, update, reconfigure)
#   WARP_REUSE=yes|no
#   FORCE_UNINSTALL=1
#   WGCF_VERSION=<version>          (leading "v" optional)
#   WIREPROXY_VERSION=<version>     (leading "v" optional)
#   SKIP_VERIFY=1                   (install without checksum verification)
#
# =====================================================

# --------------------------
# Colors
# --------------------------
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
WHITE=$'\033[1;37m'
BOLD=$'\033[1m'
RESET=$'\033[0m'

if [[ ! -t 1 ]]; then
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' WHITE='' BOLD='' RESET=''
fi

# --------------------------
# Global variables
# --------------------------
STEP=""
TMP_DIR=""
DEFAULT_PORT="40000"

CONFIG_DIR="/etc/wireproxy"
WGCF_PROFILE="${CONFIG_DIR}/wgcf-profile.conf"
WIREPROXY_CONFIG="${CONFIG_DIR}/wireproxy.conf"

WIREPROXY_BIN="/usr/local/bin/wireproxy"
WGCF_BIN="/usr/local/bin/wgcf"

SERVICE_FILE="/etc/systemd/system/wireproxy.service"
WATCHER_SERVICE="/etc/systemd/system/wireproxy-watcher.service"
WATCHER_TIMER="/etc/systemd/system/wireproxy-watcher.timer"

# Legacy timer-based watcher; kept only to detect and remove old installs.

HEALTH_CHECK_SCRIPT="${CONFIG_DIR}/wireproxy-watcher.sh"

WIREPROXY_USER="wireproxy"
MARKER_FILE="${CONFIG_DIR}/.installer-managed"
LOCK_FILE="/run/wgcf-wireproxy-installer.lock"

BACKUP_DIR=""
RUN_CMD_OUTPUT=""
HAD_INSTALLATION=false
ROLLBACK_NEEDED=false
INSTALL_COMPLETE=false
WIREPROXY_WAS_ACTIVE=false
WATCHER_WAS_ACTIVE=false

# --------------------------
# Error handling
# --------------------------
cleanup_error() {
    # shellcheck disable=SC2155 # capture the failing command's status first
    local exit_code=$?

    trap - ERR

    if [[ -n "${STEP}" ]]; then
        echo
        echo -e "${RED}[ERROR] Failed during: ${STEP}${RESET}"
        if [[ -n "${BASH_COMMAND:-}" ]]; then
            echo "Failing command: ${BASH_COMMAND}"
        fi
        echo "Check the output above, fix the issue and re-run the script."
    fi

    exit "$exit_code"
}

cleanup_tmp() {
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "$TMP_DIR" || true
    fi
}

cleanup_exit() {
    if declare -F rollback_install >/dev/null 2>&1; then
        rollback_install
    fi

    if [[ -n "${RUN_CMD_OUTPUT:-}" && -f "${RUN_CMD_OUTPUT}" ]]; then
        rm -f "$RUN_CMD_OUTPUT" || true
    fi

    rm -f "${WGCF_BIN}.new" "${WIREPROXY_BIN}.new" || true
    rm -f "${WIREPROXY_CONFIG}.new" "${HEALTH_CHECK_SCRIPT}.new" || true
    rm -f "${SERVICE_FILE}.new" "${WATCHER_SERVICE}.new" || true

    cleanup_tmp
}

trap cleanup_error ERR
trap cleanup_exit EXIT

# --------------------------
# UI helpers
# --------------------------
clear_screen() {
    if [[ -t 1 ]]; then
        clear 2>/dev/null || true
    fi
}

line() {
    local cols
    if [[ -t 1 ]]; then
        cols=$(tput cols 2>/dev/null || printf '80')
    else
        cols=80
    fi
    printf '%s%*s%s\n' "$BLUE" "$cols" '' "$RESET" | tr ' ' '='
}

welcome_banner() {
    clear_screen
    line
    echo -e "${CYAN}${BOLD}"
    echo " ██╗    ██╗ █████╗ ██████╗ ██████╗ "
    echo " ██║    ██║██╔══██╗██╔══██╗██╔══██╗"
    echo " ██║ █╗ ██║███████║██████╔╝██████╔╝"
    echo " ██║███╗██║██╔══██║██╔══██╗██╔═══╝ "
    echo " ╚███╔███╔╝██║  ██║██║  ██║██║     "
    echo "  ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     "
    echo -e "${RESET}"
    echo -e "${WHITE}${BOLD} WGCF + WireProxy Installer${RESET}"
    line
    echo
}

section_header() {
    echo
    printf '%s══> %s%s%s%s\n' "$BLUE" "$WHITE" "$BOLD" "$1" "$RESET"
    echo
}

info() {
    printf '%s[INFO]%s %s\n' "$CYAN" "$RESET" "$1"
}

success() {
    printf '%s[SUCCESS]%s %s\n' "$GREEN" "$RESET" "$1"
}

warn() {
    printf '%s[WARNING]%s %s\n' "$YELLOW" "$RESET" "$1"
}

error() {
    printf '%s[ERROR]%s %s\n' "$RED" "$RESET" "$1"
}

# --------------------------
# Generic helpers
# --------------------------
have_tty() {
    { : </dev/tty; } 2>/dev/null
}

# Prompt only when a real terminal is available; never consume piped stdin.
read_tty() {
    if have_tty; then
        read -r "$@" </dev/tty
    elif [[ -t 0 ]]; then
        read -r "$@"
    else
        return 1
    fi
}

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] &&
        (( 10#$port >= 1024 && 10#$port <= 65535 ))
}

existing_installation() {
    [[ -f "$MARKER_FILE" ||
       -d "$CONFIG_DIR" ||
       -f "$SERVICE_FILE" ||
       -f "$WATCHER_SERVICE" ||
       -f "$WATCHER_TIMER" ||
       -f "$WIREPROXY_BIN" ]]
}

# Extract the sha256 digest of a release asset from GitHub's release JSON.
github_asset_digest() {
    local json="$1" asset="$2"

    printf '%s\n' "$json" |
        jq -r --arg name "$asset" \
            '.assets[] | select(.name == $name) | .digest // empty'
}

verify_sha256() {
    local file="$1" digest="${2:-}" expected actual

    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then

        if [[ "${SKIP_VERIFY:-0}" == "1" ]]; then
            warn "No valid SHA256 digest for $(basename "$file"); skipping (SKIP_VERIFY=1)."
            return 0
        fi

        error "No valid SHA256 digest for $(basename "$file"). Set SKIP_VERIFY=1 to install unverified."
        return 1
    fi

    expected="${digest#sha256:}"
    actual=$(sha256sum "$file" | awk '{print $1}')

    if [[ "$actual" != "$expected" ]]; then
        error "SHA256 mismatch for $(basename "$file")."
        return 1
    fi

    success "Checksum verified for $(basename "$file")."
}

backup_file() {
    local src="$1" dest

    [[ -f "$src" ]] || return 0

    dest="${BACKUP_DIR}/$(basename "$src")"

    [[ -e "$dest" ]] && return 0

    cp -p "$src" "$dest"
}

backup_account() {
    [[ -f "${CONFIG_DIR}/wgcf-account.toml" ]] || return 0

    local backup
    backup="/root/wgcf-account.$(date +%Y%m%d-%H%M%S)-$$.toml"

    install -m 600 "${CONFIG_DIR}/wgcf-account.toml" "$backup"
    info "WARP account backed up to ${backup}"
}

# Best-effort restore of the previous installation after a failed update.
rollback_install() {
    [[ "${ROLLBACK_NEEDED}" == true && "${INSTALL_COMPLETE}" != true ]] || return 0

    trap - ERR
    set +e

    warn "Installation failed. Restoring the previous WireProxy setup..."

    if [[ -n "${BACKUP_DIR}" && -d "${BACKUP_DIR}" ]]; then

        local name

        for name in wgcf-account.toml wgcf-profile.conf wireproxy.conf; do
            if [[ -f "${BACKUP_DIR}/${name}" ]]; then
                cp -p "${BACKUP_DIR}/${name}" "${CONFIG_DIR}/${name}" || true
            fi
        done

        for name in wireproxy.service wireproxy-watcher.service; do
            if [[ -f "${BACKUP_DIR}/${name}" ]]; then
                cp -p "${BACKUP_DIR}/${name}" "/etc/systemd/system/${name}" || true
            fi
        done

        local bin

        for bin in wgcf wireproxy; do
            if [[ -f "${BACKUP_DIR}/${bin}" ]]; then
                install -m 0755 "${BACKUP_DIR}/${bin}" "/usr/local/bin/${bin}" || true
            fi
        done
    fi

    systemctl daemon-reload >/dev/null 2>&1 || true

    if [[ "${WIREPROXY_WAS_ACTIVE}" == true ]]; then
        systemctl start wireproxy.service >/dev/null 2>&1 || true
    fi

    if [[ "${WATCHER_WAS_ACTIVE}" == true ]]; then
        systemctl start wireproxy-watcher.service >/dev/null 2>&1 || true
    fi

    if [[ "${WIREPROXY_WAS_ACTIVE}" == true ]] &&
        systemctl is-active --quiet wireproxy.service; then
        success "Previous WireProxy service restored."
    else
        warn "Previous services could not be restored automatically; re-run the installer to retry."
    fi

    ROLLBACK_NEEDED=false
}

normalize_version() {
    local value="${1#v}"

    if [[ ! "$value" =~ ^[0-9][0-9A-Za-z._-]*$ ]]; then
        return 1
    fi

    printf '%s' "$value"
}

fetch_release_json() {
    local repo="$1" tag="$2" url

    if [[ "$tag" == "latest" ]]; then
        url="https://api.github.com/repos/${repo}/releases/latest"
    else
        url="https://api.github.com/repos/${repo}/releases/tags/${tag}"
    fi

    curl -fsSL \
        --connect-timeout 10 \
        --max-time 30 \
        --retry 3 \
        "$url"
}

release_tag() {
    printf '%s\n' "$1" | jq -r '.tag_name // empty'
}

is_elf_executable() {
    local type

    type=$(file -b "$1" 2>/dev/null) || return 1

    [[ "$type" == ELF*executable* ]]
}

# --------------------------
# Command runner
# --------------------------
spinner() {
    local pid=$1
    local delay=0.1
    local spinstr='|/-\'

    # No spinner when output is not a terminal; wait() in run_cmd still blocks.
    [[ -t 1 ]] || return 0

    while kill -0 "$pid" 2>/dev/null; do
        local temp=${spinstr#?}
        printf " [%c]  " "$spinstr"
        spinstr=$temp${spinstr%"$temp"}
        sleep "$delay"
        printf "\b\b\b\b\b\b"
    done

    printf "    \b\b\b\b"
}

run_cmd() {
    local msg="$1"
    shift

    local output_file
    output_file=$(mktemp)
    RUN_CMD_OUTPUT="$output_file"

    printf '%s➜%s %s ... ' "$BLUE" "$RESET" "$msg"

    "$@" >"$output_file" 2>&1 &
    local pid=$!

    spinner "$pid"

    local exit_code=0

    if wait "$pid"; then
        echo -e "${GREEN}Done${RESET}"
        rm -f "$output_file"
        RUN_CMD_OUTPUT=""
        return 0
    else
        exit_code=$?
        echo -e "${RED}Failed${RESET}"

        echo
        echo -e "${YELLOW}Command output:${RESET}"
        tail -n 30 "$output_file" || true

        rm -f "$output_file"
        RUN_CMD_OUTPUT=""
        exit "$exit_code"
    fi
}

# --------------------------
# Root & environment checks
# --------------------------
STEP="Pre-flight validation checks"

if [[ $EUID -ne 0 ]]; then
    error "Please run this script as root."
    exit 1
fi

if ! command -v apt >/dev/null 2>&1; then
    error "This script supports Debian/Ubuntu-based systems only."
    exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
    error "systemd is not available on this system."
    exit 1
fi

if [[ ! -d /run/systemd/system ]]; then
    error "systemd does not appear to be running (required for install and uninstall)."
    exit 1
fi

# Prevent two concurrent runs from corrupting the same files.
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        error "Another instance of the installer is already running."
        exit 1
    fi
fi

# --------------------------
# Architecture normalization
# --------------------------
ARCH=$(uname -m)

case "$ARCH" in
    x86_64)
        WGCF_ARCH="amd64"
        WIREPROXY_ARCH="linux_amd64"
        ;;
    aarch64|arm64)
        WGCF_ARCH="arm64"
        WIREPROXY_ARCH="linux_arm64"
        ;;
    armv7l|armv8l)
        WGCF_ARCH="armv7"
        WIREPROXY_ARCH="linux_arm"
        ;;
    *)
        error "Unsupported architecture: $ARCH"
        exit 1
        ;;
esac

# --------------------------
# Normalize ACTION
# --------------------------
ACTION="${ACTION:-}"

case "$ACTION" in
    "")
        ;;
    1|install|update|reconfigure)
        ACTION="install"
        ;;
    2|uninstall)
        ACTION="uninstall"
        ;;
    *)
        error "Invalid ACTION: ${ACTION} (expected install or uninstall)."
        exit 1
        ;;
esac

# --------------------------
# Existing installation detection
# --------------------------
welcome_banner

if [[ "$ACTION" == "uninstall" ]] && ! existing_installation; then
    error "No existing installation found to uninstall."
    exit 1
fi

if existing_installation; then

    HAD_INSTALLATION=true

    warn "An existing WireProxy setup was found."

    if [[ "$ACTION" == "uninstall" ]]; then
        CHOICE=2
    elif [[ "$ACTION" == "install" ]]; then
        CHOICE=1
    else
        echo -e "1) ${GREEN}Update / Reconfigure${RESET}"
        echo -e "2) ${RED}Uninstall WireProxy & WGCF${RESET}"
        echo

        if ! read_tty -rp "Select an option [1-2]: " CHOICE; then
            error "No terminal available; set ACTION=install or ACTION=uninstall."
            exit 1
        fi

        if [[ "$CHOICE" != "1" && "$CHOICE" != "2" ]]; then
            error "Invalid option: ${CHOICE}"
            exit 1
        fi
    fi

    echo

    if [[ "$CHOICE" == "2" ]]; then

        if [[ "${FORCE_UNINSTALL:-0}" != "1" ]]; then
            if ! read_tty -rp "Really remove WireProxy, WGCF and all configuration? [y/N]: " CONFIRM; then
                error "No terminal available; set FORCE_UNINSTALL=1 to uninstall non-interactively."
                exit 1
            fi

            if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
                info "Uninstall cancelled."
                exit 0
            fi
        fi

        STEP="Uninstalling software stack"

        section_header "Starting uninstallation process"

        # Back up the WARP account before deleting it.
        backup_account

        # Stop and disable all related services.
        systemctl disable --now wireproxy-watcher.timer \
            >/dev/null 2>&1 || true

        systemctl disable --now wireproxy-watcher.service \
            >/dev/null 2>&1 || true

        systemctl disable --now wireproxy.service \
            >/dev/null 2>&1 || true

        # Remove systemd files.
        run_cmd "Removing systemd service files" \
            rm -f "$SERVICE_FILE" "$WATCHER_SERVICE" "$WATCHER_TIMER"

        run_cmd "Reloading systemd daemon" systemctl daemon-reload

        # Remove binaries.
        if [[ -f "$WIREPROXY_BIN" || -f "${WIREPROXY_BIN}.new" ]]; then
            run_cmd "Removing WireProxy binary" \
                rm -f "$WIREPROXY_BIN" "${WIREPROXY_BIN}.new"
        fi

        if [[ -f "$WGCF_BIN" || -f "${WGCF_BIN}.new" ]]; then
            run_cmd "Removing WGCF binary" \
                rm -f "$WGCF_BIN" "${WGCF_BIN}.new"
        fi

        # Remove configuration and private keys.
        if [[ -d "$CONFIG_DIR" ]]; then
            run_cmd "Removing configuration files and keys" \
                rm -rf "$CONFIG_DIR"
        fi

        if id -u "$WIREPROXY_USER" >/dev/null 2>&1; then
            userdel "$WIREPROXY_USER" >/dev/null 2>&1 || true
            groupdel "$WIREPROXY_USER" >/dev/null 2>&1 || true
        fi

        echo
        line
        success "WireProxy, WGCF, services and configurations removed."
        line

        exit 0
    fi
fi

# --------------------------
# Welcome
# --------------------------
info "This installer will set up:"
echo
printf '  %s✔%s WGCF (Cloudflare WARP CLI)\n' "$GREEN" "$RESET"
printf '  %s✔%s Free Cloudflare WARP account\n' "$GREEN" "$RESET"
printf '  %s✔%s WireProxy (WireGuard SOCKS5 proxy)\n' "$GREEN" "$RESET"
printf '  %s✔%s IPv4-only WARP tunnel\n' "$GREEN" "$RESET"
printf '  %s✔%s systemd auto-start service\n' "$GREEN" "$RESET"
printf '  %s✔%s Persistent tunnel health watcher\n' "$GREEN" "$RESET"
printf '  %s✔%s Automatic recovery on connection failure\n' "$GREEN" "$RESET"
echo

if have_tty; then
    read_tty -rp "Press ENTER to continue..." || true
fi

echo

# --------------------------
# Preserve existing port on update
# --------------------------
if [[ -f "$WIREPROXY_CONFIG" ]]; then
    EXISTING_PORT=$(
        sed -n \
            's/^[[:space:]]*BindAddress[[:space:]]*=[[:space:]]*127\.0\.0\.1:\([0-9][0-9]*\).*$/\1/p' \
            "$WIREPROXY_CONFIG" | sed -n '1p'
    )

    if validate_port "$EXISTING_PORT"; then
        DEFAULT_PORT=$((10#$EXISTING_PORT))
    fi
fi

# --------------------------
# Ask SOCKS5 port
# --------------------------
if [[ -n "${SOCKS_PORT:-}" ]]; then

    if ! validate_port "$SOCKS_PORT"; then
        error "Invalid SOCKS_PORT: ${SOCKS_PORT} (expected 1024-65535)."
        exit 1
    fi

    SOCKS_PORT=$((10#$SOCKS_PORT))

else

    while true; do

        if ! read_tty -rp "Enter local SOCKS5 port [default: ${DEFAULT_PORT}]: " \
            SOCKS_PORT; then
            error "No input available; set SOCKS_PORT to run non-interactively."
            exit 1
        fi

        SOCKS_PORT=${SOCKS_PORT:-$DEFAULT_PORT}

        if validate_port "$SOCKS_PORT"; then
            SOCKS_PORT=$((10#$SOCKS_PORT))
            break
        fi

        error "Invalid port. Enter a number between 1024 and 65535."

    done

fi

success "Using SOCKS5 port: ${SOCKS_PORT}"
echo

# --------------------------
# Stop old services during update
# --------------------------
STEP="Preparing existing installation"

if systemctl is-active --quiet wireproxy.service; then
    WIREPROXY_WAS_ACTIVE=true
fi

if systemctl is-active --quiet wireproxy-watcher.service; then
    WATCHER_WAS_ACTIVE=true
fi

if [[ "$HAD_INSTALLATION" == true ]]; then
    ROLLBACK_NEEDED=true
fi

systemctl disable --now wireproxy-watcher.timer \
    >/dev/null 2>&1 || true

systemctl stop wireproxy-watcher.service \
    >/dev/null 2>&1 || true

systemctl stop wireproxy.service \
    >/dev/null 2>&1 || true

# --------------------------
# Install dependencies
# --------------------------
STEP="Installing baseline dependencies"

section_header "Installing dependencies"

run_cmd "Updating package lists" \
    env DEBIAN_FRONTEND=noninteractive apt-get update

run_cmd "Installing essential packages" \
    env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get install -y curl tar ca-certificates ncurses-bin file iproute2 jq

# Ensure the selected port is free before deploying anything.
STEP="Checking SOCKS5 port availability"

if ! command -v ss >/dev/null 2>&1; then
    warn "ss is not available; skipping port availability check."
elif ! SS_OUTPUT=$(ss -ltnH "sport = :${SOCKS_PORT}" 2>&1); then
    warn "Unable to check port ${SOCKS_PORT}: ${SS_OUTPUT}"
elif [[ -n "$SS_OUTPUT" ]]; then
    error "TCP port ${SOCKS_PORT} is already in use. Choose another port."
    exit 1
fi

# --------------------------
# Prepare temporary directory
# --------------------------
STEP="Preparing installation workspace"

TMP_DIR=$(mktemp -d)
BACKUP_DIR="${TMP_DIR}/backup"
mkdir -p "$BACKUP_DIR"

# Dedicated unprivileged account for the proxy service.
if ! getent group "$WIREPROXY_USER" >/dev/null 2>&1; then
    run_cmd "Creating WireProxy system group" \
        groupadd --system "$WIREPROXY_USER"
fi

if ! id -u "$WIREPROXY_USER" >/dev/null 2>&1; then
    run_cmd "Creating WireProxy system user" \
        useradd --system --gid "$WIREPROXY_USER" --no-create-home \
        --shell "$(command -v nologin || printf /bin/false)" \
        "$WIREPROXY_USER"
fi

install -d -m 750 -o root -g "$WIREPROXY_USER" "$CONFIG_DIR"

# --------------------------
# Install WGCF
# --------------------------
STEP="Fetching and deploying WGCF binary"

section_header "Installing WGCF"

WGCF_RELEASE_JSON=""

if [[ -n "${WGCF_VERSION:-}" ]]; then

    if ! WGCF_VERSION=$(normalize_version "$WGCF_VERSION"); then
        error "Invalid WGCF_VERSION."
        exit 1
    fi

    info "Using pinned WGCF version: v${WGCF_VERSION}"

else

    if ! WGCF_RELEASE_JSON=$(fetch_release_json ViRb3/wgcf latest); then
        error "Failed to fetch WGCF release information."
        exit 1
    fi

    WGCF_TAG=$(release_tag "$WGCF_RELEASE_JSON")
    WGCF_VERSION="${WGCF_TAG#v}"

    if [[ -z "$WGCF_VERSION" ]]; then
        error "Failed to determine latest WGCF version."
        exit 1
    fi

    info "Latest WGCF version: v${WGCF_VERSION}"

fi

if [[ -z "${WGCF_TAG:-}" ]]; then
    WGCF_TAG="v${WGCF_VERSION}"
fi

# Always fetch release metadata so the checksum is verified, pinned or not.
if [[ -z "$WGCF_RELEASE_JSON" ]]; then
    if ! WGCF_RELEASE_JSON=$(fetch_release_json ViRb3/wgcf "$WGCF_TAG"); then
        error "Failed to fetch WGCF release information for ${WGCF_TAG}."
        exit 1
    fi
fi

WGCF_ASSET="wgcf_${WGCF_VERSION}_linux_${WGCF_ARCH}"
WGCF_URL="https://github.com/ViRb3/wgcf/releases/download/${WGCF_TAG}/${WGCF_ASSET}"

# Download
run_cmd "Downloading WGCF" \
    curl -fsSL --proto '=https' --tlsv1.2 \
    --connect-timeout 10 --retry 3 --retry-delay 2 \
    -o "${TMP_DIR}/wgcf" "$WGCF_URL"

# Verify download
if [[ ! -s "${TMP_DIR}/wgcf" ]]; then
    error "WGCF download failed or produced an empty file."
    exit 1
fi

# Verify checksum
WGCF_DIGEST=$(github_asset_digest "$WGCF_RELEASE_JSON" "$WGCF_ASSET")
verify_sha256 "${TMP_DIR}/wgcf" "$WGCF_DIGEST"

# Verify executable format
if ! is_elf_executable "${TMP_DIR}/wgcf"; then
    error "Downloaded WGCF file is not a valid Linux executable."
    exit 1
fi

# Stage binary beside destination for atomic replacement
backup_file "$WGCF_BIN"

run_cmd "Preparing WGCF binary" \
    install -m 0755 "${TMP_DIR}/wgcf" "${WGCF_BIN}.new"

# Atomic deployment
run_cmd "Deploying WGCF binary" \
    mv -f "${WGCF_BIN}.new" "$WGCF_BIN"

success "WGCF installed."

# --------------------------
# Register / reuse WARP account
# --------------------------
STEP="Registering WARP account"

section_header "Setting up Cloudflare WARP account"

cd "$CONFIG_DIR"

# Restrict permissions on newly generated keys for this section.
umask 077

NEW_REGISTRATION=false

if [[ -f wgcf-account.toml ]]; then

    warn "Existing WARP account detected."

    REUSE="${WARP_REUSE:-}"
    REUSE="${REUSE,,}"

    if [[ -z "$REUSE" ]]; then
        if have_tty; then
            read_tty -rp "Reuse existing account? [Y/n]: " REUSE || true
            REUSE="${REUSE,,}"
        else
            info "No terminal available; reusing the existing WARP account."
            REUSE="yes"
        fi
    fi

    case "$REUSE" in
        ""|y|yes|true|1)
            REUSE="yes"
            ;;
        n|no|false|0)
            REUSE="no"
            ;;
        *)
            error "Invalid WARP_REUSE: ${REUSE} (expected yes or no)."
            exit 1
            ;;
    esac

    if [[ "$REUSE" == "no" ]]; then

        info "Removing old WARP account."

        # Keep a durable copy before deleting the old identity.
        backup_account
        backup_file wgcf-account.toml
        backup_file wgcf-profile.conf

        rm -f wgcf-account.toml wgcf-profile.conf

        printf '\n'
        "$WGCF_BIN" register --accept-tos
        printf '\n'

        success "New WARP account registered."

        NEW_REGISTRATION=true

    else

        info "Reusing existing WARP account."

    fi

else

    printf '\n'
    "$WGCF_BIN" register --accept-tos
    printf '\n'

    success "WARP account registered."

    NEW_REGISTRATION=true

fi

if [[ "$NEW_REGISTRATION" == true ]]; then
    info "Waiting for Cloudflare network propagation..."
    sleep 3
fi

# Protect account credentials.
if [[ -f wgcf-account.toml ]]; then
    chmod 600 wgcf-account.toml
fi

# --------------------------
# Generate WireGuard profile
# --------------------------
STEP="Generating WGCF profile"

section_header "Generating WireGuard profile"

backup_file "$WGCF_PROFILE"

rm -f "$WGCF_PROFILE"

"$WGCF_BIN" generate

if [[ ! -s "$WGCF_PROFILE" ]]; then
    error "Failed to generate WGCF profile."
    exit 1
fi

chmod 600 "$WGCF_PROFILE"

success "WireGuard profile generated."

# --------------------------
# Install WireProxy
# --------------------------
STEP="Fetching and deploying WireProxy binary"

section_header "Installing WireProxy"

WIREPROXY_RELEASE_JSON=""

if [[ -n "${WIREPROXY_VERSION:-}" ]]; then

    if ! WIREPROXY_VERSION=$(normalize_version "$WIREPROXY_VERSION"); then
        error "Invalid WIREPROXY_VERSION."
        exit 1
    fi

    info "Using pinned WireProxy version: v${WIREPROXY_VERSION}"

else

    if ! WIREPROXY_RELEASE_JSON=$(fetch_release_json windtf/wireproxy latest); then
        error "Failed to fetch WireProxy release information."
        exit 1
    fi

    WIREPROXY_TAG=$(release_tag "$WIREPROXY_RELEASE_JSON")
    WIREPROXY_VERSION="${WIREPROXY_TAG#v}"

    if [[ -z "$WIREPROXY_VERSION" ]]; then
        error "Failed to determine latest WireProxy version."
        exit 1
    fi

    info "Latest WireProxy version: v${WIREPROXY_VERSION}"

fi

if [[ -z "${WIREPROXY_TAG:-}" ]]; then
    WIREPROXY_TAG="v${WIREPROXY_VERSION}"
fi

# Always fetch release metadata so the checksum is verified, pinned or not.
if [[ -z "$WIREPROXY_RELEASE_JSON" ]]; then
    if ! WIREPROXY_RELEASE_JSON=$(fetch_release_json windtf/wireproxy "$WIREPROXY_TAG"); then
        error "Failed to fetch WireProxy release information for ${WIREPROXY_TAG}."
        exit 1
    fi
fi

WIREPROXY_ASSET="wireproxy_${WIREPROXY_ARCH}.tar.gz"
WIREPROXY_URL="https://github.com/windtf/wireproxy/releases/download/${WIREPROXY_TAG}/${WIREPROXY_ASSET}"

mkdir -p "${TMP_DIR}/wireproxy"

run_cmd "Downloading WireProxy" \
    curl -fsSL --proto '=https' --tlsv1.2 \
    --connect-timeout 10 --retry 3 --retry-delay 2 \
    -o "${TMP_DIR}/wireproxy.tar.gz" "$WIREPROXY_URL"

# Verify download
if [[ ! -s "${TMP_DIR}/wireproxy.tar.gz" ]]; then
    error "WireProxy download failed or produced an empty file."
    exit 1
fi

# Verify checksum
WIREPROXY_DIGEST=$(github_asset_digest "$WIREPROXY_RELEASE_JSON" "$WIREPROXY_ASSET")
verify_sha256 "${TMP_DIR}/wireproxy.tar.gz" "$WIREPROXY_DIGEST"

run_cmd "Extracting WireProxy" \
    tar --no-same-owner --no-same-permissions -xzf "${TMP_DIR}/wireproxy.tar.gz" -C "${TMP_DIR}/wireproxy"

WIREPROXY_FOUND=$(
    find "${TMP_DIR}/wireproxy" -type f -name wireproxy -print -quit
)

if [[ -z "$WIREPROXY_FOUND" ]]; then
    error "WireProxy binary not found in downloaded archive."
    exit 1
fi

if ! is_elf_executable "$WIREPROXY_FOUND"; then
    error "Downloaded WireProxy file is not a valid Linux executable."
    exit 1
fi

# Stage beside the destination so the final replacement is atomic.
backup_file "$WIREPROXY_BIN"

run_cmd "Installing WireProxy binary" \
    install -m 0755 "$WIREPROXY_FOUND" "${WIREPROXY_BIN}.new"

# Atomic replacement: the previous binary remains intact if installation fails.
run_cmd "Deploying WireProxy binary" \
    mv -f "${WIREPROXY_BIN}.new" "$WIREPROXY_BIN"

success "WireProxy installed."

# --------------------------
# Extract WARP connection data
# --------------------------
STEP="Extracting WireGuard profile parameters"

PRIVATE_KEY=$(
    sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
        "$WGCF_PROFILE" | sed -n '1p'
)

ADDRESS_LINES=$(
    sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$WGCF_PROFILE"
)

read -ra ADDRESS_TOKENS <<< "$(printf '%s' "$ADDRESS_LINES" | tr ',\n' '  ')"

ADDRESS=""
IPV4_CIDR='^((25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})\.){3}(25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})/([0-9]|[12][0-9]|3[0-2])$'

for token in "${ADDRESS_TOKENS[@]}"; do
    if [[ "$token" =~ $IPV4_CIDR ]]; then
        ADDRESS="$token"
        break
    fi
done

PUBLIC_KEY=$(
    sed -n 's/^[[:space:]]*PublicKey[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
        "$WGCF_PROFILE" | sed -n '1p'
)

ENDPOINT=$(
    sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
        "$WGCF_PROFILE" | sed -n '1p'
)

if [[ -z "$PRIVATE_KEY" ||
      -z "$ADDRESS" ||
      -z "$PUBLIC_KEY" ||
      -z "$ENDPOINT" ]]; then

    error "Failed to parse required fields from WGCF profile."
    exit 1
fi

# --------------------------
# Create WireProxy config
# --------------------------
STEP="Creating WireProxy backend configuration"

section_header "Creating IPv4-only WireProxy config"

cat > "${WIREPROXY_CONFIG}.new" <<EOF
[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = ${ADDRESS}
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = ${PUBLIC_KEY}
AllowedIPs = 0.0.0.0/0
Endpoint = ${ENDPOINT}
PersistentKeepalive = 25

[Socks5]
BindAddress = 127.0.0.1:${SOCKS_PORT}
EOF

chmod 640 "${WIREPROXY_CONFIG}.new"
chown root:"$WIREPROXY_USER" "${WIREPROXY_CONFIG}.new"

success "WireProxy configuration created."

# --------------------------
# Create persistent health watcher
# --------------------------
STEP="Generating persistent health watcher"

section_header "Creating tunnel health watcher"

cat > "${HEALTH_CHECK_SCRIPT}.new" <<EOF
#!/usr/bin/env bash

set -u

SOCKS_PORT="${SOCKS_PORT}"
CHECK_URL="https://www.cloudflare.com/cdn-cgi/trace"
INTERVAL=60
MAX_INTERVAL=600
FAILURES=0

check_warp() {
    local response

    response=\$(curl -fsS \\
        --connect-timeout 3 \\
        --max-time 8 \\
        --socks5-hostname "127.0.0.1:\${SOCKS_PORT}" \\
        "\${CHECK_URL}" 2>/dev/null) || return 1

    grep -qxE 'warp=(on|plus)' <<< "\$response"
}

if [[ "\${1:-}" == "--check" ]]; then
    check_warp
    exit \$?
fi

log() {
    logger -p daemon.warning -t wireproxy-watcher "\$1"
}

log_err() {
    logger -p daemon.err -t wireproxy-watcher "\$1"
}

while true; do

    if check_warp; then

        FAILURES=0
        INTERVAL=60

    else

        FAILURES=\$((FAILURES + 1))

        if (( FAILURES >= 3 )); then

            log "WARP health check failed \${FAILURES} times. Restarting WireProxy."

            if systemctl restart wireproxy; then

                RECOVERED=false

                for _ in {1..5}; do

                    sleep 3

                    if check_warp; then
                        RECOVERED=true
                        break
                    fi

                done

                if [[ "\$RECOVERED" == true ]]; then

                    FAILURES=0
                    INTERVAL=60

                else

                    log_err "WARP connection remains unhealthy after restart."

                    INTERVAL=\$(( INTERVAL * 2 ))
                    (( INTERVAL > MAX_INTERVAL )) && INTERVAL=\$MAX_INTERVAL

                fi

            else

                log_err "Failed to restart WireProxy."

                INTERVAL=\$(( INTERVAL * 2 ))
                (( INTERVAL > MAX_INTERVAL )) && INTERVAL=\$MAX_INTERVAL

            fi

            FAILURES=0

        fi

    fi

    sleep "\$INTERVAL"

done
EOF

chmod 755 "${HEALTH_CHECK_SCRIPT}.new"
chown root:root "${HEALTH_CHECK_SCRIPT}.new"
mv -f "${HEALTH_CHECK_SCRIPT}.new" "$HEALTH_CHECK_SCRIPT"

# Restore the default umask after generating secrets.
umask 022

success "Persistent health watcher created."

# --------------------------
# Validate WireProxy config
# --------------------------
STEP="Validating WireProxy configuration"

section_header "Validating configuration"

if ! VALIDATION_OUTPUT=$("$WIREPROXY_BIN" -c "${WIREPROXY_CONFIG}.new" -n 2>&1); then

    error "Generated WireProxy configuration is invalid:"
    printf '%s\n' "$VALIDATION_OUTPUT"
    exit 1
fi

backup_file "$WIREPROXY_CONFIG"
mv -f "${WIREPROXY_CONFIG}.new" "$WIREPROXY_CONFIG"

# wireproxy.conf now holds the key; drop the intermediate profile copy.
rm -f "$WGCF_PROFILE"

success "WireProxy configuration validated."

# --------------------------
# Create WireProxy systemd service
# --------------------------
STEP="Deploying WireProxy systemd service"

section_header "Creating WireProxy service"

backup_file "$SERVICE_FILE"
backup_file "$WATCHER_SERVICE"

cat > "${SERVICE_FILE}.new" <<EOF
[Unit]
Description=WireProxy WARP connection
Wants=network-online.target
After=network-online.target

StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=${WIREPROXY_USER}
Group=${WIREPROXY_USER}
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=true
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallFilter=@system-service
SystemCallArchitectures=native
ProcSubset=pid
ProtectProc=invisible
UMask=0077

ExecStart=${WIREPROXY_BIN} -c ${WIREPROXY_CONFIG}

Restart=always
RestartSec=5
TimeoutStopSec=10

LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

chmod 644 "${SERVICE_FILE}.new"
mv -f "${SERVICE_FILE}.new" "$SERVICE_FILE"

# --------------------------
# Create persistent watcher systemd service
# --------------------------
STEP="Deploying health watcher systemd service"

cat > "${WATCHER_SERVICE}.new" <<EOF
[Unit]
Description=WireProxy WARP Health Watcher
Wants=network-online.target wireproxy.service
After=network-online.target wireproxy.service

StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
User=root
ExecStart=${HEALTH_CHECK_SCRIPT}

Restart=always
RestartSec=10
TimeoutStopSec=10

NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=true
SystemCallArchitectures=native

StandardOutput=null
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

# Remove obsolete timer-based watcher.
rm -f "$WATCHER_TIMER"

chmod 644 "${WATCHER_SERVICE}.new"
mv -f "${WATCHER_SERVICE}.new" "$WATCHER_SERVICE"

# --------------------------
# Reload and enable services
# --------------------------
STEP="Reloading systemd units"

section_header "Reloading background services"

run_cmd "Reloading systemd daemon" systemctl daemon-reload

# --------------------------
# Final startup and validation
# --------------------------
STEP="Verifying tunnel startup and connectivity"

section_header "Starting and verifying WARP tunnel"

printf '%s➜%s Starting WireProxy ... ' "$BLUE" "$RESET"

if systemctl start wireproxy.service; then
    echo -e "${GREEN}Started${RESET}"
else
    echo -e "${RED}Failed${RESET}"
    error "Failed to start WireProxy service."
    exit 1
fi

info "Waiting for WARP tunnel connectivity..."

VALIDATED=false

for attempt in {1..20}; do

    if "$HEALTH_CHECK_SCRIPT" --check; then
        VALIDATED=true
        break
    fi

    if [[ "$attempt" -lt 20 ]]; then
        sleep 3
    fi

done

if [[ "$VALIDATED" == false ]]; then

    echo
    error "WARP connection could not be verified."

    info "WireProxy service status:"
    systemctl status wireproxy.service --no-pager || true

    info "Recent WireProxy logs:"
    journalctl -u wireproxy.service -n 25 --no-pager || true

    exit 1
fi

success "WARP tunnel connectivity verified."

# Enable only after the tunnel has been verified.
STEP="Enabling systemd services"

run_cmd "Enabling WireProxy service" systemctl enable wireproxy.service

run_cmd "Enabling persistent health watcher" \
    systemctl enable wireproxy-watcher.service

# --------------------------
# Start persistent watcher
# --------------------------
STEP="Starting persistent health watcher"

run_cmd "Starting health watcher" \
    systemctl start wireproxy-watcher.service

if ! systemctl is-active --quiet wireproxy-watcher.service; then
    error "Health watcher failed to start."
    exit 1
fi

success "Persistent health watcher is active."

INSTALL_COMPLETE=true

# --------------------------
# Final output
# --------------------------
STEP="Finalizing installation"

printf 'wgcf=%s\nwireproxy=%s\n' "$WGCF_VERSION" "$WIREPROXY_VERSION" > "$MARKER_FILE" 2>/dev/null || true
chmod 644 "$MARKER_FILE" 2>/dev/null || true

clear_screen
line

echo -e "${GREEN}${BOLD}WARP Setup Completed Successfully!${RESET}"

echo
line

echo -e "${WHITE}${BOLD}SOCKS5 Details${RESET}"
echo

printf '  %sAddress:%s 127.0.0.1\n' "$CYAN" "$RESET"
printf '  %sPort:%s    %s\n' "$CYAN" "$RESET" "$SOCKS_PORT"
printf '  %sProtocol:%s SOCKS5\n' "$CYAN" "$RESET"

echo
line

echo -e "${WHITE}${BOLD}Service Status${RESET}"
echo

printf '  %sWireProxy:%s ' "$CYAN" "$RESET"
systemctl is-active wireproxy.service || true

printf '  %sWatcher:%s   ' "$CYAN" "$RESET"
systemctl is-active wireproxy-watcher.service || true

echo
line

echo -e "${WHITE}${BOLD}Useful Management Commands${RESET}"
echo

printf '  %ssystemctl status wireproxy%s\n' "$YELLOW" "$RESET"
printf '  %ssystemctl restart wireproxy%s\n' "$YELLOW" "$RESET"
printf '  %ssystemctl status wireproxy-watcher%s\n' "$YELLOW" "$RESET"
printf '  %ssystemctl restart wireproxy-watcher%s\n' "$YELLOW" "$RESET"
printf '  %sjournalctl -u wireproxy -f%s\n' "$YELLOW" "$RESET"
printf '  %sjournalctl -t wireproxy-watcher -f%s\n' "$YELLOW" "$RESET"
printf '  %sjournalctl -u wireproxy-watcher -p warning%s\n' "$YELLOW" "$RESET"

echo
line

echo -e "${GREEN}Everything is installed and connectivity has been verified.${RESET}"
echo

STEP=""
