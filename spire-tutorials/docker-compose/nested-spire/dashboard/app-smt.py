#!/usr/bin/env python3
"""
LEO Nested SPIRE 星地模擬介面：SMT 撤銷樹版

後端程式，和網頁 index-smt.html 放在 nested-spire/dashboard/。執行：
    python3 dashboard/app-smt.py
再用瀏覽器打開 http://127.0.0.1:8080
（想從 VM 外面連進來時：DASH_HOST=0.0.0.0 python3 dashboard/app-smt.py，
 並在 VirtualBox 設好連接埠轉送。這個介面可以執行撤銷，請勿對外開放。）

資料來源（每 2 秒更新一次）：
  - 撤銷樹：Leader 上 smt-manager 的管理介面（docker exec smt-manager admin state）
  - 每顆衛星的狀態：satnode 寫的 telemetry/agentN.json、agentN-agent.json
    （憑證序號、效期、套用到第幾版 root、撤銷門檻、PoI 是否有效）
  - SPIRE：nestedA-server 的 agent list（是否認證、是否被封鎖）
  - 容器狀態：docker compose ps

畫面上的操作全部交給撤銷程式執行：
  撤銷身分／撤銷此憑證／解除撤銷／封鎖衛星／解除封鎖
    -> smt-manager admin（只存在 Leader 容器內的管理介面，和 satctl 相同）
  身分驗證（mTLS + PoI）
    -> satnode -role check（讓衛星立刻用自己的憑證、PoI 連同伴一次）
  星地鏈路切斷／恢復
    -> 把 root-server 從 ground_link 網路拔除／接回

只用 Python 標準函式庫。網頁 index-smt.html 每次重新整理都會重新讀取。
leader 衛星的軌道使用 dashboard/fs8a.tle（三行 TLE），不存在時用內建預設值。

時間版本（環境變數）：
  TIME_SCALE=1   正常版（預設）：畫面、軌道、星地鏈路都照真實時間
  TIME_SCALE=30  縮放版：畫面與軌道 30 倍速；後端憑證效期需另外除以 30
  SIM_EPOCH      縮放版的起點時間（epoch 秒），預設為後端啟動時間
  AUTO_LINK=1    啟動時就開啟「星地鏈路自動照過境切換」（預設關閉，可在網頁上切換）

星地鏈路自動切換：
  過境時間表由網頁用 TLE 算好後送到後端（/api/passes），後端背景執行緒照表切換網路。
  時間表涵蓋未來 24 小時（縮放版為真實 6 小時），網頁開著時每 10 分鐘更新一次；
  網頁關掉後，後端仍會照已收到的時間表繼續切換，直到時間表用完。
"""
import json
import os
import re
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# ===== 設定 =====
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)                       # nested-spire 資料夾
PROJECT = os.environ.get("COMPOSE_PROJECT_NAME", os.path.basename(ROOT))
COMPOSE = ["docker", "compose", "-f", os.path.join(ROOT, "docker-compose.yaml")]
TELE = os.path.join(ROOT, "telemetry")
SATS = [f"agent{i}" for i in range(1, 8)]
TRUST_DOMAIN = "example.org"
POLL_SECONDS = 2
STALE_STATUS = 15        # satnode 每 5 秒寫一次狀態，超過這麼久沒寫就視為沒在運行
LEADER_SILENCE = 30      # satnode 超過這麼久沒收到 Leader 的訊息就拒絕所有同伴（fail-closed）
HOST = os.environ.get("DASH_HOST", "127.0.0.1")   # 預設只在本機開放，因為可以執行撤銷
PORT = int(os.environ.get("DASH_PORT", "8080"))
TIME_SCALE = float(os.environ.get("TIME_SCALE", "1") or 1)
if TIME_SCALE <= 0:
    TIME_SCALE = 1.0
SIM_EPOCH = float(os.environ.get("SIM_EPOCH") or time.time())
TLE_FILE = os.path.join(HERE, "fs8a.tle")
INDEX_FILE = os.path.join(HERE, "index-smt.html")
DEFAULT_TLE = (
    "FORMOSAT-8A",
    "1 66666U 25276A   26314.21177990  .00001987  00000-0  16076-3 0  9992",
    "2 66666  97.6527  26.2510 0007883 106.2638 253.9454 15.00872167 51966",
)


CNAMES = {}   # compose 服務名稱 -> 實際容器名稱，由 container_states() 每次輪詢更新


def ctr(service):
    """compose 服務名稱 -> 容器名稱。
    優先用 docker compose ps 查到的實際名稱（專案名稱和資料夾名稱不同也能對上）；
    還沒查到時才用「資料夾名稱-服務-1」推算。"""
    return CNAMES.get(service) or f"{PROJECT}-{service}-1"


def wid(sat):
    return f"spiffe://{TRUST_DOMAIN}/nestedA/{sat}/workload"


def load_tle():
    try:
        with open(TLE_FILE, encoding="utf-8") as f:
            lines = [l.rstrip() for l in f if l.strip()]
        l1 = next(l for l in lines if l.startswith("1 "))
        l2 = next(l for l in lines if l.startswith("2 "))
        name = next((l for l in lines if not l.startswith(("1 ", "2 "))), "FORMOSAT-8A")
        return name.lstrip("0 ").strip() or "FORMOSAT-8A", l1, l2
    except (OSError, StopIteration):
        return DEFAULT_TLE


# ===== 小工具 =====
def run(args, timeout=20):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, "", "timeout"
    except FileNotFoundError as ex:
        return -1, "", str(ex)


def oneline(*texts):
    return " ".join(" ".join(t.split()) for t in texts if t and t.strip()) or "沒有輸出"


def admin(*args, timeout=60):
    """撤銷程式的管理介面：只存在 Leader 的 smt-manager 容器內。"""
    rc, out, err = run(["docker", "exec", ctr("smt-manager"), "/opt/sat/bin/smt-manager", "admin", *args], timeout)
    data = None
    if out.strip():
        try:
            data = json.loads(out)
        except json.JSONDecodeError:
            pass
    return rc, data, oneline(out if data is None else "", err)


def spire(*args):
    return run(["docker", "exec", ctr("nestedA-server"), "/opt/spire/bin/spire-server", *args])


def ts(s):
    """Go 的 RFC3339 時間（奈秒）-> epoch 秒。"""
    if not s or s.startswith("0001-"):
        return None
    try:
        return datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", s.replace("Z", "+00:00"))).timestamp()
    except ValueError:
        return None


def tele(name):
    """satnode 的狀態檔；回傳 (內容, 距今幾秒)。
    每個 satnode 把 /telemetry 掛到自己的子資料夾（./telemetry/agentN），
    所以檔案在 telemetry/agentN/agentN.json、telemetry/agentN/agentN-agent.json；
    子資料夾裡找不到時，才找舊的位置 telemetry/agentN.json。"""
    sat = name[:-len("-agent")] if name.endswith("-agent") else name
    path = os.path.join(TELE, sat, name + ".json")
    if not os.path.exists(path):
        path = os.path.join(TELE, name + ".json")
    try:
        with open(path) as f:
            t = json.load(f)
    except (OSError, json.JSONDecodeError):
        return None, None
    w = ts(t.get("written"))
    if w is None:
        try:
            w = os.path.getmtime(path)
        except OSError:
            w = None
    return t, (time.time() - w if w else None)


def container_states():
    rc, out, _ = run(COMPOSE + ["ps", "-a", "--format", "json"])
    states = {}
    if rc != 0:
        return states
    out = out.strip()
    try:
        items = json.loads(out) if out.startswith("[") else [json.loads(l) for l in out.splitlines() if l.strip()]
    except json.JSONDecodeError:
        return states
    for it in items:
        states[it.get("Service")] = it.get("State", "")
        if it.get("Service") and it.get("Name"):
            CNAMES[it["Service"]] = it["Name"]
    return states


def spire_agents():
    """nestedA-server 上的 agent：衛星名稱 -> {id, banned, serial}。"""
    rc, out, _ = spire("agent", "list", "-output", "json")
    res = {}
    if rc != 0:
        return res, False
    try:
        agents = json.loads(out or "{}").get("agents") or []
    except json.JSONDecodeError:
        return res, False
    for a in agents:
        sat = next((s["value"].split(":")[-1] for s in a.get("selectors") or []
                    if s.get("value", "").startswith("subject:cn:")), None)
        if sat:
            res[sat] = {"id": f"spiffe://{a['id']['trust_domain']}{a['id']['path']}", "banned": bool(a.get("banned")),
                        "serial": "%032X" % int(a.get("x509svid_serial_number") or 0)}
    return res, True


# ===== 星地鏈路：把 root-server 從 ground_link 網路拔掉／接回 =====
def ground_net():
    rc, out, _ = run(["docker", "network", "ls", "--format", "{{.Name}}"])
    names = [n for n in out.split() if n.endswith("ground_link") or n.endswith("ground-link")]
    return names[0] if names else None


def ground_link_state():
    net = ground_net()
    if not net:
        return None
    rc, out, _ = run(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", ctr("root-server")])
    if rc != 0:
        return None
    try:
        return net in json.loads(out or "{}")
    except json.JSONDecodeError:
        return None


def set_ground_link(up):
    net = ground_net()
    if not net:
        return False, "找不到 ground_link 網路"
    if up:
        rc, out, err = run(["docker", "network", "connect", "--alias", "root-server", net, ctr("root-server")])
    else:
        rc, out, err = run(["docker", "network", "disconnect", net, ctr("root-server")])
    msg = (out or err).strip()
    if rc != 0 and ("already exists" in msg or "is not connected" in msg):
        return True, msg
    return rc == 0, msg


# ===== 共用狀態 =====
STATE_LOCK = threading.Lock()
EV_LOCK = threading.Lock()
WAKE = threading.Event()
STATE = {"now": time.time(), "nodes": [], "events": [], "error": "啟動中，第一次更新需要幾秒……"}
EVENTS = []
VERIFY_LOG = []
AUTHMATRIX = {"t": None}
PREV = {}            # 上一次的撤銷樹摘要，用來產生事件
BUSY = {}            # 衛星 -> 正在進行的操作（解除封鎖會重啟容器，需要一些時間）
# 星地鏈路自動切換：passes＝[(開始, 結束), ...]，真實時間的 epoch 秒
AUTO_LOCK = threading.Lock()
AUTO = {"on": os.environ.get("AUTO_LINK", "0") == "1", "passes": [], "updated": None, "warned": False}


def auto_summary(now):
    with AUTO_LOCK:
        passes = list(AUTO["passes"])
        on, updated = AUTO["on"], AUTO["updated"]
    cur = next((p for p in passes if p[0] <= now < p[1]), None)
    nxt = next((p for p in passes if p[0] > now), None)
    return {"on": on, "updated": updated, "in_pass": cur is not None,
            "pass_end": cur[1] if cur else None,
            "next_pass": list(nxt) if nxt else None,
            "schedule_until": passes[-1][1] if passes else None}


def link_scheduler():
    """背景執行緒：自動切換開啟時，照過境時間表把 root-server 接上或拔掉。"""
    while True:
        time.sleep(1)
        now = time.time()
        with AUTO_LOCK:
            on, passes = AUTO["on"], list(AUTO["passes"])
        if not on:
            continue
        if not passes or passes[-1][1] < now:
            with AUTO_LOCK:
                if not AUTO["warned"]:
                    AUTO["warned"] = True
                    event("過境時間表已用完，星地鏈路維持目前狀態；打開網頁即可更新時間表", "warn")
            continue
        want = any(a <= now < b for a, b in passes)
        with STATE_LOCK:
            cur = STATE.get("ground_link_up")
        if cur is None or cur == want:
            continue
        ok, msg = set_ground_link(want)
        if ok:
            event("星地鏈路自動接上（衛星進入可見範圍）" if want else "星地鏈路自動切斷（衛星離開可見範圍）",
                  "info" if want else "warn")
            WAKE.set()
            time.sleep(3)   # 等下一次輪詢更新 STATE，避免重複切換
        else:
            event(f"星地鏈路自動切換失敗：{msg}", "error")
            time.sleep(10)


def event(msg, level="info"):
    with EV_LOCK:
        EVENTS.insert(0, {"t": time.time(), "msg": msg, "level": level})
        del EVENTS[150:]


def who(spiffe_id, agent_names):
    m = re.search(r"/nestedA/(agent\d+)/workload$", spiffe_id or "")
    if m:
        return f"{m.group(1)} workload"
    if spiffe_id in agent_names:
        return f"{agent_names[spiffe_id]} 的 agent"
    return spiffe_id or "?"


def workload_status(container_ok, banned, identity_revoked, tree, stale, silent):
    # 撤銷／封鎖優先：被封鎖的衛星容器會停止，但畫面要顯示「已封鎖」而不是「離線」
    if banned:
        return "banned"
    if identity_revoked:
        return "revoked_id"
    if tree == "revoked":
        return "revoked_cert"
    if not container_ok:
        return "offline"
    if stale:
        return "stale"
    if tree == "live":
        return "isolated" if silent is not None and silent > LEADER_SILENCE else "valid"
    if tree == "unregistered":
        return "unregistered"
    return "pending"


def poll():
    now = time.time()
    states = container_states()
    agents, spire_ok = spire_agents()
    rc, st, err = admin("state", timeout=15)
    link_up = ground_link_state()
    error = None
    if rc != 0 or not st:
        error = "讀不到撤銷樹（smt-manager）：" + err
        st = {"root": {}, "leaves": [], "revoked_leaves": [], "revoked_ids": []}
    if not spire_ok:
        error = (error + "\n" if error else "") + "讀不到 nestedA-server 的 agent 清單"

    live = {l["serial"]: l for l in st.get("leaves") or []}
    revoked = {l["serial"]: l for l in st.get("revoked_leaves") or []}
    revoked_ids = set(st.get("revoked_ids") or [])
    sp = st.get("spire") or {}
    unreg = {u["serial"]: u for u in sp.get("unregistered") or []}
    live_by_id = {}
    for l in live.values():
        live_by_id.setdefault(l["spiffe_id"], []).append(l)
    agent_names = {a["id"]: s for s, a in agents.items()}

    def tree_of(serial):
        if serial in live:
            return "live", None
        if serial in revoked:
            return "revoked", revoked[serial].get("revoked_why") or "已撤銷"
        if serial in unreg:
            return "unregistered", None
        return "missing", None

    nodes, workloads = [], []
    for s in SATS:
        num = s[5:]
        agent_c = states.get(f"nestedA-{s}", "未建立")
        node_c = states.get(f"satnode{num}", "未建立")
        a = agents.get(s, {})
        tw, age_w = tele(s)
        ta, age_a = tele(s + "-agent")
        tw, ta = tw or {}, ta or {}
        container_ok = agent_c == "running" and node_c == "running"

        # workload SVID
        serial = tw.get("serial") or ""
        tree, why = tree_of(serial) if serial else ("missing", None)
        if tree != "live" and wid(s) in live_by_id:  # satnode 還沒回報新憑證，但樹上已經有
            cur = max(live_by_id[wid(s)], key=lambda l: l.get("registered", ""))
            serial, tree, why = cur["serial"], "live", None
        ll = ts(tw.get("last_leader"))
        silent = now - ll if ll else None
        stale = age_w is None or age_w > STALE_STATUS
        w = {
            "id": s, "service": s, "path": f"/nestedA/{s}/workload", "spiffe_id": wid(s),
            "serial": serial, "leaf": (live.get(serial) or revoked.get(serial) or {}).get("leaf") or tw.get("leaf"),
            "expiry": ts(tw.get("not_after")), "tree": tree, "why": why,
            "identity_revoked": wid(s) in revoked_ids,
            "root_seq": (tw.get("root") or {}).get("seq"), "floor": tw.get("revoke_floor"),
            "poi_valid": tw.get("poi_valid"), "data_age": age_w, "leader_silence": silent,
            "note": tw.get("note") or tw.get("last_error") or "",
            "status": workload_status(container_ok, a.get("banned"), wid(s) in revoked_ids, tree, stale, silent),
        }
        workloads.append({"id": s, "service": s, "path": w["path"], "revoked": w["status"] in ("revoked_id", "revoked_cert", "banned")})

        # Agent-SVID
        # 先用 satnode 實際登記的序號；SPIRE 記錄的可能是更新的（agent 重新認證後）
        aserial = ta.get("serial") or a.get("serial") or ""
        atree, awhy = tree_of(aserial) if aserial else ("missing", None)
        if atree == "missing" and a.get("serial") and a["serial"] != aserial:
            aserial = a["serial"]
            atree, awhy = tree_of(aserial)
        agent_svid = {"spiffe_id": a.get("id") or ta.get("spiffe_id"), "serial": aserial,
                      "expiry": ts(ta.get("not_after")), "tree": atree, "why": awhy,
                      "identity_revoked": (a.get("id") or ta.get("spiffe_id")) in revoked_ids}

        nodes.append({
            "service": s, "label": s, "container": agent_c, "satnode": node_c,
            "attested": bool(a), "banned": bool(a.get("banned")), "agent_id": a.get("id") or ta.get("spiffe_id"),
            "busy": BUSY.get(s), "agent_svid": agent_svid, "workloads": [w],
            "mtls": {p: {"ok": r.get("ok"), "reason": r.get("reason"), "at": ts(r.get("at"))}
                     for p, r in (tw.get("mtls_outbound") or {}).items()},
        })

    root = st.get("root") or {}
    tree_info = {
        "epoch": root.get("epoch"), "seq": root.get("seq"), "root": root.get("root"),
        "last_revoke": root.get("last_revoke", 0),
        "leaves": len(live), "agent_leaves": sum(1 for l in live.values() if l.get("kind") == "agent"),
        "revoked_ids": sorted(revoked_ids),
        "revoked_leaves": sorted(({"who": who(l["spiffe_id"], agent_names), "serial": l["serial"],
                                   "why": l.get("revoked_why") or "已撤銷", "expiry": ts(l.get("not_after"))}
                                  for l in revoked.values()), key=lambda x: -(x["expiry"] or 0)),
        "spire": {"last_sync": ts(sp.get("last_sync")), "agents": sp.get("agents"), "entries": sp.get("entries"),
                  "banned": [who(b, agent_names) for b in sp.get("banned") or []],
                  "suspended": [who(x, agent_names) for x in sp.get("suspended") or []],
                  "unregistered": [f"{who(u['spiffe_id'], agent_names)} {u['serial'][:8]}.." for u in unreg.values()],
                  "last_event": sp.get("last_event"), "last_error": sp.get("last_error")},
        "state_file": st.get("state_file"), "state_error": st.get("state_error"),
    }
    make_events(tree_info, live, revoked, revoked_ids, unreg, agents, agent_names, states, link_up)

    with EV_LOCK:
        events = list(EVENTS[:80])
    return {
        "now": now, "error": error,
        "ground": {"root-server": states.get("root-server", "未建立")},
        "head": {"root-agent": states.get("root-agent", "未建立"), "nestedA-server": states.get("nestedA-server", "未建立"),
                 "smt-manager": states.get("smt-manager", "未建立"), "nested_healthy": spire_ok},
        "ground_link_up": link_up, "tree": tree_info, "auto_link": auto_summary(now),
        "workloads": workloads, "verify_log": VERIFY_LOG[:8], "authmatrix": AUTHMATRIX,
        "nodes": nodes, "events": events,
    }


def make_events(tree, live, revoked, revoked_ids, unreg, agents, agent_names, states, link_up):
    """和上一次比較，把撤銷樹與系統的變化寫進事件紀錄。"""
    cur = {"epoch": tree["epoch"], "live": set(live), "revoked": set(revoked), "ids": set(revoked_ids),
           "unreg": set(unreg), "banned": {s for s, a in agents.items() if a["banned"]},
           "states": dict(states), "link": link_up, "spire_event": tree["spire"]["last_event"]}
    if not PREV:
        PREV.update(cur)
        if tree["seq"] is not None:
            event(f"已連上撤銷樹：第 #{tree['seq']} 版 root，{tree['leaves']} 個葉節點")
        return
    if cur["epoch"] and PREV["epoch"] and cur["epoch"] != PREV["epoch"]:
        event("smt-manager 已重新啟動（新的 epoch），衛星會重新登記", "warn")
    for s in sorted(cur["revoked"] - PREV["revoked"]):
        l = revoked[s]
        event(f"撤銷樹：{who(l['spiffe_id'], agent_names)} 的憑證 {s[:8]}.. 已撤銷（{l.get('revoked_why') or '已撤銷'}）",
              "error")
    for i in sorted(cur["ids"] - PREV["ids"]):
        event(f"Leader 撤銷身分：{who(i, agent_names)}", "error")
    for i in sorted(PREV["ids"] - cur["ids"]):
        event(f"Leader 解除身分撤銷：{who(i, agent_names)}")
    new_live = cur["live"] - PREV["live"]
    for s in sorted(new_live):
        event(f"撤銷樹：{who(live[s]['spiffe_id'], agent_names)} 登記新憑證 {s[:8]}..（第 #{tree['seq']} 版附近）")
    for s in sorted(cur["unreg"] - PREV["unreg"]):
        event(f"SPIRE 已簽發但未進入撤銷樹：{who(unreg[s]['spiffe_id'], agent_names)} {s[:8]}..（satnode 沒在運行？）", "warn")
    for s in sorted(cur["banned"] - PREV["banned"]):
        event(f"SPIRE：{s} 的 agent 已被封鎖", "error")
    for s in sorted(PREV["banned"] - cur["banned"]):
        event(f"SPIRE：{s} 的 agent 已解除封鎖")
    for svc, stt in cur["states"].items():
        old = PREV["states"].get(svc)
        if old and old != stt:
            event(f"容器 {svc}：{old} → {stt}", "warn" if stt != "running" else "info")
    if PREV["link"] is not None and link_up is not None and link_up != PREV["link"]:
        event("星地鏈路已恢復連線" if link_up else "星地鏈路已切斷（root-server 與太空斷線）", "info" if link_up else "warn")
    if cur["spire_event"] and cur["spire_event"] != PREV["spire_event"] and "AttestAgent" not in cur["spire_event"]:
        event(f"SPIRE 端變動：{cur['spire_event']}")
    PREV.update(cur)


def refresh():
    """立刻更新一次狀態（操作完成後呼叫，讓回應帶著最新狀態）。"""
    try:
        s = poll()
        with STATE_LOCK:
            STATE.clear()
            STATE.update(s)
    except Exception as ex:
        event(f"更新失敗：{ex}", "error")
    with STATE_LOCK:
        return dict(STATE)


POLL_LOCK = threading.Lock()


def loop():
    while True:
        with POLL_LOCK:
            refresh()
        WAKE.wait(POLL_SECONDS)
        WAKE.clear()


# ===== 操作：全部交給撤銷程式 =====
def node_state(sat):
    with STATE_LOCK:
        return next((n for n in STATE.get("nodes", []) if n["service"] == sat), None)


def act_revoke(sat):
    rc, data, msg = admin("revoke", "-spiffe-id", wid(sat))
    if rc != 0:
        return False, msg
    event(f"操作：撤銷 {sat} 的 workload 身分（Leader 更新 #{data['seq']}，SPIRE 停止簽發）", "error")
    return True, f"已撤銷 {sat} 的身分，撤銷樹第 #{data['seq']} 版"


def act_revoke_cert(sat):
    n = node_state(sat)
    w = n and n["workloads"][0]
    if not w or not w.get("leaf") or w.get("tree") != "live":
        return False, f"{sat} 目前沒有在撤銷樹上的憑證"
    rc, data, msg = admin("revoke", "-leaf", w["leaf"])
    if rc != 0:
        return False, msg
    event(f"操作：撤銷 {sat} 目前的憑證 {w['serial'][:8]}..（Leader 更新 #{data['seq']}；身分仍有效）", "error")
    return True, f"已撤銷 {sat} 的憑證 {w['serial'][:8]}..，下次換發的新憑證會被接受"


def act_unrevoke(sat):
    rc, _, msg = admin("unrevoke", "-spiffe-id", wid(sat))
    if rc != 0:
        return False, msg
    event(f"操作：解除 {sat} 的身分撤銷（SPIRE 重建註冊項目，幾秒內換發新憑證）")
    return True, f"已解除 {sat} 的身分撤銷"


def act_ban(sat):
    n = node_state(sat)
    if not n or not n.get("agent_id"):
        return False, f"找不到 {sat} 的 agent 身分"
    rc, data, msg = admin("revoke", "-spiffe-id", n["agent_id"])
    if rc != 0:
        return False, msg
    event(f"操作：封鎖衛星 {sat}（Leader 撤銷 agent 身分並在 SPIRE 封鎖，更新 #{data['seq']}）", "error")
    return True, f"已封鎖 {sat}：agent 與它的 workload 憑證都已從撤銷樹撤銷"


def act_unban(sat):
    n = node_state(sat)
    if not n or not n.get("agent_id"):
        return False, f"找不到 {sat} 的 agent 身分"
    if BUSY.get(sat):
        return False, f"{sat} 正在{BUSY[sat]}"
    rc, _, msg = admin("unrevoke", "-spiffe-id", n["agent_id"])
    if rc != 0:
        return False, msg

    def restart():
        # 被封鎖的 agent 程序已結束；解除後重啟 agent，再重啟同一顆衛星的 satnode。
        # 還沒結束就解除的 agent 第一次重啟會被拒絕，所以重試到它穩定運行。
        BUSY[sat] = "重新啟動"
        try:
            agent = ctr(f"nestedA-{sat}")
            for _ in range(4):
                run(["docker", "restart", agent], 60)
                time.sleep(8)
                rc, out, _ = run(["docker", "inspect", "-f", "{{.State.Running}}", agent])
                if out.strip() == "true":
                    break
            run(["docker", "restart", ctr(f"satnode{sat[5:]}")], 60)
            event(f"{sat} 已重新啟動，agent 重新認證後會再次登記")
        finally:
            BUSY.pop(sat, None)
            WAKE.set()

    threading.Thread(target=restart, daemon=True).start()
    event(f"操作：解除封鎖 {sat}（SPIRE 解除封鎖，正在重啟衛星容器）")
    return True, f"已解除封鎖 {sat}，正在重啟衛星（約 10–20 秒）"


ACTIONS = {"revoke": act_revoke, "revoke-cert": act_revoke_cert, "unrevoke": act_unrevoke,
           "ban": act_ban, "unban": act_unban}


def check(src, dst):
    """讓 src 衛星立刻用自己的憑證和 PoI 連 dst 一次（真正的 mTLS + PoI 交換）。"""
    res = {"src": src, "dst": dst, "ok": False, "seen": None}
    rc, out, err = run(["docker", "exec", "-u", "1001", ctr(f"satnode{src[5:]}"), "/opt/sat/bin/satnode",
                        "-role", "check", "-name", src, "-peer", dst], 40)
    try:
        r = json.loads(out)
    except json.JSONDecodeError:
        res["msg"] = oneline(err, out)
        return res
    if r.get("error"):
        res["msg"] = r["error"]
        return res
    mine, theirs = r.get("mine") or {}, r.get("theirs") or {}
    res.update({"ok": bool(r.get("ok")), "seen": r.get("peer_id"), "ms": r.get("ms"),
                "mine": mine, "theirs": theirs, "my_seq": r.get("my_root_seq"), "floor": r.get("my_revoke_floor"),
                "peer_serial": r.get("peer_serial"), "my_serial": r.get("my_serial")})
    if res["ok"]:
        res["msg"] = f"雙方都接受：{mine.get('reason', '')}"
    elif not mine.get("accept"):
        res["msg"] = f"{src} 拒絕 {dst}：{mine.get('reason', '')}"
    else:
        res["msg"] = f"{dst} 拒絕 {src}：{theirs.get('reason', '')}"
    return res


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype):
        b = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8")

    def do_GET(self):
        if self.path == "/":
            try:
                with open(INDEX_FILE, encoding="utf-8") as f:
                    self._send(200, f.read(), "text/html; charset=utf-8")
            except OSError:
                self._send(500, f"找不到網頁檔：{INDEX_FILE}", "text/plain; charset=utf-8")
        elif self.path == "/api/tle":
            name, l1, l2 = load_tle()
            self._json(200, {"name": name, "line1": l1, "line2": l2})
        elif self.path == "/api/config":
            self._json(200, {"time_scale": TIME_SCALE, "sim_epoch": SIM_EPOCH, "server_now": time.time()})
        elif self.path == "/api/state":
            with STATE_LOCK:
                body = json.dumps(STATE, ensure_ascii=False)
            self._send(200, body, "application/json; charset=utf-8")
        else:
            self._send(404, "not found", "text/plain")

    def do_POST(self):
        global AUTHMATRIX
        try:
            n = int(self.headers.get("Content-Length", 0))
            data = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            return self._json(400, {"ok": False, "message": "格式錯誤"})

        if self.path == "/api/action":
            act, sat = str(data.get("action", "")), str(data.get("sat", ""))
            if act not in ACTIONS or sat not in SATS:
                return self._json(400, {"ok": False, "message": "不支援的操作或衛星名稱"})
            ok, msg = ACTIONS[act](sat)
            if not ok:
                event(f"操作失敗（{act} {sat}）：{msg}", "error")
            time.sleep(0.3)  # 讓撤銷更新送到各衛星、satnode 寫下新狀態
            with POLL_LOCK:
                state = refresh()
            return self._json(200, {"ok": ok, "message": msg, "state": state})

        if self.path == "/api/autolink":
            on = bool(data.get("on"))
            with AUTO_LOCK:
                AUTO["on"] = on
                AUTO["warned"] = False
            event("開啟星地鏈路自動切換（照過境時間表）" if on else "關閉星地鏈路自動切換（改為手動）")
            WAKE.set()
            return self._json(200, {"ok": True, "on": on})

        if self.path == "/api/passes":
            # 網頁用 TLE 算好的過境時間表：[[開始, 結束], ...]，真實時間的 epoch 秒
            try:
                passes = sorted((float(a), float(b)) for a, b in data.get("passes") or [] if float(b) > float(a))
            except (TypeError, ValueError):
                return self._json(400, {"ok": False, "message": "時間表格式錯誤"})
            now = time.time()
            passes = [p for p in passes if p[1] > now][:500]
            with AUTO_LOCK:
                AUTO["passes"] = passes
                AUTO["updated"] = now
                AUTO["warned"] = False
            return self._json(200, {"ok": True, "count": len(passes)})

        if self.path == "/api/groundlink":
            with AUTO_LOCK:
                auto_on = AUTO["on"]
            if auto_on and not data.get("auto"):
                return self._json(409, {"ok": False, "message": "自動切換開啟中，請先關閉再手動切換"})
            up = bool(data.get("up"))
            ok, msg = set_ground_link(up)
            if ok:
                src = "（依軌道自動）" if data.get("auto") else "（手動）"
                event(("恢復星地鏈路" if up else "切斷星地鏈路") + src, "info" if up else "warn")
            WAKE.set()
            return self._json(200, {"ok": ok, "message": msg})

        if self.path == "/api/verify":
            src, dst = str(data.get("src", "")), str(data.get("dst", ""))
            if src not in SATS or dst not in SATS or src == dst:
                return self._json(400, {"ok": False, "message": "請選擇兩顆不同的衛星"})
            r = check(src, dst)
            r.update({"t": time.time(), "ground_up": ground_link_state(),
                      "src_info": {"id": src, "service": src, "path": f"/nestedA/{src}/workload"},
                      "dst_info": {"id": dst, "service": dst, "path": f"/nestedA/{dst}/workload"}})
            VERIFY_LOG.insert(0, r)
            del VERIFY_LOG[20:]
            event(f"身分驗證 {src} → {dst}：" + ("成功" if r["ok"] else "失敗：" + r["msg"]), "info" if r["ok"] else "error")
            WAKE.set()
            return self._json(200, {"ok": True, "result": r})

        if self.path == "/api/authmatrix":
            pairs = [(a, b) for a in SATS for b in SATS if a != b]
            with ThreadPoolExecutor(max_workers=7) as ex:
                results = list(ex.map(lambda pr: check(*pr), pairs))
            cells = {}
            for r in results:
                cells.setdefault(r["src"], {})[r["dst"]] = {"ok": r["ok"], "msg": r["msg"]}
            AUTHMATRIX = {"t": time.time(), "ground_up": ground_link_state(), "ids": list(SATS), "cells": cells}
            n_ok = sum(1 for r in results if r["ok"])
            event(f"全部互相驗證（mTLS + PoI）：{n_ok}/{len(results)} 組成功", "info" if n_ok == len(results) else "error")
            with POLL_LOCK:
                state = refresh()
            return self._json(200, {"ok": True, "message": f"{n_ok}/{len(results)} 組成功", "state": state})

        self._json(404, {"ok": False, "message": "not found"})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    threading.Thread(target=link_scheduler, daemon=True).start()
    ver = "正常版（真實時間）" if TIME_SCALE == 1 else f"縮放版（{TIME_SCALE:g} 倍速）"
    print(f"儀表板（SMT 撤銷樹版・{ver}）已啟動：http://{HOST}:{PORT}  （Ctrl+C 結束）")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
