
#!/bin/bash

echo "========== TCP / UDP 端口占用检查 =========="

netstat -ntulp 2>/dev/null | awk '
BEGIN {
    ports["3306"]="MySQL"
    ports["6379"]="Redis"
    ports["9000"]="MinIO"
    ports["9001"]="MinIO"
    ports["8848"]="Nacos"
    ports["16000"]="UserCenter"
    ports["19002"]="ECMP Auth"
    ports["4000"]="ECMP Gateway"
    ports["19001"]="ECMP Registry"
    ports["19008"]="ECMP Collector"
    ports["19010"]="ECMP Product"
    ports["7000"]="Lab Portal"
    ports["80"]="Kong"
    ports["5672"]="RabbitMQ"
    ports["15672"]="RabbitMQ"
    ports["18100"]="Acohub System"
    ports["18150"]="Acohub System"
    ports["4083"]="Lab Document"
    ports["8428"]="VictoriaMetrics"
    ports["19014"]="ECMP Collector"
    ports["19015"]="ECMP Collector"
    ports["19016"]="ECMP Collector"

    order[++total]="3306"
    order[++total]="6379"
    order[++total]="9000"
    order[++total]="9001"
    order[++total]="8848"
    order[++total]="16000"
    order[++total]="19002"
    order[++total]="4000"
    order[++total]="19001"
    order[++total]="19008"
    order[++total]="19010"
    order[++total]="7000"
    order[++total]="80"
    order[++total]="5672"
    order[++total]="15672"
    order[++total]="18100"
    order[++total]="18150"
    order[++total]="4083"
    order[++total]="8428"
    order[++total]="19014"
    order[++total]="19015"
    order[++total]="19016"
}

$1 ~ /^tcp/ && $6 == "LISTEN" {
    addr=$4
    sub(/^.*:/, "", addr)
    tcp_used[addr]=tcp_used[addr] ? tcp_used[addr] "," $7 : $7
}

$1 ~ /^udp/ {
    addr=$4
    sub(/^.*:/, "", addr)
    udp_used[addr]=udp_used[addr] ? udp_used[addr] "," $7 : $7
}

END {
    print ""
    print "========== 已占用端口 =========="

    occupied=0
    for (i=1; i<=total; i++) {
        p=order[i]

        if (p in tcp_used || p in udp_used) {
            printf "[已占用] %-6s %-20s ", p, ports[p]

            if (p in tcp_used)
                printf "TCP: %s ", tcp_used[p]
            else
                printf "TCP: 未占用 "

            if (p in udp_used)
                printf "UDP: %s", udp_used[p]
            else
                printf "UDP: 未占用"

            print ""
            occupied++
        }
    }

    print ""
    print "========== 未占用端口 =========="

    unused=0
    for (i=1; i<=total; i++) {
        p=order[i]

        if (!(p in tcp_used) && !(p in udp_used)) {
            printf "[未占用] %-6s %s\n", p, ports[p]
            unused++
        }
    }

    print ""
    print "========== 检查结果汇总 =========="
    printf "端口总数：%d\n", total
    printf "已占用：%d\n", occupied
    printf "未占用：%d\n", unused
}'

