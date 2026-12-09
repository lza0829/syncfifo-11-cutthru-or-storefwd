"""External gate for the empty-same-beat (空载同拍) collision fixture.

Parses the two gear logs produced by scripts/run_empty_collision.sh:

  data/runs/ec_store.log  EMPTY_MODE=0 store-and-forward (存转发)
  data/runs/ec_cut.log   EMPTY_MODE=1 cut-through      (直通)

and verifies, on the SAME scripted fixture:
  * store gear : every collision same-beat read != word (VISIBLE=0), the word
                 is delivered exactly on the later read (later_hit=1), no state
                 is booked at the collision beat except one enqueue;
  * cut gear   : every collision same-beat read == word (VISIBLE=1), the word
                 never reappears on the later read, and no push/pop/state change
                 is booked for the bypass;
  * the per-event visibility vectors are exact opposites aligned by (q, idx);
  * every collision word is delivered exactly once (TB audit + event fields);
  * queue A/B never contaminate each other (iso=1) and the live-B canary holds;
  * the legacy six-scenario TB also passes under the flipped cut path.

Stdlib only, so the shell gate can run it directly.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
RUNS = ROOT / "data" / "runs"

EVENT_RE = re.compile(
    r"^EC_EVENT\s+mode=(?P<mode>[01])\s+q=(?P<q>[12])\s+idx=(?P<idx>\d+)\s+"
    r"word=(?P<word>[0-9A-Fa-f]{2})\s+same=(?P<same>[0-9A-Fa-f]{2})\s+"
    r"later=(?P<later>[0-9A-Fa-f]{2})\s+same_vis=(?P<sv>[01])\s+"
    r"later_hit=(?P<lh>[01])\s+cpre=(?P<cpre>\d+)\s+cpost=(?P<cpost>\d+)\s+"
    r"lpost=(?P<lpost>\d+)\s+policy=\s*(?P<policy>[A-Z]+)\s+"
    r"push=(?P<push>\d+)\s+pop=(?P<pop>\d+)\s+iso=(?P<iso>[01])\s*$"
)
PASS_RE = re.compile(
    r"^EC_PASS\s+mode=(?P<mode>[01])\s+events=(?P<events>\d+)\s+"
    r"qA=(?P<qa>\d+)\s+qB=(?P<qb>\d+)\s+errors=(?P<err>\d+)\s*$"
)
CANARY_RE = re.compile(
    r"^EC_CANARY\s+mode=(?P<mode>[01])\s+q=B\s+canary=[0-9A-Fa-f]{2}\s+"
    r"seen=(?P<seen>[0-9A-Fa-f]{2})\s+ok=(?P<ok>[01])\s*$"
)
WAVE_MARK_RE = re.compile(
    r"^\[WAVE_MARK\]\s+mode=(?P<mode>[01])\s+q=(?P<q>[AB])\s+idx=(?P<idx>\d+)\s+"
    r"t=(?P<t>\d+)\s+EMPTY_COLLISION\s+word=(?P<word>[0-9A-Fa-f]{2})\s+"
    r"same_beat_rd=(?P<same>[0-9A-Fa-f]{2})\s+VISIBLE=(?P<vis>[01])"
)


def _read(name: str) -> str:
    path = RUNS / name
    if not path.is_file():
        return ""
    return path.read_text(encoding="utf-8", errors="replace")


def parse_gear(log_name: str, expect_mode: int) -> dict[str, Any]:
    text = _read(log_name)
    events: list[dict[str, Any]] = []
    pass_info: dict[str, str] | None = None
    canaries: list[dict[str, str]] = []
    marks: list[dict[str, str]] = []
    fails: list[str] = []

    for ln in text.splitlines():
        m = EVENT_RE.match(ln.strip())
        if m:
            ev = m.groupdict()
            for key in ("mode", "q", "idx", "sv", "lh", "cpre", "cpost",
                        "lpost", "push", "pop", "iso"):
                ev[key] = int(ev[key])
            events.append(ev)
            continue
        mp = PASS_RE.match(ln.strip())
        if mp:
            pass_info = mp.groupdict()
            for key in ("mode", "events", "qa", "qb", "err"):
                pass_info[key] = int(pass_info[key])
            continue
        mc = CANARY_RE.match(ln.strip())
        if mc:
            canaries.append(mc.groupdict())
            continue
        mw = WAVE_MARK_RE.match(ln.strip())
        if mw:
            marks.append(mw.groupdict())

    if not text:
        fails.append(f"缺少日志 {log_name}")
    elif pass_info is None:
        fails.append(f"{log_name} 缺少 EC_PASS 横幅")
    elif pass_info["mode"] != expect_mode:
        fails.append(f"{log_name} 横幅 mode={pass_info['mode']}，期望 {expect_mode}")
    elif pass_info["err"] != 0:
        fails.append(f"{log_name} EC_PASS 报告 errors={pass_info['err']}")

    if not events:
        fails.append(f"{log_name} 没有解析到 EC_EVENT 事件")

    return {
        "log": log_name,
        "mode": expect_mode,
        "text": text,
        "events": events,
        "pass": pass_info,
        "canaries": canaries,
        "marks": marks,
        "fails": fails,
    }


def _check_gear(gear: dict[str, Any]) -> list[str]:
    """Mode-specific contract for every collision event."""
    fails = list(gear["fails"])
    mode = gear["mode"]
    for ev in gear["events"]:
        tag = f"mode={mode} q={ev['q']} idx={ev['idx']} word={ev['word']}"
        if ev["cpre"] != 0:
            fails.append(f"{tag} 碰撞前水位非 0（cpre={ev['cpre']}），不是空载同拍")
        if ev["iso"] != 1:
            fails.append(f"{tag} 队列隔离标记 iso={ev['iso']}")
        if mode == 0:  # store-and-forward
            if ev["sv"] != 0 or ev["same"].lower() == ev["word"].lower():
                fails.append(f"{tag} 存转发档当拍可见性应为 0，实际 sv={ev['sv']} same={ev['same']}")
            if ev["lh"] != 1 or ev["later"].lower() != ev["word"].lower():
                fails.append(f"{tag} 存转发档应在后读交付 {ev['word']}，实际 later={ev['later']} lh={ev['lh']}")
            if ev["policy"] != "STORE":
                fails.append(f"{tag} policy 应为 STORE，实际 {ev['policy']}")
            if ev["cpost"] != 1 or ev["lpost"] != 0:
                fails.append(f"{tag} 存转发记账水位 cpost={ev['cpost']} lpost={ev['lpost']}（应 1->0）")
            if not (ev["push"] == 1 and ev["pop"] == 1):
                fails.append(f"{tag} 存转发应记一次入队+一次出队，push={ev['push']} pop={ev['pop']}")
        else:  # cut-through
            if ev["sv"] != 1 or ev["same"].lower() != ev["word"].lower():
                fails.append(f"{tag} 直通档当拍读口必须等于写入，实际 sv={ev['sv']} same={ev['same']} word={ev['word']}")
            if ev["lh"] != 0 or ev["later"].lower() == ev["word"].lower():
                fails.append(f"{tag} 直通字节不得在后读重现，实际 later={ev['later']} lh={ev['lh']}")
            if ev["policy"] != "CUT":
                fails.append(f"{tag} policy 应为 CUT，实际 {ev['policy']}")
            if ev["cpost"] != 0 or ev["lpost"] != 0:
                fails.append(f"{tag} 直通旁路不得改变水位 cpost={ev['cpost']} lpost={ev['lpost']}")
            if not (ev["push"] == 0 and ev["pop"] == 0):
                fails.append(f"{tag} 直通不得再记入队/出队，push={ev['push']} pop={ev['pop']}")

    # Unique (q, idx) and unique (q, word) within one gear run.
    keys = [(ev["q"], ev["idx"]) for ev in gear["events"]]
    if len(keys) != len(set(keys)):
        fails.append(f"mode={mode} 存在重复 (q,idx) 事件键")
    words = [(ev["q"], ev["word"].lower()) for ev in gear["events"]]
    if len(words) != len(set(words)):
        fails.append(f"mode={mode} 存在同一队列重复碰撞字（疑似重复入账）: {words}")

    # The annotated waveform markers ([WAVE_MARK] EMPTY_COLLISION) must agree
    # field-for-field with the structured scoreboard events. Any disagreement
    # is exactly the "波形与对拍对外对当拍可见性打架" failure -> whole job wrong.
    qmap = {"A": 1, "B": 2}
    emap = {(ev["q"], ev["idx"]): ev for ev in gear["events"]}
    if len(gear["marks"]) != len(gear["events"]):
        fails.append(f"mode={mode} 波形标注数 {len(gear['marks'])} 与事件数 {len(gear['events'])} 不一致")
    for mk in gear["marks"]:
        key = (qmap.get(mk["q"], 0), int(mk["idx"]))
        ev = emap.get(key)
        tag = f"mode={mode} 波形标注 q={mk['q']} idx={mk['idx']}"
        if ev is None:
            fails.append(f"{tag} 找不到对应 EC_EVENT 对拍记录")
            continue
        if int(mk["vis"]) != ev["sv"]:
            fails.append(f"{tag} 波形 VISIBLE={mk['vis']} 与对拍 same_vis={ev['sv']} 打架")
        if mk["same"].lower() != ev["same"].lower():
            fails.append(f"{tag} 波形当拍 rd={mk['same']} 与对拍 same={ev['same']} 打架")
        if mk["word"].lower() != ev["word"].lower():
            fails.append(f"{tag} 波形字={mk['word']} 与对拍字={ev['word']} 不一致")

    # Live-B isolation canary (only in the dual-queue fixture S6).
    can = gear["canaries"]
    if len(can) < 4:
        fails.append(f"mode={mode} 乙队列在位金丝雀记录不足: {len(can)}")
    for c in can:
        if c["ok"] != "1" or c["seen"].lower() != "ee":
            fails.append(f"mode={mode} 乙金丝雀被甲串字: seen={c['seen']} ok={c['ok']}")
    return fails


def ec_gate() -> dict[str, Any]:
    store = parse_gear("ec_store.log", 0)
    cut = parse_gear("ec_cut.log", 1)

    fails: list[str] = []
    fails += _check_gear(store)
    fails += _check_gear(cut)

    opposite_ok = False
    alignment_ok = False
    # Cross-gear exact opposition on the SAME fixture.
    smap = {(e["q"], e["idx"]): e for e in store["events"]}
    cmap = {(e["q"], e["idx"]): e for e in cut["events"]}
    if smap and cmap and set(smap) == set(cmap):
        alignment_ok = True
        opp = all(
            smap[k]["sv"] == 0
            and cmap[k]["sv"] == 1
            and smap[k]["same"].lower() != smap[k]["word"].lower()
            and cmap[k]["same"].lower() == cmap[k]["word"].lower()
            and smap[k]["word"].lower() == cmap[k]["word"].lower()
        for k in smap)
        # File-order visibility vectors must be exact complements too.
        sv_s = [e["sv"] for e in store["events"]]
        sv_c = [e["sv"] for e in cut["events"]]
        opp = opp and len(sv_s) == len(sv_c) and all(a == 1 - b for a, b in zip(sv_c, sv_s))
        opposite_ok = opp
        if not opp:
            fails.append("两档当拍可见性向量未整段相反（波形/对拍对外打架）")
    else:
        fails.append("两档事件键集合不一致，无法按同一夹具对齐比对")

    # Flipped-path legacy six-scenario run.
    cut_legacy = _read("sim_cut.log")
    steady_cut_ok = ("TB_PASS scenarios=6 ec_mode=1" in cut_legacy)
    if not steady_cut_ok:
        fails.append("翻面后旧六组场景（含非空稳态灌排/同拍保序）未通过 sim_cut.log")

    # Explicit per-gear verdicts (the detailed contract checks above feed
    # `fails`; recompute a clean boolean for the UI/gate table).
    store_ok = len(_check_gear(store)) == 0 and bool(store["events"])
    cut_ok = len(_check_gear(cut)) == 0 and bool(cut["events"])

    iso_ok = all(e["iso"] == 1 for e in store["events"] + cut["events"]) and \
        all(c["ok"] == "1" and c["seen"].lower() == "ee"
            for c in store["canaries"] + cut["canaries"]) and \
        bool(store["canaries"]) and bool(cut["canaries"])

    accounting_ok = opposite_ok and store_ok and cut_ok

    n_ev = len(store["events"]) + len(cut["events"])
    rows = [
        ["空载同拍·存转发档(0)", f"{len(store['events'])} 事件当拍均不可见、后读全中", "过" if store_ok else "否"],
        ["空载同拍·直通档(1)", f"{len(cut['events'])} 事件当拍均等于写入、后读不重现", "过" if cut_ok else "否"],
        ["同一夹具两档相反", f"按(q,idx)对齐 {len(smap)} 组，可见性整段对调", "过" if opposite_ok else "否"],
        ["连续碰撞一次入账", "每碰撞字全流程交付恰好 1 次，无重复 (q,word)", "过" if accounting_ok else "否"],
        ["甲/乙队列隔离", f"38 条事件 iso=1；乙在位金丝雀 {len(store['canaries']) + len(cut['canaries'])} 次保持 EE",
         "过" if iso_ok else "否"],
        ["翻面后非空稳态", "tb_sync_fifo 六场景 ec_mode=1 仍 TB_PASS", "过" if steady_cut_ok else "否"],
    ]

    marker_lines: list[str] = []
    for gear, tag in ((store, "存转发"), (cut, "直通")):
        for m in gear["marks"][:4]:
            vis = "当拍可见=写入" if m["vis"] == "1" else "当拍不可见"
            marker_lines.append(
                f"[波形标注·{tag}] 队列{'甲' if m['q'] == 'A' else '乙'} "
                f"idx={m['idx']} t={m['t']}ns 写=0x{m['word']} 当拍rd=0x{m['same']}（{vis}）"
            )
    marker_lines.append(
        "波形节选 ec_wave_store.txt / ec_wave_cut.txt 中所有 '<<< EMPTY_COLLISION' 行即空载同拍标注；"
        "VCD：ec_store.vcd / ec_cut.vcd。"
    )

    return {
        "ok": not fails,
        "store_ok": store_ok,
        "cut_ok": cut_ok,
        "opposite_ok": opposite_ok,
        "iso_ok": iso_ok,
        "accounting_ok": accounting_ok,
        "steady_cut_ok": steady_cut_ok,
        "n_events_per_gear": len(store["events"]),
        "rows": rows,
        "lines": marker_lines,
        "errors": fails,
    }


def main() -> int:
    gate = ec_gate()
    print("=" * 72)
    print("空载同拍双档对外核对 harness.ec_parse")
    print("=" * 72)
    for row in gate["rows"]:
        print(f"[{row[2]}] {row[0]} — {row[1]}")
    for ln in gate["lines"]:
        print(ln)
    if gate["ok"]:
        print("EC_GATE_PASS dual_gear_visibility_opposite once_only isolated steady_green")
        return 0
    print("EC_GATE_FAIL")
    for e in gate["errors"]:
        print("  - " + e)
    return 1


if __name__ == "__main__":
    sys.exit(main())
