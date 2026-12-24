#!/bin/bash
# ip-traffic-all.sh — 统计本机与所有外部对端 IP 之间的双向流量
#
# 工作原理（每分钟由 cron 执行一次 sync）：
#   1. 发现对端：从 ss（活跃 TCP/UDP 连接）与 conntrack（兼容 conntrack 命令与
#      /proc/net/nf_conntrack 内核表，覆盖短连接与 UDP）提取正在通信的对端 IPv4，
#      合并 SEED_PEERS 固定对端，并自动过滤回环、组播及本机 Docker 虚拟网桥子网 IP；
#   2. 维护计数规则：为每个对端在 iptables mangle 表建立纯计数规则（POSTROUTING -d = tx，
#      PREROUTING -s = rx，不带 -j ACCEPT 动作，不改变后续报文流向，加 -w 锁等待防冲突）；
#   3. 清理与导出：删除超过 PRUNE_DAYS 未出现或位于 EXCLUDE_PEERS 的规则，原子写入
#      /var/lib/node_exporter/textfile/ip_traffic.prom 供 node-exporter 暴露给 Prometheus。
#
# 用法（root）：
#   /usr/local/bin/ip-traffic-all.sh sync
#   crontab:
#     * * * * * /usr/local/bin/ip-traffic-all.sh sync >/dev/null 2>&1

# 显式补齐 /usr/sbin 与 /sbin，解决 Debian/Ubuntu cron 默认 PATH 找不到 iptables/ip/ss 的问题
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
set -u

# 固定监控的对端 IP（空格分隔，即使暂时无连接也始终保留计数规则）
SEED_PEERS=""
# 排除的对端 IP（空格分隔，永不建规则，已建过的下次 sync 自动清理）
EXCLUDE_PEERS=""
# 自动排除本机 Docker / 容器虚拟网桥子网（1=开启，0=关闭；避免把本机容器间互访当成外部对端 IP）
IGNORE_DOCKER_BRIDGES=1
# 超过多少天未再出现的对端自动清理规则
PRUNE_DAYS=300
# 最大监控对端数量上限（1 个对端 = 2 条 Prometheus 时间序列）
MAX_PEERS=200

STATE_DIR="/var/lib/ip-traffic-monitor"
STATE_FILE="$STATE_DIR/peers.seen"
TEXTFILE_DIR="/var/lib/node_exporter/textfile"
PROM_FILE="$TEXTFILE_DIR/ip_traffic.prom"
LOCK_FILE="/run/ip-traffic-all.lock"

comment_tx() { echo "ip-traffic-to-$1"; }
comment_rx() { echo "ip-traffic-from-$1"; }

local_ips() {
    local ips
    ips=$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')
    if [ -z "$ips" ]; then
        ips=$(hostname -I 2>/dev/null || true)
    fi
    echo "127.0.0.1 $ips"
}

# 提取本机容器虚拟网桥（docker* / br-* / virbr* / cni* / flannel*）的 IPv4 CIDR 列表
local_bridge_cidrs() {
    [ "${IGNORE_DOCKER_BRIDGES:-1}" = "1" ] || return 0
    ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^(docker|br-|virbr|cni|flannel|veth)/ {print $4}'
}

# 判断 IPv4 是否落在本机容器虚拟网桥 CIDR 内（命中返回 0）
is_in_local_bridges() {
    local ip="$1"
    [ -n "${BRIDGE_CIDRS:-}" ] || return 1
    awk -v target="$ip" -v cidrs="$BRIDGE_CIDRS" '
    function ip2int(s,   a, n) {
        n = split(s, a, ".")
        if (n != 4) return -1
        return ((a[1]*256 + a[2])*256 + a[3])*256 + a[4]
    }
    BEGIN {
        t = ip2int(target)
        if (t < 0) exit 1
        m = split(cidrs, list, /[[:space:]]+/)
        for (i = 1; i <= m; i++) {
            if (list[i] == "") continue
            split(list[i], p, "/")
            net = ip2int(p[1])
            plen = int(p[2])
            if (net < 0 || plen < 0 || plen > 32) continue
            if (plen == 0) { exit 0 }
            factor = 2 ^ (32 - plen)
            if (int(t / factor) == int(net / factor)) { exit 0 }
        }
        exit 1
    }' </dev/null
}

# IPv4-mapped IPv6（如 ::ffff:10.12.1.170）还原为纯 IPv4
normalize_ip() {
    case "$1" in
        ::ffff:[0-9]*.[0-9]*.[0-9]*.[0-9]*) echo "${1#::ffff:}" ;;
        *) echo "$1" ;;
    esac
}

# 校验合法单播外部 IPv4（非法或需忽略返回 0）
is_bad_ip() {
    local ip="$1"
    # 仅接受合法 IPv4（iptables 为 IPv4 表）
    if ! [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        return 0
    fi
    case "$ip" in
        0.*|127.*|169.254.*|224.*|225.*|226.*|227.*|228.*|229.*|230.*|231.*|232.*|233.*|234.*|235.*|236.*|237.*|238.*|239.*|255.*)
            return 0 ;;
    esac
    case " $LOCAL_IPS " in *" $ip "*) return 0 ;; esac
    if is_in_local_bridges "$ip"; then
        return 0
    fi
    return 1
}

is_excluded() {
    local ip="$1"
    [ -n "$EXCLUDE_PEERS" ] || return 1
    case " $EXCLUDE_PEERS " in *" $ip "*) return 0 ;; esac
    return 1
}

peers_from_ss() {
    ss -tan 2>/dev/null | awk '
        NR==1 {next}
        {
            peer=$NF
            if (peer=="" || peer ~ /:\*$/) next
            if (peer ~ /^\[/) {
                sub(/^\[/,"",peer); sub(/\]:.*$/,"",peer); sub(/%.*$/,"",peer)
            } else {
                sub(/:[0-9]+$/,"",peer)
            }
            print peer
        }'
    ss -uan 2>/dev/null | awk '
        NR==1 {next}
        {
            peer=$NF
            if (peer=="" || peer ~ /:\*$/) next
            if (peer ~ /^\[/) {
                sub(/^\[/,"",peer); sub(/\]:.*$/,"",peer); sub(/%.*$/,"",peer)
            } else {
                sub(/:[0-9]+$/,"",peer)
            }
            print peer
        }'
}

# 兼容 conntrack 命令与内核 /proc/net/nf_conntrack（无需额外装包即可捕获短连接和 UDP）
peers_from_conntrack() {
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -L 2>/dev/null
    elif [ -r /proc/net/nf_conntrack ]; then
        cat /proc/net/nf_conntrack 2>/dev/null
    elif [ -r /proc/net/ip_conntrack ]; then
        cat /proc/net/ip_conntrack 2>/dev/null
    else
        return 0
    fi | grep -oE '(src|dst)=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | cut -d= -f2 || true
}

discover_peers() {
    LOCAL_IPS="$(local_ips)"
    BRIDGE_CIDRS="$(local_bridge_cidrs | tr '\n' ' ')"
    {
        echo "$SEED_PEERS" | tr ' ' '\n'
        peers_from_ss
        peers_from_conntrack
    } | grep -v '^$' | while read -r ip; do
        ip="$(normalize_ip "$ip")"
        is_bad_ip "$ip" || is_excluded "$ip" || echo "$ip"
    done | awk '!seen[$0]++' | head -n "$MAX_PEERS"
}

delete_peer_rules() {
    local peer="$1"
    # 同时兼容清理旧版带 -j ACCEPT 和新版纯计数规则
    iptables -w 5 -t mangle -D POSTROUTING -d "$peer" -m comment --comment "$(comment_tx "$peer")" 2>/dev/null || true
    iptables -w 5 -t mangle -D PREROUTING -s "$peer" -m comment --comment "$(comment_rx "$peer")" 2>/dev/null || true
    iptables -w 5 -t mangle -D POSTROUTING -d "$peer" -m comment --comment "$(comment_tx "$peer")" -j ACCEPT 2>/dev/null || true
    iptables -w 5 -t mangle -D PREROUTING -s "$peer" -m comment --comment "$(comment_rx "$peer")" -j ACCEPT 2>/dev/null || true
}

do_sync() {
    command -v iptables >/dev/null 2>&1 || {
        echo "未找到 iptables 命令（当前 PATH=$PATH）" >&2
        exit 1
    }
    mkdir -p "$STATE_DIR" "$TEXTFILE_DIR"

    LOCAL_IPS="$(local_ips)"
    BRIDGE_CIDRS="$(local_bridge_cidrs | tr '\n' ' ')"

    local now prune_sec new_state tmp_state
    now="$(date +%s)"
    prune_sec=$((PRUNE_DAYS * 86400))
    new_state="$(mktemp)"
    tmp_state="$(mktemp)"

    discover_peers > "$tmp_state"

    if [ -f "$STATE_FILE" ]; then
        while read -r old_peer old_epoch; do
            [ -n "$old_peer" ] || continue
            if grep -qxF "$old_peer" "$tmp_state"; then
                continue
            fi
            if is_excluded "$old_peer" || is_bad_ip "$old_peer"; then
                delete_peer_rules "$old_peer"
                echo "[$old_peer] 已排除或属于本机/容器网段，删除计数规则"
                continue
            fi
            if [ $((now - ${old_epoch:-0})) -gt "$prune_sec" ]; then
                delete_peer_rules "$old_peer"
                echo "[$old_peer] 超过 $PRUNE_DAYS 天未通信，删除计数规则"
            else
                echo "$old_peer $old_epoch" >> "$new_state"
            fi
        done < "$STATE_FILE"
    fi

    while read -r peer; do
        [ -n "$peer" ] || continue
        echo "$peer $now" >> "$new_state"
    done < "$tmp_state"
    sort -u -k1,1 "$new_state" -o "$new_state"
    mv "$new_state" "$STATE_FILE"
    rm -f "$tmp_state"

    local rules_out rules_in
    rules_out="$(iptables -w 5 -t mangle -S POSTROUTING 2>/dev/null || true)"
    rules_in="$(iptables -w 5 -t mangle -S PREROUTING 2>/dev/null || true)"
    while read -r peer _epoch; do
        [ -n "$peer" ] || continue
        if ! printf '%s\n' "$rules_out" | grep -qF "\"$(comment_tx "$peer")\""; then
            iptables -w 5 -t mangle -A POSTROUTING -d "$peer" -m comment --comment "$(comment_tx "$peer")"
            echo "[$peer] 添加发送计数规则"
        fi
        if ! printf '%s\n' "$rules_in" | grep -qF "\"$(comment_rx "$peer")\""; then
            iptables -w 5 -t mangle -A PREROUTING -s "$peer" -m comment --comment "$(comment_rx "$peer")"
            echo "[$peer] 添加接收计数规则"
        fi
    done < "$STATE_FILE"

    local dump_out dump_in prom_tmp
    dump_out="$(mktemp)"
    dump_in="$(mktemp)"
    prom_tmp="$PROM_FILE.$$"
    iptables -w 5 -t mangle -L POSTROUTING -v -n -x > "$dump_out" 2>/dev/null
    iptables -w 5 -t mangle -L PREROUTING -v -n -x > "$dump_in" 2>/dev/null
    {
        echo "# HELP ip_traffic_bytes_total Bytes transferred between this host and a peer IP, by direction (wire bytes, incl. headers)"
        echo "# TYPE ip_traffic_bytes_total counter"
        while read -r peer _epoch; do
            [ -n "$peer" ] || continue
            tx="$(awk -v c="$(comment_tx "$peer")" 'index($0, "/* " c " */") {print $2; exit}' "$dump_out")"
            rx="$(awk -v c="$(comment_rx "$peer")" 'index($0, "/* " c " */") {print $2; exit}' "$dump_in")"
            [ -n "$tx" ] && [ -n "$rx" ] || continue
            echo "ip_traffic_bytes_total{direction=\"tx\",peer=\"$peer\"} $tx"
            echo "ip_traffic_bytes_total{direction=\"rx\",peer=\"$peer\"} $rx"
        done < "$STATE_FILE"
    } > "$prom_tmp"
    chmod 644 "$prom_tmp"
    mv "$prom_tmp" "$PROM_FILE"
    rm -f "$dump_out" "$dump_in"
    echo "已写入 $PROM_FILE，监控对端数：$(wc -l < "$STATE_FILE")"
}

case "${1:-}" in
    sync)
        if command -v flock >/dev/null 2>&1; then
            exec 9>"$LOCK_FILE"
            flock -n 9 || { echo "已有实例正在运行，跳过本次执行"; exit 0; }
        fi
        do_sync
        ;;
    *)
        echo "用法: $0 sync"
        exit 2
        ;;
esac
