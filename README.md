# infisical-deploy-webhook

Infisical'daki secret'lari kullanarak bir sunucudaki Docker Compose projesini güncelleyen webhook ajanı.

İstek geldiğinde ajan sırasıyla:

1. `Authorization: Bearer <secret>` başlığını doğrular.
2. Sunucudaki yapılandırmadan (`/etc/deploy-agent/agent.env`) okunan Universal Auth bilgileriyle Infisical'a giriş yapar.
3. `infisical run --projectId=<proje> --env=<ortam> --path=<yol> -- docker compose up -d --pull always --remove-orphans` komutunu çalıştırır.

Aynı anda yalnızca bir deploy çalışır. Webhook gövdesinde yalnızca isteğe bağlı `env` alanı bulunur; Infisical client bilgileri ve webhook anahtarı komut satırı argümanı olarak alt süreçlere verilmez.

## Kurulum Seçenekleri

- [Docker / Compose](#docker--compose-ile-kurulum)
- [systemd servisi](#systemd-ile-kurulum)
- [GitHub Actions ve release akışı](#github-actions-ve-release-akisi)

## Yapılandırma

Tüm ayarlar çalışma zamanında ortam değişkenleriyle verilir; imaja veya binary'ye gömülü değildir. Eksik ya da geçersiz ayar varsa ajan açılışta hata verir.

### Ajan değişkenleri

| Değişken | Varsayılan | Açıklama |
| --- | --- | --- |
| `DEPLOY_WEBHOOK_SECRET` | **zorunlu** | Webhook Bearer token'ı. En az 16 karakter olmalı; boşluk/kontrol karakteri içermemeli. Rastgele hex önerilir. |
| `DEPLOY_APP_DIR` | `/opt/app` | Hedef Compose projesinin dizini. Mutlak yol olmalı ve dizin mevcut olmalı. |
| `INFISICAL_PROJECT_ID` | **zorunlu** | Infisical proje kimliği (`--projectId`). Machine identity (Universal Auth) kullanıldığında `infisical run` bu değeri ister; Dashboard → proje → Settings → General bölümünden alınır. |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID` | **zorunlu** | Universal Auth machine identity Client ID. Sunucudaki `agent.env` içinde tutulur; istek gövdesine konmaz. |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` | **zorunlu** | Universal Auth machine identity Client Secret. Sunucudaki `agent.env` içinde (`root:root`, `0600`) tutulur; istek gövdesine konmaz. |
| `INFISICAL_PATH` | `/` | `infisical run --path=...` değeri. `/` ile başlamalı. |
| `DEPLOY_DEFAULT_ENV` | `prod` | İstekte `env` alanı yoksa kullanılacak Infisical ortamı. |
| `WEBHOOK_PATH` | `/v1/update` | Webhook endpoint yolu. |
| `DEPLOY_TIMEOUT_SECS` | `600` | Deploy için saniye cinsinden zaman aşımı. `0` olamaz. |
| `MAX_BODY_BYTES` | `16384` | İstek gövdesi için bayt cinsinden üst sınır (`1`-`1048576`). Aşan istekler `413` ile reddedilir. |
| `BODY_READ_TIMEOUT_SECS` | `10` | İstek gövdesinin okunması için saniye cinsinden zaman aşımı (`1`-`3600`). Aşan istekler `408` ile reddedilir. |
| `LISTEN_ADDR` | `127.0.0.1:8000` | Doğrudan dinleme adresi. systemd socket activation kullanılıyorsa yok sayılır. |
| `IDLE_EXIT_SECS` | `60` | Boşta kapanma süresi. `0` kapalıdır. Docker ve doğrudan systemd modunda `0` kullanılır. |

`WEBHOOK_PATH` yalnızca ASCII harf, rakam, `/`, `-`, `_`, `.` içerebilir; wildcard veya parametre kabul etmez.

### Compose değişkenleri

Bu değişkenler `compose.yaml` tarafından `.env` dosyasından okunur.

| Değişken | Varsayılan | Açıklama |
| --- | --- | --- |
| `DEPLOY_WEBHOOK_SECRET` | **zorunlu** | Ajana `DEPLOY_WEBHOOK_SECRET` olarak aktarılır. |
| `DEPLOY_BIND_ADDR` | `127.0.0.1` | Host üzerinde yayınlanacak arayüz. Dışarıya açmak yerine ters proxy kullanın. |
| `DEPLOY_PORT` | `8000` | Host ve container portu birlikte bu değerden hesaplanır. |
| `DEPLOY_APP_DIR` | `/opt/app` | Host'taki hedef dizin. Container içinde de aynı yola bağlanır. |
| `DEPLOY_AGENT_IMAGE` | `ghcr.io/theunal/infisical-deploy-webhook:latest` | Kullanılacak imaj. Docker Hub için `<kullanici>/infisical-deploy-webhook:<sürüm>` kullanın. Üretimde sürüm etiketi sabitleyin. |
| `DEPLOY_DOCKER_SOCKET` | `/var/run/docker.sock` | Host'taki Docker soketinin yolu. Container içinde her zaman `/var/run/docker.sock` olur. |
| `INFISICAL_PROJECT_ID` | **zorunlu** | Ajana aktarılır. |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID` | **zorunlu** | Ajana aktarılır. |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` | **zorunlu** | Ajana aktarılır. |
| `INFISICAL_PATH` | `/` | Ajana aktarılır. |
| `DEPLOY_DEFAULT_ENV` | `prod` | Ajana aktarılır. |
| `WEBHOOK_PATH` | `/v1/update` | Ajana aktarılır. |
| `DEPLOY_TIMEOUT_SECS` | `600` | Ajana aktarılır. |
| `MAX_BODY_BYTES` | `16384` | Ajana aktarılır. |
| `BODY_READ_TIMEOUT_SECS` | `10` | Ajana aktarılır. |

Compose modunda `IDLE_EXIT_SECS=0` ve `LISTEN_ADDR=0.0.0.0:${DEPLOY_PORT}` otomatik ayarlanır.

## Docker / Compose ile Kurulum

Ön koşullar: Docker Engine, Compose eklentisi ve hedef dizinde (`DEPLOY_APP_DIR`) çalıştırılabilir bir Compose projesi.

Varsayılan imaj GHCR'dedir; paket herkese açık değilse önce giriş yapın:

```bash
docker login ghcr.io
```

Docker Hub imajını kullanmak için `.env` içinde `DEPLOY_AGENT_IMAGE=<dockerhub-kullanici-adiniz>/infisical-deploy-webhook:<sürüm>` ayarlayın; imaj private ise `docker login` çalıştırın.

Kurulum dosyaları repodaki `compose.yaml` ve `.env.example` dosyalarıdır:

```bash
cp .env.example .env
chmod 600 .env
# .env içinde DEPLOY_WEBHOOK_SECRET, DEPLOY_APP_DIR, DEPLOY_PORT,
# INFISICAL_PROJECT_ID, INFISICAL_UNIVERSAL_AUTH_CLIENT_ID ve
# INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET değerlerini düzenleyin.
# Secret üretmek için: openssl rand -hex 32
```

Not: Compose modunda bu değerler container ortam değişkeni olarak geçer ve `docker inspect` ile görülebilir; mümkünse systemd + `root:root 0600` `/etc/deploy-agent/agent.env` kurulumunu tercih edin.

`DEPLOY_APP_DIR` altında hedef projenin `compose.yaml` veya `docker-compose.yml` dosyası bulunmalıdır. Örneğin `/opt/app/compose.yaml`.

```bash
docker compose pull
docker compose up -d
docker compose logs -f deploy-agent
```

Varsayılan olarak ajan yalnızca `127.0.0.1:8000` üzerinde dinler. Dışarıya açmak için doğrudan port yayınlamak yerine TLS sonlandıran bir ters proxy kullanın.

### Yerel imajla çalıştırma

Yayınlanmış imaj yerine kaynaktan derlemek için:

```bash
docker build -t infisical-deploy-webhook:local .
```

`.env` içinde `DEPLOY_AGENT_IMAGE=infisical-deploy-webhook:local` yapıp `docker compose up -d` çalıştırın.

### Önemli notlar

- `DEPLOY_APP_DIR` host ve container içinde aynı yolda bağlanır. Hedef Compose projesindeki göreli volume yolları host'ta bu yola göre çözülür.
- Docker socket'i bağlamak container'a host üzerinde root yetkisine eşdeğer erişim verir. Ajan yalnızca güvenilir bir ağda ve tercihen ters proxy arkasında çalıştırılmalıdır.
- Private registry kullanıyorsanız `compose.yaml` içindeki yorumlu `/root/.docker/config.json` bağlamasını açabilirsiniz.

## systemd ile Kurulum

Ön koşullar:

- systemd çalışan Linux (`linux-amd64` ve `linux-arm64` statik musl binary'leri yayınlanır).
- Docker Engine ve Compose eklentisi (`docker compose version` çalışmalı).
- Infisical CLI (`infisical` komutu `PATH` içinde olmalı). Kurulum sırasında `PATH` içinde bulunamazsa script, GitHub’daki `Infisical/cli` son sürümünü SHA-256 doğrulamasıyla `/usr/local/bin/infisical` altına otomatik kurar. Belirli bir CLI sürümü için `INFISICAL_VERSION=0.46.5` verilebilir.
- Hedef dizinde (`DEPLOY_APP_DIR`, varsayılan `/opt/app`) çalıştırılabilir bir Compose projesi.

### GitHub üzerinden tek komutla kurulum ve güncelleme

Repo klonlamadan, tek satırla en son sürümü kurun veya mevcut systemd kurulumunu güncelleyin:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh | sudo sh
```

Script GitHub'daki en son release'i (`latest`) ve `SHA256SUMS` dosyasını otomatik bulur, SHA-256 doğrulamasını yapar. Platformu `uname -m` ile algılar ve varsayılan olarak kullanır; ardından İngilizce sorularla onay ister:

```text
Platform [amd64/arm64] (default: amd64):
Install deploy-agent (latest) for linux/amd64? [Y/n]:
```

Mevcut systemd kurulumu bulunursa onay sorusu `Update existing deploy-agent (latest) for linux/amd64? [Y/n]:` şeklinde gelir.

- Varsayılan platformu kabul etmek için **Enter**'a basın.
- Platformu elle değiştirmek için `amd64` veya `arm64` yazın (`x86_64`/`aarch64` de kabul edilir).
- Kurulumu iptal etmek için onay sorusuna `n` yazın.
- Sürüm etiketi girmeniz gerekmez; GitHub'daki en son release otomatik seçilir.

Kurulum ayarlarını komutun başında ortam değişkeni olarak verebilirsiniz:

| Değişken | Açıklama | Varsayılan |
| --- | --- | --- |
| `PORT` | HTTP dinleme portu (`1-65535`). `agent.env` içindeki `LISTEN_ADDR` ve socket unit'indeki `ListenStream` değerini günceller. | `8000` |
| `DEPLOY_APP_DIR` | Compose projesinin bulunduğu mutlak dizin. Belirtilirse dizin yoksa oluşturulur ve `agent.env` içine yazılır. | `/opt/app` |
| `INSTALL_DIR` | `deploy-agent` binary'sinin kurulacağı mutlak dizin. Systemd unit'indeki `ExecStart` buna göre güncellenir. | `/usr/local/bin` |
| `DEPLOY_WEBHOOK_SECRET` | Webhook Bearer anahtarı (en az 16 karakter; harf, rakam ve `._~+/=-`). Belirtilmezse ilk kurulumda rastgele 64 karakter üretilir, güncellemede mevcut değer korunur. | Rastgele |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID` | Infisical machine identity Client ID'si. Verilirse `agent.env` içine yazılır, ekrana basılmaz. | Placeholder |
| `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` | Infisical machine identity Client Secret'ı. Verilirse `agent.env` içine yazılır, ekrana basılmaz. | Placeholder |
| `INFISICAL_VERSION` | Infisical CLI eksikse kurulacak sürüm (örnek `0.46.5` veya `v0.46.5`). | `latest` |
| `PLATFORM` | Mimariyi zorlar (`amd64` veya `arm64`). | Otomatik (`uname -m`) |

Örnek — 8080 portu, `/srv/myapp` compose dizini, `/opt/deploy-agent` binary dizini ve kendi webhook anahtarınızla kurulum:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh \
  | sudo PORT=8080 DEPLOY_APP_DIR=/srv/myapp INSTALL_DIR=/opt/deploy-agent \
      DEPLOY_WEBHOOK_SECRET="uzun-ve-gizli-anahtariniz-1234" sh
```

Kurulum veya güncelleme sonunda anahtar ekrana yazılmaz; yalnızca dosya konumu ve okuma komutu gösterilir (`sudo cat /etc/deploy-agent/agent.env`). Anahtar `root:root` sahipliğinde ve `0600` izinli dosyada tutulur.

`DEPLOY_WEBHOOK_SECRET` verilmezse ilk kurulumda rastgele üretilir ve güncellemelerde değişmez. Yalnızca açıkça yeni bir değer verirseniz güncellenir.

Varsayılanları etkileşimsiz kabul etmek için (`--yes` eklendiğinde `PORT` verilmezse `8000`, `DEPLOY_APP_DIR` verilmezse `/opt/app` kullanılır):

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh | sudo sh -s -- --yes
```

Platformu, sürümü veya portu elle sabitlemek için:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh \
  | sudo sh -s -- --platform arm64 --yes

curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh \
  | sudo sh -s -- --version v0.1.0 --yes

curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh \
  | sudo PORT=8080 sh -s -- --yes
```

Mevcut kurulum algılanırsa script güncelleme yapar:

- `/etc/deploy-agent/agent.env` dosyası korunur. Yalnızca `PORT`, `DEPLOY_APP_DIR`, `DEPLOY_WEBHOOK_SECRET`, `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID` veya `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` açıkça verilmişse ilgili değer güncellenir.
- Binary ve systemd unit dosyaları yenilenir.
- `INSTALL_DIR` verilmemişse mevcut `ExecStart` dizini korunur.
- `PORT` verilmemişse mevcut port (`agent.env` ve socket unit'i) korunur.
- Doğrudan modda servis etkinleştirilip yeni binary ile yeniden başlatılır.
- Socket activation etkinse bu kip korunur; servis çalışıyorsa yeniden başlatılır, boştaysa yeni binary bir sonraki bağlantıda kullanılır.

İlk kurulumda `DEPLOY_APP_DIR` (varsayılan `/opt/app`) mevcut değilse doğrudan servis başlatılmaz, ayarları düzenlemeniz için bilgi verilir. Sadece dosyaları kurup servisi başlatmamak için `--no-start` ekleyin:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/install.sh \
  | sudo sh -s -- --yes --no-start
```

Notlar:

- GitHub deposu ve release'ler herkese açık olmalıdır; aksi halde kimlik doğrulamasız indirme başarısız olur.
- Etkileşimli sorular terminalden (`/dev/tty`) okunur; `curl ... | sudo sh` şeklinde çalıştırmak soruları engellemez.
- Terminal yoksa `--yes` verilmesi gerekir; platform otomatik algılanır veya `--platform amd64|arm64` ile sabitlenebilir.
- Kurulum scripti `amd64` ve `arm64` platformlarını destekler (`linux/amd64`, `linux/arm64`).
- Script çıktıları terminalde renklidir; `NO_COLOR=1` veya `TERM=dumb` ile renkler kapatılabilir. Pipe/dosya çıktılarında ANSI kodu üretilmez.

### Release paketini elle kurma

`latest` yolu GitHub'daki en son sürümü otomatik seçer; yalnızca platformu belirtmeniz yeterlidir:

```bash
PLATFORM=arm64 # amd64 veya arm64
curl -fLO "https://github.com/theunal/infisical-deploy-webhook/releases/latest/download/deploy-agent-linux-${PLATFORM}.tar.gz"
curl -fLO "https://github.com/theunal/infisical-deploy-webhook/releases/latest/download/SHA256SUMS"
grep "  deploy-agent-linux-${PLATFORM}.tar.gz\$" SHA256SUMS | sha256sum -c -
mkdir -p deploy-agent-linux-${PLATFORM}
tar -xzf deploy-agent-linux-${PLATFORM}.tar.gz -C deploy-agent-linux-${PLATFORM}
cd deploy-agent-linux-${PLATFORM}
sudo ./scripts/install-systemd.sh
```

Belirli bir sürümü elle kurmak için URL'lerdeki `latest/download` kısmı yerine `download/vX.Y.Z` kullanın (örnek: `download/v0.1.0`).

Kaynaktan kurulum için Linux üzerinde `cargo build --release` sonrasında:

```bash
sudo ./scripts/install-systemd.sh --bin target/release/deploy-agent
```

Port ve dizinleri ortam değişkenleriyle doğrudan `install-systemd.sh` dosyasına da verebilirsiniz:

```bash
sudo PORT=8080 DEPLOY_APP_DIR=/srv/myapp INSTALL_DIR=/opt/deploy-agent \
  DEPLOY_WEBHOOK_SECRET="uzun-ve-gizli-anahtariniz-1234" \
  INFISICAL_VERSION=0.46.5 \
  ./scripts/install-systemd.sh --bin target/release/deploy-agent
```

Infisical CLI sistemde yoksa `install-systemd.sh` ve uzaktan kurulum scripti `Infisical/cli` GitHub Release paketini indirip SHA-256 doğrulamasıyla `/usr/local/bin/infisical` altına kurar; komut bulunamazsa hata verip Infisical dokümantasyon bağlantısını gösterir.

`install-systemd.sh` şunları yapar:

- `deploy-agent` sistem kullanıcısını ve grubunu yoksa oluşturur (oluşturduğunu `/etc/deploy-agent/.created-user` ve `.created-group` dosyalarına UID/GID ile kaydeder), kullanıcıyı `docker` grubuna ekler.
- Binary'yi `INSTALL_DIR` (varsayılan `/usr/local/bin`) altına `deploy-agent` adıyla kopyalar; unit dosyalarını `/etc/systemd/system/` altına yazar ve mevcut kurulumda bunları günceller.
- `/etc/deploy-agent/agent.env` dosyasını ilk kurulumda rastgele bir secret ile oluşturur; mevcut dosyayı **asla ezmez** (yalnızca açıkça verilen `PORT` / `DEPLOY_APP_DIR` / `DEPLOY_WEBHOOK_SECRET` değerlerini günceller).
- Webhook anahtarını ekrana yazmaz; yalnızca `/etc/deploy-agent/agent.env` konumunu ve `sudo cat /etc/deploy-agent/agent.env` komutunu gösterir.
- `PORT` verilmişse `LISTEN_ADDR` ve socket unit'indeki `ListenStream` değerini bu portla günceller.
- `DEPLOY_APP_DIR` verilmiş ve dizin yoksa oluşturur.
- `systemctl daemon-reload` çalıştırır; servisi kendiliğinden başlatmaz (uzak kurulum scripti ayrıca etkinleştirip başlatır).

Ardından ayarları düzenleyin:

```bash
sudo nano /etc/deploy-agent/agent.env
sudo cat /etc/deploy-agent/agent.env
```

### Varsayılan mod: doğrudan dinleme

Bu modda port ve tüm ayarlar `/etc/deploy-agent/agent.env` dosyasından yönetilir. `LISTEN_ADDR=127.0.0.1:8000` ve `IDLE_EXIT_SECS=0` varsayılan değerlerdir.

```bash
sudo systemctl enable --now deploy-agent.service
sudo systemctl status deploy-agent.service
sudo journalctl -u deploy-agent -f
```

Değişikliklerden sonra:

```bash
sudo systemctl restart deploy-agent.service
```

### Opsiyonel mod: socket activation

Bu modda servis yalnızca bağlantı geldiğinde başlar ve `IDLE_EXIT_SECS` süresi kadar boşta kalınca kapanır. Soket systemd tarafından açık tutulur.

1. `/etc/deploy-agent/agent.env` içinde `IDLE_EXIT_SECS=60` yapın.
2. Portu `/etc/systemd/system/deploy-agent.socket` içindeki `ListenStream=` satırında ayarlayın (varsayılan `127.0.0.1:8000`).
3. Doğrudan modu kapatıp socket'i etkinleştirin:

```bash
sudo systemctl disable --now deploy-agent.service
sudo systemctl daemon-reload
sudo systemctl enable --now deploy-agent.socket
sudo systemctl status deploy-agent.socket
```

Socket activation modunda portu socket dosyası belirler; `LISTEN_ADDR` yok sayılır. Aynı anda hem `deploy-agent.service` hem `deploy-agent.socket` etkinleştirilmemelidir. Unit dosyasını güncellemek port değişikliğini sıfırlayacağı için kalıcı özelleştirmeleri `systemctl edit deploy-agent.socket` ile drop-in olarak yapın:

```ini
[Socket]
ListenStream=
ListenStream=127.0.0.1:9000
```

Socket modunda düşük port kullanmayın; ters proxy tercih edin.

### systemd güvenlik notları

- `agent.env` dosyası `root:root` ve `0600` izinlerle tutulur; Infisical client ID/secret ve project ID bu dosyada saklanır, webhook gövdesine veya GitHub'a konmaz.
- Kurulum scripti `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID` / `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` değerlerini ortamdan alırsa `agent.env` içine yazar ve asla ekrana basmaz. Elle eklemek için `sudo nano /etc/deploy-agent/agent.env` kullanın.
- Servis `ProtectSystem=strict`, `ProtectHome=true`, `NoNewPrivileges=true` ve `PrivateTmp=true` gibi sıkılaştırmalarla çalışır.
- Infisical CLI'ın oturum/önbellek dosyaları için `HOME=/var/lib/deploy-agent` kullanılır. Kurulum scripti `/var/lib/deploy-agent/.docker` dizinini `deploy-agent:deploy-agent` ve `0700` izinle otomatik oluşturur; private registry için kurulum sonunda gösterilen komutla giriş yapılır: `sudo -u deploy-agent docker --config /var/lib/deploy-agent/.docker login -u <dockerhub-kullanici>`. Config dosyası `/var/lib/deploy-agent/.docker/config.json` altında `0600` olarak tutulmalıdır.
- Docker socket erişimi `docker` grubu üzerinden verilir; bu da host üzerinde root yetkisine eşdeğerdir.

### Sorun giderme

- `deploy failed: infisical run: Permission denied (os error 13)`: Servis kullanıcısı `deploy-agent`, `DEPLOY_APP_DIR` dizinine giremiyor veya okuyamıyor demektir. Kurulum scripti bunu kurulum sırasında kontrol eder ve servisi başlatmadan uyarır. Elle kontrol için:
  ```bash
  sudo grep '^DEPLOY_APP_DIR=' /etc/deploy-agent/agent.env
  namei -l /opt/app   # kendi DEPLOY_APP_DIR değerinizi yazın
  sudo -u deploy-agent sh -c 'cd /opt/app && ls -A >/dev/null'
  ```
  Kurulum/güncelleme scripti eski kurulumlarda `DEPLOY_APP_DIR` erişilemiyorsa bunu otomatik düzeltmeyi dener (`setfacl` varsa yalnızca `deploy-agent` için `rX` ACL'i, yoksa dizin sahipliğini `deploy-agent:deploy-agent` yapar); yine erişilemezse uyarıp servisi başlatmaz. Elle düzeltmek için: `sudo chown -R deploy-agent:deploy-agent /opt/app` ve ardından `sudo systemctl restart deploy-agent.service`. `DEPLOY_APP_DIR` `/root`, `/home` veya `/run/user` altındaysa `ProtectHome=true` nedeniyle erişilemez; projeyi `/opt/app` gibi bir yola taşıyın (veya `sudo systemctl edit deploy-agent.service` ile `[Service]` altında `ProtectHome=false` ekleyin).

### Kaldırma

systemd kurulumunu tek satırla kaldırabilirsiniz:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/uninstall.sh | sudo sh
```

Script şunları yapar:

- `deploy-agent.socket` ve `deploy-agent.service` servislerini durdurur ve devre dışı bırakır.
- Unit dosyalarını, drop-in'lerini ve sembolik bağlantıları siler, `systemctl daemon-reload` çalıştırır.
- Binary'yi (`INSTALL_DIR` veya mevcut unit'teki `ExecStart` dizini; varsayılan `/usr/local/bin/deploy-agent`) siler.
- `/etc/deploy-agent` ayar dizinini ve `/var/lib/deploy-agent` durum dizinini siler.
- `deploy-agent` servis kullanıcı/gruplarını yalnızca kurulum scripti tarafından oluşturulduysa siler (`/etc/deploy-agent/.created-user` ve `.created-group` işaret dosyaları ve kayıtlı UID/GID kontrol edilir); önceden var olan veya kimliği değişmiş kullanıcı/gruplara dokunmaz.
- `DEPLOY_APP_DIR` altındaki Compose projesine ve journal loglarına dokunmaz.

Etkileşimli olarak kaldırma onayı sorar (`Remove deploy-agent from this system? [y/N]:`). Etkileşimsiz kullanım için `--yes` ekleyin. Ayarları ve webhook secret'ını korumak için `--keep-config` kullanın:

```bash
curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/uninstall.sh | sudo sh -s -- --yes

curl -fsSL https://raw.githubusercontent.com/theunal/infisical-deploy-webhook/main/scripts/uninstall.sh | sudo sh -s -- --keep-config --yes
```

Elle kaldırma için scripti indirip çalıştırabilirsiniz:

```bash
sudo ./scripts/uninstall.sh --yes
```

## Webhook Kullanımı

```bash
curl -X POST "http://127.0.0.1:8000/v1/update" \
  -H "Authorization: Bearer ${DEPLOY_WEBHOOK_SECRET}" \
  -H "Content-Type: application/json" \
  -d '{"env":"prod"}'
```

- Gövde opsiyoneldir: boş gövde veya `{}` gönderilirse `DEPLOY_DEFAULT_ENV` kullanılır.
- `{"env":"<ortam>"}` yalnızca ortamı belirtir; Infisical client bilgileri istekte gönderilmez, sunucudaki `agent.env` dosyasından okunur.
- Bilinmeyen alan içeren gövde (ör. eski `client_id`/`client_secret` alanları) `422 Invalid payload` ile reddedilir.
- `WEBHOOK_PATH` değiştirildiyse URL de buna göre değişir.
- İstek, deploy tamamlanana kadar açık kalır ve sonucu döner.

### GitHub Actions örneği

GitHub tarafında yalnızca webhook anahtarı secret olarak tutulur; Infisical kimlik bilgileri GitHub'a konmaz:

```yaml
- name: Deploy tetikle
  env:
    DEPLOY_WEBHOOK_SECRET: ${{ secrets.DEPLOY_WEBHOOK_SECRET }}
  run: |
    curl -fsS -X POST "https://sunucu-adresiniz.com/v1/update" \
      -H "Authorization: Bearer ${DEPLOY_WEBHOOK_SECRET}" \
      -H "Content-Type: application/json" \
      -d '{"env":"prod"}'
```

| Durum | Yanıt | Anlam |
| --- | --- | --- |
| `200` | `{"status":"updated"}` | Deploy başarılı |
| `401` | `{"detail":"Unauthorized"}` | Bearer token geçersiz (gövde okunmadan) |
| `408` | `{"detail":"Request timeout"}` | İstek gövdesi `BODY_READ_TIMEOUT_SECS` içinde okunamadı |
| `409` | `{"detail":"Deploy already running"}` | Başka bir deploy sürüyor |
| `413` | `{"detail":"Payload too large"}` | İstek gövdesi `MAX_BODY_BYTES` sınırını aşıyor |
| `400` | `{"detail":"Invalid payload"}` | İstek gövdesi okunamadı |
| `422` | `{"detail":"Invalid payload"}` / `{"detail":"Invalid env"}` | Gövde veya ortam adı geçersiz |
| `500` | `{"detail":"Deploy failed"}` | Giriş, Infisical veya Compose adımı başarısız |

Gövde boyutu sınırı ve okuma zaman aşımı, yetki kontrolünden sonra uygulanır; yetkisiz istekler gövde tamponlayamaz. Deploy süresi ayrıca `DEPLOY_TIMEOUT_SECS` ile sınırlıdır.

## GitHub Actions ve Release Akışı

- **CI** (`.github/workflows/ci.yml`): pull request ve `main` push'larında `shellcheck`, `cargo fmt --check`, `cargo clippy -D warnings` ve `cargo test` çalışır. Docker imaj build job'ı (`docker compose config` ve imaj build testi) şu an geçici olarak devre dışıdır (`ENABLE_DOCKER` repository variable'ı tanımlı değil; açmak için **Settings → Secrets and variables → Actions → Variables** altında `ENABLE_DOCKER=true` ekleyin).
- **Release** (`.github/workflows/release.yml`): yalnızca `vX.Y.Z` biçimindeki etiketlerde tetiklenir. Önce CI kontrollerini çalıştırır, ardından:
  - GHCR/Docker Hub imaj job'ı `ENABLE_DOCKER=true` repository variable'ı tanımlıysa çalışır; `linux/amd64` ve `linux/arm64` imajlarını GHCR'ye ve secret tanımlıysa Docker Hub'a gönderir (`X.Y.Z`, `X.Y`, `latest`).
  - GitHub'ın amd64 ve arm64 runner'larında statik musl binary'leri derler; her mimari için systemd unit'leri, kurulum scriptleri ve README içeren `deploy-agent-linux-amd64.tar.gz` ve `deploy-agent-linux-arm64.tar.gz` paketlerini üretir.
  - İki paketi ve birleştirilmiş `SHA256SUMS` dosyasını GitHub Release'e ekler.

Release oluşturmak için:

1. `Cargo.toml` içindeki `version` değerini güncelleyin (örnek `0.1.0`).
2. Değişikliği commit'leyip `v0.1.0` gibi bir etiket push edin:

```bash
git tag v0.1.0
git push origin v0.1.0
```

Etiket ile `Cargo.toml` sürümü uyuşmazsa release başarısız olur. GHCR push'u için ek secret gerekmez; `GITHUB_TOKEN` otomatik kullanılır.

### Docker Hub'a otomatik yayın

Release akışının imajı Docker Hub hesabınıza da göndermesi için repository ayarlarında (**Settings → Secrets and variables → Actions → New repository secret**) iki secret tanımlayın:

| Secret | Açıklama |
| --- | --- |
| `DOCKERHUB_USERNAME` | Docker Hub kullanıcı adınız. |
| `DOCKERHUB_TOKEN` | Docker Hub → Account settings → Personal access tokens bölümünden oluşturulan, **Read & Write** yetkili access token. |

Bu secret'lar tanımlıysa release imajı `docker.io/<DOCKERHUB_USERNAME>/infisical-deploy-webhook` adresine `X.Y.Z`, `X.Y` ve `latest` etiketleriyle gönderilir. Tanımlı değilse release yine başarılı olur; yalnızca GHCR'ye push edilir ve workflow uyarı verir.

İlk push'ta Docker Hub deposu otomatik oluşturulur. Sunucuların giriş yapmadan çekebilmesi için depo görünürlüğünü Docker Hub üzerinden **Public** yapın veya sunucuda `docker login` kullanın.

Not: `linux/arm64` paketi GitHub'ın arm64 runner'ında derlenir; bu runner'lar herkese açık depolarda ücretsizdir. Özel depolarda kullanılabilirlik GitHub planınıza bağlıdır.

GHCR paketi ilk yayında private olabilir. Sunucuların giriş yapmadan çekebilmesi için GitHub üzerinde paket ayarlarından görünürlüğü **Public** yapın veya sunucuda `docker login ghcr.io` kullanın.

## Proje Yapısı

```text
src/main.rs                       HTTP sunucusu, auth ve deploy akışı
src/config.rs                     Ortam değişkeni okuma ve doğrulama
Dockerfile                        Çok aşamalı üretim imajı
compose.yaml                      GHCR imajıyla çalıştırma
.env.example                      Compose ortam örneği
deploy/systemd/                   Service, socket ve env örnekleri
scripts/install-systemd.sh        systemd kurulum scripti
scripts/install.sh                GitHub Release'ten uzaktan kurulum scripti
scripts/uninstall.sh              systemd kurulumunu kaldırma scripti
.github/workflows/                CI ve release akışları
```
