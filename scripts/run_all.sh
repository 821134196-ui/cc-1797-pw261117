#!/usr/bin/env bash
# 一键交付流程：编译 -> 自检仿真 -> Yosys 综合(无锁存验证) -> 波形报告
# 用法：bash scripts/run_all.sh
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p sim synth

echo "=================================================================="
echo "[1/4] Icarus Verilog 编译（-Wall -g2012）"
echo "=================================================================="
iverilog -g2012 -Wall -o sim/sim.vvp rtl/sample_window_filter.v tb/tb_sample_window_filter.v

echo "=================================================================="
echo "[2/4] 运行自检仿真（80 拍定向场景 + 黄金模型）"
echo "=================================================================="
set +e
vvp sim/sim.vvp 2>&1 | tee sim/sim.log
SIM_RC=${PIPESTATUS[0]}
set -e
if [ "$SIM_RC" -ne 0 ] || ! grep -q '==== TEST PASSED ====' sim/sim.log; then
  echo "!! 仿真未通过，见 sim/sim.log" >&2
  exit 1
fi
grep -q '^PASS' sim/result.txt
echo "[sim] TEST PASSED：输出 $(grep -c '^' sim/handshake.txt | awk '{print $1-1}') 条握手；" \
     "窗外丢 $(grep -o 'drop_window   = *[0-9]*' sim/sim.log | grep -o '[0-9]*')，" \
     "溢出丢 $(grep -o 'drop_overflow = *[0-9]*' sim/sim.log | grep -o '[0-9]*')"

echo "[sim] 追加随机回归：RTL 与综合网表各 4000 拍（随机配置/反压）..."
if ! bash scripts/run_random.sh > sim/random_run.log 2>&1; then
  tail -40 sim/random_run.log
  echo "!! 随机回归失败" >&2
  exit 1
fi
grep -E 'RANDOM TEST PASSED|RANDOM SUMMARY|随机回归全部通过' sim/random_run.log | tail -6

echo "=================================================================="
echo "[3/4] Yosys 综合 + 锁存器检查"
echo "=================================================================="
yosys -s synth/synth.ys > synth/synth.log 2>&1
# 3a) stat 直方图中不得有 $latch 单元
if grep -q '\$latch' synth/synth.log; then
  echo "!! 综合统计中存在 \$latch 单元" >&2; exit 1
fi
# 3b) 网表文本中不得出现 latch
if grep -Ei 'latch' synth/sample_window_filter_synth.v; then
  echo "!! 综合网表中出现 latch" >&2; exit 1
fi
# 3c) 所有 always 块必须只对 posedge clk 敏感（无组合 always 推断锁存）
BAD_ALWAYS=$(grep -E 'always @\(' synth/sample_window_filter_synth.v | grep -v 'posedge clk' || true)
if [ -n "$BAD_ALWAYS" ]; then
  echo "!! 发现非时钟敏感 always，可能推断锁存：$BAD_ALWAYS" >&2; exit 1
fi
echo "[synth] 无 \$latch 单元；网表 always 块全部为 @(posedge clk)。触发器直方图："
grep -E '\$_DFF|\$latch|Number of cells' synth/synth.log | tail -12
grep -c 'No latch inferred' synth/synth.log | xargs echo "[synth] PROC_DLATCH 'No latch inferred' 条数:"

echo "=================================================================="
echo "[4/4] 生成 HTML/SVG/ASCII 波形报告并独立复核"
echo "=================================================================="
python3 -I scripts/build_wave_html.py

echo "=================================================================="
echo "全部完成。交付物："
echo "  waveform.html                          对照波形报告（浏览器打开）"
echo "  sim/wave.vcd                           GTKWave 全信号波形"
echo "  sim/waveform.svg / sim/waveform.txt     独立矢量波形 / ASCII 时间线"
echo "  sim/trace.csv / handshake.txt          逐拍轨迹 / 输出序号流"
echo "  synth/sample_window_filter_synth.v     综合网表（无锁存）"
echo "  synth/synth.log                        综合日志与单元统计"
echo "=================================================================="
