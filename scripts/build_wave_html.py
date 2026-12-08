#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
build_wave_html.py — 读取 TB 产物 sim/trace.csv / sim/handshake.txt /
sim/result.txt / sim/sim.log，生成：
  * waveform.html        自包含对照波形报告（内嵌 SVG 时序图 + 对账面板）
  * sim/waveform.svg     独立 SVG 波形（可直接用浏览器打开/校验）
  * sim/waveform.txt     紧凑 ASCII 时间线
仅使用 Python 标准库。用法（仓库根目录）：python3 -I scripts/build_wave_html.py
"""
import csv
import html
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SIM = ROOT / "sim"
CSV_PATH = SIM / "trace.csv"
HS_PATH = SIM / "handshake.txt"
RESULT_PATH = SIM / "result.txt"
LOG_PATH = SIM / "sim.log"
HTML_OUT = ROOT / "waveform.html"
SVG_OUT = SIM / "waveform.svg"
TXT_OUT = SIM / "waveform.txt"

# ---------------------------------------------------------------- 数据读取
def num(v, default=0):
    try:
        return int(str(v).strip())
    except (TypeError, ValueError):
        return default

rows = list(csv.DictReader(CSV_PATH.open(encoding="utf-8")))
N = len(rows)
assert N == 80, f"expected 80 trace rows, got {N}"

hs_rows = []
if HS_PATH.exists():
    for line in HS_PATH.read_text(encoding="utf-8").splitlines()[1:]:
        if line.strip():
            b, s = line.split(",")[:2]
            hs_rows.append((num(b), num(s)))

result_txt = RESULT_PATH.read_text(encoding="utf-8") if RESULT_PATH.exists() else ""
sim_log = LOG_PATH.read_text(encoding="utf-8", errors="replace") if LOG_PATH.exists() else ""
sim_pass = result_txt.splitlines()[0].strip() == "PASS" if result_txt else False
log_errors = [ln for ln in sim_log.splitlines() if "ERROR" in ln]

PHASES = [
    dict(name="P0", span=(0, 16),  main="#2563eb", soft="#dbeafe",
         title="A [2,12) 普通半开窗 · 停四拍从空队存4 · 满队同拍出入"),
    dict(name="P1", span=(16, 32), main="#059669", soft="#d1fae5",
         title="B [12,4) 跨零绕回窗 · 闭边12命中 / 开边4丢失"),
    dict(name="P2", span=(32, 48), main="#d97706", soft="#fde68a",
         title="C [0,8) · 拍32/33 真溢出丢新事件 · 恢复后排空"),
    dict(name="P3", span=(48, 64), main="#7c3aed", soft="#ede9fe",
         title="D [5,5) 空窗口 · 16 条事件全部窗外丢弃"),
    dict(name="P4", span=(64, 80), main="#0891b2", soft="#cffafe",
         title="E [0,15) · 恢复后输出口每拍一条 seq64..78"),
]
for p in PHASES:
    s, e = p["span"]
    r0 = rows[s]
    p["ws"], p["we"] = num(r0["ws"]), num(r0["we"])
    if p["ws"] == p["we"]:
        p["sem"] = "空窗口"
    elif p["ws"] < p["we"]:
        p["sem"] = "普通 [s,e)"
    else:
        p["sem"] = "跨零绕回"

def phase_of(b):
    return min(4, b // 16)

# 事件分类对账（seq == beat）
out_seqs = [s for _, s in hs_rows]
win_drop_seqs, ovf_drop_seqs = [], []
for r in rows:
    b = num(r["beat"])
    if num(r["ovf"]):
        ovf_drop_seqs.append(b)
    elif num(r["windrop"]):
        win_drop_seqs.append(b)

def ranges(seq_list):
    if not seq_list:
        return []
    out, st, prev = [], seq_list[0], seq_list[0]
    for x in seq_list[1:]:
        if x == prev + 1:
            prev = x
        else:
            out.append((st, prev))
            st = prev = x
    out.append((st, prev))
    return out

def fmt_ranges(rs):
    return ", ".join(f"{a}" if a == b else f"{a}..{b}" for a, b in rs) or "—"

EXPECTED_OUT = (list(range(2, 12)) + list(range(16, 20)) +
                list(range(28, 32)) + list(range(34, 40)) + list(range(64, 79)))
checks = []
def check(cid, desc, ok, detail=""):
    checks.append(dict(id=cid, desc=desc, ok=bool(ok), detail=detail))

check("sim", "自检仿真结束且 TB 判定 TEST PASSED", sim_pass and "==== TEST PASSED ====" in sim_log,
      "sim/result.txt: " + (result_txt.splitlines()[0] if result_txt else "missing"))
check("golden", "黄金模型逐拍比对无 ERROR（hit/push/pop/两类计数/序号顺序）",
      len(log_errors) == 0, f"{len(log_errors)} 条 ERROR")
check("counts", "分类计数：窗外丢弃 39、溢出丢弃 2、输出 39、队列清零",
      num(rows[-1]["drop_win"]) == 39 and num(rows[-1]["drop_ovf"]) == 2 and
      num(rows[-1]["drop_win"]) + num(rows[-1]["drop_ovf"]) + len(out_seqs) == 80 and
      num(rows[-1]["count_post"]) == 0,
      f"win={rows[-1]['drop_win']} ovf={rows[-1]['drop_ovf']} out={len(out_seqs)}")
check("outseq", "恢复后输出序号与期望表完全一致（39 条，有序）",
      out_seqs == EXPECTED_OUT, "、".join(map(str, out_seqs)))
check("boundary", "半开边界：闭边 start 接收、开边 end 丢弃（含绕回窗）",
      num(rows[2]["hit"]) == 1 and num(rows[12]["hit"]) == 0 and
      num(rows[20]["hit"]) == 0 and num(rows[28]["hit"]) == 1 and
      num(rows[79]["hit"]) == 0, "b2@cnt2=IN; b12@cnt12=OUT; b20@cnt4=OUT; b28@cnt12=IN; b79@cnt15=OUT")
check("empty", "空窗口 [5,5)：拍48..63 全部 hit=0",
      all(num(r["hit"]) == 0 for r in rows[48:64]), "16/16 丢弃")
check("wrap", "绕回窗 B=[12,4)：cnt12..15 与 cnt0..3 命中，cnt4..11 不命中",
      all(num(rows[b]["hit"]) == 1 for b in (16, 17, 18, 19, 28, 29, 30, 31)) and
      all(num(rows[b]["hit"]) == 0 for b in range(20, 28)), "")
check("cfgalign", "配置在计数器回零拍生效：b16/32/48/64 的 cnt=0 且 active 为新窗口",
      (num(rows[15]["cnt"]) == 15 and (num(rows[15]["ws"]), num(rows[15]["we"])) == (2, 12) and
       num(rows[16]["cnt"]) == 0 and (num(rows[16]["ws"]), num(rows[16]["we"])) == (12, 4) and
       (num(rows[32]["ws"]), num(rows[32]["we"])) == (0, 8) and
       (num(rows[48]["ws"]), num(rows[48]["we"])) == (5, 5) and
       (num(rows[64]["ws"]), num(rows[64]["we"])) == (0, 15)), "")
check("stop4", "下游连停四拍(2..5)从空队无损收 4 条，count 1→4 且溢出=0",
      [num(rows[b]["count_post"]) for b in range(2, 6)] == [1, 2, 3, 4] and
      all(num(rows[b]["drop_ovf"]) == 0 for b in range(0, 6)), "seq2..5 全在队")
check("samecycle", "满队同拍出入(6..11,34..37)：push=pop=1 且 ovf=0，不误报溢出",
      all(num(rows[b]["push"]) == 1 and num(rows[b]["pop"]) == 1 and num(rows[b]["ovf"]) == 0
          for b in list(range(6, 12)) + list(range(34, 38))), "10 个同拍周期")
check("overflow", "确实装不下时只丢新事件：b32/33 ovf=1，计数=2，旧 4 条保留并随后输出",
      num(rows[32]["ovf"]) == 1 and num(rows[33]["ovf"]) == 1 and
      [s for b, s in hs_rows if 34 <= b <= 37] == [28, 29, 30, 31] and
      ovf_drop_seqs == [32, 33], "")
check("stream", "空闲输出口连传：拍65..79 每拍一条，序号 64..78 连续",
      [s for b, s in hs_rows if 65 <= b <= 79] == list(range(64, 79)), "15 条/15 拍")

all_ok = all(c["ok"] for c in checks)

# ---------------------------------------------------------------- ASCII 时间线
def wlabel(r):
    return f"[{num(r['ws']):>2},{num(r['we']):>2})"
def ascii_line(r):
    b = num(r["beat"])
    hs = r["hs_seq"]
    hs_s = hs if num(r["hs"]) else "-"
    return (f"{b:02d} c={num(r['cnt']):2d} win={wlabel(r)} ev={num(r['in_seq']):2d} "
            f"hit={r['hit']} rdy={r['ready']} vld={r['out_valid']} hs={hs_s:>2} "
            f"pu={r['push']} po={r['pop']} ovf={r['ovf']} wd={r['windrop']} "
            f"fc={r['count_post']} dw={r['drop_win']:>2} do={r['drop_ovf']}")
TXT_OUT.write_text(
    "# sample_window_filter 定向仿真 ASCII 时间线（每一行=一个时钟拍 beat）\n"
    "# 列含义: c=判定用计数器; win=当拍生效半开窗; ev=输入序号(==beat); "
    "hit=窗内; rdy=下游就绪; vld=输出有效; hs=本拍握手输出序号(-无);\n"
    "# pu/po=入/出队; ovf=溢出丢新; wd=窗外丢; fc=拍后占用; dw/do=两类累计计数\n"
    + "\n".join(ascii_line(r) for r in rows) + "\n",
    encoding="utf-8")

# ---------------------------------------------------------------- SVG 波形
GUT, CELL, TOP = 200, 26, 96
PLOT_L = GUT
PLOT_R = GUT + N * CELL
W = PLOT_R + 18
TRACKS = [
    ("ruler",   "拍 beat",                  22, "ruler",  "#374151"),
    ("cnt",     "cnt[3:0] 计数器",           26, "bus",    "#334155"),
    ("win",     "win 生效半开窗口",          36, "win",    "#374151"),
    ("cfg_wr",  "cfg_wr 配置写入(徽章)",     28, "dig",    "#7c3aed"),
    ("in_seq",  "in_seq 事件序号(颜色=去向)", 26, "seq",   "#334155"),
    ("hit",     "hit 落入 [start,end)",     28, "dig",    "#16a34a"),
    ("ready",   "out_ready 下游就绪",        28, "dig",    "#2563eb"),
    ("out_valid","out_valid 输出有效",       28, "dig",    "#0891b2"),
    ("hs",      "输出握手序号 out_seq",       32, "hs",     "#0f766e"),
    ("push",    "push 入队",                 26, "dig",    "#16a34a"),
    ("pop",     "pop 出队",                  26, "dig",    "#0284c7"),
    ("count_post","fifo_count 占用(0..4)",   36, "bar",    "#2563eb"),
    ("drop_win", "drop_window_cnt 窗外累计",   32, "step",   "#64748b"),
    ("drop_ovf", "drop_overflow_cnt 溢出累计",32, "step",   "#dc2626"),
    ("annot",   "阶段标注",                  42, "annot",  "#374151"),
]
H = TOP + sum(t[2] for t in TRACKS) + 14
Y = {}
ycur = TOP
for key, _label, h, _kind, _color in TRACKS:
    Y[key] = (ycur, h)
    ycur += h
H = ycur + 12

svg = []
svg.append(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" '
           f'viewBox="0 0 {W} {H}" font-family="Segoe UI, Helvetica, Arial, sans-serif">')
svg.append(f'<rect x="0" y="0" width="{W}" height="{H}" fill="#ffffff"/>')

# 阶段底色带（绘图区）
for p in PHASES:
    s, e = p["span"]
    x = PLOT_L + s * CELL
    w = (e - s) * CELL
    svg.append(f'<rect x="{x}" y="{TOP-4}" width="{w}" height="{H-TOP-8}" fill="{p["soft"]}" opacity="0.35"/>')
    # 顶部阶段标题块
    svg.append(f'<rect x="{x+1}" y="8" width="{w-2}" height="34" rx="6" fill="{p["soft"]}" stroke="{p["main"]}" stroke-width="1.4"/>')
    svg.append(f'<text x="{x+w/2:.1f}" y="22" text-anchor="middle" font-size="12.5" font-weight="700" fill="{p["main"]}">'
               f'阶段 {p["name"]}  win=[{p["ws"]},{p["we"]}) · {p["sem"]}</text>')
    svg.append(f'<text x="{x+w/2:.1f}" y="36" text-anchor="middle" font-size="10.5" fill="{p["main"]}">'
               f'拍 {s}..{e-1}：{p["title"].split("·")[-1].strip()}</text>')

# 配置回零生效竖线（beat 16/32/48/64 边界）
for sb in (16, 32, 48, 64):
    x = PLOT_L + sb * CELL
    svg.append(f'<line x1="{x}" y1="50" x2="{x}" y2="{H-12}" stroke="#dc2626" '
               f'stroke-width="1.3" stroke-dasharray="6,4" opacity="0.75"/>')
    svg.append(f'<text x="{x+4}" y="58" font-size="10" font-weight="700" fill="#dc2626">配置在 cnt=0 拍生效 @beat{sb}</text>')

# 纵向网格 + 每轨分隔线
for i in range(N + 1):
    x = PLOT_L + i * CELL
    major = (i % 4 == 0)
    svg.append(f'<line x1="{x}" y1="{TOP-4}" x2="{x}" y2="{H-12}" '
               f'stroke="{"#dbe3ee" if major else "#eef2f7"}" stroke-width="1"/>')
for key, label, h, kind, color in TRACKS:
    y0, _ = Y[key]
    svg.append(f'<line x1="0" y1="{y0}" x2="{W}" y2="{y0}" stroke="#e2e8f0" stroke-width="1"/>')
    svg.append(f'<text x="{GUT-12}" y="{y0+h/2+4:.1f}" text-anchor="end" font-size="12" '
               f'font-weight="600" fill="{color if kind in ("dig","hs","bar","step","seq","win") else "#374151"}">'
               f'{html.escape(label)}</text>')
svg.append(f'<line x1="0" y1="{H-12}" x2="{W}" y2="{H-12}" stroke="#e2e8f0"/>')

def cell_x(i):
    return PLOT_L + i * CELL

def dig_path(key, color, y0, h, sw=2.2):
    vals = [num(r[key]) if key in r else 0 for r in rows]
    hi, lo = y0 + 7, y0 + h - 7
    def lvl(v): return hi if v else lo
    out = [f'<path d="M {cell_x(0)} {lvl(vals[0]):.1f}']
    for i0 in range(N):
        xr = cell_x(i0) + CELL
        out.append(f' H {xr}')
        if i0 + 1 < N and vals[i0 + 1] != vals[i0]:
            out.append(f' V {lvl(vals[i0+1]):.1f}')
    out.append(f'" fill="none" stroke="{color}" stroke-width="{sw}" stroke-linejoin="round"/>')
    for i0, v in enumerate(vals):
        if v:
            out.append(f'<rect x="{cell_x(i0)+1.5}" y="{hi-3}" width="{CELL-3}" height="{lo-hi+6}" '
                       f'rx="2" fill="{color}" opacity="0.12"/>')
    return "".join(out)

# ruler
y0, h = Y["ruler"]
for r in rows:
    b = num(r["beat"])
    xc = cell_x(b) + CELL / 2
    svg.append(f'<text x="{xc:.1f}" y="{y0+15}" text-anchor="middle" font-size="9.5" '
               f'fill="#64748b" font-family="monospace">{b}</text>')

# cnt bus
y0, h = Y["cnt"]
for r in rows:
    b = num(r["beat"])
    svg.append(f'<text x="{cell_x(b)+CELL/2:.1f}" y="{y0+h/2+4:.1f}" text-anchor="middle" '
               f'font-size="11.5" fill="#1f2937" font-family="monospace" font-weight="600">'
               f'{num(r["cnt"])}</text>')

# active window blocks
y0, h = Y["win"]
for p in PHASES:
    s, e = p["span"]
    x = cell_x(s) + 1
    w = (e - s) * CELL - 2
    svg.append(f'<rect x="{x}" y="{y0+5}" width="{w}" height="{h-10}" rx="7" '
               f'fill="{p["soft"]}" stroke="{p["main"]}" stroke-width="1.6"/>')
    txt = f'active [{p["ws"]}, {p["we"]})  —  {p["sem"]}'
    svg.append(f'<text x="{x+w/2:.1f}" y="{y0+h/2+4.5:.1f}" text-anchor="middle" font-size="12.5" '
               f'font-weight="700" fill="{p["main"]}">{txt}</text>')

# cfg_wr digital + badges
y0, h = Y["cfg_wr"]
svg.append(dig_path("cfg_wr", "#7c3aed", y0, h))
write_idx = 0
for r in rows:
    if num(r["cfg_wr"]):
        write_idx += 1
        b = num(r["beat"])
        cx = cell_x(b) + CELL / 2
        cy = y0 + 7
        svg.append(f'<circle cx="{cx:.1f}" cy="{cy:.1f}" r="7.5" fill="#7c3aed"/>')
        svg.append(f'<text x="{cx:.1f}" y="{cy+3.4:.1f}" text-anchor="middle" font-size="10" '
                   f'font-weight="700" fill="#ffffff">{write_idx}</text>')

# in_seq colored by outcome
y0, h = Y["in_seq"]
for r in rows:
    b = num(r["beat"])
    if num(r["ovf"]):
        col, weight, deco = "#d97706", "700", ""
    elif num(r["windrop"]):
        col, weight, deco = "#a3adbb", "400", ' text-decoration="line-through"'
    elif num(r["hit"]):
        col, weight, deco = "#15803d", "700", ""
    else:
        col, weight, deco = "#334155", "400", ""
    svg.append(f'<text x="{cell_x(b)+CELL/2:.1f}" y="{y0+h/2+4:.1f}" text-anchor="middle" '
               f'font-size="10.5" font-family="monospace" font-weight="{weight}" fill="{col}"{deco}>'
               f'{num(r["in_seq"])}</text>')

# digital tracks
for key, col in [("hit", "#16a34a"), ("ready", "#2563eb"), ("out_valid", "#0891b2"),
                 ("push", "#16a34a"), ("pop", "#0284c7")]:
    y0, h = Y[key]
    svg.append(dig_path(key, col, y0, h))

# output handshake chips
y0, h = Y["hs"]
for b, s in hs_rows:
    p = phase_of(b)
    x = cell_x(b) + 2
    svg.append(f'<rect x="{x}" y="{y0+4}" width="{CELL-4}" height="{h-8}" rx="5" '
               f'fill="{PHASES[p]["main"]}"/>')
    svg.append(f'<text x="{x+(CELL-4)/2:.1f}" y="{y0+h/2+4:.1f}" text-anchor="middle" '
               f'font-size="11" font-weight="700" fill="#ffffff" font-family="monospace">{s}</text>')

# fifo count bars
y0, h = Y["count_post"]
for r in rows:
    b = num(r["beat"]); v = num(r["count_post"])
    bh = v / 4.0 * (h - 12)
    bx = cell_x(b) + CELL / 2 - 7
    by = y0 + h - 5 - bh
    if v > 0:
        svg.append(f'<rect x="{bx:.1f}" y="{by:.1f}" width="14" height="{bh:.1f}" rx="2" fill="#2563eb" opacity="0.85"/>')
        svg.append(f'<text x="{cell_x(b)+CELL/2:.1f}" y="{by-3:.1f}" text-anchor="middle" '
                   f'font-size="9.5" font-weight="700" fill="#1d4ed8">{v}</text>')
    else:
        svg.append(f'<text x="{cell_x(b)+CELL/2:.1f}" y="{y0+h-7:.1f}" text-anchor="middle" '
                   f'font-size="9" fill="#94a3b8">0</text>')
svg.append(f'<line x1="{PLOT_L}" y1="{y0+h-5}" x2="{PLOT_R}" y2="{y0+h-5}" stroke="#bfdbfe" stroke-width="1"/>')

# cumulative step tracks
def step_track(key, color, y0, h, ymax, label_changes=False):
    vals = [num(r[key]) for r in rows]
    def yv(v):
        return y0 + h - 6 - (v / ymax) * (h - 14)
    d = [f'M {cell_x(0)} {yv(vals[0]):.1f}']
    for i0 in range(N):
        xr = cell_x(i0) + CELL
        d.append(f' H {xr}')
        if i0 + 1 < N and vals[i0+1] != vals[i0]:
            d.append(f' V {yv(vals[i0+1]):.1f}')
    path_d = "".join(d)
    area = path_d + f' L {PLOT_R} {y0+h-6} L {PLOT_L} {y0+h-6} Z'
    svg.append(f'<path d="{area}" fill="{color}" opacity="0.10"/>')
    svg.append(f'<path d="{path_d}" fill="none" stroke="{color}" stroke-width="2.2" stroke-linejoin="round"/>')
    for i0, v in enumerate(vals):
        if i0 == 0 or vals[i0] != vals[i0-1]:
            cx = cell_x(i0) + CELL / 2
            svg.append(f'<circle cx="{cx:.1f}" cy="{yv(v):.1f}" r="2.6" fill="{color}"/>')
            if label_changes or i0 == N - 1:
                ly = yv(v) - 6 if i0 != N - 1 else yv(v) - 6
                svg.append(f'<text x="{cx:.1f}" y="{ly:.1f}" text-anchor="middle" font-size="9.5" '
                           f'font-weight="700" fill="{color}">{v}</text>')
    svg.append(f'<text x="{PLOT_R+4}" y="{yv(vals[-1])+4:.1f}" font-size="10.5" font-weight="700" fill="{color}">= {vals[-1]}</text>')

y0, h = Y["drop_win"]
step_track("drop_win", "#64748b", y0, h, max(1, num(rows[-1]["drop_win"])))
y0, h = Y["drop_ovf"]
step_track("drop_ovf", "#dc2626", y0, h, max(2, num(rows[-1]["drop_ovf"])), label_changes=True)

# annotation brackets (short tags; full text in HTML table)
y0, h = Y["annot"]
annots = [
    (2, 5, "停4拍·存4", "#2563eb", 0),
    (6, 11, "满队同拍出入", "#059669", 0),
    (28, 31, "填满4条", "#d97706", 0),
    (32, 33, "真溢出×2", "#dc2626", 1),
    (34, 37, "同拍出入", "#059669", 0),
    (40, 43, "排空", "#0891b2", 0),
    (48, 63, "空窗·全丢16", "#7c3aed", 0),
    (65, 79, "连传15条", "#0891b2", 1),
]
for s, e, txt, col, lvl in annots:
    x = cell_x(s) + 2
    w = (e - s + 1) * CELL - 4
    yy = y0 + 5 + lvl * 19
    svg.append(f'<rect x="{x}" y="{yy}" width="{w}" height="15" rx="4" fill="{col}" opacity="0.16" stroke="{col}" stroke-width="1"/>')
    svg.append(f'<text x="{x+w/2:.1f}" y="{yy+11.5:.1f}" text-anchor="middle" font-size="10" '
               f'font-weight="700" fill="{col}">{txt}</text>')

svg.append('</svg>')
svg_str = "\n".join(svg)
SVG_OUT.write_text('<?xml version="1.0" encoding="UTF-8"?>\n' + svg_str + "\n", encoding="utf-8")

# XML 良构校验
import xml.etree.ElementTree as ET
ET.fromstring(SVG_OUT.read_text(encoding="utf-8"))

# ---------------------------------------------------------------- HTML 报告
def chip_seq_groups():
    groups = []
    for p in PHASES:
        s, e = p["span"]
        seqs = [s2 for b, s2 in hs_rows if s <= b < e]
        groups.append((p, seqs))
    return groups

def check_badge(ok):
    return ('<span class="badge pass">PASS</span>' if ok else
            '<span class="badge fail">FAIL</span>')

check_rows = "\n".join(
    f'<tr><td class="cid">{html.escape(c["id"])}</td>'
    f'<td>{html.escape(c["desc"])}</td>'
    f'<td class="num">{check_badge(c["ok"])}</td>'
    f'<td class="detail">{html.escape(c["detail"])}</td></tr>'
    for c in checks)

cfg_table_rows = [
    ("复位默认", "—", "2", "12", "普通 [2,12)", "—", "0..15（beat0 起）"),
    ("写入 ① @beat0", "beat0", "12", "4", "跨零绕回 [12,4)", "beat15 回零沿", "beat16..31（beat16 cnt=0）"),
    ("写入 ② @beat24", "beat24", "0", "8", "普通 [0,8)", "beat31 回零沿", "beat32..47（beat32 cnt=0）"),
    ("写入 ③ @beat40", "beat40", "5", "5", "空窗口（start==end）", "beat47 回零沿", "beat48..63（beat48 cnt=0）"),
    ("写入 ④ @beat56", "beat56", "0", "15", "普通 [0,15)", "beat63 回零沿", "beat64..79（beat64 cnt=0）"),
]
cfg_html = "\n".join(
    f"<tr><td>{a}</td><td>{b}</td><td class='mono'>[{c},{d})</td><td>{e}</td><td>{f}</td><td>{g}</td></tr>"
    for a, b, c, d, e, f, g in cfg_table_rows)

group_html = ""
for p, seqs in chip_seq_groups():
    chips = "".join(f'<span class="seqchip" style="background:{p["main"]}">{s}</span>' for s in seqs)
    rng = (f"{seqs[0]}..{seqs[-1]}" if seqs and len(seqs) > 1 else (str(seqs[0]) if seqs else "（无输出）"))
    group_html += (f'<div class="seqgroup"><div class="seqg-head" style="border-color:{p["main"]};color:{p["main"]}">'
                   f'{p["name"]} {html.escape(p["title"].split("·")[0].strip())} '
                   f'<span class="seqg-rng">{len(seqs)} 条：{rng}</span></div>'
                   f'<div class="chips">{chips or "<span class=muted>本阶段无握手输出</span>"}</div></div>')

win_ranges = fmt_ranges(ranges(win_drop_seqs))
ovf_ranges = fmt_ranges(ranges(ovf_drop_seqs))

html_doc = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>sample_window_filter 交付波形与验证报告</title>
<style>
  :root {{ --ink:#0f172a; --muted:#64748b; --line:#e2e8f0; --bg:#f8fafc; }}
  * {{ box-sizing: border-box; }}
  body {{ margin:0; background:var(--bg); color:var(--ink);
         font-family:"Segoe UI","PingFang SC","Microsoft YaHei",Helvetica,Arial,sans-serif; line-height:1.55; }}
  .wrap {{ max-width:1280px; margin:0 auto; padding:28px 22px 64px; }}
  h1 {{ font-size:24px; margin:0 0 6px; }}
  h2 {{ font-size:18px; margin:34px 0 12px; padding-left:10px; border-left:4px solid #2563eb; }}
  .sub {{ color:var(--muted); font-size:13.5px; margin-bottom:18px; }}
  .card {{ background:#fff; border:1px solid var(--line); border-radius:12px; padding:16px 18px;
           box-shadow:0 1px 2px rgba(15,23,42,.04); margin-bottom:16px; }}
  .badge {{ display:inline-block; padding:2px 10px; border-radius:999px; font-size:12px; font-weight:700; }}
  .badge.pass {{ background:#dcfce7; color:#15803d; }}
  .badge.fail {{ background:#fee2e2; color:#b91c1c; }}
  .scroll {{ overflow-x:auto; border:1px solid var(--line); border-radius:10px; background:#fff; }}
  .scroll svg {{ display:block; min-width:100%; }}
  table {{ border-collapse:collapse; width:100%; font-size:13px; }}
  th,td {{ border:1px solid var(--line); padding:7px 10px; text-align:left; vertical-align:top; }}
  th {{ background:#f1f5f9; font-weight:700; }}
  td.num {{ text-align:center; white-space:nowrap; }}
  td.cid {{ font-family:monospace; color:#2563eb; white-space:nowrap; }}
  td.detail {{ color:var(--muted); font-size:12px; }}
  .mono {{ font-family:Consolas,Menlo,monospace; }}
  .chips {{ display:flex; flex-wrap:wrap; gap:5px; margin-top:8px; }}
  .seqchip {{ color:#fff; font-family:Consolas,Menlo,monospace; font-weight:700; font-size:12px;
              min-width:30px; text-align:center; padding:3px 6px; border-radius:6px; }}
  .seqgroup {{ margin-bottom:14px; }}
  .seqg-head {{ font-weight:700; font-size:13.5px; border-left:4px solid; padding-left:8px; }}
  .seqg-rng {{ font-weight:400; color:var(--muted); font-size:12px; margin-left:8px; }}
  .muted {{ color:var(--muted); }}
  .legend {{ display:flex; flex-wrap:wrap; gap:14px; font-size:12.5px; color:#334155; margin:10px 2px 0; }}
  .legend i {{ display:inline-block; width:18px; height:4px; border-radius:2px; vertical-align:middle; margin-right:5px; }}
  .kpi {{ display:flex; flex-wrap:wrap; gap:12px; margin:6px 0 0; }}
  .kpi .k {{ flex:1 1 150px; background:#fff; border:1px solid var(--line); border-radius:10px; padding:12px 14px; }}
  .kpi .v {{ font-size:26px; font-weight:800; }}
  .kpi .l {{ font-size:12px; color:var(--muted); }}
  code {{ background:#f1f5f9; padding:1px 6px; border-radius:4px; font-size:12.5px; }}
  .files li {{ margin:3px 0; font-size:13px; }}
  .note {{ font-size:12.5px; color:var(--muted); }}
</style>
</head>
<body>
<div class="wrap">
  <h1>采样窗事件过滤器 <span class="mono">sample_window_filter</span> — 交付波形与验证报告</h1>
  <div class="sub">
    RTL: <code>rtl/sample_window_filter.v</code>（可综合 Verilog-2001）｜
    TB: <code>tb/tb_sample_window_filter.v</code>（Icarus Verilog 11，80 拍定向+黄金模型）｜
    波形: <code>sim/wave.vcd</code>（GTKWave）、<code>sim/waveform.svg</code>、本页内嵌 SVG｜
    总体判定：{check_badge(all_ok and sim_pass)}
  </div>

  <div class="kpi">
    <div class="k"><div class="v" style="color:#15803d">39</div><div class="l">无损输出序号（握手 39 拍）</div></div>
    <div class="k"><div class="v" style="color:#64748b">39</div><div class="l">窗外丢弃 drop_window_cnt</div></div>
    <div class="k"><div class="v" style="color:#dc2626">2</div><div class="l">溢出丢弃 drop_overflow_cnt（仅新事件 seq32/33）</div></div>
    <div class="k"><div class="v" style="color:#2563eb">4</div><div class="l">FIFO 深度；停 4 拍从空队恰存 4 条</div></div>
    <div class="k"><div class="v" style="color:#7c3aed">5</div><div class="l">窗口配置阶段（含绕回窗与空窗），均在 cnt=0 拍切换</div></div>
  </div>

  <h2>1. 对照波形（配置切换 × 积压 × 恢复后序号）</h2>
  <div class="card">
    <div class="scroll">{svg_str}</div>
    <div class="legend">
      <span><i style="background:#7c3aed"></i>cfg_wr（徽章=第几次写入）</span>
      <span><i style="background:#16a34a"></i>hit / push（绿）</span>
      <span><i style="background:#2563eb"></i>ready（蓝）</span>
      <span><i style="background:#0891b2"></i>out_valid / 连传（青）</span>
      <span><i style="background:#0284c7"></i>pop（天蓝）</span>
      <span><i style="background:#dc2626"></i>溢出/回零生效线（红虚线）</span>
      <span>序号颜色：<b style="color:#15803d">绿=窗内接收</b> /
        <span style="color:#a3adbb;text-decoration:line-through">灰删除线=窗外丢弃</span> /
        <b style="color:#d97706">橙粗=溢出丢弃</b>；彩色芯片=该拍握手输出的序号</span>
    </div>
    <p class="note">每一列 = 一个时钟拍（beat b，输入序号 in_seq=b）。红色虚线为计数器回零边界
      （beat 16/32/48/64，cnt 由 15 回到 0），新窗口恰在该拍生效；
      用 GTKWave 查看完整信号：<code>gtkwave sim/wave.vcd</code>。纯矢量版：<code>sim/waveform.svg</code>；
      ASCII 时间线：<code>sim/waveform.txt</code>。</p>
  </div>

  <h2>2. 窗口配置切换时间线（配置在计数器回到零的那拍生效）</h2>
  <div class="card">
    <table>
      <tr><th>配置来源</th><th>写入拍</th><th>配置 [start,end)</th><th>语义</th><th>pending→active 提交沿</th><th>生效区间（cnt=0 起）</th></tr>
      {cfg_html}
    </table>
    <p class="note">机制：<code>cfg_wr</code> 先锁存 pending；仅当 <code>cnt==CNT_MAX(15)</code> 的时钟沿
      （下一拍 cnt=0）把 pending 提交给 active 寄存器。事件只在到达当拍按 active 判定一次，
      已入 FIFO 的事件不受后续切换影响——典型证据：seq28..31 在 B=[12,4) 阶段（拍28..31，
      下游停）收入队列，拍32 窗口已切换为 C=[0,8)，它们仍在拍34..37 按原顺序输出（见波形
      hs 行 P2 段开头的 28..31 芯片）。</p>
  </div>

  <h2>3. 恢复后的输出序号对账（FIFO 保序，每拍一条）</h2>
  <div class="card">
    {group_html}
    <p class="note">
      80 条输入事件（seq0..79）去向完全对账：输出 <b>{len(out_seqs)}</b> 条 =
      期望 <b>{len(EXPECTED_OUT)}</b> 条；窗外丢弃区间：<span class="mono">{html.escape(win_ranges)}</span>
      （共 {len(win_drop_seqs)} 条）；溢出丢弃：<span class="mono">{html.escape(ovf_ranges)}</span>
      （共 {len(ovf_drop_seqs)} 条，满队且当拍无弹出，仅丢新事件）。
      输出序列与 golden 模型逐握手比对一致，详见 <code>sim/handshake.txt</code>。
    </p>
  </div>

  <h2>4. 需求核对清单（脚本独立复核 + TB 自检）</h2>
  <div class="card">
    <table>
      <tr><th>检查项</th><th>内容</th><th>结果</th><th>证据</th></tr>
      {check_rows}
    </table>
  </div>

  <h2>5. 综合与复现</h2>
  <div class="card">
    <ul class="files">
      <li><code>scripts/run_all.sh</code> — 一键：iverilog 编译 → vvp 仿真 → Yosys 综合/锁存检查 → 生成波形报告。</li>
      <li><code>rtl/sample_window_filter.v</code> — 设计顶层（参数 CNT_W/SEQ_W/DEPTH，默认 CNT_W=8、DEPTH=4）。</li>
      <li><code>tb/tb_sample_window_filter.v</code> — 自检 TB（内建黄金窗口模型与期望序号表，失配即打印 ERROR）。</li>
      <li><code>synth/synth.ys</code>、<code>synth/sample_window_filter_synth.v</code>、<code>synth/synth.log</code> — Yosys 综合产物。</li>
      <li><code>sim/wave.vcd</code> — 全信号 VCD 波形；<code>sim/trace.csv</code> — 逐拍轨迹；<code>sim/sim.log</code> — 仿真日志。</li>
    </ul>
    <p class="note">复现命令：<code>bash scripts/run_all.sh</code>（依赖 iverilog/vvp、yosys、python3 标准库；
      本报告由 <code>python3 -I scripts/build_wave_html.py</code> 生成）。</p>
  </div>
</div>
</body>
</html>
"""
HTML_OUT.write_text(html_doc, encoding="utf-8")

print(f"[wave] wrote {HTML_OUT.relative_to(ROOT)} ({HTML_OUT.stat().st_size} bytes)")
print(f"[wave] wrote {SVG_OUT.relative_to(ROOT)} ({SVG_OUT.stat().st_size} bytes; XML well-formed)")
print(f"[wave] wrote {TXT_OUT.relative_to(ROOT)}")
for c in checks:
    print(f"[check] {'PASS' if c['ok'] else 'FAIL'}  {c['id']:<10} {c['desc']}")
if not all_ok:
    print("[wave] SOME CHECKS FAILED", file=sys.stderr)
    sys.exit(1)
print("[wave] all independent checks passed")
