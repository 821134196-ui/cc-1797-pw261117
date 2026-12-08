# sample_window_filter — 半开采样窗事件过滤器（可综合 Verilog）

采样源每拍都可能送来一条带序号的事件且**不能被反压**。本设计用可综合 Verilog 实现：

- 按自由运行计数器 `cnt`（位宽参数化，自然绕回）判定事件是否落入**半开采样窗** `[start, end)`；
  正确处理普通区间、跨零绕回区间、`start==end` 空窗口、以及闭边 `start`（含）/开边 `end`（不含）；
- 窗口配置经 `cfg_wr` 锁存为 pending，**恰在计数器回到 0 的那拍生效**（`cnt==MAX` 的回零沿提交）；
  事件只在到达当拍判定一次，已进入 FIFO 的事件不会被后续配置重新判定；
- 深度 4 的 FWFT 环形 FIFO：下游连停 4 拍从空队列可无损收满 4 条；满队时同拍出入不算溢出；
  确实装不下时只丢新事件；**窗外丢弃**与**溢出丢弃**分别计数；
- 输出口为 valid/ready 流，下游常 ready 时每拍一条、序号保序；
- 全部时序逻辑为时钟触发、组合判定为纯函数，Yosys 综合确认**无 `$latch`、无锁存器推断**。

## 一键复现

```bash
bash scripts/run_all.sh      # 编译 -> 80 拍定向自检 -> Yosys 综合/锁存检查 -> 波形报告
bash scripts/run_random.sh     # 追加：RTL 与综合网表各 4000 拍随机回归
```

依赖：`iverilog`/`vvp`（Icarus Verilog 11）、`yosys`（0.23）、`python3`（仅标准库）。
仿真在仓库根目录运行，产物路径均为相对路径。

**主要交付物**

| 文件 | 说明 |
|---|---|
| `rtl/sample_window_filter.v` | 设计 RTL（Verilog-2001，参数 `CNT_W/SEQ_W/DEPTH/RST_WIN_*`） |
| `tb/tb_sample_window_filter.v` | 80 拍定向自检 TB（内建黄金模型 + 期望序号表，产出 VCD/CSV） |
| `tb/tb_random.v` | 端口级随机回归 TB（4000 拍，可同时对 RTL 和综合网表运行） |
| `waveform.html` | **交付波形报告**：内嵌 SVG 时序图（配置切换/积压/序号对照）+ 对账清单，浏览器直接打开 |
| `sim/wave.vcd` | 全信号 VCD，`gtkwave sim/wave.vcd` 查看 |
| `sim/waveform.svg` / `sim/waveform.txt` | 独立矢量波形 / ASCII 逐拍时间线 |
| `sim/trace.csv` | 80 拍逐拍轨迹（计数、生效/ pending 窗口、判定、握手、计数） |
| `sim/handshake.txt` | 每次输出握手的 `beat,seq` |
| `sim/sim.log` / `sim/result.txt` | 定向仿真日志与 PASS/FAIL |
| `sim/random_rtl.log` / `sim/random_gate.log` | 随机回归（RTL / 综合网表）日志 |
| `synth/synth.ys` | Yosys 综合脚本（synth→techmap→dfflegalize→check→stat→write_verilog） |
| `synth/sample_window_filter_synth.v` | 综合网表（扁平化优化 + 触发器/门） |
| `synth/synth.log` | 综合日志与单元统计（含 `No latch inferred` 证据） |
| `scripts/build_wave_html.py` | 由 trace 生成 HTML/SVG/TXT 并做 12 项独立复核 |

## 接口

```verilog
sample_window_filter #(
  .CNT_W(8),          // 计数器位宽；TB 定向场景用 4（16 拍绕回，波形紧凑）
  .SEQ_W(16),         // 事件序号位宽
  .DEPTH(4),          // FIFO 深度（需求固定 4；支持 >=2 的任意值）
  .RST_WIN_START(0),  // 复位后 active/pending 窗口
  .RST_WIN_END  (255) // 默认 [0,255)（CNT_W=8）
) dut (
  clk, rst_n,                 // 同步低复位
  in_valid, in_seq,           // 源事件：每拍至多一条；无 in_ready，源永不被反压
  cfg_wr, cfg_start, cfg_end, // 配置写入脉冲 + 新窗口端点
  cnt, win_start, win_end,    // 观测：当前计数器 / 当前生效窗口
  out_valid, out_seq, out_ready, // FWFT 输出流（首字直出，valid/ready 握手）
  drop_window_cnt,            // 窗外丢弃累计（32b）
  drop_overflow_cnt,          // 窗内但 FIFO 装不下的新事件丢弃累计（32b）
  fifo_count                  // 当前占用 0..DEPTH
);
```

## 窗口语义（圆环上的半开区间）

设当前计数器值 `c`、生效窗口 `[s,e)`：

| 配置 | 判定 | 边界行为 |
|---|---|---|
| `s < e` | `s <= c && c < e` | `c==s` 闭边**接收**；`c==e` 开边**丢弃** |
| `s > e` | `c >= s || c < e` | 窗口跨过计数器零点（绕回）；`c==s` 接收、`c==e` 丢弃 |
| `s == e` | 恒假 | **空窗口**，所有事件计窗外丢弃 |

计数器为 `CNT_W` 位无符号加法，`cnt_r + 1` 自然按 `2^CNT_W` 绕回（`CNT_W=4` 时每 16 拍回零）。

**配置生效时序**：`cfg_wr` 当拍把 `cfg_*` 锁入 `pend_*`；在 `cnt=={CNT_W{1'b1}}`（最后一个计数值）
的时钟沿，`win_* <= cfg_wr ? cfg_* : pend_*`。因此新窗口在**下一拍 `cnt==0` 的那一拍**开始用于判定；
若写入恰好与回零同拍，也直接采用新配置，不丢写。复位后 active=pending=`RST_WIN_*`。

## FIFO 与丢弃判定

- 环形缓冲 `mem[0:DEPTH-1]` + 读写指针 + 占用计数 `count_r`（0..4）；输出为 FWFT：
  `out_valid = (count!=0)`，`out_seq = mem[rd_ptr]`（组合读）。
- 每拍：`pop = out_valid && out_ready`；
  `room = (count < DEPTH) || pop`；
  `push = in_valid && hit && room`；
  `ovf_drop = in_valid && hit && !room`；
  `win_drop = in_valid && !hit`。
- 满队（count=4）且同拍 pop 时 `room=1`，push 与 pop 在同一时钟沿完成、占用保持 4，
  **不产生溢出计数**；环形指针回绕到同一槽位时，输出在沿前组合读到旧队首，写入在 NBA 后生效，
  同拍出入正确。
- 满队且无 pop 时，窗内新事件 `ovf_drop=1` 且不入队——只丢新事件，队列中旧事件不受影响。
- 两个 32 位计数器各自独立累计。

## 波形怎么看（`waveform.html` / `sim/wave.vcd`）

定向 TB 用 `CNT_W=4`，80 拍、每拍一条事件且 `in_seq == beat`，五个 16 拍阶段对应五次窗口配置：

| 拍 | 生效窗口 | 关键情节 |
|---|---|---|
| 0–15 | A `[2,12)`（复位默认） | b0/1 窗外丢 seq0/1；**b2–5 下游连停 4 拍，空队收下 seq2..5，count 1→4**；b6–11 满队同拍出入，恢复输出 seq2..7 且溢出恒 0；b12 恰为开边 12，seq12 窗外丢 |
| 16–31 | B `[12,4)` 绕回（b0 写入，b15 回零沿提交） | b16 在 `cnt=0` 新窗生效，seq16..19 命中；b20 `cnt=4==end` 丢 seq20；b28 `cnt=12==start` 闭边命中 seq28；b28–31 ready=0 填满 seq28..31 |
| 32–47 | C `[0,8)`（b24 写入，b31 提交） | **b32/33 满队无弹出，真溢出丢 seq32/33（overflow=2）**；b34–37 同拍出入输出 28..31、换入 34..37；b40 `cnt=8==end` 丢 seq40 并写入空窗 D |
| 48–63 | D `[5,5)` 空窗（b40 写入，b47 提交） | 16 条 seq48..63 全部窗外丢弃，FIFO 空 |
| 64–79 | E `[0,15)`（b56 写入，b63 提交） | b64 入队 seq64；**b65–79 输出口每拍一条 seq64..78（连续 15 条）**；b79 `cnt=15==end` 丢 seq79 同时输出队尾 seq78 |

`waveform.html` 的 SVG 轨依次为：拍号 / `cnt` / 生效窗口色块 / `cfg_wr`（①–④ 写入徽章）/
`in_seq`（绿=接收、灰删除线=窗外丢、橙粗=溢出丢）/ `hit` / `out_ready` / `out_valid` /
输出握手序号芯片 / `push` / `pop` / `fifo_count` 柱 / 两类累计计数阶跃 / 阶段标注；
红色虚线即四次 `cnt` 回零的配置生效边界。

**对账结果（TB 黄金模型 + Python 独立复核 + 日志三方一致）**：

- 80 条输入 = 输出 39（`2..11, 16..19, 28..31, 34..39, 64..78`）+ 窗外丢 39
  （`0..1, 12..15, 20..27, 40..47, 48..63, 79`）+ 溢出丢 2（`32,33`）；
- 结束时 FIFO 残留 0，两个计数分别为 39 / 2；TB 打印 `==== TEST PASSED ====`。

## 额外验证

- **随机回归**（`tb/tb_random.v`，固定种子 `0xC0FFEE01`，4000 拍、约 15 个 256 计数周期）：
  随机 valid（~7/8）、随机 ready（~62%）、随机配置（含空窗/绕回/端点偏置）与强制 6/10/4/21 拍长停；
  黄金两级配置模型逐拍比对 `cnt/win_*` 端口、队列顺序与计数。
  同一份 TB 分别编译 RTL 与 Yosys 网表，结果完全相同：`source_events=3522 handshakes=619`，
  均打印 `RANDOM TEST PASSED`、零 ERROR（见 `sim/random_rtl.log`、`sim/random_gate.log`）。
- **综合无锁存**：Yosys 0.23 `synth -top sample_window_filter` + `techmap` + `dfflegalize` 后
  stat 单元直方图含 177 个 `$_DFF_P_` 等触发器、**无 `$latch`**；`PROC_DLATCH` 对组合函数
  报告 `No latch inferred`；写出网表中 177 个 `always` 全部为 `@(posedge clk)`，无其他敏感表。
  `scripts/run_all.sh` 对这三点做了自动断言。

## 目录结构

```
rtl/sample_window_filter.v        设计
tb/tb_sample_window_filter.v      定向自检 + 波形轨迹
tb/tb_random.v                    随机/网表回归
scripts/run_all.sh                全流程（编译/仿真/综合/报告）
scripts/run_random.sh             随机回归（RTL + 网表）
scripts/build_wave_html.py        trace -> waveform.html / svg / txt + 复核
synth/synth.ys                    Yosys 脚本
sim/                              仿真产物（vvp、vcd、csv、日志、随机日志）
waveform.html                     交付波形报告（根目录）
```

设计不依赖任何厂商原语或时钟域交叉，单时钟、同步复位，可直接用于 FPGA/ASIC 综合；
仿真与综合均在上述开源工具链下完成。
