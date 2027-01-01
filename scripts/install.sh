#!/bin/sh
# Install or update deploy-agent from GitHub Releases as a systemd service.
set -eu

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
    C_RESET=$(printf '\033[0m')
    C_BOLD=$(printf '\033[1m')
    C_DIM=$(printf '\033[2m')
    C_RED=$(printf '\033[31m')
    C_GREEN=$(printf '\033[32m')
    C_YELLOW=$(printf '\033[33m')
    C_CYAN=$(printf '\033[36m')
else
    C_RESET=""
    C_BOLD=""
    C_DIM=""
    C_RED=""
    C_GREEN=""
    C_YELLOW=""
    C_CYAN=""
fi

REPO="theunal/infisical-deploy-webhook"
VERSION="latest"
START_SERVICE=1
ASSUME_YES=0
ENV_FILE="/etc/deploy-agent/agent.env"
PLATFORM="${PLATFORM:-}"
PORT="${PORT:-}"
DEPLOY_APP_DIR="${DEPLOY_APP_DIR:-}"
INSTALL_DIR="${INSTALL_DIR:-}"
DEPLOY_WEBHOOK_SECRET="${DEPLOY_WEBHOOK_SECRET:-}"
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID="${INFISICAL_UNIVERSAL_AUTH_CLIENT_ID:-}"
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET="${INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET:-}"

usage() {
    cat <<EOF
Usage:
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo sh
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo sh -s -- --yes
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo PORT=8080 DEPLOY_APP_DIR=/srv/app sh
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo sh -s -- --platform arm64 --yes

The script detects the platform automatically, asks for confirmation, and can
update an existing systemd installation while preserving ${ENV_FILE}.

Options:
  --platform ARCH   Force platform: amd64 or arm64 (default: auto-detect).
  --version TAG     Release tag to install (default: latest from GitHub).
  -y, --yes         Accept defaults without asking (non-interactive).
  --no-start        Install files only; do not enable or start the service.
  -h, --help        Show this help.

Environment variables:
  PLATFORM=amd64|arm64   Same as --platform.
  PORT=1-65535           HTTP listen port (default: 8000, or existing value).
                         Updates LISTEN_ADDR in ${ENV_FILE} and ListenStream
                         in deploy-agent.socket.
  DEPLOY_APP_DIR=DIR     Compose project directory (default: /opt/app).
                         Must be an absolute path. Created if missing.
  INSTALL_DIR=DIR        Directory for the deploy-agent binary (default:
                         /usr/local/bin, or existing ExecStart directory).
                         Must be an absolute path.
  DEPLOY_WEBHOOK_SECRET=SECRET  Webhook Bearer token (at least 16 characters;
                         allowed: letters, digits and ._~+/=-). Default: a
                         random 64-hex secret on first install; an existing
                         value is kept on update unless this variable is set.
  INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=ID
  INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=SECRET
                         Infisical machine identity credentials. Written to
                         /etc/deploy-agent/agent.env only when provided;
                         never printed.

When updating, existing settings are preserved unless the corresponding
environment variable is provided.

The webhook secret is printed at the end of the installation.
Supported platforms: linux/amd64 (x86_64), linux/arm64 (aarch64).
EOF
}

die() {
    printf '%sError: %s%s\n' "$C_RED$C_BOLD" "$*" "$C_RESET" >&2
    exit 1
}

success() {
    printf '%s%s%s\n' "$C_GREEN$C_BOLD" "$*" "$C_RESET"
}

warn() {
    printf '%s%s%s\n' "$C_YELLOW" "$*" "$C_RESET"
}

step() {
    printf '%s%s%s\n' "$C_BOLD$C_CYAN" "$*" "$C_RESET"
}

hint() {
    printf '%s%s%s\n' "$C_DIM" "$*" "$C_RESET"
}

validate_port() {
    value=$1
    case "$value" in
        '' | *[!0-9]*) die "Invalid PORT: '$value'. Allowed values: 1-65535." ;;
    esac
    [ "${#value}" -le 5 ] || die "Invalid PORT: '$value'. Allowed values: 1-65535."
    [ "$value" -ge 1 ] && [ "$value" -le 65535 ] || die "Invalid PORT: '$value'. Allowed values: 1-65535."
}

validate_abs_path() {
    name=$1
    value=$2
    case "$value" in
        /*) ;;
        *) die "$name must be an absolute path: $value" ;;
    esac
    case "$value" in
        *'
'*) die "$name must not contain newlines" ;;
    esac
}

validate_webhook_secret() {
    value=$1
    [ "${#value}" -ge 16 ] || die "DEPLOY_WEBHOOK_SECRET must be at least 16 characters."
    case "$value" in
        *[!A-Za-z0-9._~+/=-]*) die "DEPLOY_WEBHOOK_SECRET contains invalid characters. Allowed: letters, digits and ._~+/=-." ;;
    esac
}

# Unit dosyasindaki ProtectHome=true bu dizinleri servis icin erisilemez yapar.
is_under_protected_home() {
    case "$1" in
        /root | /root/* | /home | /home/* | /run/user | /run/user/*) return 0 ;;
        *) return 1 ;;
    esac
}

# deploy-agent kullanicisinin dizine girip icerigini okuyabildigini dogrular.
deploy_agent_can_use_dir() {
    _dad_dir=$1
    _dad_quoted=$(printf "'%s'" "$(printf '%s' "$_dad_dir" | sed "s/'/'\\\\''/g")")
    _dad_cmd="cd -- ${_dad_quoted} && ls -A -- ${_dad_quoted} >/dev/null 2>&1"
    if command -v runuser >/dev/null 2>&1; then
        runuser -u deploy-agent -- sh -c "$_dad_cmd" >/dev/null 2>&1
    elif command -v su >/dev/null 2>&1; then
        su -s /bin/sh deploy-agent -c "$_dad_cmd" >/dev/null 2>&1
    else
        # Kontrol araci yoksa scripti engelleme.
        return 0
    fi
}

info() {
    printf '%s\n' "$*"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --platform)
            [ "$#" -ge 2 ] || die "--platform requires a value (amd64 or arm64)"
            PLATFORM=$2
            shift 2
            ;;
        --platform=*)
            PLATFORM=${1#*=}
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || die "--version requires a value (for example v0.1.0)"
            VERSION=$2
            shift 2
            ;;
        --version=*)
            VERSION=${1#*=}
            shift
            ;;
        -y | --yes)
            ASSUME_YES=1
            shift
            ;;
        --no-start)
            START_SERVICE=0
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "Unknown option: $1"
            ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "This script must be run as root: sudo sh"

for cmd in uname tar sha256sum mktemp awk grep sed tail tr; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

[ "$(uname -s)" = "Linux" ] || die "This script only supports Linux"

if [ -n "$PORT" ]; then
    validate_port "$PORT"
fi
if [ -n "$DEPLOY_APP_DIR" ]; then
    validate_abs_path "DEPLOY_APP_DIR" "$DEPLOY_APP_DIR"
fi
if [ -n "$INSTALL_DIR" ]; then
    validate_abs_path "INSTALL_DIR" "$INSTALL_DIR"
fi
if [ -n "$DEPLOY_WEBHOOK_SECRET" ]; then
    validate_webhook_secret "$DEPLOY_WEBHOOK_SECRET"
fi

DEFAULT_ARCH=""
if [ -n "$PLATFORM" ]; then
    platform_lower=$(printf '%s' "$PLATFORM" | tr '[:upper:]' '[:lower:]')
    case "$platform_lower" in
        amd64 | x86_64)
            DEFAULT_ARCH="amd64"
            ;;
        arm64 | aarch64)
            DEFAULT_ARCH="arm64"
            ;;
        *)
            die "Invalid PLATFORM value: $PLATFORM. Allowed values: amd64, arm64."
            ;;
    esac
fi

if [ -z "$DEFAULT_ARCH" ]; then
    machine=$(uname -m)
    case "$machine" in
        x86_64 | amd64)
            DEFAULT_ARCH="amd64"
            ;;
        aarch64 | arm64)
            DEFAULT_ARCH="arm64"
            ;;
        *)
            die "Unsupported architecture: $machine. Supported values: amd64, arm64."
            ;;
    esac
fi

EXISTING=0
if [ -f /etc/systemd/system/deploy-agent.service ] || [ -f "$ENV_FILE" ] || [ -x /usr/local/bin/deploy-agent ]; then
    EXISTING=1
fi

HAS_TTY=0
if ( : < /dev/tty > /dev/tty ) 2>/dev/null; then
    HAS_TTY=1
fi

ARCH=$DEFAULT_ARCH

if [ "$ASSUME_YES" -eq 0 ]; then
    if [ "$HAS_TTY" -eq 0 ]; then
        die "No interactive terminal available. Re-run with --yes to accept defaults, or pass --platform amd64|arm64 and --yes."
    fi

    if [ "$EXISTING" -eq 1 ]; then
        step "Existing deploy-agent systemd installation detected. It will be updated and ${ENV_FILE} will be preserved."
    else
        step "No existing deploy-agent systemd installation detected. A fresh installation will be performed."
    fi

    [ -z "$PORT" ] || info "Requested port: ${PORT}"
    [ -z "$DEPLOY_APP_DIR" ] || info "Requested compose directory: ${DEPLOY_APP_DIR}"
    [ -z "$INSTALL_DIR" ] || info "Requested binary directory: ${INSTALL_DIR}"

    while :; do
        printf '%sPlatform [amd64/arm64] (default: %s): %s' "$C_BOLD" "$DEFAULT_ARCH" "$C_RESET" > /dev/tty
        IFS= read -r answer < /dev/tty || die "Input aborted."
        if [ -z "$answer" ]; then
            ARCH=$DEFAULT_ARCH
            break
        fi
        case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
            amd64 | x86_64)
                ARCH="amd64"
                break
                ;;
            arm64 | aarch64)
                ARCH="arm64"
                break
                ;;
            *)
                printf "%sInvalid platform '%s'. Allowed values: amd64, arm64.%s\n" "$C_RED" "$answer" "$C_RESET" > /dev/tty
                ;;
        esac
    done

    while :; do
        if [ "$EXISTING" -eq 1 ]; then
            printf '%sUpdate existing deploy-agent (%s) for linux/%s? [Y/n]: %s' "$C_BOLD" "$VERSION" "$ARCH" "$C_RESET" > /dev/tty
        else
            printf '%sInstall deploy-agent (%s) for linux/%s? [Y/n]: %s' "$C_BOLD" "$VERSION" "$ARCH" "$C_RESET" > /dev/tty
        fi
        IFS= read -r answer < /dev/tty || die "Input aborted."
        case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
            "" | y | yes)
                break
                ;;
            n | no)
                warn "Installation cancelled."
                exit 0
                ;;
            *)
                printf '%sPlease answer yes (y) or no (n).%s\n' "$C_YELLOW" "$C_RESET" > /dev/tty
                ;;
        esac
    done
else
    hint "Non-interactive mode (--yes): using platform linux/${ARCH}."
    if [ "$EXISTING" -eq 1 ]; then
        step "Existing deploy-agent systemd installation detected. It will be updated and ${ENV_FILE} will be preserved."
    fi
    [ -z "$PORT" ] || info "Requested port: ${PORT}"
    [ -z "$DEPLOY_APP_DIR" ] || info "Requested compose directory: ${DEPLOY_APP_DIR}"
    [ -z "$INSTALL_DIR" ] || info "Requested binary directory: ${INSTALL_DIR}"
fi

if [ "$VERSION" != "latest" ]; then
    case "$VERSION" in
        v*) ;;
        *) VERSION="v$VERSION" ;;
    esac
    case "$VERSION" in
        *[!A-Za-z0-9._-]*) die "Invalid version tag: $VERSION" ;;
    esac
fi

if [ "$VERSION" = "latest" ]; then
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
    BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

if command -v curl >/dev/null 2>&1; then
    download() {
        curl -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1"
    }
elif command -v wget >/dev/null 2>&1; then
    download() {
        wget -q -T 15 -t 3 -O "$2" "$1"
    }
else
    die "curl or wget is required"
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/deploy-agent-install.XXXXXX") || die "Could not create a temporary directory"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

ASSET="deploy-agent-linux-${ARCH}.tar.gz"

info "Downloading: ${BASE_URL}/${ASSET}"
download "${BASE_URL}/${ASSET}" "$TMP_DIR/$ASSET" || die "Could not download package: ${BASE_URL}/${ASSET}"
info "Downloading: ${BASE_URL}/SHA256SUMS"
download "${BASE_URL}/SHA256SUMS" "$TMP_DIR/SHA256SUMS" || die "Could not download SHA256SUMS: ${BASE_URL}/SHA256SUMS"

expected=$(awk -v asset="$ASSET" '$2 == asset { print tolower($1); exit }' "$TMP_DIR/SHA256SUMS")
[ -n "$expected" ] || die "${ASSET} not found in SHA256SUMS"
actual=$(sha256sum "$TMP_DIR/$ASSET" | awk '{ print tolower($1) }')
[ "$expected" = "$actual" ] || die "SHA-256 verification failed: ${ASSET}"
success "SHA-256 verified: ${ASSET}"

mkdir -p "$TMP_DIR/extract"
tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR/extract" || die "Could not extract package: ${ASSET}"
[ -f "$TMP_DIR/extract/scripts/install-systemd.sh" ] || die "install-systemd.sh not found in package"
[ -f "$TMP_DIR/extract/deploy-agent" ] || die "deploy-agent not found in package"

if [ "$EXISTING" -eq 1 ]; then
    step "Updating systemd service..."
else
    step "Installing systemd service..."
fi
PORT="$PORT" DEPLOY_APP_DIR="$DEPLOY_APP_DIR" INSTALL_DIR="$INSTALL_DIR" \
    DEPLOY_WEBHOOK_SECRET="$DEPLOY_WEBHOOK_SECRET" \
    INFISICAL_UNIVERSAL_AUTH_CLIENT_ID="$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" \
    INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET="$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" \
    sh "$TMP_DIR/extract/scripts/install-systemd.sh" --bin "$TMP_DIR/extract/deploy-agent" < /dev/null

print_summary() {
    if [ "$EXISTING" -eq 1 ]; then
        success "Update complete."
    else
        success "Installation complete."
    fi
    step "Configuration: ${ENV_FILE} (root:root, 0600)"
    hint "Webhook secret is stored in ${ENV_FILE}. View it with: sudo cat ${ENV_FILE}"
    hint "Docker registry login: sudo -u deploy-agent docker --config /var/lib/deploy-agent/.docker login -u <dockerhub-username>"
}

if [ "$START_SERVICE" -eq 0 ]; then
    warn "Service was not enabled or started (--no-start)."
    print_summary
    exit 0
fi

# Dizin erisilemezse servisi baslatma; aksi halde webhook istekleri
# "infisical run: Permission denied (os error 13)" ile basarisiz olur.
app_dir=$(sed -n 's/^[[:space:]]*DEPLOY_APP_DIR=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
can_start=1
if [ -n "$app_dir" ]; then
    if is_under_protected_home "$app_dir"; then
        can_start=0
        warn "Warning: DEPLOY_APP_DIR (${app_dir}) is under /root, /home or /run/user; ProtectHome=true blocks it for the service."
        hint "Move the project outside those directories (for example /opt/app), update ${ENV_FILE},"
        hint "or relax the unit with: sudo systemctl edit deploy-agent.service  ([Service] ProtectHome=false)"
    elif [ ! -d "$app_dir" ]; then
        can_start=0
        warn "Warning: DEPLOY_APP_DIR (${app_dir}) was not found; service was not enabled or started."
        hint "Edit ${ENV_FILE} and start it with: sudo systemctl enable --now deploy-agent.service"
    elif ! deploy_agent_can_use_dir "$app_dir"; then
        can_start=0
        warn "Warning: the deploy-agent user cannot enter or read DEPLOY_APP_DIR (${app_dir}); service was not enabled or started."
        hint "Fix ownership: sudo chown -R deploy-agent:deploy-agent ${app_dir}"
        hint "Then start it with: sudo systemctl enable --now deploy-agent.service"
    fi
fi
if [ "$can_start" -eq 1 ]; then
    project_id=$(sed -n 's/^[[:space:]]*INFISICAL_PROJECT_ID=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
    client_id=$(sed -n 's/^[[:space:]]*INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
    client_secret=$(sed -n 's/^[[:space:]]*INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
    if [ -z "$project_id" ] || [ "$project_id" = "replace-with-your-project-id" ]; then
        can_start=0
        warn "Warning: INFISICAL_PROJECT_ID is missing or still the placeholder in ${ENV_FILE}; service was not enabled or started."
        hint "Set it to the project ID from Infisical (Settings > General), then start the service."
    fi
    if [ -z "$client_id" ] || [ "$client_id" = "replace-with-your-client-id" ]; then
        can_start=0
        warn "Warning: INFISICAL_UNIVERSAL_AUTH_CLIENT_ID is missing or still the placeholder in ${ENV_FILE}; service was not enabled or started."
        hint "Add the machine identity credentials to ${ENV_FILE}, then start the service."
    fi
    if [ -z "$client_secret" ] || [ "$client_secret" = "replace-with-your-client-secret" ]; then
        can_start=0
        warn "Warning: INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET is missing or still the placeholder in ${ENV_FILE}; service was not enabled or started."
        hint "Add the machine identity credentials to ${ENV_FILE}, then start the service."
    fi
fi
if [ "$can_start" -eq 0 ]; then
    print_summary
    exit 0
fi

if systemctl is-enabled --quiet deploy-agent.socket >/dev/null 2>&1; then
    step "Socket activation is enabled; the existing activation mode is preserved."
    if systemctl is-active --quiet deploy-agent.service >/dev/null 2>&1; then
        systemctl try-restart deploy-agent.service >/dev/null 2>&1 || true
        success "Active deploy-agent.service restarted with the new binary."
    else
        info "The new binary will be used on the next socket-activated connection."
    fi
else
    if systemctl enable --quiet deploy-agent.service && systemctl restart deploy-agent.service; then
        sleep 1
        if systemctl is-active --quiet deploy-agent.service; then
            success "deploy-agent.service is enabled and running."
            hint "Logs: sudo journalctl -u deploy-agent -f"
        else
            warn "Warning: deploy-agent.service could not be started."
            hint "Check: sudo systemctl status deploy-agent.service && sudo journalctl -u deploy-agent -n 50 --no-pager"
        fi
    else
        warn "Warning: deploy-agent.service could not be enabled or started."
        hint "Check: sudo systemctl status deploy-agent.service"
    fi
fi

print_summary
