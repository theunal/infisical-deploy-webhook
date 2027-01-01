#!/bin/sh
# Install or update deploy-agent as a systemd service. Run as root.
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

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SYSTEMD_DIR="$ROOT_DIR/deploy/systemd"
ENV_EXAMPLE="$SYSTEMD_DIR/deploy-agent.env.example"
ENV_DIR="/etc/deploy-agent"
ENV_FILE="$ENV_DIR/agent.env"
DOCKER_CONFIG_DIR="/var/lib/deploy-agent/.docker"
SERVICE_FILE="/etc/systemd/system/deploy-agent.service"
SOCKET_FILE="/etc/systemd/system/deploy-agent.socket"
BIN=""

PORT="${PORT:-}"
DEPLOY_APP_DIR="${DEPLOY_APP_DIR:-}"
INSTALL_DIR="${INSTALL_DIR:-}"
DEPLOY_WEBHOOK_SECRET="${DEPLOY_WEBHOOK_SECRET:-}"
INFISICAL_UNIVERSAL_AUTH_CLIENT_ID="${INFISICAL_UNIVERSAL_AUTH_CLIENT_ID:-}"
INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET="${INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET:-}"

usage() {
    cat <<'EOF'
Usage: sudo ./scripts/install-systemd.sh [--bin /path/to/deploy-agent]

This script installs a fresh systemd service or updates an existing one.
Existing /etc/deploy-agent/agent.env is preserved unless its values are
explicitly overridden through the environment variables below.

Options:
  --bin PATH        deploy-agent binary to install.
                    Default: ./deploy-agent or ./target/release/deploy-agent
  -h, --help        Show this help.

Environment variables:
  PORT=1-65535      HTTP listen port (default: 8000, or the existing value).
                    Updates LISTEN_ADDR in agent.env and ListenStream in the
                    socket unit.
  DEPLOY_APP_DIR=DIR  Compose project directory (default: /opt/app).
                    Must be an absolute path. Created if it does not exist.
                    Writes DEPLOY_APP_DIR in agent.env.
  INSTALL_DIR=DIR   Directory for the deploy-agent binary (default:
                    /usr/local/bin, or the existing ExecStart directory).
                    Must be an absolute path.
  DEPLOY_WEBHOOK_SECRET=SECRET  Webhook Bearer token (at least 16 characters;
                    allowed: letters, digits and ._~+/=-). Default: a random
                    64-hex secret on first install; an existing value is kept
                    on update unless this variable is provided.
  INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=ID
  INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=SECRET
                    Infisical machine identity credentials. Written to
                    agent.env only when provided; never printed.
  INFISICAL_VERSION=TAG  Infisical CLI release to install when the CLI is
                    missing (default: latest; for example 0.46.5 or v0.46.5).

Requirements: systemd, Docker Engine + compose plugin, Infisical CLI.
If the Infisical CLI is missing, the script installs it to
/usr/local/bin/infisical from Infisical/cli GitHub Releases after SHA-256
verification. The webhook secret is printed at the end of the installation.
After installation, edit /etc/deploy-agent/agent.env.
EOF
}

die() {
    printf '%sError: %s%s\n' "$C_RED$C_BOLD" "$*" "$C_RESET" >&2
    exit 1
}

info() {
    printf '%s\n' "$*"
}

install_infisical_cli() {
    case "$(uname -m)" in
        x86_64 | amd64)
            _cli_arch="amd64"
            ;;
        aarch64 | arm64)
            _cli_arch="arm64"
            ;;
        *)
            die "Cannot install Infisical CLI automatically: unsupported architecture $(uname -m). Install it manually: https://infisical.com/docs/cli/overview"
            ;;
    esac

    if [ -n "${INFISICAL_VERSION:-}" ] && [ "$INFISICAL_VERSION" != "latest" ]; then
        _cli_tag=$INFISICAL_VERSION
        case "$_cli_tag" in
            v*) ;;
            *) _cli_tag="v$_cli_tag" ;;
        esac
        case "$_cli_tag" in
            *[!A-Za-z0-9._-]*) die "Invalid INFISICAL_VERSION: $INFISICAL_VERSION" ;;
        esac
        _cli_base="https://github.com/Infisical/cli/releases/download/${_cli_tag}"
    else
        _cli_base="https://github.com/Infisical/cli/releases/latest/download"
    fi

    if command -v curl >/dev/null 2>&1; then
        _cli_get() {
            curl -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1"
        }
    elif command -v wget >/dev/null 2>&1; then
        _cli_get() {
            wget -q -T 15 -t 3 -O "$2" "$1"
        }
    else
        die "Infisical CLI not found and neither curl nor wget is available. Install it manually: https://infisical.com/docs/cli/overview"
    fi

    step "Infisical CLI not found; installing it to /usr/local/bin/infisical..."
    _cli_tmp=$(mktemp -d "${TMPDIR:-/tmp}/infisical-cli.XXXXXX") || die "Could not create a temporary directory"

    _cli_get "${_cli_base}/checksums.txt" "${_cli_tmp}/checksums.txt" || {
        rm -rf "$_cli_tmp"
        die "Could not download Infisical CLI checksums from ${_cli_base}/checksums.txt"
    }

    _cli_asset=$(awk -v suffix="_linux_${_cli_arch}.tar.gz" '
        $2 ~ /^cli_/ && substr($2, length($2) - length(suffix) + 1) == suffix { print $2; exit }
    ' "${_cli_tmp}/checksums.txt")
    [ -n "$_cli_asset" ] || {
        rm -rf "$_cli_tmp"
        die "Infisical CLI package for linux/${_cli_arch} not found in checksums.txt"
    }
    _cli_expected=$(awk -v asset="$_cli_asset" '$2 == asset { print tolower($1); exit }' "${_cli_tmp}/checksums.txt")
    [ -n "$_cli_expected" ] || {
        rm -rf "$_cli_tmp"
        die "Checksum not found for ${_cli_asset}"
    }

    _cli_get "${_cli_base}/${_cli_asset}" "${_cli_tmp}/${_cli_asset}" || {
        rm -rf "$_cli_tmp"
        die "Could not download Infisical CLI package: ${_cli_base}/${_cli_asset}"
    }
    _cli_actual=$(sha256sum "${_cli_tmp}/${_cli_asset}" | awk '{ print tolower($1) }')
    [ "$_cli_expected" = "$_cli_actual" ] || {
        rm -rf "$_cli_tmp"
        die "SHA-256 verification failed for Infisical CLI: ${_cli_asset}"
    }

    mkdir -p "${_cli_tmp}/extract"
    tar -xzf "${_cli_tmp}/${_cli_asset}" -C "${_cli_tmp}/extract" || {
        rm -rf "$_cli_tmp"
        die "Could not extract Infisical CLI package: ${_cli_asset}"
    }
    [ -f "${_cli_tmp}/extract/infisical" ] || {
        rm -rf "$_cli_tmp"
        die "infisical binary not found in ${_cli_asset}"
    }

    install -m 0755 -o root -g root "${_cli_tmp}/extract/infisical" /usr/local/bin/.infisical.new
    mv -f /usr/local/bin/.infisical.new /usr/local/bin/infisical
    rm -rf "$_cli_tmp"
    PATH="/usr/local/bin:$PATH"
    export PATH
    success "Installed Infisical CLI: /usr/local/bin/infisical"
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

random_hex() {
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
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

validate_infisical_credential() {
    name=$1
    value=$2
    case "$value" in
        replace-with-*) die "$name is still the placeholder value." ;;
        *[!A-Za-z0-9._~+/=-]*) die "$name contains invalid characters. Allowed: letters, digits and ._~+/=-." ;;
    esac
}

# Isaret dosyasina olusturulan kullanici/grup kimligini yazar; uninstall
# ayni isimle sonradan baska bir kullanici olusturulduysa silmez.
write_marker() {
    printf '%s\n' "$2" > "$1"
    chown root:root "$1"
    chmod 0600 "$1"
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

# Eski kurulumlarda DEPLOY_APP_DIR root:root 0700 kalmis olabilir. Once ACL
# ile yalnizca deploy-agent'a okuma/gecis izni vermeyi dener, olmazsa
# sahipligi devreder.
fix_deploy_app_dir_permissions() {
    _fda_dir=$1
    if command -v setfacl >/dev/null 2>&1; then
        if setfacl -R -m u:deploy-agent:rX -- "$_fda_dir" >/dev/null 2>&1; then
            return 0
        fi
    fi
    chown -R deploy-agent:deploy-agent "$_fda_dir" >/dev/null 2>&1
}

# DEPLOY_APP_DIR sorunlarini raporlar ve erisim sorununu duzeltmeyi dener;
# 0 disi donus varsa dizin hala kullanilamaz.
check_deploy_app_dir() {
    _cad_dir=$1
    if [ -z "$_cad_dir" ]; then
        return 0
    fi
    if is_under_protected_home "$_cad_dir"; then
        warn "DEPLOY_APP_DIR (${_cad_dir}) is under /root, /home or /run/user; ProtectHome=true blocks it for the service."
        hint "   Move the project outside those directories (for example /opt/app), update /etc/deploy-agent/agent.env,"
        hint "   or relax the unit with: sudo systemctl edit deploy-agent.service  ([Service] ProtectHome=false)"
        return 1
    fi
    if [ ! -d "$_cad_dir" ]; then
        warn "DEPLOY_APP_DIR (${_cad_dir}) was not found."
        hint "   Edit /etc/deploy-agent/agent.env and create the directory with a compose.yaml inside it."
        return 1
    fi
    if ! deploy_agent_can_use_dir "$_cad_dir"; then
        warn "The deploy-agent user cannot enter or read DEPLOY_APP_DIR (${_cad_dir}); attempting to fix permissions..."
        if fix_deploy_app_dir_permissions "$_cad_dir" && deploy_agent_can_use_dir "$_cad_dir"; then
            success "Fixed DEPLOY_APP_DIR access for deploy-agent: ${_cad_dir}"
        else
            warn "Could not grant deploy-agent access to DEPLOY_APP_DIR (${_cad_dir}); deploys would fail with: infisical run: Permission denied (os error 13)."
            hint "   Fix ownership: sudo chown -R deploy-agent:deploy-agent ${_cad_dir}"
            hint "   Or grant read/traverse access (directories need r-x, files r) to the deploy-agent user/group."
            if command -v namei >/dev/null 2>&1; then
                hint "   Path permissions:"
                namei -l "$_cad_dir" | sed 's/^/     /'
            fi
            return 1
        fi
    fi
    return 0
}

set_env_value() {
    _sev_key=$1
    _sev_value=$2
    _sev_file=$3
    _sev_dir=$(dirname -- "$_sev_file")
    _sev_tmp=$(mktemp "$_sev_dir/.agent.env.XXXXXX")
    NEW_VALUE="$_sev_value" awk -v key="$_sev_key" '
        BEGIN { value = ENVIRON["NEW_VALUE"] }
        index($0, key "=") == 1 { print key "=" value; found = 1; next }
        { print }
        END { if (!found) print key "=" value }
    ' "$_sev_file" > "$_sev_tmp"
    chmod 0600 "$_sev_tmp"
    chown root:root "$_sev_tmp"
    mv "$_sev_tmp" "$_sev_file"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --bin)
            [ "$#" -ge 2 ] || die "--bin requires a path"
            BIN=$2
            shift 2
            ;;
        --bin=*)
            BIN=${1#*=}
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

[ "$(id -u)" -eq 0 ] || die "This script must be run as root: sudo $0"

for file in \
    "$SYSTEMD_DIR/deploy-agent.service" \
    "$SYSTEMD_DIR/deploy-agent.socket" \
    "$ENV_EXAMPLE"; do
    [ -f "$file" ] || die "Required file not found: $file"
done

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
if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" ]; then
    validate_infisical_credential "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID"
fi
if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ]; then
    validate_infisical_credential "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET"
fi

if [ -z "$BIN" ]; then
    for candidate in "$ROOT_DIR/deploy-agent" "$ROOT_DIR/target/release/deploy-agent"; do
        if [ -f "$candidate" ]; then
            BIN=$candidate
            break
        fi
    done
fi
[ -n "$BIN" ] || die "deploy-agent binary not found; use --bin PATH"
[ -f "$BIN" ] || die "Binary not found: $BIN"

for cmd in systemctl useradd groupadd usermod getent install od mktemp awk dirname \
    sed grep tail tr cp tar sha256sum uname; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done
command -v docker >/dev/null 2>&1 || die "docker not found. Install Docker Engine first"
docker compose version >/dev/null 2>&1 || die "docker compose plugin not found"
if ! command -v infisical >/dev/null 2>&1; then
    install_infisical_cli
fi
getent group docker >/dev/null 2>&1 || die "docker group not found. Check your Docker Engine installation"

# Capture existing settings so updates preserve them unless overridden.
existing_exec=""
existing_listen_addr=""
existing_socket_listen=""
if [ -f "$SERVICE_FILE" ]; then
    existing_exec=$(sed -n 's/^ExecStart=//p' "$SERVICE_FILE" | tail -n 1)
fi
if [ -f "$ENV_FILE" ]; then
    existing_listen_addr=$(sed -n 's/^[[:space:]]*LISTEN_ADDR=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
fi
if [ -f "$SOCKET_FILE" ]; then
    existing_socket_listen=$(sed -n 's/^ListenStream=//p' "$SOCKET_FILE" | tail -n 1)
fi

# Determine the binary installation directory.
if [ -z "$INSTALL_DIR" ]; then
    if [ -n "$existing_exec" ]; then
        existing_dir=$(dirname -- "$existing_exec")
        case "$existing_dir" in
            /*) INSTALL_DIR=$existing_dir ;;
            *) INSTALL_DIR="/usr/local/bin" ;;
        esac
    else
        INSTALL_DIR="/usr/local/bin"
    fi
fi

# Determine the listen host and port.
listen_host="127.0.0.1"
if [ -n "$existing_listen_addr" ]; then
    case "$existing_listen_addr" in
        *:*) listen_host=${existing_listen_addr%:*} ;;
    esac
fi
socket_host="127.0.0.1"
if [ -n "$existing_socket_listen" ]; then
    case "$existing_socket_listen" in
        *:*) socket_host=${existing_socket_listen%:*} ;;
    esac
fi

if [ -n "$PORT" ]; then
    port_explicit=1
else
    port_explicit=0
    PORT=8000
    if [ -n "$existing_listen_addr" ]; then
        existing_port=${existing_listen_addr##*:}
        case "$existing_port" in
            '' | *[!0-9]*) ;;
            *)
                if [ "${#existing_port}" -le 5 ] && [ "$existing_port" -ge 1 ] && [ "$existing_port" -le 65535 ]; then
                    PORT=$existing_port
                fi
                ;;
        esac
    elif [ -n "$existing_socket_listen" ]; then
        existing_port=${existing_socket_listen##*:}
        case "$existing_port" in
            '' | *[!0-9]*) ;;
            *)
                if [ "${#existing_port}" -le 5 ] && [ "$existing_port" -ge 1 ] && [ "$existing_port" -le 65535 ]; then
                    PORT=$existing_port
                fi
                ;;
        esac
    fi
fi

# Service user and group. Kullanici/grup onceden var olabilir; uninstall
# yalnizca bu script tarafindan olusturulanlari silsin diye isaret dosyasi
# birakilir.
install -d -m 0750 -o root -g root "$ENV_DIR"
created_user_marker="$ENV_DIR/.created-user"
created_group_marker="$ENV_DIR/.created-group"
if ! getent group deploy-agent >/dev/null 2>&1; then
    groupadd --system deploy-agent
    created_gid=$(getent group deploy-agent | sed -n 's/^[^:]*:[^:]*:\([^:]*\):.*/\1/p')
    write_marker "$created_group_marker" "$created_gid"
fi
if ! id -u deploy-agent >/dev/null 2>&1; then
    useradd --system --gid deploy-agent --home-dir /var/lib/deploy-agent \
        --create-home --shell /usr/sbin/nologin deploy-agent
    created_uid=$(id -u deploy-agent)
    write_marker "$created_user_marker" "$created_uid"
fi
if ! id -nG deploy-agent | tr ' ' '\n' | grep -qx docker; then
    usermod -aG docker deploy-agent
fi
install -d -m 0750 -o deploy-agent -g deploy-agent /var/lib/deploy-agent
install -d -m 0700 -o deploy-agent -g deploy-agent "$DOCKER_CONFIG_DIR"
if [ -f "$DOCKER_CONFIG_DIR/config.json" ]; then
    chown deploy-agent:deploy-agent "$DOCKER_CONFIG_DIR/config.json"
    chmod 0600 "$DOCKER_CONFIG_DIR/config.json"
fi

# Binary installation directory.
if [ -e "$INSTALL_DIR" ] && [ ! -d "$INSTALL_DIR" ]; then
    die "INSTALL_DIR exists but is not a directory: $INSTALL_DIR"
fi
install -d -m 0755 -o root -g root "$INSTALL_DIR"

# Replace the binary atomically.
install -m 0755 -o root -g root "$BIN" "$INSTALL_DIR/.deploy-agent.new"
mv -f "$INSTALL_DIR/.deploy-agent.new" "$INSTALL_DIR/deploy-agent"
success "Installed binary: ${INSTALL_DIR}/deploy-agent"

# systemd unit files. The socket unit is installed but not enabled automatically.
sed_escape() {
    printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}
unit_tmp=$(mktemp "${TMPDIR:-/tmp}/deploy-agent-unit.XXXXXX")
escaped_install_dir=$(sed_escape "$INSTALL_DIR")
sed "s|^ExecStart=.*|ExecStart=${escaped_install_dir}/deploy-agent|" \
    "$SYSTEMD_DIR/deploy-agent.service" > "$unit_tmp"
install -m 0644 -o root -g root "$unit_tmp" "$SERVICE_FILE"
rm -f "$unit_tmp"

socket_tmp=$(mktemp "${TMPDIR:-/tmp}/deploy-agent-socket.XXXXXX")
if [ "$port_explicit" -eq 1 ]; then
    sed "s|^ListenStream=.*|ListenStream=${socket_host}:${PORT}|" \
        "$SYSTEMD_DIR/deploy-agent.socket" > "$socket_tmp"
elif [ -n "$existing_socket_listen" ]; then
    escaped_socket_listen=$(sed_escape "$existing_socket_listen")
    sed "s|^ListenStream=.*|ListenStream=${escaped_socket_listen}|" \
        "$SYSTEMD_DIR/deploy-agent.socket" > "$socket_tmp"
else
    cp "$SYSTEMD_DIR/deploy-agent.socket" "$socket_tmp"
fi
install -m 0644 -o root -g root "$socket_tmp" "$SOCKET_FILE"
rm -f "$socket_tmp"

# Example and configuration file. Existing agent.env is never overwritten
# unless a specific value is explicitly provided through the environment.
install -m 0640 -o root -g root "$ENV_EXAMPLE" "$ENV_DIR/agent.env.example"

if [ ! -f "$ENV_FILE" ]; then
    if [ -n "$DEPLOY_WEBHOOK_SECRET" ]; then
        secret=$DEPLOY_WEBHOOK_SECRET
        secret_source="custom"
    else
        secret=$(random_hex)
        secret_source="random"
    fi
    tmp_file=$(mktemp "$ENV_DIR/.agent.env.XXXXXX")
    cp "$ENV_EXAMPLE" "$tmp_file"
    set_env_value "DEPLOY_WEBHOOK_SECRET" "$secret" "$tmp_file"
    if [ "$port_explicit" -eq 1 ]; then
        set_env_value "LISTEN_ADDR" "${listen_host}:${PORT}" "$tmp_file"
    fi
    if [ -n "$DEPLOY_APP_DIR" ]; then
        set_env_value "DEPLOY_APP_DIR" "$DEPLOY_APP_DIR" "$tmp_file"
    fi
    if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" ]; then
        set_env_value "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" "$tmp_file"
    fi
    if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ]; then
        set_env_value "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" "$tmp_file"
    fi
    chmod 0600 "$tmp_file"
    chown root:root "$tmp_file"
    mv "$tmp_file" "$ENV_FILE"
    if [ "$secret_source" = "custom" ]; then
        success "Created: ${ENV_FILE} (with the provided webhook secret)"
    else
        success "Created: ${ENV_FILE} (with a random secret)"
    fi
else
    if [ -n "$DEPLOY_WEBHOOK_SECRET" ]; then
        set_env_value "DEPLOY_WEBHOOK_SECRET" "$DEPLOY_WEBHOOK_SECRET" "$ENV_FILE"
        step "Webhook secret updated in ${ENV_FILE}"
    fi
    if [ "$port_explicit" -eq 1 ]; then
        set_env_value "LISTEN_ADDR" "${listen_host}:${PORT}" "$ENV_FILE"
    fi
    if [ -n "$DEPLOY_APP_DIR" ]; then
        set_env_value "DEPLOY_APP_DIR" "$DEPLOY_APP_DIR" "$ENV_FILE"
    fi
    if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" ] || [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ]; then
        if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" ]; then
            set_env_value "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" "$ENV_FILE"
        fi
        if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ]; then
            set_env_value "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" "$ENV_FILE"
        fi
        step "Infisical client credentials updated in ${ENV_FILE}"
    fi
    step "Existing configuration preserved: ${ENV_FILE}"
fi

if [ -n "$DEPLOY_APP_DIR" ]; then
    if [ -e "$DEPLOY_APP_DIR" ] && [ ! -d "$DEPLOY_APP_DIR" ]; then
        die "DEPLOY_APP_DIR exists but is not a directory: $DEPLOY_APP_DIR"
    fi
    if [ ! -d "$DEPLOY_APP_DIR" ]; then
        install -d -m 0755 -o root -g root "$DEPLOY_APP_DIR"
        success "Created DEPLOY_APP_DIR: ${DEPLOY_APP_DIR}"
    fi
fi

effective_app_dir=$(sed -n 's/^[[:space:]]*DEPLOY_APP_DIR=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
if ! check_deploy_app_dir "$effective_app_dir"; then
    warn "Service files were installed, but fix DEPLOY_APP_DIR before starting the service."
fi

systemctl daemon-reload

printf '\n'
success "Installation complete."
step "1) Edit settings: ${ENV_FILE}"
hint "   Webhook secret is stored in ${ENV_FILE} (root:root, 0600). View it with:"
hint "   sudo cat ${ENV_FILE}"
info "   Active port: ${PORT}; compose directory: $(sed -n 's/^DEPLOY_APP_DIR=//p' "$ENV_FILE" | tail -n 1)"
info "   Place compose.yaml (or docker-compose.yml) under DEPLOY_APP_DIR."
step "2) For direct mode:"
hint "   sudo systemctl enable --now deploy-agent.service"
hint "   sudo journalctl -u deploy-agent -f"
step "3) For optional socket activation (instead of direct mode):"
hint "   Set IDLE_EXIT_SECS=60 in ${ENV_FILE} and adjust the port in deploy-agent.socket."
hint "   sudo systemctl disable --now deploy-agent.service"
hint "   sudo systemctl enable --now deploy-agent.socket"
step "4) Private Docker registry login (optional):"
hint "   sudo -u deploy-agent docker --config ${DOCKER_CONFIG_DIR} login -u <dockerhub-username>"
hint "   Or copy an existing config: sudo install -m 0600 -o deploy-agent -g deploy-agent <config.json> ${DOCKER_CONFIG_DIR}/config.json"
if [ -n "$effective_app_dir" ]; then
    hint "   Test pull: sudo -u deploy-agent env HOME=/var/lib/deploy-agent sh -c 'cd ${effective_app_dir} && docker compose pull'"
fi
