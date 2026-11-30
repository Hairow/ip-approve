#!/bin/sh
# approved-ip-watch.sh
# 监听 wan 入站被拒流量(v4/v6)：新源 IP+目标端口 -> ip_pending{,6} + pending.list + 钉钉/Bark 推送
# 单实例：pidfile 记录主进程，启动时精确清理旧实例进程树(主进程->子shell->logread)
# 用法：approved-ip-watch.sh test <IP> | backfill

CONF='/etc/ip-approve/approved.conf'
PENDING='/etc/ip-approve/pending.list'
PENDING_LOCK='/tmp/.pending.lock'
PIDF='/tmp/.approved-ip-watch.pid'
LASTNOT='/tmp/.approved-ip-lastnot'
GEO_NALI='/etc/cn-ipset/nali'
GEO_HOME='/etc/cn-ipset'
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

[ -f "$CONF" ] && . "$CONF"
. /etc/ip-approve/ip-address.sh || { echo "IP validator unavailable" >&2; exit 1; }

# ---- 推送通道：钉钉 / Bark 两条独立通道，配了哪个就推哪个，两个都配则各推一条 ----

# 文本进 JSON 字符串前转义：反斜杠、双引号，多行压成字面 \n
_json_str() {
    printf '%s' "$1" | awk '{gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); if (NR > 1) printf "\\n"; printf "%s", $0}'
}

# 输出两行：批准链接、拒绝链接。未配置 QUICK_SECRET/QUICK_URL 时返回 1
_quick_links() {
    local ip="$1" qts="$2" sa sd
    [ -n "$QUICK_SECRET" ] && [ -n "$QUICK_URL" ] || return 1
    sa=$(printf '%s' "approve|$ip|$qts" | openssl dgst -sha256 -hmac "$QUICK_SECRET" -hex 2>/dev/null | awk '{print $NF}')
    sd=$(printf '%s' "deny|$ip|$qts" | openssl dgst -sha256 -hmac "$QUICK_SECRET" -hex 2>/dev/null | awk '{print $NF}')
    printf '%s\n%s\n' "$QUICK_URL/cgi-bin/ip-approve-quick?a=approve&ip=$ip&ts=$qts&sign=$sa" \
                     "$QUICK_URL/cgi-bin/ip-approve-quick?a=deny&ip=$ip&ts=$qts&sign=$sd"
}

# 钉钉：快捷按钮 HMAC 签名链接（30 分钟有效），未配置时退回无按钮的 Markdown 通知
notify_ding() {
    local ip="$1" port_display="$2" geo="$3" stamp="$4" now="$5"
    local url="$DING_WEBHOOK" ts sign enc body content links uok uno
    if [ -n "$DING_SECRET" ]; then
        ts=$((now * 1000))
        sign=$(printf '%s\n%s' "$ts" "$DING_SECRET" | openssl dgst -sha256 -hmac "$DING_SECRET" -binary | openssl base64)
        enc=$(printf '%s' "$sign" | awk '{gsub(/\+/,"%2B"); gsub(/\//,"%2F"); gsub(/=/,"%3D"); print}')
        url="$url&timestamp=$ts&sign=$enc"
    fi
    [ -n "$geo" ] && geo=$(_json_str "$geo")

    if links=$(_quick_links "$ip" "$now"); then
        uok=$(printf '%s\n' "$links" | head -1)
        uno=$(printf '%s\n' "$links" | tail -1)
        body="### $ip\\n\\n**时间：** $stamp\\n\\n**端口：** $port_display\\n\\n**归属地：** ${geo:-未知}\\n\\n> **备注：** 点下方按钮完成审批，链接 30 分钟内有效"
        curl -s -m 5 -H 'Content-Type: application/json' \
            -d '{"msgtype":"actionCard","actionCard":{"title":"IP审批","text":"'"$body"'","hideAvatar":"0","btnOrientation":"1","btns":[{"title":"✅ 批准","actionURL":"'"$uok"'"},{"title":"🚫 拒绝","actionURL":"'"$uno"'"}]}}' \
            "$url" >/dev/null
    else
        content="### $ip\\n\\n**时间：** $stamp\\n\\n**端口：** $port_display\\n\\n**归属地：** ${geo:-未知}\\n\\n[请及时审批](https://192.168.100.1/switch.html)"
        curl -s -m 5 -H 'Content-Type: application/json' \
            -d '{"msgtype":"markdown","markdown":{"title":"IP审批","text":"'"$content"'"}}' \
            "$url" >/dev/null
    fi
}

# Bark：POST JSON 到 BARK_URL；BARK_KEY 非空时带上 device_key（官方 /push 与自建服务都需要）
# 同时带 body（纯文本）与 markdown（与钉钉同排版）：老图标版本取 body，新版 App 渲染 markdown
notify_bark() {
    local ip="$1" port_display="$2" geo="$3" stamp="$4" now="$5"
    local body md links uok uno title payload
    body=$(printf '%s\n时间：%s\n端口：%s\n归属地：%s' "$ip" "$stamp" "$port_display" "${geo:-未知}")
    md=$(printf '### %s\n\n**时间：** %s\n\n**端口：** %s\n\n**归属地：** %s' "$ip" "$stamp" "$port_display" "${geo:-未知}")
    if links=$(_quick_links "$ip" "$now"); then
        uok=$(printf '%s\n' "$links" | head -1)
        uno=$(printf '%s\n' "$links" | tail -1)
        body=$(printf '%s\n\n批准：%s\n拒绝：%s\n\n备注：点上方链接完成审批，链接 30 分钟内有效' "$body" "$uok" "$uno")
        md=$(printf '%s\n\n#### 　　　　[✅ 批准](%s)　　　　　[🚫 拒绝](%s)\n\n> **备注：** 点上方链接完成审批，链接 30 分钟内有效' "$md" "$uok" "$uno")
    else
        body=$(printf '%s\n\n请及时审批：https://192.168.100.1/switch.html' "$body")
        md=$(printf '%s\n\n[请及时审批](https://192.168.100.1/switch.html)' "$md")
    fi
    title="IP审批"
    if [ -n "${BARK_KEY:-}" ]; then
        payload="{\"device_key\":\"$(_json_str "$BARK_KEY")\",\"title\":\"$(_json_str "$title")\",\"body\":\"$(_json_str "$body")\",\"markdown\":\"$(_json_str "$md")\",\"group\":\"IP审批\",\"level\":\"timeSensitive\",\"isArchive\":\"1\",\"ttl\":1800}"
    else
        payload="{\"title\":\"$(_json_str "$title")\",\"body\":\"$(_json_str "$body")\",\"markdown\":\"$(_json_str "$md")\",\"group\":\"IP审批\",\"level\":\"timeSensitive\",\"isArchive\":\"1\",\"ttl\":1800}"
    fi
    curl -s -m 5 -H 'Content-Type: application/json' -d "$payload" "$BARK_URL" >/dev/null
}

notify() {
    local ip="$1" port="$2" geo="$3" now last stamp port_display
    local have_ding=0 have_bark=0

    case "${DING_WEBHOOK:-}" in
        ''|*access_token=) ;;
        *) have_ding=1 ;;
    esac
    case "${BARK_URL:-}" in
        ''|*'<'*) ;;
        *) have_bark=1 ;;
    esac
    [ "$have_ding" -eq 1 ] || [ "$have_bark" -eq 1 ] || return 0

    now=$(date +%s)
    last=$(cat "$LASTNOT" 2>/dev/null || echo 0)
    [ $((now - last)) -lt 10 ] && return 0
    echo "$now" > "$LASTNOT"

    stamp=$(date '+%F %T')
    case "$port" in
        ''|'-') port_display="未知";;
        *) port_display="$port";;
    esac
    [ -n "$geo" ] && geo=$(printf '%s' "$geo" | sed 's/[[:space:]]//g')

    [ "$have_ding" -eq 1 ] && notify_ding "$ip" "$port_display" "$geo" "$stamp" "$now"
    [ "$have_bark" -eq 1 ] && notify_bark "$ip" "$port_display" "$geo" "$stamp" "$now"
    return 0
}


# 从 nali -j 的 JSON 输出提取 "text" 字段
_geo_text() {
    printf '%s' "$1" | sed -n 's/.*"text":"\([^"]*\)".*/\1/p'
}

# 归一化归属地展示：先还原 JSON 字面 \t \n \r 为空格，ip2region 竖线分段转空格，
# 去掉末尾两位国家代码；压缩多余空白
_geo_clean() {
    local s
    s=$(printf '%s' "$1" | sed 's/\\t/ /g; s/\\n/ /g; s/\\r/ /g; s/|/ /g')
    s=$(printf '%s' "$s" | sed -E 's/[[:space:]]+[A-Za-z]{2}$//')
    printf '%s' "$s" | awk '{$1=$1; print}'
}

# 查询归属地：v4 先 qqwry，无结果回退 ip2region；v6 走 zx。任何失败都返回空，不阻塞审批
geoip() {
    local ip="$1" out text
    [ -x "$GEO_NALI" ] || return 0
    case "$ip" in
        *:*)
            out=$(NALI_HOME="$GEO_HOME" "$GEO_NALI" --color never -j "$ip" 2>/dev/null) ;;
        *)
            out=$(NALI_HOME="$GEO_HOME" "$GEO_NALI" --color never -j "$ip" 2>/dev/null)
            text=$(_geo_text "$out")
            if [ -z "$text" ]; then
                out=$(NALI_HOME="$GEO_HOME" NALI_DB_IP4=ip2region "$GEO_NALI" --color never -j "$ip" 2>/dev/null)
            fi ;;
    esac
    text=$(_geo_text "$out")
    [ -n "$text" ] && _geo_clean "$text"
}

new_ip() {
    local set="$1" ip="$2" port="$3" geo
    valid_ip "$ip" || return
    grep -qF "$ip " "$PENDING" 2>/dev/null && return
    geo=$(geoip "$ip")
    (
        flock 9 || exit 1
        grep -qF "$ip " "$PENDING" 2>/dev/null && exit 2
        nft add element inet fw4 "$set" "{ $ip }" >/dev/null 2>&1 || exit 3
        if ! printf '%s\n' "$ip $(date '+%F %T') ${port:--}${geo:+ $geo}" >> "$PENDING"; then
            nft delete element inet fw4 "$set" "{ $ip }" >/dev/null 2>&1
            exit 4
        fi
    ) 9>"$PENDING_LOCK"
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -eq 2 ] || logger -t approved-ip-watch "failed to add pending IP $ip (status $rc)"
        return
    fi
    notify "$ip" "$port" "$geo"
}

by_type() {
    local ip="$1" port="$2"
    case "$ip" in
        192.168.*|10.*|127.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|169.254.*|0.0.0.0|255.255.255.255) return;;
        [fF][eE]8*|::1|::) return;;
    esac
    valid_ip "$ip" || return
    case "$ip" in
        *:*) new_ip ip_pending6 "$ip" "$port";;
        *.*.*.*) new_ip ip_pending "$ip" "$port";;
    esac
}

backfill() {
    [ -s "$PENDING" ] || return 0
    nft flush set inet fw4 ip_pending 2>/dev/null
    nft flush set inet fw4 ip_pending6 2>/dev/null
    awk '!seen[$1]++' "$PENDING" > /tmp/.pending-uniq 2>/dev/null || return 1
    {
        while read -r ip _; do
            [ -n "$ip" ] || continue
            case "$ip" in
                192.168.*|10.*|127.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|169.254.*|0.0.0.0) continue;;
                [fF][eE]8*|::1|::) continue;;
            esac
            valid_ip "$ip" || continue
            case "$ip" in
                *:*) echo "add element inet fw4 ip_pending6 { $ip }";;
                *.*.*.*) echo "add element inet fw4 ip_pending { $ip }";;
            esac
        done < /tmp/.pending-uniq
    } | nft -f - 2>/tmp/.nft-err
    if grep -q Error /tmp/.nft-err 2>/dev/null; then
        grep -oE '\{ [0-9a-fA-F:.]+ \}' /tmp/.nft-err | tr -d '{}' | tr -d ' ' | while read -r ip; do
            case "$ip" in
                *:*) nft add element inet fw4 ip_pending6 "{ $ip }" >/dev/null 2>&1;;
                *) nft add element inet fw4 ip_pending "{ $ip }" >/dev/null 2>&1;;
            esac
        done
        rm -f /tmp/.nft-err
    fi
    rm -f /tmp/.pending-uniq
}

if [ "$1" = "test" ]; then by_type "$2" "$3"; exit $?; fi
if [ "$1" = "backfill" ]; then backfill; exit $?; fi

# --- 服务入口闸门：仅 procd 托管可进入前台主循环；test/backfill 不受限 ---
# 主判据：init 经 procd env 注入 APPROVE_WATCH_SVC=1；兜底认父进程为 PID 1（procd 收养）。
# 终端裸跑（父进程为 ash/sshd）既无标记也非 PID 1，直接退出，避免第二个前台循环与服务实例冲突。
if [ "${APPROVE_WATCH_SVC:-}" != "1" ] && [ "${PPID:-}" != "1" ]; then
    echo "approved-ip-watch.sh 为 procd 托管服务，禁止直接裸跑；请用 /etc/init.d/approved-ip-watch start|restart" >&2
    exit 1
fi

# --- 单实例：清掉 pidfile 记录的旧实例进程树 ---
kill_tree() {
    local pid="$1" c1 c2
    [ -n "$pid" ] || return 0
    for c1 in $(pgrep -P "$pid" 2>/dev/null); do
        for c2 in $(pgrep -P "$c1" 2>/dev/null); do kill -9 "$c2" 2>/dev/null; done
        kill -9 "$c1" 2>/dev/null
    done
    kill -9 "$pid" 2>/dev/null
}
if [ -s "$PIDF" ]; then
    old=$(cat "$PIDF" 2>/dev/null)
    [ -n "$old" ] && [ "$old" != "$$" ] && { kill_tree "$old"; sleep 1; }
fi
echo $$ > "$PIDF"

# --- 主循环 + 信号清理 ---
LOOP_PID=""
cleanup() {
    [ -n "$LOOP_PID" ] && kill_tree "$LOOP_PID"
    rm -f "$PIDF"
    exit 0
}
trap cleanup TERM INT

(
    logread -f | while read -r line; do
        case "$line" in
            *pending-reject*|*probe-log*) ;;
            *) continue;;
        esac
        ip=$(printf '%s' "$line" | sed -n 's/.*SRC=\([^ ]*\).*/\1/p')
        port=$(printf '%s' "$line" | sed -n 's/.*DPT=\([0-9]*\).*/\1/p')
        [ -n "$ip" ] && by_type "$ip" "$port"
    done
) &
LOOP_PID=$!

backfill
wait $LOOP_PID
