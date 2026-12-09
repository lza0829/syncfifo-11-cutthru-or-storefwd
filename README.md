# 纹深（syncfifo）

同步队列器件观测台：波形仿真通过 ∧ 综合无锁存器 ∧ 读写对拍与满空灯位一致。

## 目录

- `rtl/` 器件与参数头（存储体、指针、灯位、顶层）
- `tb/` 主激励 + 水位刻度激励
- `scripts/` 仿真 / 综合 / 刻度脚本
- `harness/` 合取门禁与日志解析
- `backend/` 控制面（只回摘要字段）
- `frontend/` 中文观测页
- `data/fixtures/` 水位真值与用例名
- `data/runs/` 运行日志（挂载卷）

## 起栈

```bash
docker compose up -d --build
```

- 观测页 http://127.0.0.1:9800
- 控制面 http://127.0.0.1:14800/api/health

## 导航

器件一览 · 波形节选 · **空载同拍** · 读写对拍 · 满空灯位 · 水位刻度 · 综合体检 · 合取总评 · 对照说明

## 空载同拍：写读撞拍的两档行为

空队列同一拍上 `wr_en=1` 且 `rd_en=1`（本拍前 `empty=1、level=0`）时，本工程提供
**同一夹具、两档相反** 的可翻面行为，由参数 `EMPTY_COLLISION_MODE` 选择（`rtl/fifo_params.vh`）：

| 档位 | 宏/参数 | 撞拍当拍 `rd_data` | 记账 | 该字节后续 |
| --- | --- | --- | --- | --- |
| 存转发 STORE-FORWARD（默认 0） | `FIFO_EC_STORE_FORWARD` | **不等于**当拍 `wr_data` | 写入正常入体（count 0→1），撞拍弹出被空条件忽略，记 1 次入队 | 之后一次对齐读恰好取回，全流程交付一次 |
| 直通 CUT-THROUGH（1） | `FIFO_EC_CUT_THROUGH` | **必须等于**当拍 `wr_data`（组合旁路） | 撞拍抑制写使能与指针 push/pop，**不记入体、不记一次出队** | 之后的读不得再见到该字（不重复入账） |

两档只在严格的“空载同拍且非满”条件上插入旁路/抑制；非空稳态灌排的数据通路、读延迟与顺序
完全不动（旧六组场景在两档下均 `TB_PASS scenarios=6`）。

专用双队列夹具 `tb/tb_empty_collision.v`（甲=A/`q=1`，乙=B/`q=2`，独立 DUT 与记分板）在
**完全相同的节拍序列**下跑两档：19 个碰撞事件/档（甲 15、乙 4），含连续碰撞、与非空灌排
穿插（S2/S5）、以及甲碰撞期间乙队列在位金丝雀 `0xEE`（S6）。每事件输出结构化行：

```
EC_EVENT mode=<0|1> q=<1|2> idx=<n> word=<xx> same=<xx> later=<xx> \
          same_vis=<0|1> later_hit=<0|1> cpre=0 cpost=<0|1> lpost=0 \
          policy=<STORE|CUT> push=<0|1> pop=<0|1> iso=1
```

并在波形节选日志/VCD 上标注 `[WAVE_MARK] ... EMPTY_COLLISION ... VISIBLE=<0|1>` 与
`data/runs/ec_wave_{store,cut}.txt` 中的 `<<< EMPTY_COLLISION` 节选行。

一键复跑（本机需 `iverilog`/`yosys`，与 `Dockerfile.api` 同版本即可）：

```bash
bash scripts/run_empty_collision.sh   # 两档仿真 + 旧六场景翻档 + harness.ec_parse 对外门禁
bash scripts/run_sim.sh               # 旧主激励/刻度 + 空载同拍全套，并把 EC 报告并入 sim.log
bash scripts/run_synth.sh             # 两档 yosys 综合 + 锁存器扫描（均须无 latch 痕迹）
python3 -m harness.ec_parse          # 只跑对外核对（跨档向量相反/标注↔对拍一致/一次入账/隔离）
```

单独翻面命令：

```bash
# 空载同拍夹具：0=存转发（默认），1=直通
iverilog -g2012 -I rtl -Ptb_empty_collision.EMPTY_MODE=1 \
  -o data/runs/ec_cut.vvp rtl/fifo_mem.v rtl/fifo_ptr.v rtl/fifo_flags.v rtl/sync_fifo.v tb/tb_empty_collision.v
vvp data/runs/ec_cut.vvp
# 旧六场景在直通路径下
iverilog -g2012 -I rtl -Ptb_sync_fifo.EC_MODE=1 \
  -o data/runs/tb_sync_fifo_cut.vvp rtl/*.v tb/tb_sync_fifo.v
# 综合翻面（宏覆盖参数头默认值）
yosys -p "read_verilog -I rtl -DFIFO_EMPTY_COLLISION_MODE=1 rtl/fifo_mem.v rtl/fifo_ptr.v rtl/fifo_flags.v rtl/sync_fifo.v; hierarchy -check -top sync_fifo; proc; opt; memory; opt; stat"
```

对外门禁 `harness/ec_parse.py` 要求：两档 19 事件按 `(q,idx)` 对齐且 `same_vis` 向量
**逐位取反**；波形标注的 `VISIBLE/same/word` 与 `EC_EVENT` 字段逐条一致（打架即整笔错）；
每碰撞字 `delivery==1`、无重复 `(q,word)`；`iso=1` 且乙金丝雀始终 `EE`；`sim_cut.log` 含
`TB_PASS scenarios=6 ec_mode=1`。总评入口 `harness.suite.run_suite()` 与
`GET /api/empty-collision`、前端 `/empty-collision` 页把该门禁作为第六道合取门。

> 范围外：中途复位的软/硬变体、坏字占位不包含在本特性内。

