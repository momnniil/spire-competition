#!/usr/bin/env python3
"""把 results/ 下的 CSV 整理成可直接貼進報告 4.3 的表格與 4.4 的討論素材。

用法：python3 scripts/analyze.py
"""
import csv, os, statistics as st, sys

R = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "results")

def rows(f):
    p = os.path.join(R, f)
    if not os.path.exists(p): return None
    with open(p) as fh: return list(csv.DictReader(fh))

def num(v):
    try: return float(v)
    except: return None

def ms(xs):
    xs = [x for x in xs if x is not None]
    if not xs: return None
    return (st.mean(xs), st.pstdev(xs) if len(xs) < 2 else st.stdev(xs), len(xs))

def line(name, s, unit="ms", note=""):
    if not s: return f"| {name} | – | – | – | 未量測 |"
    m, sd, n = s
    return f"| {name} | {n} | {m:.2f} | {sd:.2f} | {note} |"

out = []
out.append("### 表 4-2　效能量測結果\n")
out.append("| 量測項目 | 樣本數 | 平均值 | 標準差 | 備註 |")
out.append("|---|---|---|---|---|")

# --- 01a：Workload API 取得延遲（扣除 kubectl exec 基準）---
a = rows("01a_fetch_latency.csv")
if a:
    base = [num(r["exec_baseline_ms"]) for r in a]
    tot  = [num(r["fetch_total_ms"]) for r in a]
    rep  = ms([num(r.get("fetch_reported_ms")) for r in a])
    if rep:
        out.append(line("SVID 取得延遲（Workload API，ms）", rep, note="spire-agent 於 Pod 內自行量測，不含 kubectl exec"))
    net = ms([t-b for t, b in zip(tot, base) if t is not None and b is not None])
    if net and (net[0] <= 0 or net[1] > abs(net[0])):
        # 相減後的差值小於量測雜訊：這一格沒有意義，不列數字
        out.append(f"| kubectl exec 相減法（ms） | {net[2]} | – | – | 無效：標準差 {net[1]:.2f} 大於平均 {net[0]:.2f}，"
                   "差值被 exec 開銷的雜訊淹沒" + ("" if rep else "；請重跑 01 取得 fetch_reported_ms") + " |")
    elif net:
        out.append(line("kubectl exec 相減法（ms）", net, note="參考用：含雜訊，以上一列為準" if rep else "已扣除 kubectl exec 基準"))
    out.append(line("　└ kubectl exec 基準（ms）", ms(base), note="量測方法之校正項"))

# --- 01b：冷啟動引導 ---
b = rows("01b_bootstrap_latency.csv")
if b:
    out.append(line("Pod 啟動至 Running（ms）", ms([num(r["pod_running_ms"]) for r in b])))
    out.append(line("Pod 啟動至首次取得 SVID（ms）", ms([num(r["first_svid_ms"]) for r in b]),
                    note="自動引導總時間，Secret Zero 之直接證據"))

# --- 02：mTLS ---
m = rows("02_mtls_overhead.csv")
thr = {}
if m:
    def col(mode, k): return [num(r[k]) for r in m if r["mode"] == mode]
    hs = [a_-c for a_, c in zip(col("mtls_newconn","time_appconnect"), col("mtls_newconn","time_connect")) if a_ and c]
    out.append(line("mTLS 握手延遲（ms）", ms([x*1000 for x in hs])))
    out.append(line("mTLS 單次請求總延遲－新連線（ms）", ms([x*1000 for x in col("mtls_newconn","time_total")])))
    out.append(line("明文 HTTP 單次請求總延遲－新連線（ms）", ms([x*1000 for x in col("plain_newconn","time_total")]),
                    note="未啟用 mTLS 之基準"))
    out.append(line("mTLS 每請求延遲－連線重用（ms）", ms([x*1000 for x in col("mtls_keepalive","time_total")])))
    out.append(line("明文 HTTP 每請求延遲－連線重用（ms）", ms([x*1000 for x in col("plain_keepalive","time_total")])))
    tm = col("mtls_throughput","time_total"); tp = col("plain_throughput","time_total")
    if tm and tp and tm[0] and tp[0]:
        thr = {"mtls": 200/tm[0], "plain": 200/tp[0]}

# --- 03：輪替負荷 ---
s = rows("03_rotation_summary.csv")
detail = []
if s:
    for r in s:
        d = rows(f"03_rotation_ttl_{r['ttl']}.csv")
        cpu = mem = None
        if d:
            cpu = ms([num(x["server_cpu_m"]) for x in d])
            mem = ms([num(x["server_mem_mi"]) for x in d])
        detail.append((r, cpu, mem))
    for r, cpu, mem in detail:
        out.append(line(f"憑證輪替 TTL={r['ttl']}　Server CPU（milli-core）", cpu,
                        note=f"輪替率 {r['rate_per_hour']} 次/時，條目 {r['n_entries']}"))
    for r, cpu, mem in detail:
        out.append(line(f"憑證輪替 TTL={r['ttl']}　Server 記憶體（MiB）", mem))

print("\n".join(out))

# ---------------- 討論素材 ----------------
print("\n\n### 4.4 討論素材（自動計算，請自行改寫成文字）\n")

if m:
    def mean(mode,k):
        v = [num(r[k]) for r in m if r["mode"]==mode]; v=[x for x in v if x is not None]
        return st.mean(v) if v else None
    mn, pn = mean("mtls_newconn","time_total"), mean("plain_newconn","time_total")
    mk, pk = mean("mtls_keepalive","time_total"), mean("plain_keepalive","time_total")
    if mn and pn:
        print(f"* 新連線情境：mTLS {mn*1000:.2f} ms vs 明文 {pn*1000:.2f} ms，"
              f"絕對增量 {(mn-pn)*1000:.2f} ms，相對增幅 {(mn/pn-1)*100:.1f}%")
    if mk and pk:
        print(f"* 連線重用情境：mTLS {mk*1000:.2f} ms vs 明文 {pk*1000:.2f} ms，"
              f"相對增幅 {(mk/pk-1)*100:.1f}%　→ 握手成本可由連線重用大幅攤銷")
    if thr:
        print(f"* 序列吞吐量：mTLS {thr['mtls']:.1f} req/s vs 明文 {thr['plain']:.1f} req/s，"
              f"下降 {(1-thr['mtls']/thr['plain'])*100:.1f}%")

if s:
    print("\n* 輪替頻率 vs 負荷（TTL、理論簽發率 2N/TTL、實測簽發率、Server CPU）：")
    print("  | TTL | 條目數 N | 理論簽發率(次/時) | 實測簽發率(次/時) | CPU(m) |")
    print("  |---|---|---|---|---|")
    for r, cpu, mem in detail:
        t = r["ttl"]; mins = float(t[:-1])*(60 if t.endswith("h") else 1)
        n = int(r["n_entries"]); theo = 2*n*60/mins
        print(f"  | {t} | {n} | {theo:.0f} | {r['rate_per_hour']} | {cpu[0]:.1f} |" if cpu
              else f"  | {t} | {n} | {theo:.0f} | {r['rate_per_hour']} | – |")
    print("\n  安全面：最壞情況下，憑證遭竊後仍可被接受的暴露窗口上限即等於 TTL；")
    print("  成本面：簽發率與 CPU 皆與 1/TTL 成正比。兩者交會處即為所謂平衡點。")
    pts = [(float(r['ttl'][:-1])*(60 if r['ttl'].endswith('h') else 1), cpu[0])
           for r, cpu, mem in detail if cpu]
    if len(pts) >= 2:
        pts.sort()
        print("\n  邊際成本（每縮短 1 分鐘 TTL 所增加的 CPU，milli-core/min）：")
        for (t1,c1),(t2,c2) in zip(pts, pts[1:]):
            print(f"    {t2:.0f}m → {t1:.0f}m：{(c1-c2)/(t2-t1):.3f}")
        print("  邊際成本開始明顯上升的那一段，即可作為建議設定值的依據。")

f6 = rows("06_functional_quant.csv")
if f6:
    print("\n### 表 4-x　功能測試量化結果（對應預期結果第 4 項）\n")
    print("| 情境 | 期望行為 | 樣本數 | 符合期望 | 符合率 | 本機拒絕(未送達) | 連線錯誤 | 平均回應時間(ms) |")
    print("|---|---|---|---|---|---|---|---|")
    desc = {"S1_valid":("持有合法 SVID","建立連線並回傳 200"),
            "S2_no_cert":("未提供憑證","伺服器 TLS 層拒絕"),
            "S3_tampered_cert":("憑證遭竄改","拒絕（多半由 curl 本機拒絕）"),
            "S4_wrong_key":("私鑰不匹配","拒絕（多半由 curl 本機拒絕）"),
            "S5_untrusted_ca":("非信任 CA 簽發","伺服器驗證憑證鏈後拒絕"),
            "S6_unauthorized":("合法身分但未授權","握手成功後回傳 403")}
    for sc in desc:
        rs = [r for r in f6 if r["scenario"] == sc]
        if not rs: continue
        n = len(rs); ok = sum(1 for r in rs if r["outcome"] == "pass")
        co = sum(1 for r in rs if r["outcome"] == "client_only")
        er = sum(1 for r in rs if r["outcome"] == "error")
        el = [num(r["elapsed_ms"]) for r in rs]; el = [x for x in el if x is not None]
        d = desc[sc]
        print(f"| {d[0]} | {d[1]} | {n} | {ok} | {ok*100/n:.1f}% | {co} | {er} | {st.mean(el):.1f} |")
    s1 = [r for r in f6 if r["scenario"] == "S1_valid"]
    if not s1 or any(r["outcome"] != "pass" for r in s1):
        print("\n  ！S1（合法憑證）沒有全部通過：目標服務可能不可用，其他情境的「拒絕」不具意義。")
    if any(r["outcome"] == "client_only" for r in f6):
        print("\n  本機拒絕：curl 在本機就拒絕使用該憑證／私鑰，請求沒有送到伺服器，"
              "只能說明客戶端不會送出損毀的憑證，不能當作伺服器端的驗證結果。")
    if any(r["outcome"] == "error" for r in f6):
        print("\n  連線錯誤：連不上目標（與憑證無關），這些筆數不應算成拒絕，請檢查服務後重跑。")
    bad = [r for r in f6 if r["outcome"] == "fail"]
    if bad:
        print(f"\n  注意：有 {len(bad)} 筆不符期望，需逐筆檢視 curl_exit 與 http_code 後於報告說明原因。")
    elif all(r["outcome"] == "pass" for r in f6):
        print("\n  全數符合期望且由伺服器端判定，可於 4.4 敘明身分驗證與授權機制在重複試驗下具一致性。")

b2 = rows("05_outage.csv")
if b2:
    out_fail = [r for r in b2 if r["phase"]=="outage" and r["svid_fetch_ok"]=="0"]
    print(f"\n* 控制面中斷：中斷期間共 {len(out_fail)}/{len([r for r in b2 if r['phase']=='outage'])} "
          f"次取證失敗；恢復階段最後一筆時間點為 {b2[-1]['t_s']}s")
