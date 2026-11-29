#!/bin/sh
# funnel-keepalive.sh
# 周期访问 QUICK_URL（Tailscale Funnel），保持 ingress 到本机的回源隧道处于热态。
# 背景：隧道空闲一段时间后，手机首次点审批链接要等 10 秒以上（TCP 重传退避），
#       紧接着第二次只要 1-2 秒。以分钟级心跳维持热态即可消除这次冷启动。
#
# 注意：本机 DNS 被 Tailscale MagicDNS 接管，QUICK_URL 会被解析成 100.x 内网地址，
#       直接访问只打到本机 tailscaled（约 0.14s），流量不出公网、ingress 侧不会变热。
#       因此这里用公共 DNS 取回 QUICK_URL 对应的真实 ingress 地址，再用 --resolve
#       把同一 URL 打到公网入口，确保真正经过 ingress 回源。
#
# 用法：funnel-keepalive.sh [-v]   # -v 打印每个 ingress 的探测结果
# 由 cron 每分钟调用，也可手动跑做诊断。

CONF='/etc/ip-approve/approved.conf'
LOCK='/tmp/.funnel-keepalive.lock'
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

[ -f "$CONF" ] && . "$CONF"
URL="${QUICK_URL:-}"
[ -n "$URL" ] || exit 0

HOST=$(printf '%s' "$URL" | sed -n 's|^[a-zA-Z]*://\([^/:]*\).*|\1|p')
[ -n "$HOST" ] || exit 0
TARGET="${URL%/}/"

VERBOSE=0
[ "$1" = "-v" ] && VERBOSE=1

# 单实例：上一轮没跑完就跳过本轮，避免 cron 叠加
exec 9>"$LOCK"
flock -n 9 || exit 0

# 用公共 DNS 绕过 MagicDNS，取回真实 ingress 地址（v4/v6 各一组）
RAW=$(nslookup "$HOST" 223.5.5.5 2>/dev/null | awk '$1 == "Address:" { print $2 }')
[ -n "$RAW" ] || RAW=$(nslookup "$HOST" 119.29.29.29 2>/dev/null | awk '$1 == "Address:" { print $2 }')

IPS4=$(printf '%s\n' "$RAW" | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$')
IPS6=$(printf '%s\n' "$RAW" | grep -E '^[0-9a-fA-F]*:' | grep -vE '^[0-9.]+:')

TOTAL=0
TMPD="/tmp/.funnel-keepalive.$$"
mkdir -p "$TMPD" || exit 0

probe() {
    if [ "$2" = "1" ]; then
        _rc=$(curl -s -o /dev/null -m 6 --resolve "$HOST:443:[$1]" \
                   -w '%{http_code} %{time_total}' "$TARGET" 2>/dev/null)
    else
        _rc=$(curl -s -o /dev/null -m 6 --resolve "$HOST:443:$1" \
                   -w '%{http_code} %{time_total}' "$TARGET" 2>/dev/null)
    fi
    case "$_rc" in
        200\ *) [ "$VERBOSE" = "1" ] && echo "  ok   $1  ${_rc#200 }s"; return 0;;
        *)      [ "$VERBOSE" = "1" ] && echo "  fail $1  ${_rc:-timeout}"; return 1;;
    esac
}

# 并行探测：每个 ingress 一个子进程，总耗时压到最慢那一个
for ip in $IPS4; do
    TOTAL=$((TOTAL + 1))
    ( probe "$ip" 0 >"$TMPD/$ip.out" 2>&1 && : > "$TMPD/$ip.ok" ) &
done
for ip in $IPS6; do
    TOTAL=$((TOTAL + 1))
    ( probe "$ip" 1 >"$TMPD/$ip.out" 2>&1 && : > "$TMPD/$ip.ok" ) &
done
wait

[ "$VERBOSE" = "1" ] && cat "$TMPD"/*.out 2>/dev/null
OK=$(ls "$TMPD" 2>/dev/null | grep -c '\.ok$')
rm -rf "$TMPD"

[ "$TOTAL" -eq 0 ] && { logger -t funnel-keepalive "ingress 地址解析失败（$HOST）"; exit 1; }
[ "$OK" -eq 0 ] && { logger -t funnel-keepalive "全部 $TOTAL 个 ingress 探测失败"; exit 1; }

exit 0
