#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "Запустите от root: sudo bash $0" >&2; exit 1; }

LOG=/var/log/3x-ui-plus-install.log
PROGRESS_ACTIVE=false
CURRENT_STAGE="инициализация"
ERROR_REPORTED=false
page_mode=""
page_status=""
PROGRESS_LINES=0

ok()   { printf '\033[1;32m%s\033[0m\n' "$*"; }
info() { printf '\033[1;34m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*" >&2; }
err()  { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }

init_log() {
    install -d -m 700 "${LOG%/*}"
    touch "$LOG"; chmod 600 "$LOG"; chown root:root "$LOG"
    printf '\n===== 3x-UI Plus: %s =====\n' "$(date -Is)" >>"$LOG"
}
progress() {
    local percent=$1 text=$2 width bar_width filled empty done_part todo_part lines=3 title="3x-UI Plus"
    width=$(tput cols 2>/dev/null || printf '80'); [[ "$width" =~ ^[0-9]+$ ]] || width=80
    bar_width=$((width - 12)); ((bar_width > 90)) && bar_width=90; ((bar_width < 36)) && bar_width=36
    filled=$((percent * bar_width / 100)); empty=$((bar_width - filled))
    printf -v done_part '%*s' "$filled" ''; done_part=${done_part// /█}
    printf -v todo_part '%*s' "$empty" ''; todo_part=${todo_part// /░}
    [[ -n "$page_status" ]] && lines=4
    if [[ "$PROGRESS_ACTIVE" == true ]]; then printf '\033[%dA' "$PROGRESS_LINES"; else clear 2>/dev/null || printf '\033[2J\033[H'; PROGRESS_ACTIVE=true; fi
    printf '\033[2K\r\033[1;36m╭─ %s ─╮\033[0m\n' "$title"
    printf '\033[2K\r│\033[1;34m%s\033[0m%s│ \033[1m%3d%%\033[0m\n' "$done_part" "$todo_part" "$percent"
    printf '\033[2K\r%s\n' "$text"
    [[ -n "$page_status" ]] && printf '\033[2K\r%s\n' "$page_status"
    if ((PROGRESS_LINES > lines)); then printf '\033[2K\r'; fi
    PROGRESS_LINES=$lines
}
progress_clear() {
    [[ "$PROGRESS_ACTIVE" == true ]] || return 0
    printf '\033[%dA\033[J' "$PROGRESS_LINES"; PROGRESS_ACTIVE=false; PROGRESS_LINES=0
}
show_failure() {
    local status=$1
    ERROR_REPORTED=true; progress_clear
    err "Ошибка на этапе «$CURRENT_STAGE» (код $status). Лог: $LOG"
    err "Последние строки журнала:"
    tail -n 20 "$LOG" >&2 || true
}
run_stage() {
    local percent=$1 label=$2; shift 2
    CURRENT_STAGE=$label; ERROR_REPORTED=false; progress "$percent" "$label"
    "$@" >>"$LOG" 2>&1
}
on_unexpected_error() {
    local status=$?
    [[ "$ERROR_REPORTED" == true ]] || show_failure "$status"
    exit "$status"
}
trap on_unexpected_error ERR

XUIDB=/etc/x-ui/x-ui.db
STATE=/etc/3x-ui-plus.env
LEGACY_STATE=/etc/3x-ui-min.env
BACKUP_ROOT=/var/backups/3x-ui-plus
PLUS_STREAM=/etc/nginx/stream-enabled/3x-ui-plus.conf
LEGACY_STREAM=/etc/nginx/stream-enabled/3x-ui-min.conf
panel_domain=""
site_domain=""
site_cert=""
site_key=""
panel_cert=""
panel_key=""
panel_backend_port=""
site_backend_port=""
PANEL_VERSION=""
RESUME=n
INSTALL=y
MODE=fresh
panel_password_known=false
cert_provider="letsencrypt"
cert_renewal="certbot (systemd timer)"
tls_mode="https"
deferred_email=""
RATE_LIMIT_DOMAIN=""
RATE_LIMIT_RETRY=""
RATE_LIMIT_EPOCH=""
RUNSSL=/root/runssl.sh
RUNSSL_ENV=/etc/3x-ui-plus/runssl.env
RUNSSL_HELPER=/usr/local/lib/3x-ui-plus/configure-https.sh
RUNSSL_LOG=/var/log/3x-ui-plus-runssl.log
ACME_PROVIDER=""
ACME_VERSION="3.1.5"
ACME_HOME=/root/.acme.sh
ACME_CERT_ROOT=/etc/3x-ui-plus/certs

usage() {
    cat <<'EOF'
Использование: sudo bash install-min.sh [параметры]
  -subdomain ДОМЕН         отдельный домен панели
  -reality_domain ДОМЕН    основной сайт и маскировка REALITY
  -version ВЕРСИЯ          версия 3x-UI, например v2.9.4
  -resume y                явно запустить восстановление существующей установки
  -install y|n             устанавливать системные пакеты при первой установке
EOF
}
while (($#)); do
    case "$1" in
        -subdomain) (($# >= 2)) || { err "Нет значения для -subdomain."; exit 2; }; panel_domain=$2; shift 2 ;;
        -reality_domain) (($# >= 2)) || { err "Нет значения для -reality_domain."; exit 2; }; site_domain=$2; shift 2 ;;
        -version) (($# >= 2)) || { err "Нет значения для -version."; exit 2; }; PANEL_VERSION=$2; shift 2 ;;
        -resume) (($# >= 2)) || { err "Нет значения для -resume."; exit 2; }; RESUME=$2; shift 2 ;;
        -install) (($# >= 2)) || { err "Нет значения для -install."; exit 2; }; INSTALL=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) err "Неизвестный аргумент: $1"; usage; exit 2 ;;
    esac
done

check_os() {
    local id version
    id=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"')
    version=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"')
    case "$id:$version" in ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;; *) err "Поддерживаются Ubuntu 24.04/26.04 и Debian 12/13 (обнаружено: $id $version)."; exit 1 ;; esac
    if grep -m1 'model name' /proc/cpuinfo 2>/dev/null | grep -qi QEMU; then
        err "Обнаружен эмулируемый QEMU CPU. Попросите хостера включить host-passthrough."; exit 1
    fi
}
randstr() { local s; s=$(head -c 4096 /dev/urandom | tr -dc 'a-zA-Z0-9' | head -c "$1" || true); ((${#s} == $1)) || return 1; printf '%s\n' "$s"; }
port_forbidden() { case "$1" in 22|80|443|7443|8443|9443|6443|5443|4443|8181) return 0 ;; *) return 1 ;; esac; }
port_occupied() {
    local p=$1
    if command -v ss >/dev/null 2>&1; then
        ss -H -lntu 2>/dev/null | awk -v p="$p" '{ a=$5; sub(/%[^:]*:/, ":", a); if (a ~ (":" p "$") || a == p) found=1 } END { exit !found }'
        return
    fi
    command -v nc >/dev/null 2>&1 && { nc -z -w 1 127.0.0.1 "$p" >/dev/null 2>&1 || nc -z -w 1 ::1 "$p" >/dev/null 2>&1; }
}
free_backend_port() {
    local p
    while :; do
        p=$((20000 + ((((RANDOM << 15) | RANDOM)) % 41000)))
        port_forbidden "$p" && continue
        [[ "$p" != "${panel_port:-}" && "$p" != "${panel_backend_port:-}" && "$p" != "${site_backend_port:-}" ]] || continue
        port_occupied "$p" || { printf '%s\n' "$p"; return; }
    done
}
free_port() { local p; while :; do p=$(( ((RANDOM<<15)|RANDOM) % 49152 + 10000 )); port_forbidden "$p" && continue; port_occupied "$p" || { echo "$p"; return; }; done; }
valid_domain() { [[ ${#1} -le 253 && "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_backend_port() { valid_port "$1" && ((10#$1 >= 20000 && 10#$1 <= 60999)) && ! port_forbidden "$1"; }
valid_path() { [[ "$1" =~ ^[A-Za-z0-9_-]{4,80}$ ]]; }
valid_email() { [[ ${#1} -le 254 && "$1" =~ ^[A-Za-z0-9.!#$%\&*+/=?^_{|}~-]+@[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; }
valid_credential() { [[ -n "$1" && ${#1} -le 256 && "$1" != *$'\n'* && "$1" != *$'\r'* ]]; }
valid_cert_path() {
    local path=$1 domain=$2 lineage base
    valid_domain "$domain" || return 1
    case "$path" in
        /etc/letsencrypt/live/*/fullchain.pem|/etc/letsencrypt/live/*/privkey.pem)
            lineage=${path#/etc/letsencrypt/live/}; lineage=${lineage%%/*}; base=${lineage%-[0-9]*}
            [[ "$lineage" == "$domain" || ( "$base" == "$domain" && "$lineage" =~ ^${domain//./\.}-[0-9]+$ ) ]]
            ;;
        /etc/3x-ui-plus/certs/*/fullchain.pem|/etc/3x-ui-plus/certs/*/privkey.pem)
            lineage=${path#/etc/3x-ui-plus/certs/}; lineage=${lineage%%/*}
            [[ "$lineage" == "$domain" ]] &&
                [[ "$path" == "/etc/3x-ui-plus/certs/$domain/fullchain.pem" || "$path" == "/etc/3x-ui-plus/certs/$domain/privkey.pem" ]]
            ;;
        /root/.acme.sh/*/fullchain.cer|/root/.acme.sh/*/*.key)
            lineage=${path#/root/.acme.sh/}; lineage=${lineage%%/*}
            [[ "$lineage" == "$domain" || "$lineage" == "${domain}_ecc" ]] &&
                [[ "$path" == "/root/.acme.sh/$lineage/fullchain.cer" || "$path" == "/root/.acme.sh/$lineage/$domain.key" ]]
            ;;
        *) return 1 ;;
    esac
}
valid_cert_paths_pair() {
    local cert=$1 key=$2
    [[ "${cert%/*}" == "${key%/*}" ]]
}
public_ipv4() { local ip=$1 a b c d n; [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1; IFS=. read -r a b c d <<<"$ip"; for n in "$a" "$b" "$c" "$d"; do ((10#$n <= 255)) || return 1; done; ((a != 0 && a != 10 && a != 127 && !(a == 169 && b == 254) && !(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168) && !(a == 100 && b >= 64 && b <= 127) && a < 224)); }

# Import only the small allow-listed subset. Unknown legacy keys are ignored rather
# than evaluated, allowing safe migration from earlier state formats.
load_state() {
    local state_file=$STATE line k value seen=" "
    [[ -f "$state_file" ]] || state_file=$LEGACY_STATE
    [[ -f "$state_file" && -x /usr/local/x-ui/x-ui && -s "$XUIDB" ]] || return 1
    local owner mode
    owner=$(stat -c %u "$state_file"); mode=$(stat -c %a "$state_file")
    [[ "$owner" == 0 && "$mode" =~ ^[0-7]00$ ]] || { warn "$state_file имеет небезопасные права; импорт пропущен."; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=([A-Za-z0-9._/-]*)$ ]] || { warn "$state_file содержит небезопасную строку; импорт пропущен."; return 1; }
        k=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
        case "$k" in
            site_cert|site_key|panel_cert|panel_key) ;;
            *) [[ "$value" =~ ^[A-Za-z0-9._-]*$ ]] || { warn "$state_file содержит небезопасное значение $k; импорт пропущен."; return 1; } ;;
        esac
        case "$k" in
            site_domain|panel_domain|panel_port|panel_backend_port|site_backend_port|panel_path|panel_user|panel_pass|page_mode|site_cert|site_key|panel_cert|panel_key|cert_provider|tls_mode)
                [[ "$seen" != *" $k "* ]] || { warn "$state_file содержит дубликат $k; импорт пропущен."; return 1; }
                printf -v "$k" '%s' "$value"; seen+="$k " ;;
        esac
    done <"$state_file"
    for k in site_domain panel_domain panel_port panel_path panel_user panel_pass; do [[ "$seen" == *" $k "* ]] || return 1; done
    valid_domain "$site_domain" && valid_domain "$panel_domain" && [[ "$site_domain" != "$panel_domain" ]] || return 1
    valid_port "$panel_port" && valid_path "$panel_path" || return 1
    [[ -z "${panel_backend_port:-}" ]] || valid_backend_port "$panel_backend_port" || return 1
    [[ -z "${site_backend_port:-}" ]] || valid_backend_port "$site_backend_port" || return 1
    [[ -z "${panel_backend_port:-}" || -z "${site_backend_port:-}" || "$panel_backend_port" != "$site_backend_port" ]] || return 1
    [[ -z "${panel_backend_port:-}" || "$panel_backend_port" != "$panel_port" ]] || return 1
    [[ -z "${site_backend_port:-}" || "$site_backend_port" != "$panel_port" ]] || return 1
    [[ -z "$panel_user" ]] || valid_credential "$panel_user" || return 1
    [[ -z "$panel_pass" ]] || valid_credential "$panel_pass" || return 1
    [[ -z "${page_mode:-}" || "$page_mode" == default || "$page_mode" == custom ]] || page_mode=""
    [[ -z "${cert_provider:-}" || "$cert_provider" == letsencrypt || "$cert_provider" == zerossl || "$cert_provider" == gts || "$cert_provider" == mixed || "$cert_provider" == pending ]] || return 1
    [[ "${tls_mode:-https}" == http || "${tls_mode:-https}" == https ]] || return 1
    tls_mode=${tls_mode:-https}
    cert_provider=${cert_provider:-letsencrypt}
    site_cert=${site_cert:-/etc/letsencrypt/live/$site_domain/fullchain.pem}; site_key=${site_key:-/etc/letsencrypt/live/$site_domain/privkey.pem}
    panel_cert=${panel_cert:-/etc/letsencrypt/live/$panel_domain/fullchain.pem}; panel_key=${panel_key:-/etc/letsencrypt/live/$panel_domain/privkey.pem}
    if [[ "$tls_mode" == https ]]; then
        valid_cert_path "$site_cert" "$site_domain" && valid_cert_path "$site_key" "$site_domain" && valid_cert_paths_pair "$site_cert" "$site_key" &&
            valid_cert_path "$panel_cert" "$panel_domain" && valid_cert_path "$panel_key" "$panel_domain" && valid_cert_paths_pair "$panel_cert" "$panel_key" || return 1
    fi
    [[ -n "$panel_pass" ]] && panel_password_known=true || panel_password_known=false
    if [[ "$site_cert" == "$ACME_CERT_ROOT"/* || "$panel_cert" == "$ACME_CERT_ROOT"/* ]]; then cert_renewal="systemd timer 3x-ui-plus-acme-renew.timer"; fi
}
save_state() {
    local tmp k; tmp=$(mktemp /etc/.3x-ui-plus.env.XXXXXX)
    chmod 600 "$tmp"; chown root:root "$tmp"
    for k in site_domain panel_domain panel_port panel_backend_port site_backend_port panel_path panel_user panel_pass page_mode site_cert site_key panel_cert panel_key cert_provider tls_mode; do printf '%s=%s\n' "$k" "${!k:-}" >>"$tmp"; done
    mv -f "$tmp" "$STATE"; chmod 600 "$STATE"; chown root:root "$STATE"
}
setting() { sqlite3 "$XUIDB" "SELECT value FROM settings WHERE key='$1' LIMIT 1;" 2>/dev/null || true; }
strip_path() { local v=${1#/}; v=${v%/}; printf '%s' "$v"; }
infer_backend_port() {
    local role=$1 stream=$PLUS_STREAM conf name value=""
    [[ -f "$stream" ]] || stream=$LEGACY_STREAM
    if [[ -f "$stream" ]]; then
        if [[ "$role" == panel ]]; then name='panel_https_backend'; else name='site_tls_backend|site_[A-Za-z0-9_]+'; fi
        value=$(sed -nE "s@^[[:space:]]*upstream[[:space:]]+($name)[[:space:]]*\\{[[:space:]]*server[[:space:]]+127\\.0\\.0\\.1:([0-9]+);.*@\\2@p" "$stream" | head -1)
    fi
    if ! valid_port "${value:-}"; then
        [[ "$role" == panel ]] && conf="/etc/nginx/sites-available/$panel_domain" || conf="/etc/nginx/sites-available/$site_domain"
        [[ -f "$conf" ]] && value=$(sed -nE 's@.*listen[[:space:]]+(127\.0\.0\.1:|\[::1\]:)?([0-9]+)[[:space:]]+ssl([^;]*)proxy_protocol;.*@\2@p' "$conf" | head -1)
    fi
    valid_port "${value:-}" && printf '%s\n' "$value"
}
backend_port_in_current_config() {
    local role=$1 port=$2 inferred
    inferred=$(infer_backend_port "$role" || true)
    [[ "$inferred" == "$port" ]]
}
ensure_backend_ports() {
    local inferred
    if [[ -z "${panel_backend_port:-}" ]]; then panel_backend_port=$(infer_backend_port panel || true); fi
    if [[ -z "${site_backend_port:-}" ]]; then site_backend_port=$(infer_backend_port site || true); fi

    if ! valid_backend_port "${panel_backend_port:-}" || [[ "$panel_backend_port" == "$panel_port" ]] || { port_occupied "$panel_backend_port" && ! backend_port_in_current_config panel "$panel_backend_port"; }; then
        panel_backend_port=""; panel_backend_port=$(free_backend_port)
    fi
    if ! valid_backend_port "${site_backend_port:-}" || [[ "$site_backend_port" == "$panel_port" || "$site_backend_port" == "$panel_backend_port" ]] || { port_occupied "$site_backend_port" && ! backend_port_in_current_config site "$site_backend_port"; }; then
        site_backend_port=""; site_backend_port=$(free_backend_port)
    fi
    valid_backend_port "$panel_backend_port" && valid_backend_port "$site_backend_port" &&
        [[ "$panel_backend_port" != "$site_backend_port" && "$panel_backend_port" != "$panel_port" && "$site_backend_port" != "$panel_port" ]] || return 1
}
infer_existing() {
    # На частично настроенном или чистом VPS sqlite3 может ещё отсутствовать:
    # это не ошибка установки, а признак того, что нужен fresh-сценарий.
    command -v sqlite3 >/dev/null 2>&1 || return 1
    [[ -x /usr/local/x-ui/x-ui && -s "$XUIDB" ]] || return 1
    local stream=$PLUS_STREAM panel_conf d v
    [[ -f "$stream" ]] || stream=$LEGACY_STREAM
    if [[ -f "$stream" ]]; then
        mapfile -t _domains < <(sed -nE 's/^[[:space:]]*"([^ "]+)"[[:space:]]+(site_[A-Za-z0-9_]+|panel_https_backend);/\1 \2/p' "$stream")
        for v in "${_domains[@]:-}"; do d=${v%% *}; [[ "$v" == *panel_https_backend ]] && panel_domain=${panel_domain:-$d} || site_domain=${site_domain:-$d}; done
    fi
    if ! valid_domain "${site_domain:-}" || ! valid_domain "${panel_domain:-}"; then
        warn "Домены не удалось надёжно импортировать. Укажите -reality_domain и -subdomain."; return 1
    fi
    [[ -f "/etc/nginx/sites-available/$site_domain" && -f "/etc/nginx/sites-available/$panel_domain" ]] || { warn "Не найдены nginx-конфиги 3x-UI Plus."; return 1; }
    panel_port=$(setting webPort); panel_path=$(strip_path "$(setting webBasePath)")
    panel_user=$(sqlite3 "$XUIDB" "SELECT username FROM users ORDER BY id LIMIT 1;" 2>/dev/null || true)
    panel_conf="/etc/nginx/sites-available/$panel_domain"
    [[ -f "$panel_conf" ]] && { valid_path "$panel_path" || panel_path=$(sed -nE 's@.*location /([^/]+)/.*@\1@p' "$panel_conf" | head -1); }
    valid_port "$panel_port" && valid_path "$panel_path" || { err "Не удалось импортировать настройки панели из рабочей установки."; return 1; }
    [[ "$panel_user" =~ ^[A-Za-z0-9._-]+$ ]] && valid_credential "$panel_user" || panel_user=""
    panel_pass=""; panel_password_known=false
}
detect_mode() {
    if load_state; then MODE=repair
    elif infer_existing; then MODE=repair
    elif [[ "$RESUME" == *y* ]]; then err "Существующая 3x-UI Plus не распознана."; exit 1
    else MODE=fresh
    fi
}
generate_fresh_values() {
    panel_port=$(free_port); panel_path=$(randstr 12)
    panel_user=$(randstr 10); panel_pass=$(randstr 16); panel_password_known=true
    ensure_backend_ports
}
server_ip() { IP4=$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true); public_ipv4 "${IP4:-}" || IP4=$(curl -4fsS --max-time 8 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true); public_ipv4 "${IP4:-}" || { err "Не удалось определить публичный IPv4."; exit 1; }; }
validate_domains() {
    server_ip
    while :; do [[ -n "$site_domain" ]] || read -r -p "Основной домен сайта и REALITY: " site_domain; site_domain=${site_domain,,}; site_domain=${site_domain%.}; valid_domain "$site_domain" && break; err "Некорректный основной домен."; site_domain=""; done
    while :; do [[ -n "$panel_domain" ]] || read -r -p "Отдельный домен панели 3x-UI: " panel_domain; panel_domain=${panel_domain,,}; panel_domain=${panel_domain%.}; valid_domain "$panel_domain" && [[ "$panel_domain" != "$site_domain" ]] && break; err "Домен панели некорректен или совпадает с основным."; panel_domain=""; done
    local resolver=1.1.1.1 d answers a
    dig +time=4 +tries=2 @1.1.1.1 A cloudflare.com +short >/dev/null 2>&1 || resolver=8.8.8.8
    for d in "$site_domain" "$panel_domain"; do answers=$(dig +time=5 +tries=2 "@$resolver" A "$d" +short 2>/dev/null | awk '/^([0-9]{1,3}\.){3}[0-9]{1,3}$/' | sort -u); [[ -n "$answers" ]] || { err "A-запись $d не найдена."; exit 1; }; while read -r a; do public_ipv4 "$a" && [[ "$a" == "$IP4" ]] || { err "$d указывает на $a, сервер — $IP4."; exit 1; }; done <<<"$answers"; done
    ok "DNS проверен: оба домена указывают на $IP4."
}
install_packages() { [[ "$INSTALL" == *y* ]] || return 0; export DEBIAN_FRONTEND=noninteractive; apt-get update; apt-get install -y --no-install-recommends ca-certificates curl wget jq bash sudo git tar gzip xz-utils unzip openssl nginx-full certbot python3-certbot-nginx sqlite3 expect ufw netcat-openbsd iproute2 iputils-ping procps psmisc cron nano dnsutils; systemctl enable --now nginx; }
clean_install() { systemctl stop x-ui nginx 2>/dev/null || true; rm -rf /usr/local/x-ui /etc/x-ui; rm -f /usr/bin/x-ui /usr/local/bin/x-ui /etc/systemd/system/x-ui.service; rm -f /etc/nginx/sites-enabled/80-plus.conf /etc/nginx/sites-available/80-plus.conf /etc/nginx/sites-available/00-plus-maps.conf /etc/nginx/sites-enabled/00-plus-maps.conf /etc/nginx/stream-enabled/3x-ui-plus.conf /etc/nginx/snippets/3x-ui-plus.conf; }
cert_pair_valid() {
    local domain=$1 cert=$2 key=$3 cert_pub key_pub sans
    [[ -s "$cert" && -s "$key" ]] || return 1
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1 || return 1
    cert_pub=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null) || return 1
    key_pub=$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null) || return 1
    [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] || return 1
    if openssl x509 -help 2>&1 | grep -q -- '-checkhost'; then
        openssl x509 -in "$cert" -noout -checkhost "$domain" >/dev/null 2>&1 || return 1
    else
        sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -nE 's/^[[:space:]]*DNS:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p') || return 1
        grep -Fxiq -- "$domain" <<<"$sans" || return 1
    fi
}
certbot_lineage_exact_domain() {
    local domain=$1 lineage=$2 domains
    [[ "$lineage" == "$domain" || "$lineage" =~ ^${domain//./\.}-[0-9]+$ ]] || return 1
    [[ -f "/etc/letsencrypt/renewal/$lineage.conf" ]] || return 1
    domains=$(sed -nE 's/^[[:space:]]*domains[[:space:]]*=[[:space:]]*(.*)[[:space:]]*$/\1/p' "/etc/letsencrypt/renewal/$lineage.conf" | tail -1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    [[ "$domains" == "$domain" ]]
}
select_existing_certificate() {
    local domain=$1 best_cert="" best_key="" best_end=0 lineage cert key end dir
    local -a dirs=()
    shopt -s nullglob
    dirs=("/etc/letsencrypt/live/$domain" "/etc/letsencrypt/live/$domain-"[0-9]*)
    shopt -u nullglob
    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        lineage=${dir##*/}; cert="$dir/fullchain.pem"; key="$dir/privkey.pem"
        certbot_lineage_exact_domain "$domain" "$lineage" || continue
        cert_pair_valid "$domain" "$cert" "$key" || continue
        end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)
        end=$(date -d "$end" +%s 2>/dev/null || printf '0')
        ((end > best_end)) && { best_end=$end; best_cert=$cert; best_key=$key; }
    done
    if cert_pair_valid "$domain" "$ACME_CERT_ROOT/$domain/fullchain.pem" "$ACME_CERT_ROOT/$domain/privkey.pem"; then
        best_cert="$ACME_CERT_ROOT/$domain/fullchain.pem"; best_key="$ACME_CERT_ROOT/$domain/privkey.pem"
        best_end=$(openssl x509 -in "$best_cert" -noout -enddate 2>/dev/null | cut -d= -f2-)
        best_end=$(date -d "$best_end" +%s 2>/dev/null || printf '0')
    fi
    if [[ -z "$best_cert" ]]; then
        for lineage in "$domain" "${domain}_ecc"; do
            cert="/root/.acme.sh/$lineage/fullchain.cer"; key="/root/.acme.sh/$lineage/$domain.key"
            if valid_cert_path "$cert" "$domain" && valid_cert_path "$key" "$domain" && cert_pair_valid "$domain" "$cert" "$key"; then
                end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)
                end=$(date -d "$end" +%s 2>/dev/null || printf '0')
                ((end > best_end)) && { best_end=$end; best_cert=$cert; best_key=$key; }
            fi
        done
    fi
    [[ -n "$best_cert" ]] || return 1
    SELECTED_CERT=$best_cert; SELECTED_KEY=$best_key
}
certbot_rate_limit_error() {
    local domain=$1 output=$2 candidate=""
    RATE_LIMIT_DOMAIN=$domain
    RATE_LIMIT_RETRY=$(grep -oiE 'retry[- ]after[=: ]+[^[:cntrl:]]+|retry after[^.]*([. ]|$)' "$output" | tail -1 || true)
    candidate=$(sed -nE 's/.*retry[- ]after[=: ]+//Ip' "$output" | tail -1 | sed -E 's/[[:space:]]*\([^)]*\)[[:space:]]*$//; s/[.;][[:space:]]*$//' || true)
    RATE_LIMIT_EPOCH=""
    [[ -n "$candidate" ]] && RATE_LIMIT_EPOCH=$(date -u -d "$candidate" +%s 2>/dev/null || true)
    [[ -n "$RATE_LIMIT_RETRY" ]] || RATE_LIMIT_RETRY="точное время повтора смотрите в выводе последней попытки: $LOG"
    printf "Лимит Let's Encrypt для %s; %s\n" "$domain" "$RATE_LIMIT_RETRY" >&2
}
ensure_certbot_renewal_hook() {
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    cat >/etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh <<'EOF'
#!/usr/bin/env bash
systemctl is-active --quiet nginx && systemctl reload nginx || true
systemctl is-active --quiet x-ui && systemctl restart x-ui || true
EOF
    chmod 755 /etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh
}
certbot_issue_one() {
    local domain=$1 output status=0
    ensure_certbot_renewal_hook
    output=$(mktemp /tmp/3x-ui-certbot.XXXXXX); chmod 600 "$output"
    certbot certonly --standalone --non-interactive --agree-tos --register-unsafely-without-email --cert-name "$domain" -d "$domain" --pre-hook 'systemctl stop nginx' --post-hook 'systemctl start nginx' --deploy-hook '/etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh' >"$output" 2>&1 || status=$?
    cat "$output" >>"$LOG"
    if ((status != 0)); then
        if grep -Eqi '(^|[^[:alpha:]])rateLimited([^[:alpha:]]|$)|too many certificates|too many requests' "$output"; then
            certbot_rate_limit_error "$domain" "$output"; rm -f "$output"; return 75
        fi
        printf 'Certbot не смог выпустить сертификат %s (код %d); это не подтверждённый rate limit.\n' "$domain" "$status" >&2
        rm -f "$output"; return "$status"
    fi
    rm -f "$output"
}
install_acme_client() {
    local source
    if [[ -x "$ACME_HOME/acme.sh" ]]; then return 0; fi
    source=$(mktemp -d /tmp/acme.sh.XXXXXX)
    git clone --depth 1 --branch "$ACME_VERSION" https://github.com/acmesh-official/acme.sh.git "$source" || { rm -rf "$source"; return 1; }
    [[ -s "$source/acme.sh" ]] && head -1 "$source/acme.sh" | grep -q '^#!' || { rm -rf "$source"; err "Некорректный установщик acme.sh."; return 1; }
    "$source/acme.sh" --install --home "$ACME_HOME" --nocron
    rm -rf "$source"
    [[ -x "$ACME_HOME/acme.sh" ]]
}
configure_acme_timer() {
    cat >/etc/systemd/system/3x-ui-plus-acme-renew.service <<'EOF'
[Unit]
Description=Renew 3x-UI Plus ACME certificates
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/root/.acme.sh/acme.sh --cron --home /root/.acme.sh
ExecStartPost=-/usr/bin/systemctl reload nginx
ExecStartPost=-/usr/bin/systemctl restart x-ui
EOF
    cat >/etc/systemd/system/3x-ui-plus-acme-renew.timer <<'EOF'
[Unit]
Description=Daily 3x-UI Plus ACME renewal check

[Timer]
OnCalendar=daily
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    # The pinned acme.sh installer is invoked with --nocron; remove only its standard root entry.
    { crontab -l 2>/dev/null || true; } | grep -vF "$ACME_HOME/acme.sh --cron" | crontab -
    systemctl daemon-reload
    systemctl enable --now 3x-ui-plus-acme-renew.timer
    cert_renewal="systemd timer 3x-ui-plus-acme-renew.timer"
}
acme_register() {
    local provider=$1 kid=$2 hmac=$3 server
    case "$provider" in zerossl) server=zerossl ;; gts) server=google ;; *) return 2 ;; esac
    "$ACME_HOME/acme.sh" --register-account --home "$ACME_HOME" --server "$server" --eab-kid "$kid" --eab-hmac-key "$hmac"
}
acme_issue_one() {
    local domain=$1 provider=$2 target="$ACME_CERT_ROOT/$domain" server
    case "$provider" in zerossl) server=zerossl ;; gts) server=google ;; *) return 2 ;; esac
    install -d -m 700 "$target"
    systemctl stop nginx 2>/dev/null || true
    port_occupied 80 && { err "Порт 80 занят; standalone HTTP-01 невозможен."; return 1; }
    "$ACME_HOME/acme.sh" --issue --home "$ACME_HOME" --server "$server" --standalone --httpport 80 --keylength 2048 -d "$domain" --pre-hook "systemctl stop nginx" --post-hook "systemctl start nginx"
    "$ACME_HOME/acme.sh" --install-cert --home "$ACME_HOME" --server "$server" -d "$domain" --key-file "$target/privkey.pem" --fullchain-file "$target/fullchain.pem" --reloadcmd "systemctl reload nginx 2>/dev/null || true"
    chmod 600 "$target/privkey.pem"; chmod 644 "$target/fullchain.pem"
    cert_pair_valid "$domain" "$target/fullchain.pem" "$target/privkey.pem" || { err "CA вернул некорректную пару для $domain."; return 1; }
    if [[ "$domain" == "$site_domain" ]]; then site_cert="$target/fullchain.pem"; site_key="$target/privkey.pem"; else panel_cert="$target/fullchain.pem"; panel_key="$target/privkey.pem"; fi
}
issue_alternate_certificates() {
    local provider=$1 d
    install_acme_client
    for d in "$panel_domain" "$site_domain"; do
        if [[ "$d" == "$site_domain" ]]; then
            cert_pair_valid "$d" "${site_cert:-}" "${site_key:-}" && continue
        else
            cert_pair_valid "$d" "${panel_cert:-}" "${panel_key:-}" && continue
        fi
        printf 'Выпуск %s через %s.\n' "$d" "$provider"
        acme_issue_one "$d" "$provider"
    done
    configure_acme_timer
    if { [[ "${site_cert:-}" == /etc/letsencrypt/* || "${panel_cert:-}" == /etc/letsencrypt/* ]]; } && { [[ "${site_cert:-}" == "$ACME_CERT_ROOT"/* || "${panel_cert:-}" == "$ACME_CERT_ROOT"/* ]]; }; then
        cert_provider=mixed
    else
        cert_provider=$provider
    fi
    cert_links
}
setup_deferred_tls() {
    local when now utc local_time
    while :; do
        read -r -p "Email для Let's Encrypt и уведомлений об истечении: " deferred_email
        valid_email "$deferred_email" && break
        err "Некорректный email. Используйте обычный ASCII-адрес вида user@example.com."
    done
    now=$(date +%s)
    if [[ "$RATE_LIMIT_EPOCH" =~ ^[0-9]+$ ]] && ((RATE_LIMIT_EPOCH > now)); then when=$((RATE_LIMIT_EPOCH + 3600)); else when=$((now + 90000)); warn "Retry-After не удалось надёжно разобрать; запуск назначен через 25 часов."; fi
    utc=$(date -u -d "@$when" '+%Y-%m-%d %H:%M:%S UTC')
    local_time=$(date -d "@$when" '+%Y-%m-%d %H:%M:%S %Z')
    install -d -m 700 /etc/3x-ui-plus /usr/local/lib/3x-ui-plus
    {
        printf 'SITE_DOMAIN=%q\n' "$site_domain"; printf 'PANEL_DOMAIN=%q\n' "$panel_domain"
        printf 'PANEL_PATH=%q\n' "$panel_path"; printf 'PANEL_PORT=%q\n' "$panel_port"
        printf 'SITE_BACKEND_PORT=%q\n' "$site_backend_port"; printf 'PANEL_BACKEND_PORT=%q\n' "$panel_backend_port"
        printf 'EMAIL=%q\n' "$deferred_email"; printf 'STATE=%q\n' "$STATE"
    } >"$RUNSSL_ENV"
    chmod 600 "$RUNSSL_ENV"; chown root:root "$RUNSSL_ENV"
    cat >"$RUNSSL_HELPER" <<'HELPER'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
ENV=/etc/3x-ui-plus/runssl.env
[[ $(id -u) -eq 0 && -f $ENV && $(stat -c %u "$ENV") == 0 && $(stat -c %a "$ENV") =~ ^[0-7]00$ ]] || exit 1
# shellcheck disable=SC1090
source "$ENV"
valid_domain() { [[ ${#1} -le 253 && "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_path() { [[ "$1" =~ ^[A-Za-z0-9_-]{4,80}$ ]]; }
valid_email() { [[ ${#1} -le 254 && "$1" =~ ^[A-Za-z0-9.!#$%\&*+/=?^_{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,63}$ ]]; }
valid_domain "$SITE_DOMAIN" && valid_domain "$PANEL_DOMAIN" && [[ "$SITE_DOMAIN" != "$PANEL_DOMAIN" ]] && valid_path "$PANEL_PATH" && valid_port "$PANEL_PORT" && valid_port "$SITE_BACKEND_PORT" && valid_port "$PANEL_BACKEND_PORT" && valid_email "$EMAIL" || exit 2
cert_ok() { [[ -s "$2" && -s "$3" ]] && openssl x509 -in "$2" -noout -checkend 86400 -checkhost "$1" >/dev/null 2>&1 && [[ "$(openssl x509 -in "$2" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)" == "$(openssl pkey -in "$3" -pubout -outform DER | openssl dgst -sha256)" ]]; }
find_cert() {
    local d=$1 dir name listed
    shopt -s nullglob
    for dir in "/etc/letsencrypt/live/$d" "/etc/letsencrypt/live/$d-"[0-9]*; do
        [[ -d "$dir" ]] || continue; name=${dir##*/}; [[ -f "/etc/letsencrypt/renewal/$name.conf" ]] || continue
        listed=$(sed -nE 's/^[[:space:]]*domains[[:space:]]*=[[:space:]]*(.*)$/\1/p' "/etc/letsencrypt/renewal/$name.conf" | tail -1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
        [[ "$listed" == "$d" ]] && cert_ok "$d" "$dir/fullchain.pem" "$dir/privkey.pem" && { printf '%s|%s\n' "$dir/fullchain.pem" "$dir/privkey.pem"; shopt -u nullglob; return 0; }
    done
    shopt -u nullglob; return 1
}
issue() {
    local d=$1 pair
    pair=$(find_cert "$d" || true); [[ -n "$pair" ]] && return 0
    certbot certonly --standalone --non-interactive --agree-tos --email "$EMAIL" --no-eff-email --cert-name "$d" -d "$d" --pre-hook 'systemctl stop nginx' --post-hook 'systemctl start nginx' --deploy-hook '/etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh'
    find_cert "$d" >/dev/null
}
issue "$SITE_DOMAIN" && issue "$PANEL_DOMAIN"
site_pair=$(find_cert "$SITE_DOMAIN"); panel_pair=$(find_cert "$PANEL_DOMAIN")
SC=${site_pair%%|*}; SK=${site_pair#*|}; PC=${panel_pair%%|*}; PK=${panel_pair#*|}
install -d -m 700 "/root/cert/$PANEL_DOMAIN"
ln -sfn "$PC" "/root/cert/$PANEL_DOMAIN/fullchain.pem"; ln -sfn "$PK" "/root/cert/$PANEL_DOMAIN/privkey.pem"
backup=$(mktemp -d /etc/nginx/.3x-ui-plus-http.XXXXXX)
cp -a /etc/nginx/sites-available/80-plus.conf "$backup/"; cp -a "/etc/nginx/sites-available/$SITE_DOMAIN" "$backup/site"; cp -a "/etc/nginx/sites-available/$PANEL_DOMAIN" "$backup/panel"
cat >/etc/nginx/stream-enabled/3x-ui-plus.conf <<EOF
map \$ssl_preread_server_name \$plus_sni_backend { "$SITE_DOMAIN" site_tls_backend; "$PANEL_DOMAIN" panel_https_backend; default reject_unknown_sni; }
upstream site_tls_backend { server 127.0.0.1:$SITE_BACKEND_PORT; }
upstream panel_https_backend { server 127.0.0.1:$PANEL_BACKEND_PORT; }
upstream reject_unknown_sni { server unix:/run/3x-ui-plus-reject.sock; }
server { listen 443; listen [::]:443; proxy_protocol on; ssl_preread on; proxy_pass \$plus_sni_backend; }
EOF
cat >/etc/nginx/sites-available/80-plus.conf <<EOF
server { listen 80; listen [::]:80; server_name $SITE_DOMAIN $PANEL_DOMAIN; return 301 https://\$host\$request_uri; }
EOF
cat >"/etc/nginx/sites-available/$SITE_DOMAIN" <<EOF
server { listen 127.0.0.1:$SITE_BACKEND_PORT ssl proxy_protocol; server_name $SITE_DOMAIN; root /var/www/html; index index.html; real_ip_header proxy_protocol; set_real_ip_from 127.0.0.1; ssl_certificate $SC; ssl_certificate_key $SK; location / { try_files \$uri \$uri/ /index.html; } }
EOF
cat >"/etc/nginx/sites-available/$PANEL_DOMAIN" <<EOF
server { listen 127.0.0.1:$PANEL_BACKEND_PORT ssl proxy_protocol; server_name $PANEL_DOMAIN; root /var/www/html; index index.html; real_ip_header proxy_protocol; set_real_ip_from 127.0.0.1; absolute_redirect off; ssl_certificate $PC; ssl_certificate_key $PK; location /$PANEL_PATH/ { proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection \$plus_connection_upgrade; proxy_set_header Host \$host; proxy_set_header X-Real-IP \$remote_addr; proxy_set_header X-Forwarded-Proto https; proxy_pass https://127.0.0.1:$PANEL_PORT; } location = /$PANEL_PATH { return 301 /$PANEL_PATH/; } location / { try_files \$uri \$uri/ /index.html; } }
EOF
ln -sfn "/etc/nginx/sites-available/$SITE_DOMAIN" "/etc/nginx/sites-enabled/$SITE_DOMAIN"
ln -sfn "/etc/nginx/sites-available/$PANEL_DOMAIN" "/etc/nginx/sites-enabled/$PANEL_DOMAIN"
rollback() { cp -f "$backup/80-plus.conf" /etc/nginx/sites-available/80-plus.conf; cp -f "$backup/site" "/etc/nginx/sites-available/$SITE_DOMAIN"; cp -f "$backup/panel" "/etc/nginx/sites-available/$PANEL_DOMAIN"; rm -f /etc/nginx/stream-enabled/3x-ui-plus.conf; ln -sfn "/etc/nginx/sites-available/$SITE_DOMAIN" "/etc/nginx/sites-enabled/$SITE_DOMAIN"; ln -sfn "/etc/nginx/sites-available/$PANEL_DOMAIN" "/etc/nginx/sites-enabled/$PANEL_DOMAIN"; sqlite3 /etc/x-ui/x-ui.db "BEGIN IMMEDIATE; UPDATE settings SET value='' WHERE key IN ('webCertFile','webKeyFile'); COMMIT;" || true; systemctl restart x-ui || true; nginx -t >/dev/null 2>&1 && systemctl restart nginx || true; }
nginx -t || { rollback; exit 1; }
/usr/local/x-ui/x-ui cert -webCert "/root/cert/$PANEL_DOMAIN/fullchain.pem" -webCertKey "/root/cert/$PANEL_DOMAIN/privkey.pem" || { rollback; exit 1; }
systemctl restart x-ui; systemctl restart nginx
code=$(curl -ksS --resolve "$PANEL_DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$PANEL_DOMAIN/$PANEL_PATH/" || true); [[ "$code" == 200 ]] || { rollback; exit 1; }
code=$(curl -ksS --resolve "$SITE_DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$SITE_DOMAIN/" || true); [[ "$code" == 200 ]] || { rollback; exit 1; }
sed -i -E 's/^tls_mode=.*/tls_mode=https/; s/^cert_provider=.*/cert_provider=letsencrypt/; s|^site_cert=.*|site_cert='"$SC"'|; s|^site_key=.*|site_key='"$SK"'|; s|^panel_cert=.*|panel_cert='"$PC"'|; s|^panel_key=.*|panel_key='"$PK"'|' "$STATE"
command -v ufw >/dev/null 2>&1 && ufw allow 443/tcp >/dev/null || true
systemctl enable --now certbot.timer >/dev/null 2>&1 || true
systemctl disable --now 3x-ui-plus-runssl.timer 2>/dev/null || true
rm -f /etc/systemd/system/3x-ui-plus-runssl.timer /etc/systemd/system/3x-ui-plus-runssl.service "$ENV" /usr/local/lib/3x-ui-plus/configure-https.sh
systemctl daemon-reload
rm -rf "$backup"
rm -f -- /root/runssl.sh
HELPER
    chmod 700 "$RUNSSL_HELPER"; chown root:root "$RUNSSL_HELPER"
    cat >"$RUNSSL" <<'RUNSSL'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
LOG=/var/log/3x-ui-plus-runssl.log
exec >>"$LOG" 2>&1
printf '\n===== deferred TLS: %s =====\n' "$(date -Is)"
/usr/local/lib/3x-ui-plus/configure-https.sh
RUNSSL
    chmod 700 "$RUNSSL"; chown root:root "$RUNSSL"
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    cat >/etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh <<'HOOK'
#!/usr/bin/env bash
systemctl is-active --quiet nginx && systemctl reload nginx || true
systemctl is-active --quiet x-ui && systemctl restart x-ui || true
HOOK
    chmod 755 /etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh
    cat >/etc/systemd/system/3x-ui-plus-runssl.service <<EOF
[Unit]
Description=Deferred 3x-UI Plus TLS setup
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$RUNSSL
EOF
    cat >/etc/systemd/system/3x-ui-plus-runssl.timer <<EOF
[Unit]
Description=One-shot deferred 3x-UI Plus TLS setup
[Timer]
OnCalendar=$utc
Persistent=true
Unit=3x-ui-plus-runssl.service
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload; systemctl enable --now 3x-ui-plus-runssl.timer
    tls_mode=http; cert_provider=pending; cert_renewal="ожидает: $utc ($local_time)"
}

choose_http_fallback() {
    local answer
    progress_clear
    warn "TLS-сертификаты получить не удалось. Автоматического downgrade не будет."
    read -r -p "Продолжить явно по HTTP и отложить TLS? [y/N] " answer || answer=""
    [[ "$answer" =~ ^[Yy]$ ]] || return 1
    setup_deferred_tls
}

choose_alternate_provider() {
    local answer choice kid hmac kid_var hmac_var
    printf "Превышен лимит получения SSL сертификата. Продолжить с получением сертификата через другого провайдера? [y/N] "
    read -r answer || answer=""; printf '\n'
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        choose_http_fallback && return 10
        err "Выпуск остановлен. Повторите после: $RATE_LIMIT_RETRY"; return 1
    fi
    printf 'Доступные варианты:\n  1) ZeroSSL (нужны EAB KID/HMAC)\n  2) Google Trust Services (нужны заранее полученные Google Public CA EAB KID/HMAC)\n  3) Установить сертификаты позже и продолжить по HTTP\n  - Buypass недоступен: публичный ACME-выпуск прекращён.\n'
    read -r -p "Вариант [1]: " choice; choice=${choice:-1}
    case "$choice" in
        1) ACME_PROVIDER=zerossl; kid_var=ZEROSSL_EAB_KID; hmac_var=ZEROSSL_EAB_HMAC_KEY ;;
        2) ACME_PROVIDER=gts; kid_var=GTS_EAB_KID; hmac_var=GTS_EAB_HMAC_KEY ;;
        3) setup_deferred_tls; return 10 ;;
        *) err "Некорректный вариант."; return 1 ;;
    esac
    kid=${!kid_var:-}; hmac=${!hmac_var:-}
    unset "$kid_var" "$hmac_var"
    [[ -n "$kid" ]] || read -r -p "EAB KID: " kid
    if [[ -z "$hmac" ]]; then read -r -s -p "EAB HMAC key: " hmac; printf '\n'; fi
    valid_credential "$kid" && valid_credential "$hmac" || { err "Некорректные EAB credentials."; unset kid hmac; return 1; }
    progress 42 "Регистрация ACME-аккаунта $ACME_PROVIDER"
    if ! { install_acme_client && acme_register "$ACME_PROVIDER" "$kid" "$hmac"; } >>"$LOG" 2>&1; then unset kid hmac; err "Не удалось зарегистрировать ACME-аккаунт $ACME_PROVIDER. Лог: $LOG"; return 1; fi
    unset kid hmac
}
certificates() {
    systemctl stop nginx 2>/dev/null || true
    fuser -k 80/tcp 443/tcp 2>/dev/null || true
    local d status
    for d in "$panel_domain" "$site_domain"; do
        SELECTED_CERT=""; SELECTED_KEY=""
        if select_existing_certificate "$d"; then
            printf 'Переиспользуется действующий сертификат %s: %s\n' "$d" "$SELECTED_CERT"
        else
            printf 'Действующий сертификат %s не найден; запрашивается canonical lineage.\n' "$d"
            status=0; certbot_issue_one "$d" || status=$?
            ((status == 0)) || return "$status"
            SELECTED_CERT="/etc/letsencrypt/live/$d/fullchain.pem"; SELECTED_KEY="/etc/letsencrypt/live/$d/privkey.pem"
            cert_pair_valid "$d" "$SELECTED_CERT" "$SELECTED_KEY" || { err "Получен некорректный сертификат $d."; return 1; }
        fi
        if [[ "$d" == "$site_domain" ]]; then site_cert=$SELECTED_CERT; site_key=$SELECTED_KEY; else panel_cert=$SELECTED_CERT; panel_key=$SELECTED_KEY; fi
    done
    if [[ "$site_cert" == /etc/letsencrypt/* && "$panel_cert" == /etc/letsencrypt/* ]]; then
        cert_provider=letsencrypt
    elif [[ "$site_cert" == /etc/letsencrypt/* || "$panel_cert" == /etc/letsencrypt/* ]]; then
        cert_provider=mixed
    elif [[ "$site_cert" == "$ACME_CERT_ROOT"/* && "$panel_cert" == "$ACME_CERT_ROOT"/* ]]; then
        [[ "$cert_provider" == zerossl || "$cert_provider" == gts ]] || cert_provider=mixed
    else
        cert_provider=mixed
    fi
    cert_links
}
certificate_stage() {
    local percent=$1 label=$2 status=0
    if run_stage "$percent" "$label" certificates; then tls_mode=https; return 0; else status=$?; fi
    ((status == 75)) || return "$status"
    progress_clear
    status=0; choose_alternate_provider || status=$?
    if ((status == 10)); then return 0; fi
    if ((status != 0)); then choose_http_fallback; return; fi
    if run_stage "$percent" "Получение TLS-сертификатов через $ACME_PROVIDER" issue_alternate_certificates "$ACME_PROVIDER"; then
        tls_mode=https; return 0
    fi
    choose_http_fallback
}
cert_links() {
    valid_cert_path "$site_cert" "$site_domain" && valid_cert_path "$site_key" "$site_domain" && valid_cert_paths_pair "$site_cert" "$site_key" && cert_pair_valid "$site_domain" "$site_cert" "$site_key" || { err "Нет действительного сертификата $site_domain."; return 1; }
    valid_cert_path "$panel_cert" "$panel_domain" && valid_cert_path "$panel_key" "$panel_domain" && valid_cert_paths_pair "$panel_cert" "$panel_key" && cert_pair_valid "$panel_domain" "$panel_cert" "$panel_key" || { err "Нет действительного сертификата $panel_domain."; return 1; }
    mkdir -p "/root/cert/$panel_domain"
    ln -sfn "$panel_cert" "/root/cert/$panel_domain/fullchain.pem"
    ln -sfn "$panel_key" "/root/cert/$panel_domain/privkey.pem"
}

fetch_version() {
    local choice page=1 json count i; local -a tags=() pre=()
    [[ -n "$PANEL_VERSION" ]] && return
    echo "Выберите версию 3x-UI:"; echo "  1) Последняя стабильная"; echo "  2) Из полного списка опубликованных релизов"; echo "  3) Ввести тег вручную"; read -r -p "Вариант [1]: " choice; choice=${choice:-1}
    if [[ "$choice" == 3 ]]; then read -r -p "Тег версии (например, v2.9.4): " PANEL_VERSION; return; fi
    while :; do json=$(curl -fsSL --retry 3 "https://api.github.com/repos/MHSanaei/3x-ui/releases?per_page=100&page=$page") || { err "Не удалось получить релизы."; exit 1; }; count=$(jq 'length' <<<"$json"); while IFS=$'\t' read -r t p; do [[ -n "$t" ]] && { tags+=("$t"); pre+=("$p"); }; done < <(jq -r '.[] | select(.draft == false) | [.tag_name,(.prerelease|tostring)] | @tsv' <<<"$json"); ((count < 100)) && break; ((page++)); done
    ((${#tags[@]})) || { err "Релизы не найдены."; exit 1; }
    if [[ "$choice" == 1 ]]; then for i in "${!tags[@]}"; do [[ "${pre[$i]}" == false ]] && { PANEL_VERSION=${tags[$i]}; return; }; done
    elif [[ "$choice" == 2 ]]; then for i in "${!tags[@]}"; do printf '  %d) %s%s\n' "$((i+1))" "${tags[$i]}" "$([[ ${pre[$i]} == true ]] && echo ' (предварительная)')"; done; read -r -p "Номер версии: " i; [[ "$i" =~ ^[0-9]+$ ]] && ((i >= 1 && i <= ${#tags[@]})) || { err "Некорректный номер."; exit 1; }; PANEL_VERSION=${tags[$((i-1))]}
    else err "Некорректный вариант."; exit 1; fi
}
run_official_installer() {
    [[ -n "$PANEL_VERSION" ]] || { err "Версия 3x-UI не выбрана."; return 1; }; [[ "$PANEL_VERSION" =~ ^[0-9] ]] && PANEL_VERSION="v$PANEL_VERSION"; [[ "$PANEL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || { err "Ожидается версия vX.Y.Z."; return 1; }
    if [[ "$MODE" == repair ]]; then
        local installed confirm
        installed=$(current_version); installed=${installed#v}
        if [[ "$installed" =~ ^[0-9]+\.[0-9]+\.[0-9]+ && $(printf '%s\n' "${PANEL_VERSION#v}" "$installed" | sort -V | head -1) == "${PANEL_VERSION#v}" && "${PANEL_VERSION#v}" != "$installed" ]]; then
            warn "Выбрана версия старше установленной ($installed). Миграции базы при downgrade могут быть несовместимы."
            read -r -p "Для продолжения введите точно $PANEL_VERSION: " confirm
            [[ "$confirm" == "$PANEL_VERSION" ]] || { warn "Downgrade отменён."; return 1; }
        fi
    fi
    curl -fsLo /dev/null --retry 3 "https://api.github.com/repos/MHSanaei/3x-ui/releases/tags/$PANEL_VERSION" || { err "Релиз $PANEL_VERSION не найден."; return 1; }
    local installer cert key expect_script status=0 temp_tls=""
    installer=$(mktemp /tmp/3x-ui-official.XXXXXX.sh); expect_script=$(mktemp /tmp/3x-ui-wizard.XXXXXX.exp)
    trap 'rm -f "${installer:-}" "${expect_script:-}"; [[ -z "${temp_tls:-}" ]] || rm -rf -- "$temp_tls"' RETURN
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/MHSanaei/3x-ui/$PANEL_VERSION/install.sh" -o "$installer" || return 1
    cert="$panel_cert"; key="$panel_key"
    if [[ "$tls_mode" == http ]]; then
        temp_tls=$(mktemp -d /root/.3x-ui-installer-tls.XXXXXX); chmod 700 "$temp_tls"
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" -keyout "$temp_tls/key.pem" -out "$temp_tls/cert.pem" >/dev/null 2>&1
        cert="$temp_tls/cert.pem"; key="$temp_tls/key.pem"
    fi
    [[ -s "$cert" && -s "$key" ]] || { err "Временная или публичная пара сертификатов отсутствует."; return 1; }
    if grep -q 'XUI_NONINTERACTIVE' "$installer" && grep -q 'XUI_SSL_MODE' "$installer" && grep -q 'XUI_CERT_PATH' "$installer" && grep -q 'XUI_KEY_PATH' "$installer"; then
        XUI_NONINTERACTIVE=1 XUI_SSL_MODE=custom XUI_CERT_PATH="$cert" XUI_KEY_PATH="$key" XUI_DB_TYPE=sqlite bash "$installer" "$PANEL_VERSION" || status=$?
    else
        cat >"$expect_script" <<'EXPECT'
#!/usr/bin/expect -f
set timeout 120
log_user 0
if {$argc != 7} { exit 64 }
set installer [lindex $argv 0]; set tag [lindex $argv 1]; set domain [lindex $argv 2]; set cert [lindex $argv 3]; set key [lindex $argv 4]; set logfile [lindex $argv 5]; set email [lindex $argv 6]
log_file -a $logfile
spawn env XUI_NONINTERACTIVE=0 bash $installer $tag
expect {
    -nocase -re {customize[^\r\n]*panel port[^\r\n]*} { send -- "n\r"; exp_continue }
    -nocase -re {choose ssl certificate setup method[^\r\n]*} { exp_continue }
    -nocase -re {choose an option[^\r\n]*default[^\r\n]*ip[^\r\n]*} { send -- "3\r"; exp_continue }
    -nocase -re {domain name certificate issued for[^\r\n]*} { send -- "$domain\r"; exp_continue }
    -nocase -re {(input|enter)[^\r\n]*(certificate|cert)[^\r\n]*path[^\r\n]*} { send -- "$cert\r"; exp_continue }
    -nocase -re {(input|enter)[^\r\n]*private[^\r\n]*key[^\r\n]*path[^\r\n]*} { send -- "$key\r"; exp_continue }
    -nocase -re {(input|enter)[^\r\n]*e-?mail[^\r\n]*} { if {$email eq ""} { puts stderr "ОШИБКА: installer запросил email, но он не задан"; exit 72 }; send -- "$email\r"; exp_continue }
    -nocase -re {modify[^\r\n]*reloadcmd[^\r\n]*} { send -- "n\r"; exp_continue }
    -nocase -re {set[^\r\n]*certificate[^\r\n]*(for )?panel[^\r\n]*} { send -- "y\r"; exp_continue }
    -nocase -re {(continue|proceed|start installation)[^\r\n]*} { send -- "y\r"; exp_continue }
    -nocase -re {(enable|install)[^\r\n]*(geodata|bbr)[^\r\n]*} { send -- "n\r"; exp_continue }
    -nocase -re {ipv6} { puts stderr "ОШИБКА: мастер перешёл к IP-сертификату вместо пользовательского"; exit 71 }
    timeout { puts stderr "ОШИБКА: неизвестный или изменившийся prompt мастера. Укажите вручную option 3, домен $domain, сертификат $cert и ключ $key"; exit 70 }
    eof { catch wait result; exit [lindex $result 3] }
}
EXPECT
        chmod 700 "$expect_script"
        expect "$expect_script" "$installer" "$PANEL_VERSION" "$panel_domain" "$cert" "$key" "$LOG" "$deferred_email" || status=$?
    fi
    ((status == 0)) || { err "Официальный installer завершился с кодом $status. Для ручного запуска используйте option 3, $cert и $key."; return "$status"; }
    [[ -x /usr/local/x-ui/x-ui ]] || { err "Официальный installer не установил 3x-UI."; return 1; }
    /usr/local/x-ui/x-ui migrate
    if [[ "$tls_mode" == https ]]; then
        /usr/local/x-ui/x-ui cert -webCert "$cert" -webCertKey "$key"
    else
        sqlite3 "$XUIDB" "BEGIN IMMEDIATE; UPDATE settings SET value='' WHERE key IN ('webCertFile','webKeyFile'); COMMIT;"
    fi
}
current_version() { local v=""; v=$(/usr/local/x-ui/x-ui version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?' | head -1 || true); [[ -n "$v" ]] || v=$(/usr/local/x-ui/x-ui -v 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true); [[ -n "$v" ]] || v=$(journalctl -u x-ui -n 100 --no-pager 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | tail -1 || true); printf '%s' "${v:-не определена}"; }

set_panel_display_domain() {
    [[ -f "$XUIDB" ]] || return 1
    sqlite3 -bail "$XUIDB" <<SQL
BEGIN IMMEDIATE;
INSERT OR REPLACE INTO settings(key,value) VALUES ('webDomain','$panel_domain');
COMMIT;
SQL
    [[ "$(setting webDomain)" == "$panel_domain" ]]
}
configure_panel_fresh() {
    [[ -f "$XUIDB" ]] || { err "База 3x-UI не найдена."; exit 1; }
    local count
    count=$(sqlite3 "$XUIDB" 'SELECT count(*) FROM inbounds;' 2>/dev/null) || { err "Не удалось проверить новую базу 3x-UI."; return 1; }
    [[ "$count" == 0 ]] || { err "Официальный installer создал $count inbound(s) в новой БД; автоматическое удаление запрещено. Удалите их вручную и повторите запуск."; return 1; }
    /usr/local/x-ui/x-ui setting -username "$panel_user" -password "$panel_pass" -port "$panel_port" -webBasePath "$panel_path"
    set_panel_display_domain || { err "Не удалось задать домен панели в настройках 3x-UI."; return 1; }
    if [[ "$tls_mode" == https ]]; then
        /usr/local/x-ui/x-ui cert -webCert "/root/cert/$panel_domain/fullchain.pem" -webCertKey "/root/cert/$panel_domain/privkey.pem"
    else
        sqlite3 "$XUIDB" "BEGIN IMMEDIATE; UPDATE settings SET value='' WHERE key IN ('webCertFile','webKeyFile'); COMMIT;"
        [[ -z "$(setting webCertFile)" && -z "$(setting webKeyFile)" ]] || { err "Не удалось отключить TLS панели в БД."; return 1; }
    fi
    x-ui restart
}
write_default_page() {
    cat >/var/www/html/index.html <<'HTML'
<!doctype html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="generator" content="3x-UI Plus default page">
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
  <meta name="theme-color" content="#080b12">
  <meta name="color-scheme" content="dark">
  <title>Сайт готовится</title>
  <style>
    :root { color-scheme: dark; font-family: Inter, ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
    * { box-sizing: border-box; }
    html, body { margin: 0; min-height: 100%; }
    body { min-height: 100vh; min-height: 100dvh; display: grid; grid-template-rows: 1fr auto; color: #f3f6ff; background: radial-gradient(circle at 18% 18%, rgba(73,102,180,.20), transparent 38rem), radial-gradient(circle at 85% 78%, rgba(84,58,140,.16), transparent 34rem), #080b12; padding: max(1.25rem, env(safe-area-inset-top)) max(1.25rem, env(safe-area-inset-right)) max(1rem, env(safe-area-inset-bottom)) max(1.25rem, env(safe-area-inset-left)); }
    main { display: grid; place-items: center; }
    .card { width: min(100%, 48rem); padding: clamp(2rem, 7vw, 5rem); text-align: center; border: 1px solid rgba(255,255,255,.12); border-radius: clamp(1.5rem,4vw,2.5rem); background: linear-gradient(145deg,rgba(255,255,255,.075),rgba(255,255,255,.025)); box-shadow: 0 2rem 6rem rgba(0,0,0,.34); backdrop-filter: blur(16px); }
    .mark { width: 3rem; height: .25rem; margin: 0 auto 2rem; border-radius: 1rem; background: linear-gradient(90deg,#7797e8,#a58be0); }
    h1 { margin: 0; font-size: clamp(2rem,7vw,4.5rem); line-height: 1.05; letter-spacing: -.045em; }
    p { margin: 1.5rem 0 0; color: #b8c1d8; font-size: clamp(1rem,2.4vw,1.25rem); line-height: 1.7; }
    footer { padding-top: 2rem; color: #727b91; font-size: .78rem; letter-spacing: .08em; text-align: center; text-transform: uppercase; }
  </style>
</head>
<body><main><section class="card" aria-labelledby="page-title"><div class="mark" aria-hidden="true"></div><h1 id="page-title">Скоро здесь будет новый сайт</h1><p>Пожалуйста, загляните позже.</p></section></main><footer>LarsGravesen</footer></body>
</html>
HTML
}
detect_page_mode() {
    local page=/var/www/html/index.html
    if [[ -s "$page" ]] && grep -Fqx '  <meta name="generator" content="3x-UI Plus default page">' "$page"; then
        page_mode=default; page_status="Страница сайта: используется заглушка по умолчанию"
    else
        page_mode=custom; page_status="Страница сайта: выбрана пользовательская HTML-страница"
    fi
}
choose_site_page() {
    local choice page=/var/www/html/index.html
    mkdir -p /var/www/html
    printf 'Какую страницу использовать?\n  1) Страница-заглушка по умолчанию (recommended/default Enter)\n  2) Пользовательская HTML-страница\n'
    read -r -p "Вариант [1]: " choice; choice=${choice:-1}
    case "$choice" in
        1) write_default_page; page_mode=default; page_status="Страница сайта: используется заглушка по умолчанию" ;;
        2) info "Сейчас откроется nano. Вставьте полный HTML-документ, сохраните его и закройте редактор."
           read -r -p "Нажмите Enter, чтобы продолжить..."
           : >"$page"; nano "$page"
           if ! grep -q '[^[:space:]]' "$page"; then warn "Страница пуста; установлена заглушка по умолчанию."; write_default_page; page_mode=default; page_status="Страница сайта: используется заглушка по умолчанию"
           else page_mode=custom; page_status="Страница сайта: выбрана пользовательская HTML-страница"; fi ;;
        *) err "Некорректный вариант."; return 1 ;;
    esac
    chown -R www-data:www-data /var/www/html; chmod 644 "$page"
}

configure_nginx() {
    mkdir -p /etc/nginx/stream-enabled /etc/nginx/snippets /etc/nginx/sites-available /etc/nginx/sites-enabled /var/www/html
    if [[ "$tls_mode" == http ]]; then
        cat >/etc/nginx/sites-available/00-plus-maps.conf <<'EOF'
map $http_upgrade $plus_connection_upgrade { default upgrade; '' close; }
EOF
        cat >/etc/nginx/sites-available/80-plus.conf <<EOF
server { listen 80; listen [::]:80; server_name $site_domain; root /var/www/html; index index.html; location / { try_files \$uri \$uri/ /index.html; } }
EOF
        cat >"/etc/nginx/sites-available/$site_domain" <<EOF
# 3x-UI Plus HTTP site marker for $site_domain
EOF
        cat >"/etc/nginx/sites-available/$panel_domain" <<EOF
server { listen 80; listen [::]:80; server_name $panel_domain; root /var/www/html; index index.html; absolute_redirect off; location /$panel_path/ { proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection \$plus_connection_upgrade; proxy_set_header Host \$host; proxy_set_header X-Real-IP \$remote_addr; proxy_set_header X-Forwarded-Proto http; proxy_pass http://127.0.0.1:$panel_port; } location = /$panel_path { return 301 /$panel_path/; } location / { try_files \$uri \$uri/ /index.html; } }
EOF
        rm -f "$PLUS_STREAM" "$LEGACY_STREAM" /etc/nginx/sites-enabled/default
        ln -sfn /etc/nginx/sites-available/00-plus-maps.conf /etc/nginx/sites-enabled/00-plus-maps.conf
        ln -sfn /etc/nginx/sites-available/80-plus.conf /etc/nginx/sites-enabled/80-plus.conf
        ln -sfn "/etc/nginx/sites-available/$panel_domain" "/etc/nginx/sites-enabled/$panel_domain"
        rm -f "/etc/nginx/sites-enabled/$site_domain"
        nginx -t; systemctl restart nginx; rm -f "$LEGACY_STATE"
        return
    fi
    local hv hl=" http2" ho=""; hv=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1); if [[ $(printf '%s\n' 1.25.1 "$hv" | sort -V | head -1) == 1.25.1 ]]; then hl=""; ho='http2 on;'; fi
    cat >/etc/nginx/stream-enabled/3x-ui-plus.conf <<EOF
map \$ssl_preread_server_name \$plus_sni_backend {
    "$site_domain" site_tls_backend;
    "$panel_domain" panel_https_backend;
    default reject_unknown_sni;
}
upstream site_tls_backend { server 127.0.0.1:$site_backend_port; }
upstream panel_https_backend { server 127.0.0.1:$panel_backend_port; }
upstream reject_unknown_sni { server unix:/run/3x-ui-plus-reject.sock; }
server { listen 443; listen [::]:443; proxy_protocol on; ssl_preread on; proxy_pass \$plus_sni_backend; }
EOF
    cat >/etc/nginx/sites-available/00-plus-maps.conf <<'EOF'
map $http_upgrade $plus_connection_upgrade { default upgrade; '' close; }
EOF
    rm -f /etc/nginx/snippets/3x-ui-plus.conf
    cat >/etc/nginx/sites-available/80-plus.conf <<EOF
server { listen 80; listen [::]:80; server_name $site_domain $panel_domain; return 301 https://\$host\$request_uri; }
EOF
    cat >"/etc/nginx/sites-available/$site_domain" <<EOF
server { listen 127.0.0.1:$site_backend_port ssl$hl proxy_protocol; $ho
 server_name $site_domain; root /var/www/html; index index.html; real_ip_header proxy_protocol; set_real_ip_from 127.0.0.1;
 ssl_certificate $site_cert; ssl_certificate_key $site_key;
 location / { try_files \$uri \$uri/ /index.html; }
}
EOF
    cat >"/etc/nginx/sites-available/$panel_domain" <<EOF
server { listen 127.0.0.1:$panel_backend_port ssl$hl proxy_protocol; $ho
 server_name $panel_domain; root /var/www/html; index index.html; real_ip_header proxy_protocol; set_real_ip_from 127.0.0.1; absolute_redirect off;
 ssl_certificate $panel_cert; ssl_certificate_key $panel_key;
 location /$panel_path/ { proxy_http_version 1.1; proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection \$plus_connection_upgrade; proxy_set_header Host \$host; proxy_set_header X-Real-IP \$remote_addr; proxy_set_header X-Forwarded-Proto https; proxy_pass https://127.0.0.1:$panel_port; }
  location = /$panel_path { return 301 /$panel_path/; }
  location / { try_files \$uri \$uri/ /index.html; }
}
EOF
    rm -f /etc/nginx/sites-enabled/default; ln -sfn /etc/nginx/sites-available/00-plus-maps.conf /etc/nginx/sites-enabled/00-plus-maps.conf; ln -sfn /etc/nginx/sites-available/80-plus.conf /etc/nginx/sites-enabled/80-plus.conf; ln -sfn "/etc/nginx/sites-available/$site_domain" "/etc/nginx/sites-enabled/$site_domain"; ln -sfn "/etc/nginx/sites-available/$panel_domain" "/etc/nginx/sites-enabled/$panel_domain"
    grep -qxF 'stream { include /etc/nginx/stream-enabled/*.conf; }' /etc/nginx/nginx.conf || printf '\nstream { include /etc/nginx/stream-enabled/*.conf; }\n' >>/etc/nginx/nginx.conf
    # Never load the dynamic stream module twice.
    if grep -RqsE '^[[:space:]]*load_module[[:space:]]+.*ngx_stream_module[^;]*;' /etc/nginx/modules-enabled 2>/dev/null; then sed -i '/^[[:space:]]*load_module[[:space:]]\+\/usr\/lib\/nginx\/modules\/ngx_stream_module\.so;[[:space:]]*$/d' /etc/nginx/nginx.conf; elif nginx -V 2>&1 | grep -q -- '--with-stream=dynamic' && ! grep -qE '^[[:space:]]*load_module[[:space:]]+.*ngx_stream_module[^;]*;' /etc/nginx/nginx.conf; then sed -i '1i load_module /usr/lib/nginx/modules/ngx_stream_module.so;' /etc/nginx/nginx.conf; fi
    grep -qxF 'worker_rlimit_nofile 16384;' /etc/nginx/nginx.conf || printf '\nworker_rlimit_nofile 16384;\n' >>/etc/nginx/nginx.conf
    rm -f /etc/nginx/stream-enabled/3x-ui-min.conf /etc/nginx/snippets/3x-ui-min.conf /etc/nginx/sites-enabled/80-min.conf /etc/nginx/sites-available/80-min.conf /etc/nginx/sites-enabled/00-min-maps.conf /etc/nginx/sites-available/00-min-maps.conf
    nginx -t; systemctl restart nginx
    rm -f "$LEGACY_STATE"
}
tune_and_secure() { local p; for p in 'net.core.default_qdisc=fq' 'net.ipv4.tcp_congestion_control=bbr' 'fs.file-max=2097152' 'net.ipv4.tcp_timestamps=1' 'net.ipv4.tcp_sack=1' 'net.ipv4.tcp_window_scaling=1' 'net.core.rmem_max=16777216' 'net.core.wmem_max=16777216' 'net.ipv4.tcp_rmem=4096 87380 16777216' 'net.ipv4.tcp_wmem=4096 65536 16777216'; do grep -qxF "$p" /etc/sysctl.conf || echo "$p" >>/etc/sysctl.conf; done; sysctl -p >/dev/null; { crontab -l 2>/dev/null || true; } | grep -vE '3x-ui-plus|3x-ui-min|certbot renew.*systemctl stop nginx' | crontab -; { crontab -l 2>/dev/null || true; echo '@daily x-ui restart >/dev/null 2>&1 && nginx -s reload # 3x-ui-plus'; } | crontab -; systemctl enable --now certbot.timer >/dev/null 2>&1 || true; ufw --force disable >/dev/null 2>&1 || true; ufw allow 22/tcp; ufw allow 80/tcp; [[ "$tls_mode" == https ]] && ufw allow 443/tcp || true; ufw --force enable; }
e2e() { local code scheme port; if [[ "$tls_mode" == http ]]; then scheme=http; port=80; else scheme=https; port=443; fi; code=$(curl -ksS --resolve "$panel_domain:$port:127.0.0.1" -o /dev/null -w '%{http_code}' "$scheme://$panel_domain/$panel_path/" || true); [[ "$code" == 200 ]] || { err "E2E панели: HTTP $code."; return 1; }; code=$(curl -ksS --resolve "$panel_domain:$port:127.0.0.1" -o /dev/null -w '%{http_code}' "$scheme://$panel_domain/" || true); [[ "$code" == 200 ]] || { err "E2E сайта на домене панели: HTTP $code."; return 1; }; code=$(curl -ksS --resolve "$site_domain:$port:127.0.0.1" -o /dev/null -w '%{http_code}' "$scheme://$site_domain/" || true); [[ "$code" == 200 ]] || { err "E2E сайта: HTTP $code."; return 1; }; ok "E2E сайта и панели по $scheme пройден."; }

show_summary() {
    clear
    local pass=$panel_pass user=$panel_user version scheme=https tls_note=""
    if [[ "$tls_mode" == http ]]; then scheme=http; tls_note=$'\n[ВАЖНО: ВРЕМЕННЫЙ HTTP]\n  Учётные данные передаются без шифрования. Выполните как можно скорее:\n  sudo /root/runssl.sh\n  Лог: /var/log/3x-ui-plus-runssl.log'; fi
    [[ "$panel_password_known" == true ]] || pass='(сохранён в 3x-UI; изменить через x-ui)'
    [[ -n "$user" ]] || user='(сохранён в 3x-UI; посмотреть или изменить через x-ui)'
    version=$(current_version)
    cat <<EOF
+--------------------------------------------------------------------+
|                   3x-UI Plus: итоговая конфигурация                 |
+--------------------------------------------------------------------+
  Основной сайт / REALITY : $scheme://$site_domain/
  Сайт на домене панели   : $scheme://$panel_domain/
  Публичная панель        : $scheme://$panel_domain/$panel_path/
  Страница сайта         : $page_mode
  Версия 3x-UI            : $version
  Сертификаты             : $cert_provider; обновление: $cert_renewal
  Логин                    : $user
  Пароль                   : $pass
$tls_note

[Управление страницей]
  nano /var/www/html/index.html
  nginx -t && systemctl reload nginx

[Управление 3x-UI]
  x-ui
  x-ui status
  x-ui restart
  journalctl -u x-ui -f

[Клиенты и подключения в 3x-UI]
  - Сейчас inbounds не созданы. Создайте нужный inbound вручную, затем добавьте
    клиента внутри него: панель сгенерирует UUID, пароль и другие параметры.
  - Перед выбором listen-порта выполните: ss -lntup. Порт должен быть числом
    от 1 до 65535; порт 0 использовать нельзя.
  - 3x-UI Plus резервирует только 22, 80, 443, panel=$panel_port и два внутренних
    loopback backend-порта: panel=$panel_backend_port, site=$site_backend_port. Последние два —
    внутренние порты nginx, не клиентские. Также нельзя выбирать уже занятый порт.
  - Порты 7443, 8443, 9443, 6443, 5443, 4443 и 8181 НЕ зарезервированы
    3x-UI Plus: любой из них можно использовать, если ss -lntup подтверждает, что он свободен.
  - Для обычного публичного inbound выберите свободный внешний порт и разрешите
    его: ufw allow PORT/tcp. UDP открывайте только если выбранный протокол
    действительно его требует. Клиенты должны подключаться именно к этому порту.
  - Адрес публичной панели указан выше; схема зависит от текущего TLS-режима.
  - Для REALITY выбирайте target/decoy осознанно; $site_domain сохраняет роль
    сайта маскировки и доступен через nginx. При HTTPS публичный 443 занят
    SNI-схемой nginx; в текущем HTTP-режиме 443 не настроен до успешного runssl.
    Используйте отдельный свободный внешний порт и откройте его в UFW либо
    осознанно переработайте stream routing. Transparent REALITY на :443 здесь нет.
  - У outbound нет listen-порта: порт внешнего назначения outbound не является
    портом, на котором принимает подключения inbound.
+--------------------------------------------------------------------+
EOF
}
repair() { [[ "$tls_mode" == http ]] || certificates; set_panel_display_domain; configure_nginx; systemctl daemon-reload; systemctl enable x-ui.service >/dev/null 2>&1 || true; x-ui restart; e2e; save_state; }
update_panel() {
    local backup before_user before_port before_path
    CURRENT_STAGE="Резервное копирование перед обновлением"; progress 10 "$CURRENT_STAGE"
    backup="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup" >>"$LOG" 2>&1; cp -a /etc/x-ui "$backup/x-ui" >>"$LOG" 2>&1
    [[ -f "$STATE" ]] && cp -a "$STATE" "$backup/state"
    before_user=$(sqlite3 "$XUIDB" 'SELECT username FROM users ORDER BY id LIMIT 1;' 2>/dev/null || true); before_port=$(setting webPort); before_path=$(setting webBasePath)

    CURRENT_STAGE="Загрузка и установка обновления 3x-UI"; progress 40 "$CURRENT_STAGE"
    if ! run_official_installer >>"$LOG" 2>&1; then
        warn "Обновление не установлено; восстанавливается резервная копия."
        systemctl stop x-ui >>"$LOG" 2>&1 || true; rm -rf /etc/x-ui; cp -a "$backup/x-ui" /etc/x-ui
        [[ -f "$backup/state" ]] && cp -a "$backup/state" "$STATE"
        systemctl restart x-ui >>"$LOG" 2>&1 || true
        show_failure 1; return 1
    fi

    CURRENT_STAGE="Проверка обновлённой панели"; progress 68 "$CURRENT_STAGE"
    if [[ ! -s "$XUIDB" ]] || ! x-ui restart >>"$LOG" 2>&1 || ! systemctl is-active --quiet x-ui; then
        warn "Обновление не прошло проверку; восстанавливается резервная копия."
        systemctl stop x-ui >>"$LOG" 2>&1 || true; rm -rf /etc/x-ui; cp -a "$backup/x-ui" /etc/x-ui
        [[ -f "$backup/state" ]] && cp -a "$backup/state" "$STATE"
        systemctl restart x-ui >>"$LOG" 2>&1 || true
        show_failure 1; return 1
    fi
    if [[ "$(setting webPort)" != "$before_port" || "$(setting webBasePath)" != "$before_path" || "$(sqlite3 "$XUIDB" 'SELECT username FROM users ORDER BY id LIMIT 1;' 2>/dev/null || true)" != "$before_user" ]]; then
        warn "Настройки после обновления изменились; выполняется откат."
        systemctl stop x-ui >>"$LOG" 2>&1 || true; rm -rf /etc/x-ui; cp -a "$backup/x-ui" /etc/x-ui
        systemctl restart x-ui >>"$LOG" 2>&1 || true
        show_failure 1; return 1
    fi

    CURRENT_STAGE="Восстановление nginx и проверка маршрутов"; progress 86 "$CURRENT_STAGE"
    repair >>"$LOG" 2>&1
    progress 98 "Финальная проверка обновления"
}

main() {
    init_log
    run_stage 3 "Проверка системы и установленной конфигурации" check_os
    CURRENT_STAGE="Определение режима установки"
    if detect_mode >>"$LOG" 2>&1; then
        :
    else
        local_status=$?
        show_failure "$local_status"
        exit "$local_status"
    fi
    [[ "$MODE" == repair ]] && { detect_page_mode; ensure_backend_ports; }
    progress 6 "Режим установки определён: $MODE"

    progress 9 "Проверка доменов и DNS"
    progress_clear
    validate_domains

    if [[ "$MODE" == fresh ]]; then
        run_stage 12 "Генерация безопасной конфигурации" generate_fresh_values
        run_stage 18 "Подготовка чистой установки" clean_install
        run_stage 30 "Установка системных пакетов" install_packages
        certificate_stage 42 "Получение TLS-сертификатов"

        progress 45 "Выбор версии 3x-UI"
        progress_clear
        fetch_version
        run_stage 58 "Установка официальной панели 3x-UI" run_official_installer
        run_stage 68 "Настройка панели" configure_panel_fresh

        progress 71 "Выбор страницы сайта"
        progress_clear
        choose_site_page
        progress 74 "Страница сайта подготовлена"
        run_stage 82 "Настройка nginx и публичного SNI entry" configure_nginx
        run_stage 90 "Системная настройка и защита" tune_and_secure
        run_stage 94 "Запуск сервисов" systemctl enable x-ui.service
        run_stage 96 "Перезапуск 3x-UI" x-ui restart
        run_stage 98 "Сквозная проверка подключений" e2e
        run_stage 99 "Сохранение состояния 3x-UI Plus" save_state
        progress 100 "Установка успешно завершена"
        sleep 1; progress_clear; show_summary
        return
    fi

    if [[ "$tls_mode" == https ]]; then
        certificate_stage 30 "Проверка и выбор TLS-сертификатов"
    else
        progress 30 "HTTP-режим восстановлен; TLS запускается вручную: /root/runssl.sh"
    fi
    run_stage 52 "Восстановление конфигурации nginx" configure_nginx
    run_stage 64 "Обновление конфигурации systemd" systemctl daemon-reload
    systemctl enable x-ui.service >>"$LOG" 2>&1 || true
    run_stage 76 "Перезапуск сервисов 3x-UI" x-ui restart
    run_stage 90 "Сквозная проверка подключений" e2e
    run_stage 98 "Сохранение восстановленного состояния" save_state
    progress 100 "Восстановление успешно завершено"
    sleep 1; progress_clear; show_summary

    local answer
    if [[ "$tls_mode" == http ]]; then
        warn "Обновление панели в HTTP-режиме пропущено. Сначала выполните sudo /root/runssl.sh, затем повторите installer."
        exit 0
    fi
    read -r -p "Обновить 3x-UI, сохранив все настройки? [y/N] " answer || answer=""
    [[ "$answer" =~ ^[Yy]$ ]] || { show_summary; exit 0; }
    PANEL_VERSION=""
    fetch_version
    update_panel
    progress 100 "Обновление успешно завершено"
    sleep 1; progress_clear; show_summary
}
main
