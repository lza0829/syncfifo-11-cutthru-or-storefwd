#!/bin/sh
set -e
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/data/runs"
mkdir -p "$OUT"
cd "$ROOT"

# Gear 0 (default): store-and-forward empty-collision path -> synth.log
yosys -Q -p "
  read_verilog -I rtl rtl/fifo_mem.v rtl/fifo_ptr.v rtl/fifo_flags.v rtl/sync_fifo.v
  hierarchy -check -top sync_fifo
  proc; opt; fsm; opt; memory; opt
  check -assert
  stat
" 2>&1 | tee "$OUT/synth.log"

# Gear 1 (path flipped): cut-through empty-collision path -> synth_cut.log
# The -D macro overrides the header default (FIFO_EMPTY_COLLISION_MODE=1).
yosys -Q -p "
  read_verilog -I rtl -DFIFO_EMPTY_COLLISION_MODE=1 rtl/fifo_mem.v rtl/fifo_ptr.v rtl/fifo_flags.v rtl/sync_fifo.v
  hierarchy -check -top sync_fifo
  proc; opt; fsm; opt; memory; opt
  check -assert
  stat
" 2>&1 | tee "$OUT/synth_cut.log"

scan_latch() {
  L="$1"
  if grep -E "\\$_DLATCH|\\$dlatch" "$L" >/dev/null 2>&1; then
    echo "SYNTH_FAIL latch_markers_present $L" | tee -a "$OUT/synth.log"
    return 1
  fi
  # Positive latch wording without an explicit zero-latch excuse.
  if grep -Ei "inferred latch|latches were inferred" "$L" >/dev/null 2>&1; then
    echo "SYNTH_FAIL inferred_latch_wording $L" | tee -a "$OUT/synth.log"
    return 1
  fi
  return 0
}

scan_latch "$OUT/synth.log"
scan_latch "$OUT/synth_cut.log"

echo "SYNTH_PASS no_latch_markers modes=store_forward=0,cut_through=1" | tee -a "$OUT/synth.log"
