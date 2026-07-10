#!/bin/bash

# macOS 上的 Tailscale Exit Node 中国大陆双栈直连管理工具。
# 路由修改需要 sudo；配置和状态默认保存在 ~/.tailscale-cn-direct。

set -uo pipefail
umask 022

colors_supported() {
    [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]
}

if colors_supported; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    CYAN='\033[0;36m'
    HEADING='\033[1;36m'
    DIM='\033[2m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    CYAN=''
    HEADING=''
    DIM=''
    NC=''
fi

SCRIPT_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
STATE_DIR="${CN_DIRECT_STATE_DIR:-$HOME/.tailscale-cn-direct}"
CHINA_IPV4_LIST="$STATE_DIR/china_ip_list.txt"
CHINA_IPV6_LIST="$STATE_DIR/china_ipv6_list.txt"
EXTRA_IP_LIST="$STATE_DIR/extra_ips.txt"
ROUTES_BACKUP="$STATE_DIR/routes_backup.txt"
ROUTE_STATE="$STATE_DIR/route_state.txt"
ENABLED_FILE="$STATE_DIR/enabled"
UPDATE_ATTEMPT_FILE="$STATE_DIR/last_update_attempt"
OPERATION_LOCK="$STATE_DIR/.operation.lock"

MIN_IPV4_ROUTES="${CN_DIRECT_MIN_IPV4_ROUTES:-3000}"
MIN_IPV6_ROUTES="${CN_DIRECT_MIN_IPV6_ROUTES:-1000}"
UPDATE_MAX_AGE="${CN_DIRECT_UPDATE_MAX_AGE:-604800}"
UPDATE_RETRY_AGE="${CN_DIRECT_UPDATE_RETRY_AGE:-86400}"
MIN_IPV4_PREFIX="${CN_DIRECT_MIN_IPV4_PREFIX:-8}"
MIN_IPV6_PREFIX="${CN_DIRECT_MIN_IPV6_PREFIX:-16}"
ROUTE_JOBS=8
STATE_OWNER_UID="${CN_DIRECT_OWNER_UID:-$(id -u)}"
STATE_OWNER_GID="${CN_DIRECT_OWNER_GID:-$(id -g)}"

LAUNCHD_LABEL="com.postdare.tailscale-cn-direct"
LAUNCHD_PLIST="/Library/LaunchDaemons/$LAUNCHD_LABEL.plist"
INSTALL_PATH="/usr/local/libexec/tailscale-cn-direct"

heading() { printf '%b%s%b\n' "$HEADING" "$*" "$NC"; }
info() { printf '%s\n' "$*"; }
success() { printf '%b%s%b\n' "$GREEN" "$*" "$NC"; }
warn() { printf '%b%s%b\n' "$YELLOW" "$*" "$NC" >&2; }
error() { printf '%b%s%b\n' "$RED" "$*" "$NC" >&2; }
muted() { printf '%b%s%b\n' "$DIM" "$*" "$NC"; }

styled() {
    local tone="$1"
    shift

    case "$tone" in
        ok) printf '%b%s%b' "$GREEN" "$*" "$NC" ;;
        warn) printf '%b%s%b' "$YELLOW" "$*" "$NC" ;;
        fail) printf '%b%s%b' "$RED" "$*" "$NC" ;;
        accent) printf '%b%s%b' "$CYAN" "$*" "$NC" ;;
        muted) printf '%b%s%b' "$DIM" "$*" "$NC" ;;
        *) printf '%s' "$*" ;;
    esac
}

text_display_width() {
    local text="$1"
    local character
    local width=0
    local LC_ALL=en_US.UTF-8

    while [ -n "$text" ]; do
        character=${text:0:1}
        text=${text:1}
        case "$character" in
            [[:ascii:]]) width=$((width + 1)) ;;
            *) width=$((width + 2)) ;;
        esac
    done
    printf '%s' "$width"
}

print_label_padding() {
    local target_width="$2"
    local width
    local padding

    width=$(text_display_width "$1")
    padding=$((target_width - width))
    [ "$padding" -gt 0 ] || padding=1
    printf '%*s' "$padding" ''
}

status_line() {
    local label="$1"
    local value="$2"
    local tone="$3"

    printf '  ● %s' "$label"
    print_label_padding "$label" 12
    styled "$tone" "$value"
    printf '\n'
}

detail_line() {
    printf '  %s' "$1"
    print_label_padding "$1" 14
    printf '%s\n' "$2"
}

elapsed_text() {
    local started="$1"
    local elapsed=$((SECONDS - started))

    if [ "$elapsed" -eq 0 ]; then
        printf '<1 秒'
    else
        printf '%s 秒' "$elapsed"
    fi
}

ensure_state_dir() {
    mkdir -p "$STATE_DIR"
    [ -f "$EXTRA_IP_LIST" ] || : > "$EXTRA_IP_LIST"
}

process_is_running() {
    ps -p "$1" >/dev/null 2>&1
}

acquire_operation_lock() {
    local owner_pid=''

    ensure_state_dir || return 1
    if (set -C; printf '%s\n' "$$" > "$OPERATION_LOCK") 2>/dev/null; then
        return 0
    fi

    owner_pid=$(sed -n '1p' "$OPERATION_LOCK" 2>/dev/null || true)
    if [[ "$owner_pid" =~ ^[0-9]+$ ]] && process_is_running "$owner_pid"; then
        error "另一个 cn-direct 操作正在运行（PID ${owner_pid}），请稍后重试。"
        return 1
    fi

    rm -f "$OPERATION_LOCK"
    if (set -C; printf '%s\n' "$$" > "$OPERATION_LOCK") 2>/dev/null; then
        return 0
    fi

    error "无法获取操作锁，请稍后重试。"
    return 1
}

release_operation_lock() {
    local owner_pid=''

    [ -f "$OPERATION_LOCK" ] || return 0
    owner_pid=$(sed -n '1p' "$OPERATION_LOCK" 2>/dev/null || true)
    if [ "$owner_pid" = "$$" ]; then
        rm -f "$OPERATION_LOCK"
    fi
}

require_dependencies() {
    local missing='' cmd

    for cmd in curl dig netstat route awk; do
        command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
    done
    if [ -n "$missing" ]; then
        error "缺少依赖命令：${missing# }"
        return 1
    fi
}

as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

require_privileges() {
    if [ "$(id -u)" -ne 0 ]; then
        sudo -v
    fi
}

fix_state_ownership() {
    if [ "$(id -u)" -eq 0 ] && [ "$STATE_OWNER_UID" != "0" ]; then
        chown "$STATE_OWNER_UID:$STATE_OWNER_GID" "$STATE_DIR" 2>/dev/null || true
        chown "$STATE_OWNER_UID:$STATE_OWNER_GID" "$STATE_DIR"/* 2>/dev/null || true
    fi
}

normalize_route() {
    local route="${1:-}"
    local ip prefix octet o1 o2 o3 o4

    [ -n "$route" ] || return 1

    if [[ "$route" == */* ]]; then
        ip="${route%%/*}"
        prefix="${route#*/}"
        [[ "$prefix" != */* ]] || return 1
    else
        ip="$route"
        if [[ "$ip" == *:* ]]; then
            prefix=128
        else
            prefix=32
        fi
    fi

    [[ "$prefix" =~ ^[0-9]+$ ]] || return 1

    if [[ "$ip" == *:* ]]; then
        [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
        (( 10#$prefix >= 0 && 10#$prefix <= 128 )) || return 1
        printf '%s/%s\n' "$ip" "$((10#$prefix))"
        return 0
    fi

    IFS=. read -r o1 o2 o3 o4 <<< "$ip"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
        [[ "$octet" =~ ^(0|[1-9][0-9]*)$ ]] || return 1
        (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
    done
    (( 10#$prefix >= 0 && 10#$prefix <= 32 )) || return 1

    printf '%s/%s\n' "$ip" "$((10#$prefix))"
}

route_family() {
    if [[ "$1" == *:* ]]; then
        printf '6\n'
    else
        printf '4\n'
    fi
}

# 唯一的"允许改道"判定：丢弃空行、注释、保护/保留网段、与保护网段
# 重叠的网段，以及前缀短于下限的过大网段；IPv6 输出统一转小写。
filter_safe_candidates() {
    awk -v min4="$MIN_IPV4_PREFIX" -v min6="$MIN_IPV6_PREFIX" '
        function ip2int(ip,  a) {
            split(ip, a, ".")
            return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
        }
        BEGIN {
            if (min6 < 10) min6 = 10
            n = split("0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 " \
                      "169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3",
                      ranges, " ")
            for (i = 1; i <= n; i++) {
                split(ranges[i], p, "/")
                rstart[i] = ip2int(p[1])
                rend[i] = rstart[i] + 2 ^ (32 - p[2]) - 1
            }
        }
        NF == 0 || $0 ~ /^[[:space:]]*#/ { next }
        index($0, ":") > 0 {
            cidr = tolower($0)
            split(cidr, p, "/")
            prefix = (p[2] == "" ? 128 : p[2] + 0)
            if (prefix < min6) next
            if (p[1] ~ /^[0:]+$/ || p[1] ~ /^[0:]+1$/) next
            if (p[1] ~ /^(fc|fd|fe[89ab]|ff)/) next
            print cidr
            next
        }
        $0 ~ /(^|\.)0[0-9]/ { next }
        {
            split($0, p, "/")
            prefix = (p[2] == "" ? 32 : p[2] + 0)
            if (prefix < min4) next
            start = ip2int(p[1])
            size = 2 ^ (32 - prefix)
            start = start - (start % size)
            end = start + size - 1
            for (i = 1; i <= n; i++)
                if (start <= rend[i] && end >= rstart[i]) next
            print $0
        }
    '
}

is_protected_route() {
    [ -z "$(printf '%s\n' "$1" | filter_safe_candidates)" ]
}

validate_route_file() {
    local file="$1"
    local expected_family="$2"
    local minimum="$3"
    local line count=0 invalid=0

    [ -s "$file" ] || return 1

    while IFS= read -r line || [ -n "$line" ]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        if ! normalize_route "$line" >/dev/null; then
            invalid=$((invalid + 1))
            continue
        fi
        if { [ "$expected_family" = 4 ] && [[ "$line" == *:* ]]; } \
            || { [ "$expected_family" = 6 ] && [[ "$line" != *:* ]]; }; then
            invalid=$((invalid + 1))
            continue
        fi
        count=$((count + 1))
    done < "$file"

    [ "$invalid" -eq 0 ] && [ "$count" -ge "$minimum" ]
}

validate_ipv4_file() { validate_route_file "$1" 4 "$MIN_IPV4_ROUTES"; }
validate_ipv6_file() { validate_route_file "$1" 6 "$MIN_IPV6_ROUTES"; }

download_one() {
    local label="$1"
    local destination="$2"
    local validator="$3"
    local source
    shift 3

    for source in "$@"; do
        info "下载 ${label}：$source"
        if curl --fail --location --silent --show-error \
            --connect-timeout 8 --max-time 60 "$source" -o "$destination" \
            && "$validator" "$destination"; then
            return 0
        fi
        warn "$label 下载或校验失败，尝试备用源。"
    done
    return 1
}

download_lists() {
    local tmp4="$STATE_DIR/china_ipv4.tmp.$$"
    local tmp6="$STATE_DIR/china_ipv6.tmp.$$"

    ensure_state_dir || return 1
    rm -f "$tmp4" "$tmp6"

    if ! download_one "中国 IPv4 列表" "$tmp4" validate_ipv4_file \
        "https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china.txt" \
        "https://fastly.jsdelivr.net/gh/gaoyifan/china-operator-ip@ip-lists/china.txt"; then
        rm -f "$tmp4" "$tmp6"
        error "无法获得有效的中国 IPv4 列表。"
        return 1
    fi

    if ! download_one "中国 IPv6 列表" "$tmp6" validate_ipv6_file \
        "https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt" \
        "https://fastly.jsdelivr.net/gh/gaoyifan/china-operator-ip@ip-lists/china6.txt"; then
        rm -f "$tmp4" "$tmp6"
        error "无法获得有效的中国 IPv6 列表，现有列表保持不变。"
        return 1
    fi

    if ! mv "$tmp4" "$CHINA_IPV4_LIST"; then
        rm -f "$tmp4" "$tmp6"
        error "IPv4 路由列表替换失败。"
        return 1
    fi
    if ! mv "$tmp6" "$CHINA_IPV6_LIST"; then
        rm -f "$tmp6"
        error "IPv6 路由列表替换失败；IPv4 列表已更新为新版本。"
        return 1
    fi
    fix_state_ownership
    success "✓ 路由列表已更新：IPv4 $(wc -l < "$CHINA_IPV4_LIST" | tr -d ' ') 条，IPv6 $(wc -l < "$CHINA_IPV6_LIST" | tr -d ' ') 条"
}

lists_are_stale() {
    local now mtime4 mtime6

    now=$(date +%s)
    mtime4=$(stat -f %m "$CHINA_IPV4_LIST" 2>/dev/null || echo 0)
    mtime6=$(stat -f %m "$CHINA_IPV6_LIST" 2>/dev/null || echo 0)
    (( now - mtime4 > UPDATE_MAX_AGE || now - mtime6 > UPDATE_MAX_AGE ))
}

update_attempt_is_due() {
    local now attempted

    [ -f "$UPDATE_ATTEMPT_FILE" ] || return 0
    now=$(date +%s)
    attempted=$(stat -f %m "$UPDATE_ATTEMPT_FILE" 2>/dev/null || echo 0)
    (( now - attempted > UPDATE_RETRY_AGE ))
}

ensure_lists() {
    local existing_valid=true

    validate_ipv4_file "$CHINA_IPV4_LIST" || existing_valid=false
    validate_ipv6_file "$CHINA_IPV6_LIST" || existing_valid=false

    if [ "$existing_valid" = false ]; then
        download_lists
        return $?
    fi

    if lists_are_stale && update_attempt_is_due; then
        warn "路由列表超过 7 天，尝试更新。"
        touch "$UPDATE_ATTEMPT_FILE"
        fix_state_ownership
        download_lists || warn "更新失败，继续使用已经通过校验的现有列表。"
    fi
}

get_ipv4_route_info() {
    netstat -rn -f inet 2>/dev/null | awk '
        $1 == "default" && $NF !~ /^utun/ && $2 !~ /^link#/ { print $2, $NF; exit }
    '
}

get_ipv6_route_info() {
    netstat -rn -f inet6 2>/dev/null | awk '
        $1 == "default" && $NF !~ /^utun/ && $2 !~ /^link#/ { print $2, $NF; exit }
    '
}

route_interface4() {
    route -n get "$1" 2>/dev/null | awk '/interface:/ { print $2; exit }'
}

route_interface6() {
    route -n get -inet6 "$1" 2>/dev/null | awk '/interface:/ { print $2; exit }'
}

resolve_ipv4() {
    dig +time=3 +tries=1 +short A "$1" 2>/dev/null \
        | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[$0]++ { print }'
}

resolve_ipv6() {
    dig +time=3 +tries=1 +short AAAA "$1" 2>/dev/null \
        | awk '/^[0-9A-Fa-f:]+$/ && !seen[$0]++ { print }'
}

classify_address() {
    local address="$1"
    local family="$2"
    local local_interface="$3"
    local tailscale_interface="$4"

    if [ "$family" = 4 ]; then
        CHECK_INTERFACE=$(route_interface4 "$address")
    else
        CHECK_INTERFACE=$(route_interface6 "$address")
    fi

    if [ -n "$local_interface" ] && [ "$CHECK_INTERFACE" = "$local_interface" ]; then
        CHECK_CLASS=local
        CHECK_LABEL='本地直连'
        CHECK_TONE=ok
    elif [ -n "$tailscale_interface" ] && [ "$CHECK_INTERFACE" = "$tailscale_interface" ]; then
        CHECK_CLASS=exit
        CHECK_LABEL='Tailscale Exit Node'
        CHECK_TONE=accent
    elif [[ "$CHECK_INTERFACE" == utun* ]]; then
        CHECK_CLASS=other
        CHECK_LABEL='其他 VPN'
        CHECK_TONE=warn
    elif [ -z "$CHECK_INTERFACE" ]; then
        CHECK_CLASS=other
        CHECK_INTERFACE='未知'
        CHECK_LABEL='无可用路由'
        CHECK_TONE=fail
    else
        CHECK_CLASS=other
        CHECK_LABEL='其他接口'
        CHECK_TONE=warn
    fi
}

check_domain() {
    local domain="${1:-}"
    local route4 route6 local4 local6 tailscale_interface ip
    local total=0 local_count=0 exit_count=0 other_count=0

    if [ -z "$domain" ] || ! [[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] \
        || [[ "$domain" == .* || "$domain" == *. || "$domain" == *..* ]]; then
        error "请输入域名，例如：$0 check www.qq.com"
        return 1
    fi

    route4=$(get_ipv4_route_info)
    local4=${route4#* }
    [ "$route4" != "$local4" ] || local4=''

    route6=$(get_ipv6_route_info)
    local6=${route6#* }
    [ "$route6" != "$local6" ] || local6=''

    tailscale_interface=$(route_interface4 100.100.100.100)
    [ -n "$tailscale_interface" ] || tailscale_interface=$(route_interface6 fd7a:115c:a1e0::53)

    heading "$domain 路由检查"
    printf '\n'
    while IFS= read -r ip || [ -n "$ip" ]; do
        [ -n "$ip" ] || continue
        classify_address "$ip" 4 "$local4" "$tailscale_interface"
        printf '%-5s %-39s -> %-8s ' A "$ip" "$CHECK_INTERFACE"
        styled "$CHECK_TONE" "$CHECK_LABEL"
        printf '\n'
        total=$((total + 1))
        case "$CHECK_CLASS" in
            local) local_count=$((local_count + 1)) ;;
            exit) exit_count=$((exit_count + 1)) ;;
            *) other_count=$((other_count + 1)) ;;
        esac
    done < <(resolve_ipv4 "$domain")

    while IFS= read -r ip || [ -n "$ip" ]; do
        [ -n "$ip" ] || continue
        classify_address "$ip" 6 "$local6" "$tailscale_interface"
        printf '%-5s %-39s -> %-8s ' AAAA "$ip" "$CHECK_INTERFACE"
        styled "$CHECK_TONE" "$CHECK_LABEL"
        printf '\n'
        total=$((total + 1))
        case "$CHECK_CLASS" in
            local) local_count=$((local_count + 1)) ;;
            exit) exit_count=$((exit_count + 1)) ;;
            *) other_count=$((other_count + 1)) ;;
        esac
    done < <(resolve_ipv6 "$domain")

    if [ "$total" -eq 0 ]; then
        error "没有解析到 $domain 的 A 或 AAAA 地址。"
        return 1
    fi

    printf '\n结论：'
    if [ "$local_count" -eq "$total" ]; then
        styled ok '全部走本地直连'
    elif [ "$exit_count" -eq "$total" ]; then
        styled accent '全部走 Tailscale Exit Node'
    elif [ "$other_count" -eq "$total" ]; then
        styled warn '全部走其他或未知路径'
    else
        styled warn '混合路由，实际连接可能随 IPv4/IPv6 和 CDN 地址变化'
    fi
    printf '\n'
}

upsert_route() {
    local cidr="$1"
    local gateway="$2"
    local family ip prefix

    family=$(route_family "$cidr")
    if [ "$family" = 4 ]; then
        if [[ "$cidr" == */32 ]]; then
            ip="${cidr%/32}"
            as_root route -n add -host "$ip" "$gateway" 2>/dev/null \
                || as_root route -n change -host "$ip" "$gateway" 2>/dev/null
        else
            as_root route -n add -net "$cidr" "$gateway" 2>/dev/null \
                || as_root route -n change -net "$cidr" "$gateway" 2>/dev/null
        fi
        return $?
    fi

    ip="${cidr%%/*}"
    prefix="${cidr#*/}"
    as_root route -n add -inet6 -net "$ip" -prefixlen "$prefix" "$gateway" 2>/dev/null \
        || as_root route -n change -inet6 -net "$ip" -prefixlen "$prefix" "$gateway" 2>/dev/null
}

delete_route_entry() {
    local cidr="$1"
    local ip prefix

    if [[ "$cidr" != *:* ]]; then
        if [[ "$cidr" == */32 ]]; then
            as_root route -n delete -host "${cidr%/32}" >/dev/null 2>&1
        else
            as_root route -n delete -net "$cidr" >/dev/null 2>&1
        fi
        return $?
    fi

    ip="${cidr%%/*}"
    prefix="${cidr#*/}"
    as_root route -n delete -inet6 -net "$ip" -prefixlen "$prefix" >/dev/null 2>&1
}

delete_routes_file() {
    local file="$1"

    [ -r "$file" ] || return 1

    awk 'NF && index($0, ":") == 0 && /\/32$/ { sub(/\/32$/, ""); print }' "$file" \
        | xargs -P "$ROUTE_JOBS" -n 1 route -n delete -host >/dev/null 2>&1 || true
    awk 'NF && index($0, ":") == 0 && !/\/32$/ { print }' "$file" \
        | xargs -P "$ROUTE_JOBS" -n 1 route -n delete -net >/dev/null 2>&1 || true
    awk 'NF && index($0, ":") > 0 { print }' "$file" \
        | xargs -P "$ROUTE_JOBS" -n 1 route -n delete -inet6 -net >/dev/null 2>&1 || true
}

delete_routes_batch() {
    local file="$1"

    if [ "$(id -u)" -eq 0 ]; then
        delete_routes_file "$file"
    else
        as_root "$SCRIPT_PATH" __delete-batch "$file"
    fi
}

apply_routes_file() {
    local file="$1"
    local gateway4="$2"
    local gateway6="$3"
    local failed=0

    [ -r "$file" ] || return 1

    if ! awk 'NF && index($0, ":") == 0 && /\/32$/ { sub(/\/32$/, ""); print }' "$file" \
        | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n add -host % "$gateway4" >/dev/null 2>&1; then
        awk 'NF && index($0, ":") == 0 && /\/32$/ { sub(/\/32$/, ""); print }' "$file" \
            | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n change -host % "$gateway4" >/dev/null 2>&1 \
            || failed=1
    fi
    if ! awk 'NF && index($0, ":") == 0 && !/\/32$/ { print }' "$file" \
        | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n add -net % "$gateway4" >/dev/null 2>&1; then
        awk 'NF && index($0, ":") == 0 && !/\/32$/ { print }' "$file" \
            | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n change -net % "$gateway4" >/dev/null 2>&1 \
            || failed=1
    fi
    if [ -n "$gateway6" ]; then
        if ! awk 'NF && index($0, ":") > 0 { print }' "$file" \
            | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n add -inet6 -net % "$gateway6" >/dev/null 2>&1; then
            awk 'NF && index($0, ":") > 0 { print }' "$file" \
                | xargs -P "$ROUTE_JOBS" -n 1 -J % route -n change -inet6 -net % "$gateway6" >/dev/null 2>&1 \
                || failed=1
        fi
    fi

    return "$failed"
}

apply_routes_batch() {
    local file="$1"
    local gateway4="$2"
    local gateway6="$3"

    if [ "$(id -u)" -eq 0 ]; then
        apply_routes_file "$file" "$gateway4" "$gateway6"
    else
        as_root "$SCRIPT_PATH" __apply-batch "$file" "$gateway4" "$gateway6"
    fi
}

file_hash() {
    shasum -a 256 "$1" 2>/dev/null | awk '{ print $1 }'
}

write_route_state() {
    local gateway4="$1"
    local interface4="$2"
    local gateway6="$3"
    local interface6="$4"
    local tmp="$ROUTE_STATE.tmp.$$"

    {
        printf 'gateway4=%s\n' "$gateway4"
        printf 'interface4=%s\n' "$interface4"
        printf 'gateway6=%s\n' "$gateway6"
        printf 'interface6=%s\n' "$interface6"
        printf 'ipv4_hash=%s\n' "$(file_hash "$CHINA_IPV4_LIST")"
        printf 'ipv6_hash=%s\n' "$(file_hash "$CHINA_IPV6_LIST")"
        printf 'extra_hash=%s\n' "$(file_hash "$EXTRA_IP_LIST")"
    } > "$tmp"
    mv "$tmp" "$ROUTE_STATE"
}

refresh_route_state() {
    local route4 route6 gateway4 interface4 gateway6 interface6

    route4=$(get_ipv4_route_info)
    gateway4=${route4%% *}
    interface4=${route4#* }
    if [ -z "$route4" ] || [ "$route4" = "$interface4" ]; then
        return 1
    fi

    route6=$(get_ipv6_route_info)
    gateway6=${route6%% *}
    interface6=${route6#* }
    if [ -z "$route6" ] || [ "$route6" = "$interface6" ]; then
        gateway6=''
        interface6=''
    fi

    write_route_state "$gateway4" "$interface4" "$gateway6" "$interface6"
    fix_state_ownership
}

state_value() {
    local key="$1"
    [ -f "$ROUTE_STATE" ] || return 1
    awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$ROUTE_STATE"
}

metadata_matches() {
    local route4 route6 gateway4 interface4 gateway6 interface6

    route4=$(get_ipv4_route_info)
    gateway4=${route4%% *}
    interface4=${route4#* }
    [ "$route4" != "$interface4" ] || interface4=''

    route6=$(get_ipv6_route_info)
    gateway6=${route6%% *}
    interface6=${route6#* }
    [ "$route6" != "$interface6" ] || interface6=''

    [ "$(state_value gateway4 2>/dev/null || true)" = "$gateway4" ] \
        && [ "$(state_value interface4 2>/dev/null || true)" = "$interface4" ] \
        && [ "$(state_value gateway6 2>/dev/null || true)" = "$gateway6" ] \
        && [ "$(state_value interface6 2>/dev/null || true)" = "$interface6" ] \
        && [ "$(state_value ipv4_hash 2>/dev/null || true)" = "$(file_hash "$CHINA_IPV4_LIST")" ] \
        && [ "$(state_value ipv6_hash 2>/dev/null || true)" = "$(file_hash "$CHINA_IPV6_LIST")" ] \
        && [ "$(state_value extra_hash 2>/dev/null || true)" = "$(file_hash "$EXTRA_IP_LIST")" ]
}

apply_routes() {
    local route4 route6 gateway4 interface4 gateway6 interface6
    local raw normalized
    local route_count=0 invalid_count=0 skipped_count=0
    local tmp_candidates="$ROUTES_BACKUP.candidates.$$"
    local tmp_backup="$ROUTES_BACKUP.tmp.$$"

    route4=$(get_ipv4_route_info)
    gateway4=${route4%% *}
    interface4=${route4#* }
    if [ -z "$route4" ] || [ "$route4" = "$interface4" ]; then
        error "无法识别物理网络的 IPv4 默认网关。"
        return 1
    fi

    route6=$(get_ipv6_route_info)
    gateway6=${route6%% *}
    interface6=${route6#* }
    if [ -z "$route6" ] || [ "$route6" = "$interface6" ]; then
        gateway6=''
        interface6=''
        warn "没有可用的物理 IPv6 默认网关，本次只应用 IPv4 路由。"
    fi

    filter_safe_candidates < "$CHINA_IPV4_LIST" > "$tmp_candidates"
    if [ -n "$gateway6" ]; then
        filter_safe_candidates < "$CHINA_IPV6_LIST" >> "$tmp_candidates"
    fi

    while IFS= read -r raw || [ -n "$raw" ]; do
        [[ -z "$raw" || "$raw" =~ ^[[:space:]]*# ]] && continue
        raw=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
        if ! normalized=$(normalize_route "$raw"); then
            warn "跳过无效路由：$raw"
            invalid_count=$((invalid_count + 1))
            continue
        fi
        if is_protected_route "$normalized"; then
            skipped_count=$((skipped_count + 1))
            continue
        fi
        if [[ "$normalized" == *:* ]] && [ -z "$gateway6" ]; then
            skipped_count=$((skipped_count + 1))
            continue
        fi
        printf '%s\n' "$normalized" >> "$tmp_candidates"
    done < "$EXTRA_IP_LIST"

    awk 'NF && !seen[$0]++ { print }' "$tmp_candidates" > "$tmp_backup"
    rm -f "$tmp_candidates"
    route_count=$(wc -l < "$tmp_backup" | tr -d ' ')

    info "本地 IPv4：$gateway4 ($interface4)"
    [ -z "$gateway6" ] || info "本地 IPv6：$gateway6 ($interface6)"
    info "开始应用中国大陆直连路由……"

    mv "$tmp_backup" "$ROUTES_BACKUP"
    rm -f "$ROUTE_STATE"
    fix_state_ownership

    if ! apply_routes_batch "$ROUTES_BACKUP" "$gateway4" "$gateway6"; then
        error "批量应用失败；已记录 ${route_count} 条目标路由以便清理，若已安装自动恢复任务将自动重试。"
        return 1
    fi

    write_route_state "$gateway4" "$interface4" "$gateway6" "$interface6"
    fix_state_ownership

    [ "$invalid_count" -eq 0 ] || warn "extra_ips.txt 中有 ${invalid_count} 条无效条目未应用，请检查该文件。"
    success "✓ 已提交 ${route_count} 条路由（跳过 ${skipped_count}）"
}

remove_routes() {
    local count

    if [ ! -s "$ROUTES_BACKUP" ]; then
        rm -f "$ROUTES_BACKUP" "$ROUTE_STATE"
        return 0
    fi

    count=$(wc -l < "$ROUTES_BACKUP" | tr -d ' ')
    info "删除脚本记录的直连路由……"
    if ! delete_routes_batch "$ROUTES_BACKUP"; then
        error "批量删除失败，路由记录已保留。"
        return 1
    fi

    rm -f "$ROUTES_BACKUP" "$ROUTE_STATE"
    fix_state_ownership
    success "✓ 已清理 $count 条记录"
}

china_routes_healthy() {
    local route4 route6 interface4 interface6

    route4=$(get_ipv4_route_info)
    interface4=${route4#* }
    [ -n "$route4" ] && [ "$route4" != "$interface4" ] || return 1

    [ "$(route_interface4 114.114.114.114)" = "$interface4" ] || return 1
    [ "$(route_interface4 223.5.5.5)" = "$interface4" ] || return 1

    route6=$(get_ipv6_route_info)
    if [ -n "$route6" ]; then
        interface6=${route6#* }
        [ "$route6" != "$interface6" ] || return 1
        [ "$(route_interface6 2400:3200::1)" = "$interface6" ] || return 1
    fi

    return 0
}

exit_node_active() {
    [[ "$(route_interface4 1.1.1.1)" == utun* ]]
}

routes_are_healthy() {
    china_routes_healthy && exit_node_active
}

enable_routes() {
    local started=$SECONDS

    ensure_lists || return 1
    if [ -f "$ENABLED_FILE" ] && china_routes_healthy && metadata_matches; then
        exit_node_active || warn "提示：Tailscale Exit Node 未启用，国外流量正走本地网络。"
        success "✓ 中国大陆直连已经启用，路由状态正常（用时 $(elapsed_text "$started")）"
        return 0
    fi

    require_privileges || return 1
    remove_routes || return 1

    touch "$ENABLED_FILE"
    fix_state_ownership
    if apply_routes; then
        success "✓ 中国大陆 IPv4/IPv6 直连已启用（用时 $(elapsed_text "$started")）"
        return 0
    fi

    error "启用未完全成功；若已安装自动恢复任务将自动重试，也可运行 '$0 doctor' 查看状态。"
    return 1
}

disable_routes() {
    local started=$SECONDS

    if [ ! -s "$ROUTES_BACKUP" ]; then
        rm -f "$ENABLED_FILE" "$ROUTES_BACKUP" "$ROUTE_STATE"
        fix_state_ownership
        success "✓ 中国大陆直连已经关闭（用时 $(elapsed_text "$started")）"
        return 0
    fi

    require_privileges || return 1
    remove_routes || return 1
    rm -f "$ENABLED_FILE"
    fix_state_ownership
    success "✓ 中国大陆直连已关闭（用时 $(elapsed_text "$started")）"
}

reconcile_routes() {
    if [ ! -f "$ENABLED_FILE" ]; then
        info "直连未启用，无需恢复。"
        return 0
    fi

    ensure_lists || return 1
    if china_routes_healthy && metadata_matches; then
        exit_node_active || warn "提示：Tailscale Exit Node 未启用，国外流量正走本地网络。"
        success "✓ 路由状态正常，无需重建"
        return 0
    fi

    warn "检测到网关、列表或路由状态变化，开始重建。"
    require_privileges || return 1
    remove_routes || return 1
    apply_routes
}

add_line_once() {
    local file="$1"
    local line="$2"

    touch "$file"
    grep -Fxq "$line" "$file" 2>/dev/null || printf '%s\n' "$line" >> "$file"
}

remove_line() {
    local file="$1"
    local line="$2"
    local tmp="$file.tmp.$$"

    [ -f "$file" ] || return 0
    grep -Fxv "$line" "$file" > "$tmp" || true
    mv "$tmp" "$file"
}

add_single_route() {
    local raw="${1:-}"
    local normalized family route_info gateway

    raw=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
    if ! normalized=$(normalize_route "$raw"); then
        error "请输入有效的 IPv4、IPv6 或 CIDR。"
        return 1
    fi
    if is_protected_route "$normalized"; then
        error "$normalized 属于本地、VPN、保留网段或网段过大（IPv4 至少 /$MIN_IPV4_PREFIX、IPv6 至少 /$MIN_IPV6_PREFIX），不会强制改道。"
        return 1
    fi

    ensure_state_dir || return 1
    add_line_once "$EXTRA_IP_LIST" "$normalized"
    if [ ! -f "$ENABLED_FILE" ]; then
        success "✓ 已保存 ${normalized}；下次启用时生效"
        return 0
    fi

    family=$(route_family "$normalized")
    if [ "$family" = 4 ]; then
        route_info=$(get_ipv4_route_info)
    else
        route_info=$(get_ipv6_route_info)
    fi
    gateway=${route_info%% *}
    [ -n "$route_info" ] && [ "$route_info" != "${route_info#* }" ] || {
        error "无法识别对应地址族的本地网关。"
        return 1
    }

    require_privileges || return 1
    if upsert_route "$normalized" "$gateway"; then
        add_line_once "$ROUTES_BACKUP" "$normalized"
        if ! refresh_route_state; then
            error "路由已添加，但状态同步失败；后台任务会在下次检查时修复。"
            return 1
        fi
        success "✓ 已添加 $normalized"
    else
        error "保存成功，但当前路由添加失败。"
        return 1
    fi
}

delete_single_route() {
    local raw="${1:-}"
    local normalized

    raw=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
    if ! normalized=$(normalize_route "$raw"); then
        error "请输入有效的 IPv4、IPv6 或 CIDR。"
        return 1
    fi

    if grep -qxF "$normalized" "$CHINA_IPV4_LIST" "$CHINA_IPV6_LIST" 2>/dev/null; then
        warn "注意：$normalized 同时存在于中国列表，reconcile 或重新启用后会被重新添加。"
    fi

    remove_line "$EXTRA_IP_LIST" "$normalized"
    remove_line "$ROUTES_BACKUP" "$normalized"
    if [ -f "$ENABLED_FILE" ]; then
        require_privileges || return 1
        delete_route_entry "$normalized" || true
        if ! refresh_route_state; then
            error "路由已移除，但状态同步失败；后台任务会在下次检查时修复。"
            return 1
        fi
    fi
    fix_state_ownership
    success "✓ 已移除 $normalized"
}

tailscale_exit_node_id() {
    tailscale debug prefs 2>/dev/null | awk -F'"' '/"ExitNodeID":/ { print $4; exit }'
}

count_route_entries() {
    local file="$1"

    [ -f "$file" ] || {
        printf '0\n'
        return
    }
    awk 'NF && $0 !~ /^[[:space:]]*#/ { count++ } END { print count + 0 }' "$file"
}

file_modified_at() {
    local file="$1"

    if [ -f "$file" ]; then
        stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$file" 2>/dev/null || printf '未知\n'
    else
        printf '未生成\n'
    fi
}

daemon_status() {
    if [ ! -f "$LAUNCHD_PLIST" ]; then
        printf '未安装\n'
    elif launchctl print "system/$LAUNCHD_LABEL" >/dev/null 2>&1; then
        printf '运行中\n'
    else
        printf '已安装但未运行\n'
    fi
}

show_status() {
    local route4 route6

    command -v tailscale >/dev/null 2>&1 \
        || warn "未找到 tailscale 命令；若使用 App Store 版 Tailscale，Exit Node 状态将无法检测。"
    local configured='未启用' configured_tone=warn
    local selected='未启用' selected_tone=warn
    local health='未应用' health_tone=muted
    local automation automation_tone

    if [ -f "$ENABLED_FILE" ]; then
        configured='已启用'
        configured_tone=ok
    fi
    if [ -n "$(tailscale_exit_node_id)" ]; then
        selected='已启用'
        selected_tone=accent
    fi
    if routes_are_healthy; then
        if [ -f "$ENABLED_FILE" ]; then
            health='正常'
            health_tone=ok
        else
            health='存在未托管路由'
            health_tone=warn
        fi
    elif [ -f "$ENABLED_FILE" ]; then
        health='异常'
        health_tone=fail
    fi
    route4=$(get_ipv4_route_info)
    route6=$(get_ipv6_route_info)
    automation=$(daemon_status)
    case "$automation" in
        运行中) automation_tone=ok ;;
        未安装) automation_tone=warn ;;
        *) automation_tone=fail ;;
    esac

    heading 'cn-direct 状态'
    printf '\n'
    status_line '直连配置' "$configured" "$configured_tone"
    status_line '真实路由' "$health" "$health_tone"
    status_line 'Exit Node' "$selected" "$selected_tone"

    printf '\n'
    heading '本地网络'
    detail_line 'IPv4' "${route4:-未检测到}"
    detail_line 'IPv6' "${route6:-未检测到}"

    printf '\n'
    heading '路由数据'
    detail_line '已记录' "$(count_route_entries "$ROUTES_BACKUP") 条"
    detail_line '自定义路由' "$(count_route_entries "$EXTRA_IP_LIST") 条"
    detail_line 'IPv4 列表' "$(count_route_entries "$CHINA_IPV4_LIST") 条 · $(file_modified_at "$CHINA_IPV4_LIST")"
    detail_line 'IPv6 列表' "$(count_route_entries "$CHINA_IPV6_LIST") 条 · $(file_modified_at "$CHINA_IPV6_LIST")"
    detail_line '最近应用' "$(file_modified_at "$ROUTE_STATE")"

    printf '\n'
    heading '自动化'
    status_line '自动恢复' "$automation" "$automation_tone"
}

doctor() {
    local failures=0 route4 route6 interface4 interface6 probe iface dns exit_id url

    heading '路由诊断'
    route4=$(get_ipv4_route_info)
    route6=$(get_ipv6_route_info)
    printf '物理 IPv4 默认路由：%s\n' "${route4:-未检测到}"
    printf '物理 IPv6 默认路由：%s\n' "${route6:-未检测到}"

    interface4=${route4#* }
    for probe in 114.114.114.114 223.5.5.5; do
        iface=$(route_interface4 "$probe")
        if [ -n "$route4" ] && [ "$iface" = "$interface4" ]; then
            printf '✓ 国内 IPv4 %-15s -> %s\n' "$probe" "$iface"
        else
            printf '✗ 国内 IPv4 %-15s -> %s（预期 %s）\n' "$probe" "${iface:-未知}" "${interface4:-物理接口}"
            failures=$((failures + 1))
        fi
    done

    iface=$(route_interface4 1.1.1.1)
    if [[ "$iface" == utun* ]]; then
        printf '✓ 国外 IPv4 1.1.1.1         -> %s\n' "$iface"
    else
        printf '✗ 国外 IPv4 1.1.1.1         -> %s（预期 utun）\n' "${iface:-未知}"
        failures=$((failures + 1))
    fi

    if [ -n "$route6" ]; then
        interface6=${route6#* }
        iface=$(route_interface6 2400:3200::1)
        if [ "$iface" = "$interface6" ]; then
            printf '✓ 国内 IPv6 2400:3200::1    -> %s\n' "$iface"
        else
            printf '✗ 国内 IPv6 2400:3200::1    -> %s（预期 %s）\n' "${iface:-未知}" "$interface6"
            failures=$((failures + 1))
        fi
    fi

    printf '\n'
    heading 'Tailscale 与 DNS'
    command -v tailscale >/dev/null 2>&1 \
        || warn "未找到 tailscale 命令；若使用 App Store 版 Tailscale，Exit Node 状态将无法检测。"
    exit_id=$(tailscale_exit_node_id)
    if [ -n "$exit_id" ]; then
        printf '✓ Exit Node 已选择\n'
    else
        printf '✗ 没有检测到已选择的 Exit Node\n'
        failures=$((failures + 1))
    fi

    tailscale status 2>/dev/null | awk '/active; exit node/ { print "链路：" $0; found=1 } END { if (!found) print "链路：未检测到活动 Exit Node" }'
    dns=$(scutil --dns 2>/dev/null | awk '/nameserver\[0\]/ { print $3; exit }')
    printf '系统主 DNS：%s\n' "${dns:-未检测到}"
    if tailscale debug prefs 2>/dev/null | grep -q '"CorpDNS": false'; then
        warn "提示：当前未使用 Tailscale DNS。国外域名若使用国内 DNS，可能发生解析污染或 CDN 地域不匹配。"
    fi

    printf '\n'
    heading 'HTTPS 快速测试'
    for url in https://www.baidu.com/ https://www.cloudflare.com/cdn-cgi/trace; do
        curl -4 -L -o /dev/null -sS --connect-timeout 4 --max-time 8 \
            -w "$url code=%{http_code} total=%{time_total}s remote=%{remote_ip}\n" "$url" \
            || failures=$((failures + 1))
    done

    if [ "$failures" -eq 0 ]; then
        success "✓ 所有核心检查通过"
        return 0
    fi
    error "发现 $failures 项异常。"
    return 1
}

install_daemon() {
    local tmp="$STATE_DIR/$LAUNCHD_LABEL.plist.tmp"

    case "$STATE_DIR" in
        *'&'*|*'<'*|*'>'*) error "状态目录包含无法写入 plist 的特殊字符。"; return 1 ;;
    esac

    ensure_state_dir || return 1
    require_privileges || return 1
    as_root install -d -m 755 "$(dirname "$INSTALL_PATH")"
    as_root install -m 755 "$SCRIPT_PATH" "$INSTALL_PATH"

    cat > "$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LAUNCHD_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$INSTALL_PATH</string>
        <string>reconcile</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>CN_DIRECT_STATE_DIR</key>
        <string>$STATE_DIR</string>
        <key>CN_DIRECT_OWNER_UID</key>
        <string>$STATE_OWNER_UID</string>
        <key>CN_DIRECT_OWNER_GID</key>
        <string>$STATE_OWNER_GID</string>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>300</integer>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>/var/log/tailscale-cn-direct.log</string>
    <key>StandardErrorPath</key>
    <string>/var/log/tailscale-cn-direct.log</string>
</dict>
</plist>
EOF

    plutil -lint "$tmp" >/dev/null || {
        rm -f "$tmp"
        error "生成的 launchd 配置无效。"
        return 1
    }

    as_root install -m 644 "$tmp" "$LAUNCHD_PLIST"
    rm -f "$tmp"
    as_root launchctl bootout "system/$LAUNCHD_LABEL" >/dev/null 2>&1 || true
    as_root launchctl bootstrap system "$LAUNCHD_PLIST"
    as_root launchctl enable "system/$LAUNCHD_LABEL"

    printf '/var/log/tailscale-cn-direct.log : 644 5 1024 * J\n' > "$tmp.newsyslog"
    as_root install -m 644 "$tmp.newsyslog" /etc/newsyslog.d/tailscale-cn-direct.conf
    rm -f "$tmp.newsyslog"
    success "✓ 已安装自动恢复任务（开机运行，每 5 分钟健康检查）"
}

uninstall_daemon() {
    require_privileges || return 1
    as_root launchctl bootout "system/$LAUNCHD_LABEL" >/dev/null 2>&1 || true
    as_root rm -f "$LAUNCHD_PLIST" "$INSTALL_PATH" /etc/newsyslog.d/tailscale-cn-direct.conf
    success "✓ 已卸载自动恢复任务；当前路由未被关闭"
}

show_help() {
    heading 'Tailscale 中国大陆直连管理工具'
    muted 'macOS · IPv4 + IPv6'
    printf '\n用法：%s <命令>\n' "$0"

    printf '\n'
    heading '常用'
    cat <<EOF
  on                    启用中国大陆直连
  off                   关闭中国大陆直连
  status                查看配置和真实路由状态
  check DOMAIN          检查网站走本地直连还是 Exit Node
  add IP/CIDR           添加额外 IPv4 或 IPv6 直连
  del IP/CIDR           删除额外直连
EOF

    printf '\n'
    heading '维护'
    cat <<EOF
  doctor                检查路由、Exit Node、DNS 和 HTTPS
  update                更新 IPv4/IPv6 列表
  reconcile             按需恢复路由
  install-daemon        安装自动恢复任务
  uninstall-daemon      卸载自动恢复任务
  help                  显示帮助
EOF
}

main() {
    local command="${1:-help}"

    case "$command" in
        help|-h|--help) ;;
        *) require_dependencies || return 1 ;;
    esac

    case "$command" in
        on|off|reconcile|update|add|del|install-daemon|uninstall-daemon)
            trap release_operation_lock EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            acquire_operation_lock || return 1
            ;;
    esac

    case "$command" in
        on) enable_routes ;;
        off) disable_routes ;;
        reconcile) reconcile_routes ;;
        status) show_status ;;
        doctor) doctor ;;
        check) check_domain "${2:-}" ;;
        update)
            download_lists || return 1
            if [ -f "$ENABLED_FILE" ]; then
                reconcile_routes
            fi
            ;;
        add) add_single_route "${2:-}" ;;
        del) delete_single_route "${2:-}" ;;
        install-daemon) install_daemon ;;
        uninstall-daemon) uninstall_daemon ;;
        __apply-batch)
            if [ "$(id -u)" -ne 0 ] || [ -z "${2:-}" ] || [ -z "${3:-}" ]; then
                return 1
            fi
            apply_routes_file "$2" "$3" "${4:-}"
            ;;
        __delete-batch)
            if [ "$(id -u)" -ne 0 ] || [ -z "${2:-}" ]; then
                return 1
            fi
            delete_routes_file "$2"
            ;;
        help|-h|--help) show_help ;;
        *) error "未知命令：$command"; show_help; return 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
