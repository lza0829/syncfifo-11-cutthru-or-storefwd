#!/bin/sh
set -e
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/data/runs"
mkdir -p "$OUT"
cd "$ROOT"

RTL="rtl/fifo_mem.v rtl/fifo_ptr.v rtl/fifo_flags.v rtl/sync_fifo.v"

iverilog -g2012 -I rtl -o "$OUT/tb_sync_fifo.vvp" \
  $RTL tb/tb_sync_fifo.v
vvp "$OUT/tb_sync_fifo.vvp" | tee "$OUT/sim.log"
grep -q "TB_PASS" "$OUT/sim.log"

iverilog -g2012 -I rtl -o "$OUT/tb_level_marks.vvp" \
  $RTL tb/tb_level_marks.v
vvp "$OUT/tb_level_marks.vvp" | tee "$OUT/marks.log"
grep -q "MARKS_PASS" "$OUT/marks.log"

# Empty same-beat collision: both gears (store-forward + cut-through),
# dual queues A/B isolation, once-only accounting, opposite visibility.
sh "$ROOT/scripts/run_empty_collision.sh"

# Carry the collision markers and the external consistency verdict onto the
# main waveform-excerpt log so the 波形节选 surface and the 对拍 view share
# exactly the same same-beat visibility verdict.
{
  echo "---- EMPTY SAME-BEAT COLLISION (dual gear) ----"
  cat "$OUT/empty_collision.log"
  PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}" python3 -m harness.ec_parse 2>&1 || true
} >> "$OUT/sim.log"

echo "SIM_SUITE_PASS" | tee -a "$OUT/sim.log"
