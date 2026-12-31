#!/bin/sh
# deploy-agent'i systemd servisi olarak kurar. Root olarak calistirin.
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
Kullanim: sudo ./scripts/install-systemd.sh [--bin /yol/deploy-agent]

Secenekler:
  --bin YOL   Kurulacak deploy-agent binary'si.
              Varsayilan: ./deploy-agent veya ./target/release/deploy-agent
  -h, --help  Bu yardimi gosterir.

Gereksinimler: systemd, Docker Engine + compose eklentisi, Infisical CLI.
Kurulum sonrasi /etc/deploy-agent/agent.env dosyasini duzenleyin.
EOF
}

die() {
    printf 'Hata: %s\n' "$*" >&2
    exit 1
}

random_hex() {
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --bin)
            [ "$#" -ge 2 ] || die "--bin icin bir yol gerekli"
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
            die "Bilinmeyen secenek: $1"
            ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Bu script root olarak calistirilmali: sudo $0"

for file in \
    "$SYSTEMD_DIR/deploy-agent.service" \
    "$SYSTEMD_DIR/deploy-agent.socket" \
    "$ENV_EXAMPLE"; do
    [ -f "$file" ] || die "Gerekli dosya bulunamadi: $file"
done

if [ -z "$BIN" ]; then
    for candidate in "$ROOT_DIR/deploy-agent" "$ROOT_DIR/target/release/deploy-agent"; do
        if [ -f "$candidate" ]; then
            BIN=$candidate
            break
        fi
    done
fi
[ -n "$BIN" ] || die "deploy-agent binary'si bulunamadi; --bin YOL kullanin"
[ -f "$BIN" ] || die "Binary bulunamadi: $BIN"

for cmd in systemctl useradd groupadd usermod getent install od; do
    command -v "$cmd" >/dev/null 2>&1 || die "Gerekli komut bulunamadi: $cmd"
done
command -v docker >/dev/null 2>&1 || die "docker bulunamadi. Once Docker Engine kurun"
docker compose version >/dev/null 2>&1 || die "docker compose eklentisi bulunamadi"
command -v infisical >/dev/null 2>&1 || die "infisical CLI bulunamadi (https://infisical.com/docs/cli/overview)"
getent group docker >/dev/null 2>&1 || die "docker grubu bulunamadi. Docker Engine kurulumunu kontrol edin"

# Servis kullanicisi ve grup.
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

# Binary'yi atomik olarak yenile.
install -m 0755 -o root -g root "$BIN" /usr/local/bin/deploy-agent.new
mv -f /usr/local/bin/deploy-agent.new /usr/local/bin/deploy-agent

# systemd unit dosyalari. Socket unit'i kurulur ama otomatik etkinlestirilmez.
install -m 0644 -o root -g root "$SYSTEMD_DIR/deploy-agent.service" /etc/systemd/system/deploy-agent.service
install -m 0644 -o root -g root "$SYSTEMD_DIR/deploy-agent.socket" /etc/systemd/system/deploy-agent.socket

# Ornek ve ilk kurulum ayar dosyasi. Mevcut agent.env asla ezilmez.
install -d -m 0750 -o root -g root "$ENV_DIR"
install -m 0640 -o root -g root "$ENV_EXAMPLE" "$ENV_DIR/agent.env.example"

if [ ! -f "$ENV_FILE" ]; then
    secret=$(random_hex)
    tmp_file=$(mktemp "$ENV_DIR/.agent.env.XXXXXX")
    sed "s|^DEPLOY_WEBHOOK_SECRET=.*|DEPLOY_WEBHOOK_SECRET=$secret|" "$ENV_EXAMPLE" > "$tmp_file"
    chmod 0600 "$tmp_file"
    chown root:root "$tmp_file"
    mv "$tmp_file" "$ENV_FILE"
    printf 'Olusturuldu: %s (rastgele secret ile)\n' "$ENV_FILE"
else
    printf 'Mevcut ayar dosyasi korundu: %s\n' "$ENV_FILE"
fi

systemctl daemon-reload

printf '\nKurulum tamamlandi.\n'
printf '1) Ayarlari duzenleyin: %s\n' "$ENV_FILE"
printf '   Secret degeri: sudo grep ^DEPLOY_WEBHOOK_SECRET %s\n' "$ENV_FILE"
printf '   DEPLOY_APP_DIR altinda compose.yaml (veya docker-compose.yml) bulundurun.\n'
printf '2) Dogrudan mod icin:\n'
printf '   sudo systemctl enable --now deploy-agent.service\n'
printf '   sudo journalctl -u deploy-agent -f\n'
printf '3) Opsiyonel socket activation icin (dogrudan mod yerine):\n'
printf '   %s icinde IDLE_EXIT_SECS=60 yapin, portu deploy-agent.socket icinde ayarlayin.\n' "$ENV_FILE"
printf '   sudo systemctl disable --now deploy-agent.service\n'
printf '   sudo systemctl enable --now deploy-agent.socket\n'
