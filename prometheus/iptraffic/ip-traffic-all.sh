#!/bin/bash
# ip-traffic-all.sh — 统计本机与所有对端 IP 之间的双向流量
#
# 思路：iptables/nftables 的计数是按规则来的，不会自动按 IP 分流。
# 所以这个脚本每分钟做三件事：
#   1. 发现对端：从 ss（TCP/UDP 连接）和 conntrack（包含短连接和 UDP）
#      里找出本机正在通话的对端 IP，加上下面 SEED_PEERS 里写死的；
#   2. 给每个对端各建两条计数规则（POSTROUTING -d 对端 = tx，
#      PREROUTING -s 对端 = rx），规则一旦建好就一直在内核里计数，
#      哪怕连接断了也不会丢；
#   3. 超过 PRUNE_DAYS 没再见到的对端删规则，读全部计数写进
#      node-exporter textfile，Prometheus 采走后 rate() 看速度、
#      increase() 看数据量。
#
# 指标名和之前那个固定 2 个 IP 的脚本一样（ip_traffic_bytes_total），
# 所以同一份仪表盘（ip-traffic-dashboard.json）不用改，peer 变量里
# 会自动列出所有对端。注意：两个脚本二选一，不要同时跑，
# 它们写同一个 .prom 文件。
#
# 用法（在使用机器上，root）：
#   ./ip-traffic-all.sh sync    # 发现 + 建规则 + 采集（放 cron 每分钟跑）
#   crontab（root）：
#     * * * * * /usr/local/bin/ip-traffic-all.sh sync
#
# 前置：本机 node-exporter 要开 textfile 采集
#   --collector.textfile.directory=/var/lib/node_exporter/textfile
set -u

# 固定要监控的对端（即使一时没有连接也保留规则）。
# 为空就是纯发现模式：只统计 ss / conntrack 里实际在通话的对端。
# 想让某个 IP 即使空闲也一直有规则（不漏它恢复后的第一笔流量），
# 再把它写进来，例如 SEED_PEERS="10.12.7.251 10.12.7.235"
SEED_PEERS=""
# 不监控的对端（写在这里的 IP 永远不会建规则；之前建过的会被删掉。
# 用来“换 IP”时排除旧对端：即使它还在通话也不会再被发现）
EXCLUDE_PEERS=""
# 对端超过这么多天没再见到就删规则（300 天≈ 10 个月：基本不删，
# 只有长期不通的对端才会被清理；想让某个对端永不被删，写进 SEED_PEERS）
PRUNE_DAYS=300
# 最多监控多少个对端（防规则和指标爆炸；一个对端 = 2 条 Prometheus 序列）
MAX_PEERS=200
STATE_DIR="/var/lib/ip-traffic-monitor"
STATE_FILE="$STATE_DIR/peers.seen"
TEXTFILE_DIR="/var/lib/node_exporter/textfile"
PROM_FILE="$TEXTFILE_DIR/ip_traffic.prom"

comment_tx() { echo "ip-traffic-to-$1"; }
comment_rx() { echo "ip-traffic-from-$1"; }

local_ips() {
    # 本机 IP（hostname -I 为主，ip 命令兜底），加 127.0.0.1
    local ips
    ips=$(hostname -I 2>/dev/null || true)
    if [ -z "$ips" ]; then
        ips=$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')
    fi
    echo "127.0.0.1 $ips"
}

# 坏 IP 返回 0（跳过）：空、本机、回环、链路本地、组播、未指定
is_bad_ip() {
    local ip="$1"
    case "$ip" in
        ""|0.0.0.0|::) return 0 ;;
    esac
    case " $LOCAL_IPS " in *" $ip "*) return 0 ;; esac
    case "$ip" in
        0.*|127.*|169.254.*|224.*|225.*|226.*|227.*|228.*|229.*|230.*|231.*|232.*|233.*|234.*|235.*|236.*|237.*|238.*|239.*) return 0 ;;
        ::1|fe80:*|ff*:*) return 0 ;;
    esac
    return 1
}

# 在排除列表里返回 0（跳过）
is_excluded() {
    local ip="$1"
    [ -n "$EXCLUDE_PEERS" ] || return 1
    case " $EXCLUDE_PEERS " in *" $ip "*) return 0 ;; esac
    return 1
}

# IPv4-mapped IPv6 还原成 IPv4：服务监听在双栈套接字上时，ss 会把
# 对端写成 [::ffff:10.7.1.146] 这种形式；iptables（IPv4）不认它，
# 必须先还原成 10.7.1.146 再建规则，否则规则建失败、对端悄悄丢了
normalize_ip() {
    case "$1" in
        ::ffff:[0-9]*.[0-9]*.[0-9]*.[0-9]*) echo "${1#::ffff:}" ;;
        *) echo "$1" ;;
    esac
}

# 从 ss 解析对端 IP（TCP + UDP，含监听之外的所有状态）
# 用 $NF（最后一个字段）取对端，不用 $6：不同 ss 版本的列数可能不同
peers_from_ss() {
    ss -tan 2>/dev/null | awk '
        NR==1 {next}
        {
            peer=$NF
            if (peer=="") next
            if (peer ~ /:\*$/) next          # 监听套接字，对端是 *
            if (peer ~ /^\[/) {              # IPv6：[addr]:port
                sub(/^\[/,"",peer); sub(/\]:.*$/,"",peer); sub(/%.*$/,"",peer)
            } else {                          # IPv4：addr:port
                sub(/:[0-9]+$/,"",peer)
            }
            print peer
        }'
    ss -uan 2>/dev/null | awk '
        NR==1 {next}
        {
            peer=$NF
            if (peer=="") next
            if (peer ~ /:\*$/) next
            if (peer ~ /^\[/) {
                sub(/^\[/,"",peer); sub(/\]:.*$/,"",peer); sub(/%.*$/,"",peer)
            } else {
                sub(/:[0-9]+$/,"",peer)
            }
            print peer
        }'
}

# 从 conntrack 解析对端 IP（能抓到 ss 一分钟轮询可能错过的短连接和 UDP）
peers_from_conntrack() {
    command -v conntrack >/dev/null 2>&1 || return 0
    conntrack -L 2>/dev/null | grep -oE '(src|dst)=[0-9A-Fa-f:.]+' | sed 's/.*=//'
}

discover_peers() {
    LOCAL_IPS=$(local_ips)
    {
        echo "$SEED_PEERS" | tr ' ' '\n'
        peers_from_ss
        peers_from_conntrack
    } | grep -v '^$' | while read -r ip; do
        ip=$(normalize_ip "$ip")
        is_bad_ip "$ip" || is_excluded "$ip" || echo "$ip"
    done | awk '!seen[$0]++' | head -n "$MAX_PEERS"  # 去重保留首次出现顺序（seed 优先）
}

do_sync() {
    command -v iptables >/dev/null 2>&1 || {
        echo "没有 iptables 命令。Debian 12 一般自带（iptables-nft）。"
        echo "如果用 nftables，思路相同：给每个对端建带 counter 的规则，"
        echo "再用 nftables-exporter 或 nfprom 读数（见 README）。"
        exit 1
    }
    mkdir -p "$STATE_DIR" "$TEXTFILE_DIR"
    local now prune_sec new_state tmp_state
    now=$(date +%s)
    prune_sec=$((PRUNE_DAYS * 86400))
    new_state=$(mktemp)
    tmp_state=$(mktemp)

    # 当前见到的对端（seed 优先，排在前面）
    discover_peers > "$tmp_state"
    # 旧 state 里没再见到的：没过期就保留（带旧时间），过期就删规则；
    # 在排除列表里的不管过没过期都删规则、不保留
    if [ -f "$STATE_FILE" ]; then
        while read -r old_peer old_epoch; do
            [ -n "$old_peer" ] || continue
            if grep -qxF "$old_peer" "$tmp_state"; then
                continue  # 还在，稍后按 now 写
            fi
            if is_excluded "$old_peer"; then
                iptables -t mangle -D POSTROUTING -d "$old_peer" -m comment --comment "$(comment_tx "$old_peer")" -j ACCEPT 2>/dev/null || true
                iptables -t mangle -D PREROUTING -s "$old_peer" -m comment --comment "$(comment_rx "$old_peer")" -j ACCEPT 2>/dev/null || true
                echo "[$old_peer] 在排除列表里，删除计数规则"
                continue
            fi
            if [ $((now - old_epoch)) -gt "$prune_sec" ]; then
                iptables -t mangle -D POSTROUTING -d "$old_peer" -m comment --comment "$(comment_tx "$old_peer")" -j ACCEPT 2>/dev/null || true
                iptables -t mangle -D PREROUTING -s "$old_peer" -m comment --comment "$(comment_rx "$old_peer")" -j ACCEPT 2>/dev/null || true
                echo "[$old_peer] 超过 $PRUNE_DAYS 天没见到，删除计数规则"
            else
                echo "$old_peer $old_epoch" >> "$new_state"
            fi
        done < "$STATE_FILE"
    fi
    # 当前见到的对端记 now
    while read -r peer; do
        [ -n "$peer" ] || continue
        echo "$peer $now" >> "$new_state"
    done < "$tmp_state"
    sort -u "$new_state" -o "$new_state"
    mv "$new_state" "$STATE_FILE"
    rm -f "$tmp_state"

    # 现有规则快照（一次读出，避免每个对端调一次 iptables -C）
    local rules_out rules_in
    rules_out=$(iptables -t mangle -S POSTROUTING 2>/dev/null || true)
    rules_in=$(iptables -t mangle -S PREROUTING 2>/dev/null || true)
    while read -r peer _epoch; do
        [ -n "$peer" ] || continue
        if ! printf '%s\n' "$rules_out" | grep -qF "\"$(comment_tx "$peer")\""; then
            iptables -t mangle -A POSTROUTING -d "$peer" -m comment --comment "$(comment_tx "$peer")" -j ACCEPT
            echo "[$peer] 添加发送计数规则"
        fi
        if ! printf '%s\n' "$rules_in" | grep -qF "\"$(comment_rx "$peer")\""; then
            iptables -t mangle -A PREROUTING -s "$peer" -m comment --comment "$(comment_rx "$peer")" -j ACCEPT
            echo "[$peer] 添加接收计数规则"
        fi
    done < "$STATE_FILE"

    # 读计数（每条链一次 -L，解析全部对端）
    local dump_out dump_in prom_tmp
    dump_out=$(mktemp); dump_in=$(mktemp); prom_tmp="$PROM_FILE.$$"
    iptables -t mangle -L POSTROUTING -v -n -x > "$dump_out" 2>/dev/null
    iptables -t mangle -L PREROUTING -v -n -x > "$dump_in" 2>/dev/null
    {
        echo "# HELP ip_traffic_bytes_total Bytes transferred between this host and a peer IP, by direction (wire bytes, incl. headers)"
        echo "# TYPE ip_traffic_bytes_total counter"
        while read -r peer _epoch; do
            [ -n "$peer" ] || continue
            tx=$(awk -v c="$(comment_tx "$peer")" 'index($0, "/* " c " */") {print $2; exit}' "$dump_out")
            rx=$(awk -v c="$(comment_rx "$peer")" 'index($0, "/* " c " */") {print $2; exit}' "$dump_in")
            [ -n "$tx" ] && [ -n "$rx" ] || continue
            echo "ip_traffic_bytes_total{direction=\"tx\",peer=\"$peer\"} $tx"
            echo "ip_traffic_bytes_total{direction=\"rx\",peer=\"$peer\"} $rx"
        done < "$STATE_FILE"
    } > "$prom_tmp"
    mv "$prom_tmp" "$PROM_FILE"
    rm -f "$dump_out" "$dump_in"
    echo "已写入 $PROM_FILE，对端数：$(wc -l < "$STATE_FILE")"
}

case "${1:-}" in
    sync) do_sync ;;
    *) echo "用法: $0 sync"; exit 2 ;;
esac
