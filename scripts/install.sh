#!/bin/sh
# GitHub Release uzerinden deploy-agent'i indirip systemd servisi olarak kurar.
set -eu

REPO="theunal/infisical-deploy-webhook"
VERSION="latest"
START_SERVICE=1
ENV_FILE="/etc/deploy-agent/agent.env"
PLATFORM="${PLATFORM:-}"

usage() {
    cat <<EOF
Kullanim:
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo sh
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sudo PLATFORM=arm64 sh

Secenekler:
  --platform MIMARI   Mimariyi zorla secer: amd64 veya arm64 (varsayilan: otomatik).
  --version TAG       Kurulacak release etiketi (varsayilan: GitHub'daki latest).
  --no-start          Servisi etkinlestirip baslatmadan yalnizca kur.
  -h, --help          Bu yardimi gosterir.

Ortam degiskenleri:
  PLATFORM=amd64|arm64  Mimariyi zorla secer; bos birakilirsa uname -m kullanilir.

Desteklenen mimariler: linux/amd64 (x86_64), linux/arm64 (aarch64).
Kurulum sonrasi ayarlar ${ENV_FILE} dosyasindan yonetilir.
EOF
}

die() {
    printf 'Hata: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '%s\n' "$*"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --platform)
            [ "$#" -ge 2 ] || die "--platform icin bir deger gerekli"
            PLATFORM=$2
            shift 2
            ;;
        --platform=*)
            PLATFORM=${1#*=}
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || die "--version icin bir deger gerekli"
            VERSION=$2
            shift 2
            ;;
        --version=*)
            VERSION=${1#*=}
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
            die "Bilinmeyen secenek: $1"
            ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Bu script root olarak calistirilmali: sudo sh"

for cmd in uname tar sha256sum mktemp awk grep sed tail tr; do
    command -v "$cmd" >/dev/null 2>&1 || die "Gerekli komut bulunamadi: $cmd"
done

[ "$(uname -s)" = "Linux" ] || die "Bu script yalnizca Linux'ta desteklenir"
platform_lower=$(printf '%s' "$PLATFORM" | tr '[:upper:]' '[:lower:]')
case "$platform_lower" in
    "")
        machine=$(uname -m)
        ;;
    amd64 | x86_64)
        machine="x86_64"
        ;;
    arm64 | aarch64)
        machine="aarch64"
        ;;
    *)
        die "Gecersiz PLATFORM: $PLATFORM (desteklenen: amd64, arm64)"
        ;;
esac

case "$machine" in
    x86_64 | amd64)
        ARCH="amd64"
        ;;
    aarch64 | arm64)
        ARCH="arm64"
        ;;
    *)
        die "Desteklenmeyen mimari: $machine (desteklenen: x86_64/amd64, aarch64/arm64)"
        ;;
esac

if [ "$VERSION" != "latest" ]; then
    case "$VERSION" in
        v*) ;;
        *) VERSION="v$VERSION" ;;
    esac
    case "$VERSION" in
        *[!A-Za-z0-9._-]*) die "Gecersiz surum etiketi: $VERSION" ;;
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
    die "curl veya wget bulunamadi"
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/deploy-agent-install.XXXXXX") || die "Gecici dizin olusturulamadi"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

ASSET="deploy-agent-linux-${ARCH}.tar.gz"

info "Indiriliyor: ${BASE_URL}/${ASSET}"
download "${BASE_URL}/${ASSET}" "$TMP_DIR/$ASSET" || die "Paket indirilemedi: ${BASE_URL}/${ASSET}"
info "Indiriliyor: ${BASE_URL}/SHA256SUMS"
download "${BASE_URL}/SHA256SUMS" "$TMP_DIR/SHA256SUMS" || die "SHA256SUMS indirilemedi: ${BASE_URL}/SHA256SUMS"

expected=$(awk -v asset="$ASSET" '$2 == asset { print tolower($1); exit }' "$TMP_DIR/SHA256SUMS")
[ -n "$expected" ] || die "SHA256SUMS icinde ${ASSET} bulunamadi"
actual=$(sha256sum "$TMP_DIR/$ASSET" | awk '{ print tolower($1) }')
[ "$expected" = "$actual" ] || die "SHA-256 dogrulamasi basarisiz: ${ASSET}"
info "SHA-256 dogrulandi: ${ASSET}"

mkdir -p "$TMP_DIR/extract"
tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR/extract" || die "Paket acilamadi: ${ASSET}"
[ -f "$TMP_DIR/extract/scripts/install-systemd.sh" ] || die "Paket icinde install-systemd.sh bulunamadi"
[ -f "$TMP_DIR/extract/deploy-agent" ] || die "Paket icinde deploy-agent bulunamadi"

info "systemd servisi kuruluyor..."
sh "$TMP_DIR/extract/scripts/install-systemd.sh" --bin "$TMP_DIR/extract/deploy-agent"

if [ "$START_SERVICE" -eq 0 ]; then
    info "Servis etkinlestirilmedi (--no-start)."
    exit 0
fi

if systemctl is-enabled --quiet deploy-agent.socket >/dev/null 2>&1; then
    info "Socket activation etkin; dogrudan servis baslatilmadi, mevcut kip korunuyor."
    info "Servis su an calisiyorsa yeni binary icin yeniden baslatiliyor."
    systemctl try-restart deploy-agent.service >/dev/null 2>&1 || true
else
    app_dir=$(sed -n 's/^[[:space:]]*DEPLOY_APP_DIR=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")
    if [ -n "$app_dir" ] && [ ! -d "$app_dir" ]; then
        info "Uyari: DEPLOY_APP_DIR (${app_dir}) bulunamadi; servis etkinlestirilmedi."
        info "Ayarlari duzenleyin (${ENV_FILE}) ve baslatin: sudo systemctl enable --now deploy-agent.service"
        exit 0
    fi

    if systemctl enable --quiet deploy-agent.service && systemctl restart deploy-agent.service; then
        sleep 1
        if systemctl is-active --quiet deploy-agent.service; then
            info "deploy-agent.service etkin ve calisiyor."
            info "Gunlukler: sudo journalctl -u deploy-agent -f"
        else
            info "Uyari: deploy-agent.service baslatilamadi."
            info "Kontrol: sudo systemctl status deploy-agent.service && sudo journalctl -u deploy-agent -n 50 --no-pager"
        fi
    else
        info "Uyari: deploy-agent.service etkinlestirilemedi veya baslatilamadi."
        info "Kontrol: sudo systemctl status deploy-agent.service"
    fi
fi

info "Webhook secret: sudo grep ^DEPLOY_WEBHOOK_SECRET= ${ENV_FILE}"
