"""Alertmanager -> 飞书卡片中转（增量补丁版）。

与原版的区别，只在卡片，不改采集、规则和路由：
- 卡片加按钮：快速沉默、修改规则、查询告警、查看大屏（大屏可选）。
- 卡片正文改成飞书原生表格（tag: table，两列：项目 / 内容），
  和原文的表格样式一致；白名单标签只放有的，缺失的不再占一行，不编造。
- 黑盒接口告警（带 api_name 标签的）：表格里单独加三行——接口、请求 URL、
  状态码；状态码从规则的 status_code annotation 读（规则里用 {{ $value }} 写
  进去），ProbeFailed 没有 HTTP 响应，显示“无响应”。
- 所有公开地址只从环境变量读：GRAFANA_URL / ALERTMANAGER_URL /
  GRAFANA_DASHBOARD_URL。地址只留在服务器本地 .env，不需要告诉任何人。
- 大屏地址留空时不生成“查看大屏”按钮，不编造大屏 UID。
- 飞书地址只从 FEISHU_WEBHOOK_URL 读，留空时只记日志，返回 200。
"""
import os
import time
import datetime
import urllib.parse
import requests
from flask import Flask, request, jsonify

app = Flask(__name__)
FEISHU_URL = os.environ.get("FEISHU_WEBHOOK_URL", "").strip()
GRAFANA_URL = os.environ.get("GRAFANA_URL", "").strip().rstrip("/")
ALERTMANAGER_URL = os.environ.get("ALERTMANAGER_URL", "").strip().rstrip("/")
DASHBOARD_URL = os.environ.get("GRAFANA_DASHBOARD_URL", "").strip()
WHITELIST = [
    x.strip() for x in os.environ.get(
        "LABEL_WHITELIST", "hostname,ip,env,pod,namespace,mountpoint"
    ).split(",") if x.strip()
]


def fmt_time(s):
    if not s:
        return "-"
    try:
        dt = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
        return (dt + datetime.timedelta(hours=8)).strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        return s


def _button(text, url):
    return {"tag": "button", "text": {"tag": "plain_text", "content": text},
            "type": "default", "url": url}


@app.route("/webhook", methods=["POST"])
def webhook():
    data = request.get_json(force=True, silent=True) or {}
    status = data.get("status", "firing")
    alerts = data.get("alerts", [])
    if not alerts:
        return jsonify({"status": "ok", "ignored": True})

    first = alerts[0]
    labels = first.get("labels", {})
    annotations = first.get("annotations", {})
    alertname = labels.get("alertname", "未知告警")
    severity = labels.get("severity", "warning")
    is_resolved = status == "resolved"

    if is_resolved:
        template, title = "green", f"恢复：{alertname}（{len(alerts)} 条）"
    elif severity == "critical":
        template, title = "red", f"严重告警：{alertname}（{len(alerts)} 条）"
    elif severity == "warning":
        template, title = "yellow", f"警告：{alertname}（{len(alerts)} 条）"
    else:
        template, title = "blue", f"告警：{alertname}（{len(alerts)} 条）"

    def _cell(v):
        # 表格单元格不支持换行，换行改为空格；空值显示为 -
        s = "" if v is None else str(v).replace("\r", " ").replace("\n", " ").strip()
        return s or "-"

    def _status_code():
        # 状态码只存在于指标值里，Alertmanager 的 webhook 不带 $value，
        # 所以规则里要把 {{ $value }} 写进 status_code 这个 annotation，
        # 卡片才能显示；ProbeFailed 没有 HTTP 响应，显示“无响应”
        sc = annotations.get("status_code")
        if sc and str(sc).strip() not in ("", "0", "-"):
            return str(sc).strip()
        if alertname == "ProbeFailed":
            return "无响应"
        return "-"

    group = data.get("groupLabels") or {}
    group_text = "、".join(f"{k}={v}" for k, v in group.items()) or "-"
    is_api = bool(labels.get("api_name"))
    rows = [
        {"field": "状态", "value": "已恢复" if is_resolved else "触发中"},
        {"field": "级别", "value": severity},
        {"field": "分组", "value": group_text},
    ]
    if is_api:
        # 黑盒接口告警：接口名、请求 URL、状态码单独成行，不用去详情里找；
        # 注意 instance 只有在 job 的 relabel 把它写成目标 URL 时才是 URL，
        # 我们给的 blackbox-api-prometheus-job.yml 就是这样写的
        rows += [
            {"field": "接口", "value": _cell(labels.get("api_name"))},
            {"field": "请求 URL", "value": _cell(labels.get("instance"))},
            {"field": "状态码", "value": _status_code()},
        ]
    else:
        rows.append({"field": "实例", "value": _cell(labels.get("instance"))})
    rows.append({"field": "任务", "value": _cell(labels.get("job"))})
    # 白名单标签只放有的：缺失的不再占一行，你截图里那 6 行 - 就没了；
    # api_name 已经单独成行了，不再重复
    for key in WHITELIST:
        if key == "api_name" and is_api:
            continue
        if labels.get(key):
            rows.append({"field": key, "value": _cell(labels.get(key))})
    rows += [
        {"field": "摘要", "value": _cell(annotations.get("summary"))},
        {"field": "详情", "value": _cell(annotations.get("description"))},
        {"field": "开始", "value": fmt_time(first.get("startsAt"))},
    ]
    if is_resolved:
        rows.append({"field": "结束", "value": fmt_time(first.get("endsAt"))})

    elements = [
        {
            "tag": "table",
            # 列宽：项目列固定 80px（两字标签够用，不再占一半宽度），
            # 内容列自适应，占满剩余宽度。
            # 注意：不设 row_height（用飞书默认的低行高，紧凑单行）。
            # "auto" 会被机器人 webhook 拒绝（2026-11-09 实测 code=11246 /
            # ErrCode: 200905 "table row height is invalid"，且是 HTTP 200 带非 0 code）；
            # "high" 是固定高行，所有行都变高、卡片臃肿，却不是按内容自动适配，
            # 长内容一样可能被截，不如默认紧凑。超长内容点一下单元格可看全文。
            "columns": [
                {"name": "field", "display_name": "项目", "data_type": "text", "width": "80px"},
                {"name": "value", "display_name": "内容", "data_type": "text", "width": "auto"},
            ],
            "rows": rows,
        },
        {"tag": "hr"},
    ]

    actions = []
    if ALERTMANAGER_URL:
        filt = urllib.parse.quote(f'alertname="{alertname}"')
        actions.append(_button("快速沉默", f"{ALERTMANAGER_URL}/#/silences?filter={filt}"))
    if GRAFANA_URL:
        actions.append(_button("修改规则", f"{GRAFANA_URL}/alerting/list"))
    if first.get("generatorURL"):
        actions.append(_button("查询告警", first["generatorURL"]))
    if DASHBOARD_URL:
        actions.append(_button("查看大屏", DASHBOARD_URL))
    if actions:
        elements.append({"tag": "action", "actions": actions})

    body = {
        "msg_type": "interactive",
        "card": {
            "header": {
                "template": template,
                "title": {"tag": "plain_text", "content": title},
            },
            "elements": elements,
        },
    }

    if not FEISHU_URL:
        app.logger.warning("FEISHU_WEBHOOK_URL 为空，跳过发送：%s", title)
        return jsonify({"status": "ok", "sent": False, "reason": "no feishu url"})

    # 发飞书：DNS 解析失败、连接超时这类瞬时网络问题（比如容器里一秒解析
    # 不到 open.feishu.cn），重试 3 次再放弃；3 次都失败才返回 500，
    # 让 Alertmanager 之后再重试。飞书明确拒绝（4xx）则不重试。
    last_exc = None
    for attempt in range(3):
        try:
            resp = requests.post(FEISHU_URL, json=body, timeout=10)
            resp.raise_for_status()
            # 飞书即使返回 HTTP 200，正文里的 code 也可能不是 0（消息并未真正发出），
            # 只看 HTTP 状态会把“200 但没送达”误判成成功，必须检查 code。
            # 比如 09:31 那张 ContainerKilled 的 POST 返回了 200，
            # 但群里找不到卡，很可能就是 code 非 0。
            try:
                data = resp.json()
            except Exception:
                data = {}
            if data.get("code", 0) != 0:
                app.logger.error("飞书未接受消息 [%s]：code=%s msg=%s", alertname, data.get("code"), data.get("msg"))
                return jsonify({"status": "error", "sent": False, "reason": "feishu code=%s" % data.get("code")}), 500
            return jsonify({"status": "ok", "sent": True})
        except (requests.ConnectionError, requests.Timeout) as exc:
            last_exc = exc
            app.logger.warning("发飞书失败 [%s]（第 %d/3 次）：%s", alertname, attempt + 1, exc)
            if attempt < 2:
                time.sleep(2)
        except requests.HTTPError as exc:
            # 飞书返回的正文里有拒绝的具体原因（code/msg），必须记下来，
            # 否则只看到 400 不知道是哪一项卡片内容不合规
            try:
                detail = resp.text[:500]
            except Exception:
                detail = ""
            app.logger.error("飞书拒绝了请求 [%s]：%s | 飞书返回：%s", alertname, exc, detail)
            return jsonify({"status": "error", "sent": False, "reason": str(exc)}), 500
    app.logger.error("发飞书 3 次都失败 [%s]：%s", alertname, last_exc)
    return jsonify({"status": "error", "sent": False, "reason": str(last_exc)}), 500


@app.route("/-/healthy", methods=["GET"])
def healthy():
    return jsonify({"status": "ok"})


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8081"))
    app.run(host="0.0.0.0", port=port, debug=False)
