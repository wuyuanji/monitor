#!/bin/bash
# ip-traffic-monitor.sh — 统计本机（10.7.1.31）与指定对端 IP 之间的双向流量
#
# 思路：不再只盯某一个服务或端口，直接数两个 IP 之间走的全部流量。
# 在本机用 iptables 在 mangle 表计数：
#   POSTROUTING 链 -d <对端>：本机发往对端的字节（tx）
#   PREROUTING 链  -s <对端>：本机从对端收到的字节（rx）
# mangle 表的这两条链能看到所有进出流量（本机进程和容器转发都算），
# 不用管服务是 host 网络还是桥接网络。
# 计数写进 node-exporter textfile，Prometheus 采走后 rate() 看速度、
# increase() 看数据量。
#
# 默认监控两个对端（都在 10.7.1.31 上跑）：
#   10.12.7.251 — Gitea 镜像同步（.31 发过去的是代码，收回来的是请求）
#   10.12.7.235 — MinIO 双向复制（tx 是 .31→.235，rx 是 .235→.31）
# 要改对端直接改下面 PEERS 这一行，空格分隔。
#
# 用法（在 10.7.1.31 上，root）：
#   ./ip-traffic-monitor.sh setup     # 建计数规则 + textfile 目录（只跑一次）
#   ./ip-traffic-monitor.sh collect   # 读计数写 .prom（放 cron 每分钟跑）
#   crontab（root）：
#     * * * * * /usr/local/bin/ip-traffic-monitor.sh collect
#
# 前置：.31 的 node-exporter 要开 textfile 采集
#   --collector.textfile.directory=/var/lib/node_exporter/textfile
#   没开的话指标不会进 Prometheus，见 README。
set -u

PEERS="10.12.7.251 10.12.7.235"
TEXTFILE_DIR="/var/lib/node_exporter/textfile"
PROM_FILE="$TEXTFILE_DIR/ip_traffic.prom"

comment_tx() { echo "ip-traffic-to-$1"; }
comment_rx() { echo "ip-traffic-from-$1"; }

rule_exists() {
    # $1=chain $2=peer $3=to|from
    local chain="$1" peer="$2" dir="$3" c
    if [ "$dir" = "to" ]; then
        c=$(comment_tx "$peer")
        iptables -t mangle -C "$chain" -d "$peer" -m comment --comment "$c" -j ACCEPT 2>/dev/null
    else
        c=$(comment_rx "$peer")
        iptables -t mangle -C "$chain" -s "$peer" -m comment --comment "$c" -j ACCEPT 2>/dev/null
    fi
}

do_setup() {
    command -v iptables >/dev/null 2>&1 || {
        echo "没有 iptables 命令。Debian 12 一般自带（iptables-nft）。"
        echo "如果用 nftables，建等价规则（以 10.12.7.251 为例）："
        echo "  nft add rule ip mangle POSTROUTING ip daddr 10.12.7.251 counter comment \"ip-traffic-to-10.12.7.251\""
        echo "  nft add rule ip mangle PREROUTING ip saddr 10.12.7.251 counter comment \"ip-traffic-from-10.12.7.251\""
        exit 1
    }
    mkdir -p "$TEXTFILE_DIR"
    for peer in $PEERS; do
        if rule_exists POSTROUTING "$peer" to; then
            echo "[$peer] 发送计数规则已存在"
        else
            iptables -t mangle -A POSTROUTING -d "$peer" -m comment --comment "$(comment_tx "$peer")" -j ACCEPT
            echo "[$peer] 发送计数规则已添加"
        fi
        if rule_exists PREROUTING "$peer" from; then
            echo "[$peer] 接收计数规则已存在"
        else
            iptables -t mangle -A PREROUTING -s "$peer" -m comment --comment "$(comment_rx "$peer")" -j ACCEPT
            echo "[$peer] 接收计数规则已添加"
        fi
    done
    echo "注意：iptables 规则重启后会丢失，请用 iptables-persistent 保存，或把 setup 放进开机启动。"
    echo "然后把 collect 加进 root 的 crontab，每分钟跑一次。"
}

read_counter() {
    # $1=chain $2=comment -> 字节数，找不到返回空
    iptables -t mangle -L "$1" -v -n -x 2>/dev/null \
        | awk -v c="$2" 'index($0, "/* " c " */") {print $2; exit}'
}

do_collect() {
    command -v iptables >/dev/null 2>&1 || { echo "没有 iptables 命令，先跑 setup"; exit 1; }
    mkdir -p "$TEXTFILE_DIR"
    tmp="$PROM_FILE.$$"
    {
        echo "# HELP ip_traffic_bytes_total Bytes transferred between this host (10.7.1.31) and a peer IP, by direction (wire bytes, incl. headers)"
        echo "# TYPE ip_traffic_bytes_total counter"
        for peer in $PEERS; do
            tx=$(read_counter POSTROUTING "$(comment_tx "$peer")")
            rx=$(read_counter PREROUTING "$(comment_rx "$peer")")
            if [ -z "$tx" ] || [ -z "$rx" ]; then
                echo "[$peer] 计数规则不存在，先跑 $0 setup" >&2
                rm -f "$tmp"
                exit 1
            fi
            echo "ip_traffic_bytes_total{direction=\"tx\",peer=\"$peer\"} $tx"
            echo "ip_traffic_bytes_total{direction=\"rx\",peer=\"$peer\"} $rx"
        done
    } > "$tmp"
    mv "$tmp" "$PROM_FILE"
}

case "${1:-}" in
    setup) do_setup ;;
    collect) do_collect ;;
    *) echo "用法: $0 setup|collect"; exit 2 ;;
esac
