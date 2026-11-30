#!/usr/bin/env bash
set -u
umask 077

YES=false
STATE=/etc/3x-ui-plus.env
LEGACY_STATE=/etc/3x-ui-min.env
STREAM=/etc/nginx/stream-enabled/3x-ui-plus.conf
LEGACY_STREAM=/etc/nginx/stream-enabled/3x-ui-min.conf
BACKUP_ROOT=/var/backups/3x-ui-plus
LEGACY_BACKUP_ROOT=/var/backups/3x-ui-min

domains=()
cert_names=()
acme_dirs=()
domain_source="не обнаружены"

info() { printf '\033[1;34m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*" >&2; }
err()  { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }
usage() {
    cat <<'EOF'
Использование: sudo bash uninstall-min.sh [--yes]

  --yes       удалить найденные ресурсы без интерактивного подтверждения
  -h, --help  показать эту справку

Домены определяются автоматически. Доменные аргументы не принимаются.
EOF
}

while (($#)); do
    case "$1" in
        --yes) YES=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) err "Неизвестный аргумент: $1"; usage; exit 2 ;;
    esac
done

[[ ${EUID:-$(id -u)} -eq 0 ]] || { err "Запустите от root: sudo bash $0"; exit 1; }

valid_domain() {
    [[ ${#1} -le 253 && "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}
add_domain() {
    local d=${1,,} existing
    d=${d%.}
    valid_domain "$d" || return 1
    for existing in "${domains[@]:-}"; do [[ "$existing" == "$d" ]] && return 0; done
    domains+=("$d")
}
add_cert_name() {
    local name=$1 existing
    [[ "$name" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?(-[0-9]+)?$ ]] || return 1
    for existing in "${cert_names[@]:-}"; do [[ "$existing" == "$name" ]] && return 0; done
    cert_names+=("$name")
}
exists_text() { [[ -e "$1" || -L "$1" ]] && printf 'есть' || printf 'нет'; }
unit_status() {
    if systemctl list-unit-files "$1.service" --no-legend 2>/dev/null | grep -q "^$1.service"; then
        systemctl is-active "$1" 2>/dev/null || printf 'неактивен'
    else
        printf 'не найден'
    fi
}

# Read state strictly as inert data. Never source it.
detect_from_state() {
    local state_file=$1
    [[ -f "$state_file" ]] || return 1
    local owner mode line key value site="" panel="" site_count=0 panel_count=0
    owner=$(stat -c %u "$state_file" 2>/dev/null) || return 1
    mode=$(stat -c %a "$state_file" 2>/dev/null) || return 1
    [[ "$owner" == 0 && "$mode" =~ ^[0-7]00$ ]] || { warn "$state_file не доверен: требуются владелец root и права без доступа group/other."; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^(site_domain|panel_domain|panel_port|panel_backend_port|site_backend_port|sub_port|ws_port|trojan_port|panel_path|sub_path|json_path|ws_path|trojan_path|xhttp_path|panel_user|panel_pass|page_mode|site_cert|site_key|panel_cert|panel_key|cert_provider|tls_mode)=[A-Za-z0-9._/-]*$ ]] || { warn "$state_file содержит строку вне строгого формата; state не используется для доменов."; return 1; }
        key=${line%%=*}; value=${line#*=}
        case "$key" in
            site_domain) ((site_count++)); site=${value,,}; site=${site%.} ;;
            panel_domain) ((panel_count++)); panel=${value,,}; panel=${panel%.} ;;
        esac
    done <"$state_file"
    [[ "$site_count" -eq 1 && "$panel_count" -eq 1 ]] || return 1
    valid_domain "$site" && valid_domain "$panel" && [[ "$site" != "$panel" ]] || return 1
    add_domain "$site"; add_domain "$panel"
    domain_source="$state_file (проверен как данные)"
}

detect_from_stream() {
    local stream_file=$1
    [[ -f "$stream_file" ]] || return 1
    local line d role found=0
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*\"([^\"[:space:]]+)\"[[:space:]]+(site_reality_backend|panel_https_backend)\;[[:space:]]*$ ]]; then
            d=${BASH_REMATCH[1],,}; role=${BASH_REMATCH[2]}
            if valid_domain "$d" && add_domain "$d"; then found=1; fi
        fi
    done <"$stream_file"
    ((found)) || return 1
    domain_source="$stream_file (точные quoted mappings)"
}

looks_like_project_domain_conf() {
    local file=$1 d=$2
    [[ -f "$file" ]] || return 1
    grep -Eq "^[[:space:]]*server_name[[:space:]]+$d;" "$file" || grep -Fqx "# 3x-UI Plus HTTP site marker for $d" "$file" || return 1
    if grep -Fqx "# 3x-UI Plus HTTP site marker for $d" "$file"; then return 0; fi
    if grep -Eq 'proxy_pass[[:space:]]+http://127\.0\.0\.1:[0-9]+;' "$file" && grep -Fq 'X-Forwarded-Proto http' "$file"; then return 0; fi
    grep -Fq "/etc/letsencrypt/live/$d/fullchain.pem" "$file" || return 1
    grep -Fq "/etc/letsencrypt/live/$d/privkey.pem" "$file" || return 1
    grep -Eq 'listen[[:space:]]+(127\.0\.0\.1:|\[::1\]:)?[0-9]+[[:space:]]+ssl' "$file" || return 1
}
detect_from_nginx_names() {
    local path target name found=0
    shopt -s nullglob
    for path in /etc/nginx/sites-enabled/*; do
        [[ -L "$path" ]] || continue
        name=${path##*/}; valid_domain "$name" || continue
        target=$(readlink -f -- "$path" 2>/dev/null || true)
        [[ "$target" == "/etc/nginx/sites-available/$name" ]] || continue
        looks_like_project_domain_conf "$target" "$name" || continue
        add_domain "$name" && found=1
    done
    for path in /etc/nginx/sites-available/*; do
        name=${path##*/}; valid_domain "$name" || continue
        looks_like_project_domain_conf "$path" "$name" || continue
        add_domain "$name" && found=1
    done
    shopt -u nullglob
    ((found)) || return 1
    domain_source="строго распознанные имена/содержимое nginx-конфигов"
}

detect_from_state "$STATE" || true
detect_from_state "$LEGACY_STATE" || true
detect_from_stream "$STREAM" || true
detect_from_stream "$LEGACY_STREAM" || true
if ((${#domains[@]} == 0)); then detect_from_nginx_names || true; fi

# Recognize only Certbot lineages whose renewal config names a single detected domain.
detect_cert_names() {
    local d conf name listed normalized
    shopt -s nullglob
    for d in "${domains[@]:-}"; do
        for conf in /etc/letsencrypt/renewal/*.conf; do
            name=${conf##*/}; name=${name%.conf}
            [[ "$name" == "$d" || "$name" =~ ^${d//./\.}-[0-9]+$ ]] || continue
            listed=$(sed -nE 's/^[[:space:]]*domains[[:space:]]*=[[:space:]]*(.*)[[:space:]]*$/\1/p' "$conf" | head -n1)
            normalized=${listed//[[:space:]]/}
            [[ "$normalized" == "$d" ]] || continue
            grep -Eq "^[[:space:]]*archive_dir[[:space:]]*=[[:space:]]*/etc/letsencrypt/archive/$name[[:space:]]*$" "$conf" || continue
            add_cert_name "$name" || true
        done
    done
    shopt -u nullglob
    # A normal lineage can be absent from renewal/ but still safely addressed by exact domain.
    for d in "${domains[@]:-}"; do
        [[ -d "/etc/letsencrypt/live/$d" ]] && add_cert_name "$d" || true
    done
}

# Record only ACME directories reached by this installation's domain certificate links.
detect_acme_dirs() {
    local d link target dir base existing
    for d in "${domains[@]:-}"; do
        [[ -d "/root/cert/$d" ]] || continue
        while IFS= read -r -d '' link; do
            target=$(readlink -f -- "$link" 2>/dev/null || true)
            case "$target" in
                /root/.acme.sh/*/$d.cer|/root/.acme.sh/*/${d}.key|/root/.acme.sh/*/fullchain.cer)
                    dir=${target%/*}; base=${dir##*/}; base=${base%_ecc}
                    [[ "$base" == "$d" ]] || continue
                    for existing in "${acme_dirs[@]:-}"; do [[ "$existing" == "$dir" ]] && continue 2; done
                    acme_dirs+=("$dir")
                    ;;
            esac
        done < <(find "/root/cert/$d" -type l -print0 2>/dev/null)
    done
}
detect_cert_names
detect_acme_dirs

clear
printf '\033[1;36mУДАЛЕНИЕ 3x-UI PLUS\033[0m\n'
printf '\nНайдены ресурсы 3x-UI Plus:\n'
printf '  Домены (%s): %s\n' "$domain_source" "$([[ ${#domains[@]} -gt 0 ]] && printf '%s' "${domains[*]}" || printf 'не обнаружены')"
printf '  x-ui service: %s; /usr/local/x-ui: %s; /etc/x-ui: %s; DB: %s\n' "$(unit_status x-ui)" "$(exists_text /usr/local/x-ui)" "$(exists_text /etc/x-ui)" "$(exists_text /etc/x-ui/x-ui.db)"
printf '  Xray service/files: %s; /etc/xray: %s; /usr/local/etc/xray: %s\n' "$(unit_status xray)" "$(exists_text /etc/xray)" "$(exists_text /usr/local/etc/xray)"
printf '  State: %s (%s); legacy state: %s\n' "$STATE" "$(exists_text "$STATE")" "$(exists_text "$LEGACY_STATE")"
printf '  Резервные копии: %s (%s); legacy: %s\n' "$BACKUP_ROOT" "$(exists_text "$BACKUP_ROOT")" "$(exists_text "$LEGACY_BACKUP_ROOT")"
printf '  Webroots: /var/www/html (%s), /var/www/subpage (%s)\n' "$(exists_text /var/www/html)" "$(exists_text /var/www/subpage)"
printf '  nginx 3x-UI Plus: 80-plus.conf (%s), 00-plus-maps.conf (%s), snippet (%s), stream (%s); legacy set: %s\n' "$(exists_text /etc/nginx/sites-available/80-plus.conf)" "$(exists_text /etc/nginx/sites-available/00-plus-maps.conf)" "$(exists_text /etc/nginx/snippets/3x-ui-plus.conf)" "$(exists_text "$STREAM")" "$(exists_text "$LEGACY_STREAM")"
if ((${#domains[@]})); then
    printf '  Доменные nginx-конфиги:\n'
    for d in "${domains[@]}"; do printf '    - %s: available=%s, enabled=%s\n' "$d" "$(exists_text "/etc/nginx/sites-available/$d")" "$(exists_text "/etc/nginx/sites-enabled/$d")"; done
    printf '  Certbot cert names: %s\n' "$([[ ${#cert_names[@]} -gt 0 ]] && printf '%s' "${cert_names[*]}" || printf 'не найдены')"
else
    warn "Домены не обнаружены: фиксированные артефакты будут удалены, но доменные nginx-конфиги и сертификаты автоматически не удаляются."
fi
printf '  Deferred TLS: runssl=%s, env=%s, helper=%s, service=%s, timer=%s, log=%s\n' "$(exists_text /root/runssl.sh)" "$(exists_text /etc/3x-ui-plus/runssl.env)" "$(exists_text /usr/local/lib/3x-ui-plus/configure-https.sh)" "$(exists_text /etc/systemd/system/3x-ui-plus-runssl.service)" "$(exists_text /etc/systemd/system/3x-ui-plus-runssl.timer)" "$(exists_text /var/log/3x-ui-plus-runssl.log)"
printf '  Certbot deploy hook: %s\n' "$(exists_text /etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh)"
printf '  Root cert dirs: %s\n' "$([[ ${#domains[@]} -gt 0 ]] && printf '/root/cert/%s ' "${domains[@]}" || printf 'нет обнаруженных')"
printf '  Cron: root с меткой 3x-ui-plus=%s; /etc/cron.d/3x-ui-plus=%s; legacy=%s\n' "$(crontab -l 2>/dev/null | grep -q '3x-ui-plus' && printf 'есть' || printf 'нет')" "$(exists_text /etc/cron.d/3x-ui-plus)" "$(crontab -l 2>/dev/null | grep -q '3x-ui-min' && printf 'есть' || printf 'нет')"
printf '  sysctl: проектные точные строки будут удалены из /etc/sysctl.conf (%s)\n' "$(exists_text /etc/sysctl.conf)"
printf '  UFW: будет отключён для сохранения SSH-доступа (сейчас: %s)\n' "$(command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | head -n1 || printf 'не установлен')"

if [[ "$YES" != true ]]; then
    [[ -t 0 ]] || { err "Без интерактивного терминала используйте --yes."; exit 2; }
    read -r -p "Для подтверждения введите ровно УДАЛИТЬ: " answer
    [[ "$answer" == "УДАЛИТЬ" ]] || { warn "Отменено."; exit 0; }
fi

info "Остановка и удаление x-ui/Xray..."
for unit in x-ui xray 3x-ui-plus-acme-renew.timer 3x-ui-plus-acme-renew.service 3x-ui-plus-runssl.timer 3x-ui-plus-runssl.service; do systemctl stop "$unit" 2>/dev/null || true; systemctl disable "$unit" 2>/dev/null || true; done
pkill -x x-ui 2>/dev/null || true
pkill -x xray 2>/dev/null || true
rm -f /etc/systemd/system/x-ui.service /lib/systemd/system/x-ui.service /usr/lib/systemd/system/x-ui.service
rm -f /etc/systemd/system/xray.service /lib/systemd/system/xray.service /usr/lib/systemd/system/xray.service
rm -f /etc/systemd/system/3x-ui-plus-acme-renew.service /etc/systemd/system/3x-ui-plus-acme-renew.timer /etc/systemd/system/3x-ui-plus-runssl.service /etc/systemd/system/3x-ui-plus-runssl.timer
rm -f /root/runssl.sh /etc/3x-ui-plus/runssl.env /usr/local/lib/3x-ui-plus/configure-https.sh /etc/letsencrypt/renewal-hooks/deploy/3x-ui-plus.sh /var/log/3x-ui-plus-runssl.log
rmdir /etc/3x-ui-plus /usr/local/lib/3x-ui-plus 2>/dev/null || true
rm -f /usr/bin/x-ui /usr/local/bin/x-ui /usr/bin/xray /usr/local/bin/xray
rm -rf /usr/local/x-ui /etc/x-ui /usr/local/etc/xray /etc/xray /var/log/xray
rm -rf /var/www/html /var/www/subpage "$BACKUP_ROOT" "$LEGACY_BACKUP_ROOT" /etc/3x-ui-plus/certs
rm -f "$STATE" "$LEGACY_STATE"

info "Удаление точно определённых nginx-артефактов..."
rm -f /etc/nginx/sites-enabled/80-plus.conf /etc/nginx/sites-available/80-plus.conf /etc/nginx/sites-enabled/80-min.conf /etc/nginx/sites-available/80-min.conf
rm -f /etc/nginx/sites-enabled/00-plus-maps.conf /etc/nginx/sites-available/00-plus-maps.conf /etc/nginx/sites-enabled/00-min-maps.conf /etc/nginx/sites-available/00-min-maps.conf
rm -f /etc/nginx/snippets/3x-ui-plus.conf /etc/nginx/snippets/3x-ui-min.conf "$STREAM" "$LEGACY_STREAM"
for d in "${domains[@]:-}"; do
    looks_like_project_domain_conf "/etc/nginx/sites-available/$d" "$d" && rm -f -- "/etc/nginx/sites-available/$d"
    if [[ -L "/etc/nginx/sites-enabled/$d" ]]; then
        target=$(readlink -f -- "/etc/nginx/sites-enabled/$d" 2>/dev/null || true)
        [[ "$target" == "/etc/nginx/sites-available/$d" || ! -e "$target" ]] && rm -f -- "/etc/nginx/sites-enabled/$d"
    fi
done
rmdir /etc/nginx/snippets /etc/nginx/stream-enabled 2>/dev/null || true
if [[ -f /etc/nginx/nginx.conf ]]; then
    tmp=$(mktemp)
    awk '$0=="stream { include /etc/nginx/stream-enabled/*.conf; }" || $0=="worker_rlimit_nofile 16384;" || $0=="load_module /usr/lib/nginx/modules/ngx_stream_module.so;" { next } { print }' /etc/nginx/nginx.conf >"$tmp" && cat "$tmp" >/etc/nginx/nginx.conf
    rm -f "$tmp"
fi

if ((${#domains[@]})); then
    info "Удаление сертификатов только обнаруженных доменов..."
    if command -v certbot >/dev/null 2>&1; then
        for name in "${cert_names[@]:-}"; do certbot delete --non-interactive --cert-name "$name" >/dev/null 2>&1 || warn "Certbot не удалил сертификат $name."; done
    fi
    for d in "${domains[@]}"; do rm -rf -- "/root/cert/$d"; done
    for dir in "${acme_dirs[@]:-}"; do rm -rf -- "$dir"; done
    rmdir /root/cert 2>/dev/null || true
fi

info "Очистка точных cron/sysctl-настроек..."
old=$(mktemp); new=$(mktemp)
crontab -l >"$old" 2>/dev/null || :
awk '!/#[[:space:]]*3x-ui-(plus|min)[[:space:]]*$/ && $0!="@monthly certbot renew --non-interactive --pre-hook \"systemctl stop nginx\" --post-hook \"systemctl start nginx\" >/dev/null 2>&1 # 3x-ui-min"' "$old" >"$new"
crontab "$new" 2>/dev/null || true
rm -f "$old" "$new" /etc/cron.d/3x-ui-plus /etc/cron.d/3x-ui-min /etc/cron.d/x-ui
if [[ -f /etc/sysctl.conf ]]; then
    tmp=$(mktemp)
    awk '$0=="net.core.default_qdisc=fq" || $0=="net.ipv4.tcp_congestion_control=bbr" || $0=="fs.file-max=2097152" || $0=="net.ipv4.tcp_timestamps=1" || $0=="net.ipv4.tcp_sack=1" || $0=="net.ipv4.tcp_window_scaling=1" || $0=="net.core.rmem_max=16777216" || $0=="net.core.wmem_max=16777216" || $0=="net.ipv4.tcp_rmem=4096 87380 16777216" || $0=="net.ipv4.tcp_wmem=4096 65536 16777216" { next } { print }' /etc/sysctl.conf >"$tmp" && cat "$tmp" >/etc/sysctl.conf
    rm -f "$tmp"
fi
sysctl -p >/dev/null 2>&1 || true

info "Отключение UFW..."
command -v ufw >/dev/null 2>&1 && ufw --force disable >/dev/null 2>&1 || true
systemctl daemon-reload 2>/dev/null || true
systemctl reset-failed 2>/dev/null || true
nginx_result="nginx не установлен"
if command -v nginx >/dev/null 2>&1; then
    if nginx -t; then
        if systemctl restart nginx 2>/dev/null; then nginx_result="конфигурация проверена, nginx перезапущен"; else nginx_result="конфигурация верна, но nginx не удалось перезапустить"; warn "$nginx_result."; fi
    else
        nginx_result="оставшаяся конфигурация некорректна, nginx не перезапущен"
        warn "$nginx_result. Проверьте оставшиеся сторонние конфиги командой nginx -t."
    fi
fi

clear
cat <<EOF
+--------------------------------------------------------------------+
|                      3x-UI PLUS УДАЛЁН                             |
+--------------------------------------------------------------------+
  Домены: $([[ ${#domains[@]} -gt 0 ]] && printf '%s' "${domains[*]}" || printf 'не обнаружены; доменные cert/config оставлены')
  Nginx: $nginx_result.
  Системные пакеты сохранены.
  UFW отключён — проверьте правила SSH перед повторным включением.
  Перезагрузка не требуется.
+--------------------------------------------------------------------+
EOF
