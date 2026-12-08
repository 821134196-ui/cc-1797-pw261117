#!/usr/bin/env bash
# 随机回归：同一端口级 TB 分别对 RTL 和 Yosys 综合网表跑 4000 拍。
# 用法：bash scripts/run_random.sh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p sim

run_one() {
  local name="$1"; shift
  local src="$1"; shift
  echo "=================================================================="
  echo "随机回归 [$name]：$src"
  echo "=================================================================="
  iverilog -g2012 -Wall -o "sim/rand_${name}.vvp" "$src" tb/tb_random.v
  set +e
  vvp "sim/rand_${name}.vvp" 2>&1 | tee "sim/random_${name}.log"
  local rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ] || ! grep -q '==== RANDOM TEST PASSED ====' "sim/random_${name}.log"; then
    echo "!! 随机回归 [$name] 失败，见 sim/random_${name}.log" >&2
    exit 1
  fi
  if grep -q '^ERROR' "sim/random_${name}.log"; then
    echo "!! 随机回归 [$name] 日志含 ERROR" >&2
    exit 1
  fi
  grep 'RANDOM SUMMARY' "sim/random_${name}.log"
}

run_one rtl  rtl/sample_window_filter.v
run_one gate synth/sample_window_filter_synth.v

echo "=================================================================="
echo "随机回归全部通过：RTL 与综合网表各 4000 拍，黄金模型逐拍一致。"
echo "=================================================================="
