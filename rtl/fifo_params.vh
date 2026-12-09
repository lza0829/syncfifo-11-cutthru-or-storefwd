// Shared sizing for the synchronous queue stack.
`ifndef FIFO_PARAMS_VH
`define FIFO_PARAMS_VH
`define FIFO_DATA_W   8
`define FIFO_DEPTH    16
`define FIFO_ADDR_W   4
`define FIFO_AF_LEVEL 12
`define FIFO_AE_LEVEL 4

// Empty-queue write/read collision policy (the "empty same-beat" path).
//   0 = store-and-forward (存转发, legacy default): the collision beat does
//       not expose the new byte on rd_data; the write lands in the body and a
//       later read returns it exactly once.
//   1 = cut-through (直通): while empty and wr_en & rd_en collide in one beat,
//       rd_data is driven by wr_data in that same beat; the byte bypasses the
//       body and no push/pop is booked (single accounting).
// The value can be flipped at elaboration/synthesis time, e.g.
//   iverilog -Ptb_empty_collision.EMPTY_MODE=1 ...
//   yosys read_verilog -DFIFO_EMPTY_COLLISION_MODE=1 ...
`define FIFO_EC_STORE_FORWARD 0
`define FIFO_EC_CUT_THROUGH   1
`ifndef FIFO_EMPTY_COLLISION_MODE
`define FIFO_EMPTY_COLLISION_MODE `FIFO_EC_STORE_FORWARD
`endif
`endif
