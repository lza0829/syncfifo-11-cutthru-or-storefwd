// Top-level synchronous queue: storage + pointers + occupancy lamps.
//
// Empty same-beat write+read collision policy is selected by
// EMPTY_COLLISION_MODE (see fifo_params.vh):
//   0 STORE_FORWARD : legacy body path, byte visible only on a later read.
//   1 CUT_THROUGH   : empty collision forwards wr_data to rd_data in the same
//                     beat and performs no body write / pointer accounting.
// The non-empty steady-state fill/drain datapath is untouched in both modes.
`include "fifo_params.vh"

module sync_fifo #(
    parameter integer DATA_W   = `FIFO_DATA_W,
    parameter integer DEPTH    = `FIFO_DEPTH,
    parameter integer ADDR_W   = `FIFO_ADDR_W,
    parameter integer AF_LEVEL = `FIFO_AF_LEVEL,
    parameter integer AE_LEVEL = `FIFO_AE_LEVEL,
    parameter integer EMPTY_COLLISION_MODE = `FIFO_EMPTY_COLLISION_MODE
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 wr_en,
    input  wire [DATA_W-1:0]    wr_data,
    input  wire                 rd_en,
    output wire [DATA_W-1:0]    rd_data,
    output wire                 full,
    output wire                 empty,
    output wire                 almost_full,
    output wire                 almost_empty,
    output wire [ADDR_W:0]      level
);
    wire [ADDR_W-1:0] wptr;
    wire [ADDR_W-1:0] rptr;
    wire              we;
    wire              ptr_full;
    wire              ptr_empty;
    wire [DATA_W-1:0] mem_rdata;

    // The cut-through collision fires ONLY on the genuinely empty beat where
    // an accepted write and a read are presented together. Any non-empty
    // cycle keeps the ordinary storage path exactly as before.
    wire ec_cut_fire = (EMPTY_COLLISION_MODE == `FIFO_EC_CUT_THROUGH)
                     && ptr_empty
                     && wr_en
                     && rd_en
                     && ~ptr_full;

    // In cut-through collision the byte is forwarded, not stored: suppress the
    // body write so the same word is never recorded as an enqueue.
    assign we = wr_en & ~ptr_full & ~ec_cut_fire;

    fifo_ptr #(
        .DEPTH(DEPTH),
        .ADDR_W(ADDR_W)
    ) u_ptr (
        .clk   (clk),
        .rst_n (rst_n),
        // Suppress pointer accounting for the bypassed collision so the byte
        // is neither pushed nor popped (count/level stay at zero).
        .push  (wr_en & ~ec_cut_fire),
        .pop   (rd_en & ~ec_cut_fire),
        .wptr  (wptr),
        .rptr  (rptr),
        .count (level),
        .full  (ptr_full),
        .empty (ptr_empty)
    );

    fifo_mem #(
        .DATA_W(DATA_W),
        .DEPTH (DEPTH),
        .ADDR_W(ADDR_W)
    ) u_mem (
        .clk   (clk),
        .we    (we),
        .waddr (wptr),
        .wdata (wr_data),
        .raddr (rptr),
        .rdata (mem_rdata)
    );

    // Same-beat read port: cut-through mux wins only for the empty collision;
    // otherwise the ordinary combinational body read drives rd_data.
    assign rd_data = ec_cut_fire ? wr_data : mem_rdata;

    fifo_flags #(
        .ADDR_W  (ADDR_W),
        .DEPTH   (DEPTH),
        .AF_LEVEL(AF_LEVEL),
        .AE_LEVEL(AE_LEVEL)
    ) u_flags (
        .level        (level),
        .full         (full),
        .empty        (empty),
        .almost_full  (almost_full),
        .almost_empty (almost_empty)
    );
endmodule
