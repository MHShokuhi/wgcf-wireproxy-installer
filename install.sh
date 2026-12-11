#!/usr/bin/env bash

set -euo pipefail

# =====================================================
# WGCF + WireProxy Installer
# =====================================================
#
# Optional non-interactive overrides:
#   SOCKS_PORT=40000
#   ACTION=install|uninstall
#   WARP_REUSE=yes|no
#   FORCE_UNINSTALL=1
#   WGCF_VERSION=2.2.25
#   WIREPROXY_VERSION=<exact release tag>
#
# =====================================================

# --------------------------
# Colors
# --------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
BOLD='\033[1m'
RESET='\033[0m'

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

HEALTH_CHECK_SCRIPT="${CONFIG_DIR}/wireproxy-watcher.sh"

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
        echo "Fix the structural issue and re-run the script."
    fi

    exit "$exit_code"
}

cleanup_tmp() {
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "$TMP_DIR" || true
    fi
}

trap cleanup_error ERR
trap cleanup_tmp EXIT

# Restrict permissions on newly generated keys and configs.
umask 077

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
read_tty() {
    if [[ -e /dev/tty ]]; then
        read "$@" </dev/tty
    else
        read "$@"
    fi
}

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] &&
        (( 10#$port >= 1024 && 10#$port <= 65535 ))
}

existing_installation() {
    [[ -f "$SERVICE_FILE" ||
       -f "$WATCHER_SERVICE" ||
       -f "$WATCHER_TIMER" ||
       -f "$WIREPROXY_BIN" ]]
}

# Extract the sha256 digest of a release asset from GitHub's release JSON.
github_asset_digest() {
    local json="$1" asset="$2"

    printf '%s\n' "$json" | awk -v want="$asset" '
        /"name"[[:space:]]*:/ {
            value = $0
            sub(/.*"name"[[:space:]]*:[[:space:]]*"/, "", value)
            sub(/".*/, "", value)
            current = value
        }
        /"digest"[[:space:]]*:/ && current == want {
            value = $0
            sub(/.*"digest"[[:space:]]*:[[:space:]]*"/, "", value)
            sub(/".*/, "", value)
            print value
            exit
        }
    '
}

verify_sha256() {
    local file="$1" digest="${2:-}" expected actual

    if [[ "$digest" != sha256:* ]]; then
        warn "No SHA256 digest available for $(basename "$file"); skipping verification."
        return 0
    fi

    expected="${digest#sha256:}"
    actual=$(sha256sum "$file" | awk '{print $1}')

    if [[ "$actual" != "$expected" ]]; then
        error "SHA256 mismatch for $(basename "$file")."
        return 1
    fi

    success "Checksum verified for $(basename "$file")."
}

# --------------------------
# Command runner
# --------------------------
spinner() {
    local pid=$1
    local delay=0.1
    local spinstr='|/-\'

    while ps -p "$pid" >/dev/null 2>&1; do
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

    printf '%s➜%s %s ... ' "$BLUE" "$RESET" "$msg"

    "$@" >"$output_file" 2>&1 &
    local pid=$!

    spinner "$pid"

    local exit_code=0

    if wait "$pid"; then
        echo -e "${GREEN}Done${RESET}"
        rm -f "$output_file"
        return 0
    else
        exit_code=$?
        echo -e "${RED}Failed${RESET}"

        echo
        echo -e "${YELLOW}Command output:${RESET}"
        tail -n 30 "$output_file" || true

        rm -f "$output_file"
        return "$exit_code"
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

if ! id nobody >/dev/null 2>&1 || ! getent group nogroup >/dev/null 2>&1; then
    error "Required nobody:nogroup account/group not found."
    exit 1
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
# Existing installation detection
# --------------------------
if [[ "${ACTION:-}" =~ ^(uninstall|2)$ ]] && ! existing_installation; then
    error "No existing installation found to uninstall."
    exit 1
fi

if existing_installation; then

    welcome_banner

    warn "An existing WireProxy setup was found."

    echo -e "1) ${GREEN}Update / Reconfigure${RESET}"
    echo -e "2) ${RED}Uninstall WireProxy & WGCF${RESET}"
    echo

    CHOICE="${ACTION:-}"

    case "$CHOICE" in
        1|install|update|reconfigure)
            CHOICE=1
            ;;
        2|uninstall)
            CHOICE=2
            ;;
        "")
            read_tty -rp "Select an option [1-2]: " CHOICE

            if [[ "$CHOICE" != "1" && "$CHOICE" != "2" ]]; then
                error "Invalid option: ${CHOICE}"
                exit 1
            fi
            ;;
        *)
            error "Invalid ACTION: ${CHOICE}"
            exit 1
            ;;
    esac

    echo

    if [[ "$CHOICE" == "2" ]]; then

        if [[ "${FORCE_UNINSTALL:-0}" != "1" ]]; then
            read_tty -rp "Really remove WireProxy, WGCF and all configuration? [y/N]: " CONFIRM

            if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
                info "Uninstall cancelled."
                exit 0
            fi
        fi

        STEP="Uninstalling software stack"

        section_header "Starting uninstallation process"

        # Back up the WARP account before deleting it.
        if [[ -f "${CONFIG_DIR}/wgcf-account.toml" ]]; then
            ACCOUNT_BACKUP="/root/wgcf-account.$(date +%Y%m%d-%H%M%S).toml"
            install -m 600 "${CONFIG_DIR}/wgcf-account.toml" "$ACCOUNT_BACKUP"
            info "WARP account backed up to ${ACCOUNT_BACKUP}"
        fi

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
        if [[ -f "$WIREPROXY_BIN" ]]; then
            run_cmd "Removing WireProxy binary" rm -f "$WIREPROXY_BIN"
        fi

        if [[ -f "$WGCF_BIN" ]]; then
            run_cmd "Removing WGCF binary" rm -f "$WGCF_BIN"
        fi

        # Remove configuration and private keys.
        if [[ -d "$CONFIG_DIR" ]]; then
            run_cmd "Removing configuration files and keys" \
                rm -rf "$CONFIG_DIR"
        fi

        systemctl reset-failed wireproxy.service wireproxy-watcher.service \
            wireproxy-watcher.timer >/dev/null 2>&1 || true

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
welcome_banner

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

if [[ -e /dev/tty ]]; then
    read_tty -rp "Press ENTER to continue..."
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

    if [[ "$EXISTING_PORT" =~ ^[0-9]{1,5}$ ]] &&
       (( 10#$EXISTING_PORT >= 1024 && 10#$EXISTING_PORT <= 65535 )); then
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

systemctl disable --now wireproxy-watcher.timer \
    >/dev/null 2>&1 || true

systemctl stop wireproxy-watcher.service \
    >/dev/null 2>&1 || true

systemctl stop wireproxy.service \
    >/dev/null 2>&1 || true

# Ensure the selected port is free before deploying anything.
STEP="Checking SOCKS5 port availability"

if command -v ss >/dev/null 2>&1; then
    if [[ -n "$(ss -ltnH "sport = :${SOCKS_PORT}" 2>/dev/null || true)" ]]; then
        error "TCP port ${SOCKS_PORT} is already in use. Choose another port."
        exit 1
    fi
fi

# --------------------------
# Install dependencies
# --------------------------
STEP="Installing baseline dependencies"

section_header "Installing dependencies"

run_cmd "Updating package lists" \
    env DEBIAN_FRONTEND=noninteractive apt-get update

run_cmd "Installing essential packages" \
    env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get install -y curl wget tar ca-certificates ncurses-bin file iproute2

# --------------------------
# Prepare temporary directory
# --------------------------
STEP="Preparing installation workspace"

TMP_DIR=$(mktemp -d)

mkdir -p "$CONFIG_DIR"
chmod 755 "$CONFIG_DIR"

# --------------------------
# Install WGCF
# --------------------------
STEP="Fetching and deploying WGCF binary"

section_header "Installing WGCF"

WGCF_RELEASE_JSON=""

if [[ -n "${WGCF_VERSION:-}" ]]; then

    WGCF_VERSION="${WGCF_VERSION#v}"

    if [[ -z "$WGCF_VERSION" ]]; then
        error "Invalid WGCF_VERSION."
        exit 1
    fi

    info "Using pinned WGCF version: v${WGCF_VERSION}"

else

    if ! WGCF_RELEASE_JSON=$(
        curl -fsSL \
            --connect-timeout 10 \
            --max-time 30 \
            --retry 3 \
            https://api.github.com/repos/ViRb3/wgcf/releases/latest
    ); then
        error "Failed to fetch WGCF release information."
        exit 1
    fi

    WGCF_VERSION=$(
        printf '%s\n' "$WGCF_RELEASE_JSON" |
        sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' |
        sed -n '1p'
    )
    WGCF_VERSION="${WGCF_VERSION#v}"

    if [[ -z "$WGCF_VERSION" ]]; then
        error "Failed to determine latest WGCF version."
        exit 1
    fi

    info "Latest WGCF version: v${WGCF_VERSION}"

fi

WGCF_ASSET="wgcf_${WGCF_VERSION}_linux_${WGCF_ARCH}"
WGCF_URL="https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}/${WGCF_ASSET}"

# Download
run_cmd "Downloading WGCF" \
    wget -q --timeout=30 --tries=3 -O "${TMP_DIR}/wgcf" "$WGCF_URL"

# Verify download
if [[ ! -s "${TMP_DIR}/wgcf" ]]; then
    error "WGCF download failed or produced an empty file."
    exit 1
fi

# Verify checksum when release metadata is available.
if [[ -n "$WGCF_RELEASE_JSON" ]]; then
    WGCF_DIGEST=$(github_asset_digest "$WGCF_RELEASE_JSON" "$WGCF_ASSET")
    verify_sha256 "${TMP_DIR}/wgcf" "$WGCF_DIGEST"
fi

# Verify executable format
if ! file "${TMP_DIR}/wgcf" | grep -q 'ELF'; then
    error "Downloaded WGCF file is not a valid Linux executable."
    exit 1
fi

# Stage binary beside destination for atomic replacement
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

NEW_REGISTRATION=false

if [[ -f wgcf-account.toml ]]; then

    warn "Existing WARP account detected."

    REUSE="${WARP_REUSE:-}"

    if [[ -z "$REUSE" ]]; then
        read_tty -rp "Reuse existing account? [Y/n]: " REUSE
    fi

    if [[ "$REUSE" =~ ^[Nn]([Oo])?$ ]]; then

        info "Removing old WARP account."

        rm -f wgcf-account.toml wgcf-profile.conf

        printf '\n'
        "$WGCF_BIN" register --accept-tos </dev/tty
        printf '\n'

        success "New WARP account registered."

        NEW_REGISTRATION=true

    else

        info "Reusing existing WARP account."

    fi

else

    printf '\n'
    "$WGCF_BIN" register --accept-tos </dev/tty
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

    info "Using pinned WireProxy version: ${WIREPROXY_VERSION}"

else

    if ! WIREPROXY_RELEASE_JSON=$(
        curl -fsSL \
            --connect-timeout 10 \
            --max-time 30 \
            --retry 3 \
            https://api.github.com/repos/windtf/wireproxy/releases/latest
    ); then
        error "Failed to fetch WireProxy release information."
        exit 1
    fi

    WIREPROXY_VERSION=$(
        printf '%s\n' "$WIREPROXY_RELEASE_JSON" |
        sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' |
        sed -n '1p'
    )

    if [[ -z "$WIREPROXY_VERSION" ]]; then
        error "Failed to determine latest WireProxy version."
        exit 1
    fi

    info "Latest WireProxy version: ${WIREPROXY_VERSION}"

fi

WIREPROXY_ASSET="wireproxy_${WIREPROXY_ARCH}.tar.gz"
WIREPROXY_URL="https://github.com/windtf/wireproxy/releases/download/${WIREPROXY_VERSION}/${WIREPROXY_ASSET}"

mkdir -p "${TMP_DIR}/wireproxy"

run_cmd "Downloading WireProxy" \
    wget -q --timeout=30 --tries=3 -O "${TMP_DIR}/wireproxy.tar.gz" "$WIREPROXY_URL"

# Verify checksum when release metadata is available.
if [[ -n "$WIREPROXY_RELEASE_JSON" ]]; then
    WIREPROXY_DIGEST=$(github_asset_digest "$WIREPROXY_RELEASE_JSON" "$WIREPROXY_ASSET")
    verify_sha256 "${TMP_DIR}/wireproxy.tar.gz" "$WIREPROXY_DIGEST"
fi

run_cmd "Extracting WireProxy" \
    tar --no-same-owner -xzf "${TMP_DIR}/wireproxy.tar.gz" -C "${TMP_DIR}/wireproxy"

WIREPROXY_FOUND=$(
    find "${TMP_DIR}/wireproxy" -type f -name wireproxy -print -quit
)

if [[ -z "$WIREPROXY_FOUND" ]]; then
    error "WireProxy binary not found in downloaded archive."
    exit 1
fi

if ! file "$WIREPROXY_FOUND" | grep -q 'ELF'; then
    error "Downloaded WireProxy file is not a valid Linux executable."
    exit 1
fi

# Stage beside the destination so the final replacement is atomic.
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

cd "$CONFIG_DIR"

PRIVATE_KEY=$(
    sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
        "$WGCF_PROFILE" | sed -n '1p'
)

ADDRESS_LINE=$(
    sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$WGCF_PROFILE" |
    sed -n '1p'
)

read -ra ADDRESS_TOKENS <<< "$ADDRESS_LINE"

ADDRESS=""

for token in "${ADDRESS_TOKENS[@]}"; do
    token="${token%,}"

    if [[ "$token" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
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

cat > "$WIREPROXY_CONFIG" <<EOF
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

chmod 600 "$WIREPROXY_CONFIG"
chown nobody:nogroup "$WIREPROXY_CONFIG"

success "WireProxy configuration created."

# --------------------------
# Create persistent health watcher
# --------------------------
STEP="Generating persistent health watcher"

section_header "Creating tunnel health watcher"

cat > "$HEALTH_CHECK_SCRIPT" <<EOF
#!/usr/bin/env bash

set -u

SOCKS_PORT="${SOCKS_PORT}"
CHECK_URL="https://www.cloudflare.com/cdn-cgi/trace"

check_warp() {
    local response

    response=\$(curl -fsS \
        --connect-timeout 3 \
        --max-time 8 \
        --socks5-hostname "127.0.0.1:\${SOCKS_PORT}" \
        "\${CHECK_URL}" 2>/dev/null) || return 1

    grep -qxE 'warp=(on|plus)' <<< "\$response"
}

if [[ "\${1:-}" == "--check" ]]; then
    check_warp
    exit \$?
fi

log_failure() {
    logger -p daemon.warning -t wireproxy-watcher "\$1"
}

while true; do

    if ! check_warp; then

        log_failure "WARP health check failed. Restarting WireProxy."

        systemctl reset-failed wireproxy.service >/dev/null 2>&1 || true

        if ! systemctl restart wireproxy; then

            log_failure "Failed to restart WireProxy."

        else

            RECOVERED=false

            for attempt in {1..3}; do

                sleep 3

                if check_warp; then
                    RECOVERED=true
                    break
                fi

            done

            if [[ "\$RECOVERED" == false ]]; then

                logger -p daemon.err -t wireproxy-watcher \
                    "WARP connection remains unhealthy after restart."

            fi

        fi

    fi

    sleep 60

done
EOF

chmod 755 "$HEALTH_CHECK_SCRIPT"
chown root:root "$HEALTH_CHECK_SCRIPT"

success "Persistent health watcher created."

# --------------------------
# Validate WireProxy config
# --------------------------
STEP="Validating WireProxy configuration"

section_header "Validating configuration"

if ! "$WIREPROXY_BIN" -c "$WIREPROXY_CONFIG" -n \
    >/dev/null 2>&1; then

    error "Generated WireProxy configuration is invalid."
    exit 1
fi

success "WireProxy configuration validated."

# --------------------------
# Create WireProxy systemd service
# --------------------------
STEP="Deploying WireProxy systemd service"

section_header "Creating WireProxy service"

cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WireProxy WARP connection
Wants=network-online.target
After=network-online.target

StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=nobody
Group=nogroup
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=true
RestrictRealtime=true
LockPersonality=true
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallFilter=@system-service

ExecStart=${WIREPROXY_BIN} -c ${WIREPROXY_CONFIG}

Restart=always
RestartSec=5

LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

# --------------------------
# Create persistent watcher systemd service
# --------------------------
STEP="Deploying health watcher systemd service"

cat > "$WATCHER_SERVICE" <<EOF
[Unit]
Description=WireProxy WARP Health Watcher
Wants=network-online.target wireproxy.service
After=network-online.target wireproxy.service

[Service]
Type=simple
User=root
ExecStart=${HEALTH_CHECK_SCRIPT}

Restart=on-failure
RestartSec=5
TimeoutStopSec=10

StandardOutput=null
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

# Remove obsolete timer-based watcher.
rm -f "$WATCHER_TIMER"

# Unit files are created under umask 077; restore conventional permissions.
chmod 644 "$SERVICE_FILE" "$WATCHER_SERVICE"

# --------------------------
# Reload and enable services
# --------------------------
STEP="Enabling systemd services"

section_header "Enabling background services"

run_cmd "Reloading systemd daemon" systemctl daemon-reload

run_cmd "Enabling WireProxy service" systemctl enable wireproxy.service

run_cmd "Enabling persistent health watcher" \
    systemctl enable wireproxy-watcher.service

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
fi

info "Waiting for WARP tunnel connectivity..."

VALIDATED=false

for attempt in {1..12}; do

    if "$HEALTH_CHECK_SCRIPT" --check; then
        VALIDATED=true
        break
    fi

    if [[ "$attempt" -lt 12 ]]; then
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

# --------------------------
# Final output
# --------------------------
STEP="Finalizing installation"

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
systemctl is-active wireproxy.service

printf '  %sWatcher:%s   ' "$CYAN" "$RESET"
systemctl is-active wireproxy-watcher.service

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
