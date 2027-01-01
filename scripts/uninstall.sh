#!/bin/sh
# Remove a systemd installation of deploy-agent. Run as root.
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
SYSTEMD_DIR="/etc/systemd/system"
SERVICE_FILE="$SYSTEMD_DIR/deploy-agent.service"
SOCKET_FILE="$SYSTEMD_DIR/deploy-agent.socket"
ENV_DIR="/etc/deploy-agent"
USER_MARKER="$ENV_DIR/.created-user"
GROUP_MARKER="$ENV_DIR/.created-group"
STATE_DIR="/var/lib/deploy-agent"
SERVICE_USER="deploy-agent"
ASSUME_YES=0
KEEP_CONFIG=0
INSTALL_DIR="${INSTALL_DIR:-}"

usage() {
    cat <<EOF
Usage:
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/uninstall.sh | sudo sh
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/uninstall.sh | sudo sh -s -- --yes
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/uninstall.sh | sudo sh -s -- --keep-config --yes

Stops and disables deploy-agent, then removes its systemd units, binary,
configuration directory (${ENV_DIR}), service user/group and state directory
(${STATE_DIR}). The Compose project under DEPLOY_APP_DIR is never removed.

Options:
  -y, --yes        Remove without asking for confirmation.
  --keep-config    Keep ${ENV_DIR} (agent.env and webhook secret).
  -h, --help       Show this help.

Environment variables:
  INSTALL_DIR=DIR  Directory containing the deploy-agent binary. Used only if
                   the existing systemd unit cannot be read. Default:
                   /usr/local/bin.
EOF
}

die() {
    printf '%sError: %s%s\n' "$C_RED$C_BOLD" "$*" "$C_RESET" >&2
    exit 1
}

info() {
    printf '%s\n' "$*"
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

# Install script'in biraktigi isaret dosyasi yalnizca olusturulan kimlik
# hala ayniysa silme yetkisi verir.
installer_created_user() {
    [ -f "$USER_MARKER" ] || return 1
    _recorded_uid=$(sed -n '1s/[^0-9]//g;1p' "$USER_MARKER")
    _current_uid=$(id -u "$SERVICE_USER" 2>/dev/null) || return 1
    [ -n "$_recorded_uid" ] && [ "$_recorded_uid" = "$_current_uid" ]
}

installer_created_group() {
    [ -f "$GROUP_MARKER" ] || return 1
    _recorded_gid=$(sed -n '1s/[^0-9]//g;1p' "$GROUP_MARKER")
    _current_gid=$(getent group "$SERVICE_USER" 2>/dev/null | sed -n 's/^[^:]*:[^:]*:\([^:]*\):.*/\1/p')
    [ -n "$_recorded_gid" ] && [ "$_recorded_gid" = "$_current_gid" ]
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -y | --yes)
            ASSUME_YES=1
            shift
            ;;
        --keep-config)
            KEEP_CONFIG=1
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

for cmd in systemctl rm sed dirname; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

if [ -n "$INSTALL_DIR" ]; then
    validate_abs_path "INSTALL_DIR" "$INSTALL_DIR"
fi

# Locate the installed binary from the unit before removing the unit.
if [ -z "$INSTALL_DIR" ]; then
    installed_exec=""
    if [ -f "$SERVICE_FILE" ]; then
        installed_exec=$(sed -n 's/^ExecStart=//p' "$SERVICE_FILE" | tail -n 1 | tr -d '"')
    fi
    if [ -n "$installed_exec" ]; then
        INSTALL_DIR=$(dirname -- "$installed_exec")
        case "$INSTALL_DIR" in
            /*) ;;
            *) INSTALL_DIR="/usr/local/bin" ;;
        esac
    else
        INSTALL_DIR="/usr/local/bin"
    fi
fi
BINARY="$INSTALL_DIR/deploy-agent"

FOUND=0
if [ -f "$SERVICE_FILE" ] || [ -f "$SOCKET_FILE" ] || [ -d "$ENV_DIR" ] || [ -e "$BINARY" ] || [ -d "$STATE_DIR" ]; then
    FOUND=1
fi

if [ "$FOUND" -eq 0 ]; then
    info "No deploy-agent systemd installation found."
    exit 0
fi

HAS_TTY=0
if ( : < /dev/tty > /dev/tty ) 2>/dev/null; then
    HAS_TTY=1
fi

step "The following deploy-agent components will be removed:"
info "  - systemd units: ${SERVICE_FILE}, ${SOCKET_FILE} (including drop-ins)"
info "  - binary: ${BINARY}"
if [ "$KEEP_CONFIG" -eq 1 ]; then
    warn "  - configuration: ${ENV_DIR} (kept because of --keep-config)"
else
    info "  - configuration: ${ENV_DIR}"
fi
if installer_created_user; then
    info "  - service user: ${SERVICE_USER} (created by install script)"
else
    info "  - service user: ${SERVICE_USER} (kept; not created by install script)"
fi
if installer_created_group; then
    info "  - service group: ${SERVICE_USER} (created by install script)"
else
    info "  - service group: ${SERVICE_USER} (kept; not created by install script)"
fi
info "  - state directory: ${STATE_DIR}"
hint "The Compose project directory (DEPLOY_APP_DIR) and journal logs will be kept."

if [ "$ASSUME_YES" -eq 0 ]; then
    if [ "$HAS_TTY" -eq 0 ]; then
        die "No interactive terminal available. Re-run with --yes to remove without confirmation."
    fi
    while :; do
        printf '%sRemove deploy-agent from this system? [y/N]: %s' "$C_BOLD" "$C_RESET" > /dev/tty
        IFS= read -r answer < /dev/tty || die "Input aborted."
        case "$answer" in
            "" | n | N | no | NO | No)
                warn "Removal cancelled."
                exit 0
                ;;
            y | Y | yes | YES | Yes)
                break
                ;;
            *)
                printf '%sPlease answer yes (y) or no (n).%s\n' "$C_YELLOW" "$C_RESET" > /dev/tty
                ;;
        esac
    done
fi

step "Stopping and disabling services..."
systemctl disable --now deploy-agent.socket >/dev/null 2>&1 || true
systemctl disable --now deploy-agent.service >/dev/null 2>&1 || true
systemctl stop deploy-agent.socket >/dev/null 2>&1 || true
systemctl stop deploy-agent.service >/dev/null 2>&1 || true

step "Removing systemd units..."
rm -f "$SERVICE_FILE" "$SOCKET_FILE"
rm -rf "$SYSTEMD_DIR/deploy-agent.service.d" "$SYSTEMD_DIR/deploy-agent.socket.d"
rm -f "$SYSTEMD_DIR/multi-user.target.wants/deploy-agent.service" \
    "$SYSTEMD_DIR/sockets.target.wants/deploy-agent.socket"

systemctl daemon-reload >/dev/null 2>&1 || true
systemctl reset-failed deploy-agent.service deploy-agent.socket >/dev/null 2>&1 || true

step "Removing binary..."
rm -f "$BINARY" "$INSTALL_DIR/.deploy-agent.new"
if [ "$INSTALL_DIR" != "/usr/local/bin" ] && [ "$INSTALL_DIR" != "/usr/bin" ] && [ "$INSTALL_DIR" != "/bin" ]; then
    rmdir "$INSTALL_DIR" 2>/dev/null || true
fi

if installer_created_user; then
    step "Removing service user created by install script: ${SERVICE_USER}"
    if command -v userdel >/dev/null 2>&1 && userdel "$SERVICE_USER" >/dev/null 2>&1; then
        rm -f "$USER_MARKER"
    else
        warn "Could not remove service user ${SERVICE_USER}; marker kept at ${USER_MARKER}."
    fi
else
    if id -u "$SERVICE_USER" >/dev/null 2>&1; then
        warn "Keeping existing user ${SERVICE_USER} (not created by install script or UID changed)."
    fi
    rm -f "$USER_MARKER"
fi
if installer_created_group; then
    step "Removing service group created by install script: ${SERVICE_USER}"
    if command -v groupdel >/dev/null 2>&1 && groupdel "$SERVICE_USER" >/dev/null 2>&1; then
        rm -f "$GROUP_MARKER"
    else
        warn "Could not remove service group ${SERVICE_USER}; marker kept at ${GROUP_MARKER}."
    fi
else
    if getent group "$SERVICE_USER" >/dev/null 2>&1; then
        warn "Keeping existing group ${SERVICE_USER} (not created by install script or GID changed)."
    fi
    rm -f "$GROUP_MARKER"
fi
rm -rf "$STATE_DIR"

if [ "$KEEP_CONFIG" -eq 1 ]; then
    warn "Keeping configuration: ${ENV_DIR}"
else
    step "Removing configuration: ${ENV_DIR}"
    rm -rf "$ENV_DIR"
fi

success "Removal complete."
if [ "$KEEP_CONFIG" -eq 1 ]; then
    hint "Configuration was kept at ${ENV_DIR}."
fi
hint "The Compose project (DEPLOY_APP_DIR) and journal logs were not removed."
