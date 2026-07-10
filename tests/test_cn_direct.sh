#!/bin/bash
# cn-direct.sh 纯函数单元测试：无需 root，不修改系统路由，不访问网络。
set -u

CN_DIRECT_STATE_DIR=$(mktemp -d)
export CN_DIRECT_STATE_DIR
trap 'rm -rf "$CN_DIRECT_STATE_DIR"' EXIT

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$TEST_DIR/../cn-direct.sh"

PASS=0
FAIL=0

assert_ok() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n' "$description"
    fi
}

assert_fail() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n' "$description"
    else
        PASS=$((PASS + 1))
    fi
}

assert_eq() {
    local description="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s（期望 [%s]，实际 [%s]）\n' "$description" "$expected" "$actual"
    fi
}

# --- normalize_route 特征测试 ---
assert_eq 'IPv4 裸地址补 /32' '1.2.3.4/32' "$(normalize_route 1.2.3.4)"
assert_eq 'IPv4 CIDR 原样保留' '223.5.0.0/16' "$(normalize_route 223.5.0.0/16)"
assert_eq 'IPv4 前缀去前导零' '1.2.3.4/24' "$(normalize_route 1.2.3.4/024)"
assert_eq 'IPv6 裸地址补 /128' '2400:3200::1/128' "$(normalize_route 2400:3200::1)"
assert_fail 'IPv4 五段地址拒绝' normalize_route 1.2.3.4.5
assert_fail 'IPv4 越界八位组拒绝' normalize_route 1.2.3.256
assert_fail 'IPv4 前缀越界拒绝' normalize_route 1.2.3.4/33
assert_fail 'IPv6 前缀越界拒绝' normalize_route ::1/129
assert_fail '空输入拒绝' normalize_route ''
assert_fail '双斜杠拒绝' normalize_route 1.2.3.4/8/8

# --- 安全过滤（Task 2）---
assert_ok '大写 FE80 链路本地应受保护' is_protected_route "$(normalize_route FE80::1/64)"
assert_ok '8.0.0.0/5 覆盖 10/8 应受保护' is_protected_route 8.0.0.0/5
assert_ok '172.0.0.0/8 覆盖 172.16/12 应受保护' is_protected_route 172.0.0.0/8
assert_ok '1.2.3.4/0 过大 IPv4 网段应被拒绝' is_protected_route 1.2.3.4/0
assert_ok '2400::/8 过大 IPv6 网段应被拒绝' is_protected_route 2400::/8
assert_ok '192.168.1.0/24 私有网段应受保护' is_protected_route 192.168.1.0/24
assert_ok '100.100.100.100/32 CGNAT 应受保护' is_protected_route 100.100.100.100/32
assert_fail '114.114.114.114/32 应放行' is_protected_route 114.114.114.114/32
assert_fail '223.5.0.0/16 应放行' is_protected_route 223.5.0.0/16
assert_fail '2400:3200::/32 应放行' is_protected_route 2400:3200::/32

filter_out=$(printf '%s\n' '# 注释' '' '1.0.1.0/24' '10.0.0.0/8' 'FC00::/32' '2409:8000::/20' | filter_safe_candidates)
filter_expected=$(printf '%s\n' '1.0.1.0/24' '2409:8000::/20')
assert_eq 'filter_safe_candidates 丢弃注释/保护网段并转小写' "$filter_expected" "$filter_out"

# --- 锁信号清理（Task 5）---
lock_file="$CN_DIRECT_STATE_DIR/.operation.lock"
bash -c '
    source "'"$TEST_DIR"'/../cn-direct.sh"
    trap release_operation_lock EXIT
    trap "exit 130" INT
    trap "exit 143" TERM
    acquire_operation_lock || exit 1
    kill -TERM $$
' >/dev/null 2>&1
assert_fail 'SIGTERM 后锁文件应被清理' test -f "$lock_file"

# --- 消息不解释反斜杠转义（Task 6）---
assert_eq 'info 不解释转义序列' 'a\nb' "$(info 'a\nb')"
assert_eq 'warn 不解释消息体转义' 'a\tb' "$(warn 'a\tb' 2>&1)"

# --- 终审修复：八进制/零展开绕过（F1/F3）---
assert_fail '前导零八位组拒绝（八进制歧义）' normalize_route 0177.0.0.1
assert_fail '前导零八位组拒绝（10 网段八进制）' normalize_route 012.1.1.1/8
assert_ok '零展开 loopback 应受保护' is_protected_route 0:0:0:0:0:0:0:1/128
assert_ok '::0:1 变体应受保护' is_protected_route ::0:1/128

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
