#!/bin/sh
# Install or update deploy-agent as a systemd service. Run as root.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SYSTEMD_DIR="$ROOT_DIR/deploy/systemd"
ENV_EXAMPLE="$SYSTEMD_DIR/deploy-agent.env.example"
ENV_DIR="/etc/deploy-agent"
ENV_FILE="$ENV_DIR/agent.env"
BIN=""

usage() {
    cat <<'EOF'
Usage: sudo ./scripts/install-systemd.sh [--bin /path/to/deploy-agent]

Options:
  --bin PATH   deploy-agent binary to install.
               Default: ./deploy-agent or ./target/release/deploy-agent
  -h, --help   Show this help.

Requirements: systemd, Docker Engine + compose plugin, Infisical CLI.
After installation, edit /etc/deploy-agent/agent.env.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

random_hex() {
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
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

for cmd in systemctl useradd groupadd usermod getent install od; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done
command -v docker >/dev/null 2>&1 || die "docker not found. Install Docker Engine first"
docker compose version >/dev/null 2>&1 || die "docker compose plugin not found"
command -v infisical >/dev/null 2>&1 || die "infisical CLI not found (https://infisical.com/docs/cli/overview)"
getent group docker >/dev/null 2>&1 || die "docker group not found. Check your Docker Engine installation"

# Service user and group.
if ! getent group deploy-agent >/dev/null 2>&1; then
    groupadd --system deploy-agent
fi
if ! id -u deploy-agent >/dev/null 2>&1; then
    useradd --system --gid deploy-agent --home-dir /var/lib/deploy-agent \
        --create-home --shell /usr/sbin/nologin deploy-agent
fi
if ! id -nG deploy-agent | tr ' ' '\n' | grep -qx docker; then
    usermod -aG docker deploy-agent
fi
install -d -m 0750 -o deploy-agent -g deploy-agent /var/lib/deploy-agent

# Replace the binary atomically.
install -m 0755 -o root -g root "$BIN" /usr/local/bin/deploy-agent.new
mv -f /usr/local/bin/deploy-agent.new /usr/local/bin/deploy-agent

# systemd unit files. The socket unit is installed but not enabled automatically.
install -m 0644 -o root -g root "$SYSTEMD_DIR/deploy-agent.service" /etc/systemd/system/deploy-agent.service
install -m 0644 -o root -g root "$SYSTEMD_DIR/deploy-agent.socket" /etc/systemd/system/deploy-agent.socket

# Example and initial configuration file. Never overwrite an existing agent.env.
install -d -m 0750 -o root -g root "$ENV_DIR"
install -m 0640 -o root -g root "$ENV_EXAMPLE" "$ENV_DIR/agent.env.example"

if [ ! -f "$ENV_FILE" ]; then
    secret=$(random_hex)
    tmp_file=$(mktemp "$ENV_DIR/.agent.env.XXXXXX")
    sed "s|^DEPLOY_WEBHOOK_SECRET=.*|DEPLOY_WEBHOOK_SECRET=$secret|" "$ENV_EXAMPLE" > "$tmp_file"
    chmod 0600 "$tmp_file"
    chown root:root "$tmp_file"
    mv "$tmp_file" "$ENV_FILE"
    printf 'Created: %s (with a random secret)\n' "$ENV_FILE"
else
    printf 'Existing configuration preserved: %s\n' "$ENV_FILE"
fi

systemctl daemon-reload

printf '\nInstallation complete.\n'
printf '1) Edit settings: %s\n' "$ENV_FILE"
printf '   Show the secret: sudo grep ^DEPLOY_WEBHOOK_SECRET= %s\n' "$ENV_FILE"
printf '   Place compose.yaml (or docker-compose.yml) under DEPLOY_APP_DIR.\n'
printf '2) For direct mode:\n'
printf '   sudo systemctl enable --now deploy-agent.service\n'
printf '   sudo journalctl -u deploy-agent -f\n'
printf '3) For optional socket activation (instead of direct mode):\n'
printf '   Set IDLE_EXIT_SECS=60 in %s and adjust the port in deploy-agent.socket.\n' "$ENV_FILE"
printf '   sudo systemctl disable --now deploy-agent.service\n'
printf '   sudo systemctl enable --now deploy-agent.socket\n'
