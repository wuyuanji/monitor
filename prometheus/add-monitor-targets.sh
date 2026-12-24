#!/bin/bash
# add-monitor-targets.sh — 交互式管理被监控节点（增加 / 更新 / 去除 / 查看）
#
# 功能特性：
#   1. 菜单支持：[1] 增加/更新节点  [2] 去除/下线节点  [3] 查看当前已接入节点
#      也支持命令行快捷参数：bash add-monitor-targets.sh [add|remove|list]
#   2. 同步维护 prometheus.yml 中的 Node(:9100)、Containers(:8080)、minio-job(:9000) 抓取目标，
#      以及 alert-rules.yml 中的逐容器常驻守护规则（expected_container_info）；
#   3. 增加/更新节点时：支持逗号 `,` 分隔多台 IP，优先静默测试 SSH 免密登录（免密零打扰），
#      自动结合 docker ps -a + docker inspect + docker-compose.yml 扫描未启动/已注释容器，
#      逐台打印并支持 +/- /=/e/s 自由修改；
#   4. 去除/下线节点时：列出当前所有已接入节点及各自的 Node/Containers/MinIO/守护容器数量，
#      支持按序号或 IP 批量移除，并可选调用 TSDB 接口清理历史数据；
#   5. 所有修改写入前均经 promtool 严格校验（失败自动回滚），通过后自动同步挂载目录并热重载。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

PROM_FILE="${SCRIPT_DIR}/prometheus.yml"
RULES_FILE="${SCRIPT_DIR}/alert-rules.yml"

if [ ! -f "$PROM_FILE" ] || [ ! -f "$RULES_FILE" ]; then
    echo "错误：未在 ${SCRIPT_DIR} 下找到 prometheus.yml 或 alert-rules.yml" >&2
    exit 1
fi

CTL_DIR="$(mktemp -d /tmp/prom-ssh-mux.XXXXXX)"
cleanup() {
    if [ -d "$CTL_DIR" ]; then
        for sock in "$CTL_DIR"/mux-*; do
            [ -S "$sock" ] && ssh -S "$sock" -O exit dummy >/dev/null 2>&1 || true
        done
        rm -rf "$CTL_DIR"
    fi
}
trap cleanup EXIT

valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

validate_and_reload() {
    if command -v docker >/dev/null 2>&1 && docker image inspect prom/prometheus:v3.5.0 >/dev/null 2>&1; then
        if ! docker run --rm --entrypoint promtool -v "${SCRIPT_DIR}:/etc/prometheus:ro" prom/prometheus:v3.5.0 check config /etc/prometheus/prometheus.yml; then
            echo "错误：promtool 校验失败，正在自动回滚修改！" >&2
            [ -f "${PROM_FILE}.bak-manage" ] && mv -f "${PROM_FILE}.bak-manage" "$PROM_FILE"
            [ -f "${RULES_FILE}.bak-manage" ] && mv -f "${RULES_FILE}.bak-manage" "$RULES_FILE"
            exit 1
        fi
    fi
    rm -f "${PROM_FILE}.bak-manage" "${RULES_FILE}.bak-manage"

    if [ -d /opt/prometheus-data/conf ]; then
        cp "$PROM_FILE" "$RULES_FILE" /opt/prometheus-data/conf/
        if curl -sf -X POST http://127.0.0.1:9091/-/reload >/dev/null 2>&1; then
            echo "✅ 配置已同步至 /opt/prometheus-data/conf/ 并完成 Prometheus 热重载生效！"
        else
            echo "✅ 配置已同步至 /opt/prometheus-data/conf/（当前 Prometheus 尚未运行，启动后自动生效）。"
        fi
    else
        echo "✅ 已更新本地 ${PROM_FILE} 与 ${RULES_FILE}。"
    fi
}

# 解析并打印当前 prometheus.yml 与 alert-rules.yml 中已接入的节点汇总
get_current_nodes_json() {
    python3 - "$PROM_FILE" "$RULES_FILE" <<'PY'
import json
import re
import sys
from pathlib import Path

prom = Path(sys.argv[1]).read_text(encoding="utf-8")
rules = Path(sys.argv[2]).read_text(encoding="utf-8")

def extract_job_hosts(text, job_name):
    m = re.search(rf"^\s*-\s*job_name:\s*['\"]?{re.escape(job_name)}['\"]?\s*$", text, re.M)
    if not m:
        return set()
    rest = text[m.end():]
    next_job = re.search(r"^\s*-\s*job_name:", rest, re.M)
    section = rest[:next_job.start()] if next_job else rest
    hosts = set()
    for line in section.splitlines():
        if line.lstrip().startswith("#"):
            continue
        hm = re.match(r"^\s*-\s*['\"]?([0-9]{1,3}(?:\.[0-9]{1,3}){3}):\d+['\"]?\s*(?:#.*)?$", line)
        if hm:
            hosts.add(hm.group(1))
    return hosts

node_hosts = extract_job_hosts(prom, "Node")
cont_hosts = extract_job_hosts(prom, "Containers")
minio_hosts = extract_job_hosts(prom, "minio-job")

# 统计每个 IP 在 alert-rules.yml 中静态配置的守护容器数
rule_counts = {}
for m in re.finditer(r'labels:\s*\{\s*instance:\s*"([0-9.]+)"\s*,\s*container:\s*"([^"]+)"\s*\}', rules):
    rule_counts.setdefault(m.group(1), []).append(m.group(2))

all_hosts = sorted(node_hosts | cont_hosts | minio_hosts | set(rule_counts.keys()))
out = []
for ip in all_hosts:
    out.append({
        "ip": ip,
        "node": ip in node_hosts,
        "containers": ip in cont_hosts,
        "minio": ip in minio_hosts,
        "guarded_containers": sorted(set(rule_counts.get(ip, []))),
    })
print(json.dumps(out, ensure_ascii=False))
PY
}

show_nodes() {
    local nodes_json
    nodes_json="$(get_current_nodes_json)"
    printf '%s' "$nodes_json" | python3 -c '
import sys, json
nodes = json.load(sys.stdin)
print("")
print("当前已接入监控的节点列表（共 %d 台）：" % len(nodes))
print("-" * 78)
print("  %-5s %-16s %-8s %-12s %-8s %s" % ("序号", "主机 IP", "Node", "Containers", "MinIO", "静态守护容器数"))
print("-" * 78)
if not nodes:
    print("  （暂无已配置的具体 IP 节点，仅保留 AUTHIP 模板占位符）")
for idx, n in enumerate(nodes, 1):
    idx_s = "[%d]" % idx
    print("  %-5s %-16s %-8s %-12s %-8s %d 个" % (
        idx_s,
        n["ip"],
        "✓" if n["node"] else "-",
        "✓" if n["containers"] else "-",
        "✓" if n["minio"] else "-",
        len(n["guarded_containers"]),
    ))
print("-" * 78)
'
}

do_remove_nodes() {
    local nodes_json
    nodes_json="$(get_current_nodes_json)"
    local total
    total="$(printf '%s' "$nodes_json" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))')"
    if [ "$total" -eq 0 ]; then
        echo "当前没有可移除的具体 IP 节点。"
        return 0
    fi

    show_nodes
    read -r -p "请输入要移除的节点序号或 IP（多个用逗号 , 分隔，直接回车取消）: " rm_raw
    if [ -z "${rm_raw:-}" ]; then
        echo "已取消移除操作。"
        return 0
    fi

    local rm_ips=()
    mapfile -t rm_ips < <(printf '%s' "$nodes_json" | python3 -c '
import sys, json, re
nodes = json.load(sys.stdin)
raw = sys.argv[1]
tokens = [t.strip() for t in re.split(r"[\s,，]+", raw) if t.strip()]
picked = []
for tk in tokens:
    if tk.isdigit():
        i = int(tk)
        if 1 <= i <= len(nodes):
            ip = nodes[i - 1]["ip"]
            if ip not in picked:
                picked.append(ip)
    elif re.match(r"^([0-9]{1,3}\.){3}[0-9]{1,3}$", tk):
        if any(n["ip"] == tk for n in nodes) and tk not in picked:
            picked.append(tk)
for ip in picked:
    print(ip)
' "$rm_raw")

    if [ "${#rm_ips[@]}" -eq 0 ]; then
        echo "未匹配到任何已接入的节点，已取消。"
        return 0
    fi

    echo ""
    echo "即将从监控中彻底移除以下节点（同步清理 Node / Containers / MinIO 抓取目标及容器常驻告警规则）："
    for rip in "${rm_ips[@]}"; do
        echo "  - ${rip}"
    done
    read -r -p "确认移除？[Y/n]: " confirm_rm
    case "${confirm_rm:-Y}" in
        [Yy]* ) ;;
        * )
            echo "已取消移除操作。"
            return 0
            ;;
    esac

    cp "$PROM_FILE" "${PROM_FILE}.bak-manage"
    cp "$RULES_FILE" "${RULES_FILE}.bak-manage"

    python3 - "$PROM_FILE" "$RULES_FILE" "${rm_ips[@]}" <<'PY'
import re
import sys
from pathlib import Path

prom_p = Path(sys.argv[1])
rules_p = Path(sys.argv[2])
rm_ips = sys.argv[3:]

prom = prom_p.read_text(encoding="utf-8")
rules = rules_p.read_text(encoding="utf-8")

for ip in rm_ips:
    # 1. 从 prometheus.yml 中移除该 IP 的活跃抓取行（保留注释示例）
    prom = re.sub(
        rf"^[ \t]*-[ \t]*['\"]?{re.escape(ip)}:\d+['\"]?[ \t]*(?:#.*)?\n",
        "",
        prom,
        flags=re.M,
    )

    # 2. 从 alert-rules.yml 中移除 AUTO-MANAGED 块
    marker_re = re.compile(
        rf"\n?[ \t]*# >>> AUTO-MANAGED HOST {re.escape(ip)} START[\s\S]*?# <<< AUTO-MANAGED HOST {re.escape(ip)} END\n?",
        re.M,
    )
    rules = marker_re.sub("\n", rules)

    # 3. 兼容移除手工编写的该 IP 静态 record 块
    static_re = re.compile(
        rf"^[ \t]*-[ \t]*record:[ \t]*expected_container_info[ \t]*\n[ \t]*expr:[ \t]*vector\(1\)[ \t]*\n[ \t]*labels:[ \t]*\{{[ \t]*instance:[ \t]*\"{re.escape(ip)}\"[^\}}]*\}}[ \t]*\n?",
        re.M,
    )
    rules = static_re.sub("", rules)

    # 4. 清理空注释标题行（如 "# 业务主机 (x.x.x.x) ..." 下已无规则）
    rules = re.sub(rf"^[ \t]*#.*\({re.escape(ip)}\).*\n(?=[ \t]*\n)", "", rules, flags=re.M)

prom_p.write_text(prom, encoding="utf-8")
rules_p.write_text(rules, encoding="utf-8")
PY

    validate_and_reload

    echo ""
    read -r -p "是否尝试清理 Prometheus TSDB 中以上节点的历史指标（需已开启 Admin API）？[y/N]: " purge_tsdb
    case "${purge_tsdb:-N}" in
        [Yy]* )
            for rip in "${rm_ips[@]}"; do
                code="$(curl -s -o /dev/null -w '%{http_code}' -X POST 'http://127.0.0.1:9091/api/v1/admin/tsdb/delete_series' --data-urlencode "match[]={instance=~\"${rip}.*\"}" || echo "000")"
                if [ "$code" = "204" ] || [ "$code" = "200" ]; then
                    curl -sf -X POST 'http://127.0.0.1:9091/api/v1/admin/tsdb/clean_tombstones' >/dev/null 2>&1 || true
                    echo "  - 已触发清理 TSDB 历史序列: ${rip}"
                else
                    echo "  - 提示：Prometheus 未开启 --web.enable-admin-api（HTTP ${code}），历史数据将在 retention 期满后自动过期（Grafana 当前已不再采集新数据）。"
                    break
                fi
            done
            ;;
        * )
            echo "保留历史数据，不再采集新指标。"
            ;;
    esac

    echo ""
    echo "移除完成！最新节点清单："
    show_nodes
}

do_add_nodes() {
    echo ""
    read -r -p "请输入要增加/更新的目标主机 IP（多台请用逗号 , 分隔，直接回车返回）: " RAW_INPUT
    if [ -z "${RAW_INPUT:-}" ]; then
        return 0
    fi

    local NORMALIZED
    NORMALIZED="$(printf '%s' "$RAW_INPUT" | tr '，,' '  ')"
    local TARGET_IPS=()
    for token in $NORMALIZED; do
        if valid_ip "$token"; then
            local dup=0
            for existing in "${TARGET_IPS[@]:-}"; do
                if [ "$existing" = "$token" ]; then
                    dup=1
                    break
                fi
            done
            if [ "$dup" -eq 0 ]; then
                TARGET_IPS+=("$token")
            fi
        else
            echo "警告：跳过非法 IPv4 地址 '$token'"
        fi
    done

    if [ "${#TARGET_IPS[@]}" -eq 0 ]; then
        echo "未输入有效目标 IP，已返回。"
        return 0
    fi

    local CONFIRMED_HOSTS=()
    declare -A HOST_MINIO_OK
    declare -A HOST_CONTAINERS

    for ip in "${TARGET_IPS[@]}"; do
        echo ""
        echo "------------------------------------------------------------"
        echo ">>> 正在连接检查目标主机: ${ip}"
        echo "------------------------------------------------------------"

        local SOCK="${CTL_DIR}/mux-${ip}"
        local SSH_USER="root"
        local SSH_OPTS=(-o ControlPath="$SOCK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

        if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@${ip}" true 2>/dev/null; then
            echo "[免密连接成功] root@${ip} 可直接访问，正在扫描容器与编排文件..."
            ssh -n -fN -M -o ControlPersist=180s "${SSH_OPTS[@]}" "root@${ip}"
        else
            read -r -p "主机 ${ip} 未检测到 root 免密登录，请输入 SSH 用户名 [默认 root，输入 s 跳过该主机]: " input_user
            if [ "${input_user:-}" = "s" ] || [ "${input_user:-}" = "S" ]; then
                echo "已跳过主机 ${ip}。"
                continue
            fi
            SSH_USER="${input_user:-root}"
            echo "正在建立到 ${SSH_USER}@${ip} 的复用 SSH 连接（仅需验证一次密码）..."
            if ! ssh -fN -M -o ControlPersist=180s -o ConnectTimeout=10 "${SSH_OPTS[@]}" "${SSH_USER}@${ip}"; then
                echo "错误：无法连接 ${SSH_USER}@${ip}，跳过该主机。"
                continue
            fi
        fi

        local SCAN_OUT
        SCAN_OUT="$(ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" 'python3 -' <<'REMOTE_PY'
import json
import os
import re
import subprocess
import urllib.request

def run(cmd):
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=15)
        return r.returncode, r.stdout
    except Exception:
        return 1, ""

def check_http(url):
    try:
        with urllib.request.urlopen(url, timeout=3) as resp:
            return resp.status == 200
    except Exception:
        return False

port_9100 = check_http("http://127.0.0.1:9100/metrics")
port_8080 = check_http("http://127.0.0.1:8080/metrics")
port_9000 = check_http("http://127.0.0.1:9000/minio/v2/metrics/cluster")

rc, out = run(["docker", "ps", "-a", "-q"])
cids = [x.strip() for x in out.splitlines() if x.strip()] if rc == 0 else []

ps_containers = {}
service_to_cname = {}
compose_files = []

if cids:
    rc, ins_out = run(["docker", "inspect"] + cids)
    if rc == 0:
        for obj in json.loads(ins_out):
            name = (obj.get("Name") or "").lstrip("/")
            if not name:
                continue
            state = (obj.get("State") or {}).get("Status") or "unknown"
            labels = (obj.get("Config") or {}).get("Labels") or {}
            cfiles_raw = labels.get("com.docker.compose.project.config_files") or ""
            wdir = labels.get("com.docker.compose.project.working_dir") or ""
            svc = labels.get("com.docker.compose.service") or ""

            resolved_files = []
            for cf in [x.strip() for x in cfiles_raw.split(",") if x.strip()]:
                if not os.path.isabs(cf) and wdir:
                    cf = os.path.normpath(os.path.join(wdir, cf))
                resolved_files.append(cf)
                if os.path.isfile(cf) and cf not in compose_files:
                    compose_files.append(cf)
                if svc:
                    service_to_cname[(cf, svc)] = name

            ps_containers[name] = {"state": state, "service": svc, "compose_files": resolved_files}

def expand_env_default(val):
    return re.sub(r"\$\{[^:}]+:-([^}]+)\}", r"\1", val)

def parse_compose_services(cf):
    project = os.path.basename(os.path.dirname(cf)) or "app"
    rc, out = run(["docker", "compose", "-f", cf, "config", "--format", "json"])
    if rc == 0 and out.strip().startswith("{"):
        try:
            data = json.loads(out)
            proj = data.get("name") or project
            res = {}
            for svc, sconf in (data.get("services") or {}).items():
                cname = (sconf or {}).get("container_name") or service_to_cname.get((cf, svc)) or f"{proj}-{svc}-1"
                res[svc] = cname
            if res:
                return res
        except Exception:
            pass

    res = {}
    try:
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        return res

    in_services = False
    services_indent = None
    svc_indent = None
    cur_svc = None
    svc_cnames = {}

    for raw in lines:
        stripped = raw.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(stripped)
        clean = stripped.split("#")[0].rstrip()
        if not clean:
            continue

        if not in_services:
            if re.match(r"^services\s*:\s*$", clean):
                in_services = True
                services_indent = indent
            continue

        if indent <= services_indent:
            in_services = False
            cur_svc = None
            continue

        m_key = re.match(r"^([A-Za-z0-9_.-]+)\s*:\s*$", clean)
        if m_key and (svc_indent is None or indent == svc_indent):
            svc_indent = indent
            cur_svc = m_key.group(1)
            svc_cnames.setdefault(cur_svc, None)
            continue

        if cur_svc and svc_indent is not None and indent > svc_indent:
            m_cn = re.match(r"^container_name\s*:\s*['\"]?([^'\"\s]+)['\"]?\s*$", clean)
            if m_cn:
                svc_cnames[cur_svc] = expand_env_default(m_cn.group(1))

    for svc, cname in svc_cnames.items():
        if not cname:
            cname = service_to_cname.get((cf, svc)) or (svc if svc in ps_containers else f"{project}-{svc}-1")
        res[svc] = cname
    return res

compose_expected = {}
for cf in compose_files:
    for svc, cname in parse_compose_services(cf).items():
        compose_expected.setdefault(cname, cf)

merged = []
for name in sorted(set(ps_containers.keys()) | set(compose_expected.keys())):
    in_ps = name in ps_containers
    in_cp = name in compose_expected
    if in_ps and in_cp:
        state = ps_containers[name]["state"]
        source = f"compose+容器 ({compose_expected[name]})"
    elif in_ps and not in_cp:
        state = ps_containers[name]["state"]
        orig_cfs = ps_containers[name]["compose_files"]
        source = f"仅残留容器(compose已注释/移除: {orig_cfs[0]})" if orig_cfs else "独立运行容器(非compose创建)"
    else:
        state = "missing(未创建/未启动)"
        source = f"仅在compose定义 ({compose_expected[name]})"
    merged.append({"name": name, "state": state, "source": source})

print(json.dumps({
    "ports": {"node_exporter_9100": port_9100, "cadvisor_8080": port_8080, "minio_9000": port_9000},
    "compose_files": compose_files,
    "containers": merged,
}, ensure_ascii=False))
REMOTE_PY
)"

        ssh -S "$SOCK" -O exit "${SSH_USER}@${ip}" >/dev/null 2>&1 || true

        if [ -z "$SCAN_OUT" ]; then
            echo "错误：主机 ${ip} 容器扫描未返回结果（请确认目标机已安装 docker 与 python3），跳过。"
            continue
        fi

        local P9100 P8080 P9000
        P9100="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("正常" if json.load(sys.stdin)["ports"]["node_exporter_9100"] else "未开启")')"
        P8080="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("正常" if json.load(sys.stdin)["ports"]["cadvisor_8080"] else "未开启")')"
        P9000="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("可用" if json.load(sys.stdin)["ports"]["minio_9000"] else "未公开/无")')"

        echo ""
        echo "主机 ${ip} 采集端口状态: node-exporter(9100)=${P9100} | cadvisor(8080)=${P8080} | minio(9000)=${P9000}"
        if [ "$P9100" != "正常" ] || [ "$P8080" != "正常" ]; then
            echo "提示：该主机 9100 或 8080 尚未就绪，接入监控前请确保目标机已启动 node-exporter 与 cadvisor。"
        fi

        printf '%s' "$SCAN_OUT" | python3 -c '
import sys, json
d = json.load(sys.stdin)
cfs = d["compose_files"]
if cfs:
    print("识别到的 docker-compose 文件:")
    for cf in cfs:
        print("  -", cf)
else:
    print("识别到的 docker-compose 文件: 无")
print("-" * 76)
print("  %-5s %-22s %-26s %s" % ("序号", "当前状态", "容器名", "发现来源"))
print("-" * 76)
for idx, c in enumerate(d["containers"], 1):
    idx_s = "[%d]" % idx
    print("  %-5s %-22s %-26s %s" % (idx_s, c["state"], c["name"], c["source"]))
print("-" * 76)
'

        local CUR_LIST=()
        mapfile -t CUR_LIST < <(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; [print(c["name"]) for c in json.load(sys.stdin)["containers"]]')

        local SKIP_HOST=0
        while true; do
            echo ""
            echo "主机 [${ip}] 当前待监控容器清单（共 ${#CUR_LIST[@]} 个）："
            if [ "${#CUR_LIST[@]}" -eq 0 ]; then
                echo "  （空：仅监控主机 Node 与通用指标，不配置单容器常驻守护）"
            else
                for i in "${!CUR_LIST[@]}"; do
                    printf "  [%d] %s\n" "$((i + 1))" "${CUR_LIST[$i]}"
                done
            fi
            echo ""
            echo "操作说明："
            echo "  直接回车 或 输入 Y : 确认监控以上容器清单（同步写入 Node / Containers / 告警规则）"
            echo "  -序号 或 -容器名   : 移除不需要监控的项（如: -13,-15 或 -svn,-acocloud-web）"
            echo "  +容器名            : 追加其他需要监控的容器（如: +my-app）"
            echo "  =容器1,容器2       : 直接重置替换为指定的容器列表"
            echo "  e                  : 打开文本编辑器 (${EDITOR:-vi}) 自由编辑容器清单"
            echo "  s                  : 跳过主机 ${ip}（不写入任何监控配置）"
            read -r -p "请对主机 [${ip}] 确认或修改 [Y/-/+ /=/e/s]: " act

            case "${act:-Y}" in
                [Yy])
                    break
                    ;;
                [Ss])
                    SKIP_HOST=1
                    echo "已跳过主机 ${ip}。"
                    break
                    ;;
                [Ee])
                    local TMP_EDIT
                    TMP_EDIT="$(mktemp)"
                    printf "%s\n" "${CUR_LIST[@]}" > "$TMP_EDIT"
                    "${EDITOR:-vi}" "$TMP_EDIT"
                    mapfile -t CUR_LIST < <(grep -v '^[[:space:]]*#' "$TMP_EDIT" | awk 'NF{print $1}' | awk '!seen[$0]++')
                    rm -f "$TMP_EDIT"
                    ;;
                =*)
                    local custom_raw="${act#=}"
                    mapfile -t CUR_LIST < <(printf '%s' "$custom_raw" | tr '，,' '\n\n' | tr ' ' '\n' | awk 'NF{print $1}' | awk '!seen[$0]++')
                    ;;
                *)
                    local NEW_LIST=("${CUR_LIST[@]}")
                    local TOKENS
                    TOKENS="$(printf '%s' "$act" | tr '，,' '  ')"
                    declare -A TO_REMOVE=()
                    local TO_ADD=()
                    for tk in $TOKENS; do
                        if [[ "$tk" == -* ]]; then
                            local val="${tk#-}"
                            if [[ "$val" =~ ^[0-9]+$ ]] && [ "$val" -ge 1 ] && [ "$val" -le "${#CUR_LIST[@]}" ]; then
                                TO_REMOVE["${CUR_LIST[$((val - 1))]}"]=1
                            elif [ -n "$val" ]; then
                                TO_REMOVE["$val"]=1
                            fi
                        elif [[ "$tk" == +* ]]; then
                            local val="${tk#+}"
                            if [ -n "$val" ]; then
                                TO_ADD+=("$val")
                            fi
                        else
                            echo "提示：未识别的指令 '$tk'（移除请加前缀 -，新增请加前缀 +，确认请输入 Y）"
                        fi
                    done
                    local FILTERED=()
                    for item in "${NEW_LIST[@]:-}"; do
                        if [ -z "$item" ]; then
                            continue
                        fi
                        if [ -z "${TO_REMOVE[$item]:-}" ]; then
                            FILTERED+=("$item")
                        fi
                    done
                    for add_item in "${TO_ADD[@]:-}"; do
                        if [ -z "$add_item" ]; then
                            continue
                        fi
                        local exists=0
                        for f in "${FILTERED[@]:-}"; do
                            if [ "$f" = "$add_item" ]; then
                                exists=1
                                break
                            fi
                        done
                        if [ "$exists" -eq 0 ]; then
                            FILTERED+=("$add_item")
                        fi
                    done
                    CUR_LIST=("${FILTERED[@]:-}")
                    unset TO_REMOVE
                    ;;
            esac
        done

        if [ "$SKIP_HOST" -eq 0 ]; then
            CONFIRMED_HOSTS+=("$ip")
            HOST_MINIO_OK["$ip"]="$P9000"
            HOST_CONTAINERS["$ip"]="${CUR_LIST[*]:-}"
        fi
    done

    if [ "${#CONFIRMED_HOSTS[@]}" -eq 0 ]; then
        echo ""
        echo "没有已确认的主机需要写入配置。"
        return 0
    fi

    echo ""
    echo "============================================================"
    echo "正在生成配置并通过 promtool 严格校验语法..."
    echo "============================================================"

    cp "$PROM_FILE" "${PROM_FILE}.bak-manage"
    cp "$RULES_FILE" "${RULES_FILE}.bak-manage"

    local PAYLOAD_FILE
    PAYLOAD_FILE="$(mktemp)"
    {
        echo "["
        for idx in "${!CONFIRMED_HOSTS[@]}"; do
            local hip="${CONFIRMED_HOSTS[$idx]}"
            local m_ok="${HOST_MINIO_OK[$hip]}"
            local c_str="${HOST_CONTAINERS[$hip]}"
            local comma=","
            [ "$idx" -eq "$(( ${#CONFIRMED_HOSTS[@]} - 1 ))" ] && comma=""
            python3 - "$hip" "$m_ok" "$c_str" "$comma" <<'PY'
import json, sys
hip, m_ok, c_str, comma = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
cs = [x for x in c_str.split() if x]
print(json.dumps({"ip": hip, "minio": m_ok == "可用", "containers": cs}) + comma)
PY
        done
        echo "]"
    } > "$PAYLOAD_FILE"

    python3 - "$PROM_FILE" "$RULES_FILE" "$PAYLOAD_FILE" <<'PY'
import json
import re
import sys
from pathlib import Path

prom_p = Path(sys.argv[1])
rules_p = Path(sys.argv[2])
items = json.loads(Path(sys.argv[3]).read_text(encoding="utf-8"))

prom = prom_p.read_text(encoding="utf-8")
rules = rules_p.read_text(encoding="utf-8")

def add_job_target(yaml_text, job_regex, target):
    if re.search(rf"^\s*-\s*['\"]?{re.escape(target)}['\"]?\s*$", yaml_text, re.M):
        return yaml_text
    m = re.search(job_regex, yaml_text, re.M)
    if not m:
        return yaml_text
    pos = m.end()
    t_match = re.search(r"^(\s*-\s*targets:\s*\n)(\s*-\s*[^\n]+)", yaml_text[pos:], re.M)
    if not t_match:
        return yaml_text
    indent_line = re.match(r"^(\s*-\s*)", t_match.group(2)).group(1)
    insert_at = pos + t_match.end()
    return yaml_text[:insert_at] + f"\n{indent_line}{target}" + yaml_text[insert_at:]

for item in items:
    ip = item["ip"]
    prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?Node['\"]?\s*$", f"{ip}:9100")
    prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?Containers['\"]?\s*$", f"{ip}:8080")
    if item["minio"]:
        prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?minio-job['\"]?\s*$", f"{ip}:9000")

    marker_re = re.compile(
        rf"\n?[ \t]*# >>> AUTO-MANAGED HOST {re.escape(ip)} START[\s\S]*?# <<< AUTO-MANAGED HOST {re.escape(ip)} END\n?",
        re.M,
    )
    rules = marker_re.sub("\n", rules)

    static_re = re.compile(
        rf"^[ \t]*-[ \t]*record:[ \t]*expected_container_info[ \t]*\n[ \t]*expr:[ \t]*vector\(1\)[ \t]*\n[ \t]*labels:[ \t]*\{{[ \t]*instance:[ \t]*\"{re.escape(ip)}\"[^\}}]*\}}[ \t]*\n?",
        re.M,
    )
    rules = static_re.sub("", rules)

    biz_containers = [c for c in item["containers"] if c not in ("node-exporter", "cadvisor")]
    if biz_containers:
        block_lines = [f"      # >>> AUTO-MANAGED HOST {ip} START"]
        for c in biz_containers:
            block_lines.append("      - record: expected_container_info")
            block_lines.append("        expr: vector(1)")
            block_lines.append(f'        labels: {{ instance: "{ip}", container: "{c}" }}')
        block_lines.append(f"      # <<< AUTO-MANAGED HOST {ip} END")
        block_str = "\n".join(block_lines) + "\n\n"

        anchor = "      - alert: ContainerDown"
        if anchor in rules:
            rules = rules.replace(anchor, block_str + anchor, 1)

prom_p.write_text(prom, encoding="utf-8")
rules_p.write_text(rules, encoding="utf-8")
PY
    rm -f "$PAYLOAD_FILE"

    validate_and_reload

    echo ""
    echo "本次已完成接入/更新确认的主机汇总："
    for hip in "${CONFIRMED_HOSTS[@]}"; do
        echo "  - ${hip} : Node(:9100) + Containers(:8080) | 守护容器 [${HOST_CONTAINERS[$hip]:-仅基础指标}]"
    done
}

show_help() {
    cat <<'EOF'
用法：
  bash add-monitor-targets.sh [子命令/选项]

子命令：
  (无参数)         进入交互式菜单（增加/更新、去除、查看被监控节点）
  add              直接进入“增加 / 更新被监控节点”流程（支持逗号分隔多台 IP、
                   SSH 免密自动扫描 docker ps -a / inspect / docker-compose.yml，
                   同步写入 Node(:9100)、Containers(:8080)、minio-job(:9000) 及容器常驻规则）
  remove | rm | del
                   直接进入“去除 / 下线被监控节点”流程（支持按序号或 IP 批量移除，
                   同步清理 Node / Containers / MinIO 抓取目标及对应告警规则，可选清理 TSDB）
  list             查看当前已接入监控的节点列表及各项监控开关/守护容器数量
  -h | --help | help
                   显示本帮助信息

示例：
  bash add-monitor-targets.sh          # 打开交互式主菜单
  bash add-monitor-targets.sh add      # 批量扫描并接入新节点
  bash add-monitor-targets.sh remove   # 下线节点并同步移除 Node/容器监控
  bash add-monitor-targets.sh list     # 查看当前节点汇总表
EOF
}

# 支持命令行快捷参数：list / add / remove / -h
case "${1:-}" in
    -h|--help|help)
        show_help
        exit 0
        ;;
    list)
        show_nodes
        exit 0
        ;;
    add)
        do_add_nodes
        exit 0
        ;;
    remove|rm|del)
        do_remove_nodes
        exit 0
        ;;
    "")
        ;;
    *)
        echo "未知参数: $1" >&2
        echo ""
        show_help
        exit 2
        ;;
esac

echo "============================================================"
echo "  被监控节点统一管理脚本（同步维护 Node / Containers / 告警规则）"
echo "============================================================"
echo "  [1] 增加 / 更新被监控节点（自动 SSH 扫描容器与 docker-compose.yml）"
echo "  [2] 去除 / 下线被监控节点（同步移除 Node / Containers / MinIO 与规则）"
echo "  [3] 查看当前已接入的所有节点"
echo "  [q] 退出"
read -r -p "请选择操作 [1/2/3/q，默认 1]: " MENU_CHOICE

case "${MENU_CHOICE:-1}" in
    1) do_add_nodes ;;
    2) do_remove_nodes ;;
    3) show_nodes ;;
    [Qq]) echo "已退出。"; exit 0 ;;
    *) echo "无效选项: ${MENU_CHOICE}"; exit 1 ;;
esac
