`timescale 1ns/1ps
`include "../rtl/fifo_params.vh"

// ============================================================================
// tb_empty_collision.v
// 空载同拍（空队列上 write 与 read 撞在同一拍）双档夹具。
//
//   EMPTY_MODE = 0 -> 存转发 STORE_FORWARD（默认/旧路径）：
//                    碰撞当拍读口看不到新字节；当拍写入入体，之后的读才见到。
//   EMPTY_MODE = 1 -> 直通 CUT_THROUGH（路径翻面）：
//                    碰撞当拍读口必须等于当拍写入；该字节旁路、不入体、
//                    不记一次入队+出队，全流程只入账一次。
//
// 同一套节拍序列在两档各重打一次；两档的“当拍可见性”向量必须整段相反，
// 由 harness/ec_parse.py 对外核对。
//
// 队列甲(A)/队列乙(B) 是两个独立 DUT、两套独立记分板：甲的空载同拍不得把
// 字串进乙的对拍（含乙非空在位的隔离金丝雀）。连续多次空载同拍每个碰撞字
// 只允许在模式正确的检查点被交付一次；碰撞连试之间穿插非空稳态灌排段。
//
// 产物（相对仿真 cwd=/workspace）：
//   data/runs/ec_store.log / ec_cut.log   仿真日志（EC_EVENT/[WAVE_MARK]）
//   data/runs/ec_wave_store.txt / ec_wave_cut.txt  带标注的波形节选
//   data/runs/ec_store.vcd / ec_cut.vcd   波形
// ============================================================================
module tb_empty_collision #(
    parameter integer EMPTY_MODE = `FIFO_EC_STORE_FORWARD
);
    localparam integer DATA_W = `FIFO_DATA_W;
    localparam integer DEPTH  = `FIFO_DEPTH;
    localparam integer ADDR_W = `FIFO_ADDR_W;

    reg              clk;
    reg              rst_n;

    // ---------------- 队列甲 (A) ----------------
    reg               a_wr_en;
    reg [DATA_W-1:0]  a_wr_data;
    reg               a_rd_en;
    wire [DATA_W-1:0] a_rd_data;
    wire              a_full, a_empty, a_af, a_ae;
    wire [ADDR_W:0]   a_level;

    // ---------------- 队列乙 (B) ----------------
    reg               b_wr_en;
    reg [DATA_W-1:0]  b_wr_data;
    reg               b_rd_en;
    wire [DATA_W-1:0] b_rd_data;
    wire              b_full, b_empty, b_af, b_ae;
    wire [ADDR_W:0]   b_level;

    sync_fifo #(
        .DATA_W(DATA_W),
        .DEPTH(DEPTH),
        .ADDR_W(ADDR_W),
        .AF_LEVEL(`FIFO_AF_LEVEL),
        .AE_LEVEL(`FIFO_AE_LEVEL),
        .EMPTY_COLLISION_MODE(EMPTY_MODE)
    ) dut_q_a (
        .clk(clk), .rst_n(rst_n),
        .wr_en(a_wr_en), .wr_data(a_wr_data),
        .rd_en(a_rd_en), .rd_data(a_rd_data),
        .full(a_full), .empty(a_empty),
        .almost_full(a_af), .almost_empty(a_ae), .level(a_level)
    );

    sync_fifo #(
        .DATA_W(DATA_W),
        .DEPTH(DEPTH),
        .ADDR_W(ADDR_W),
        .AF_LEVEL(`FIFO_AF_LEVEL),
        .AE_LEVEL(`FIFO_AE_LEVEL),
        .EMPTY_COLLISION_MODE(EMPTY_MODE)
    ) dut_q_b (
        .clk(clk), .rst_n(rst_n),
        .wr_en(b_wr_en), .wr_data(b_wr_data),
        .rd_en(b_rd_en), .rd_data(b_rd_data),
        .full(b_full), .empty(b_empty),
        .almost_full(b_af), .almost_empty(b_ae), .level(b_level)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // ---------------- per-queue scoreboards / audit arrays ----------------
    reg [DATA_W-1:0] exp_a [0:4095];
    reg [DATA_W-1:0] exp_b [0:4095];
    integer a_head, a_tail, a_count;
    integer b_head, b_tail, b_count;

    integer errors;
    integer events_a, events_b;
    integer coll_set_a [0:255];   // collision word values driven on A
    integer coll_set_b [0:255];   // collision word values driven on B
    integer delivery_a [0:255];   // exactly-once delivery count per A word
    integer delivery_b [0:255];   // exactly-once delivery count per B word

    integer wf_fd;
    integer k;

    // ------------------------------------------------------------------
    // Normal single-direction push (steady path; mirrors tb_sync_fifo).
    // ------------------------------------------------------------------
    task automatic q_push(input integer q, input [7:0] d);
        begin
            @(posedge clk);
            #1;
            if (q == 1) begin
                if (a_full) begin
                    $display("EC_FAIL q=A push while full d=%02h", d);
                    errors = errors + 1;
                    a_wr_en = 1'b0;
                end else begin
                    a_wr_data = d;
                    a_wr_en   = 1'b1;
                    @(posedge clk);
                    #1;
                    a_wr_en = 1'b0;
                    exp_a[a_tail] = d;
                    a_tail = a_tail + 1;
                    a_count = a_count + 1;
                end
            end else begin
                if (b_full) begin
                    $display("EC_FAIL q=B push while full d=%02h", d);
                    errors = errors + 1;
                    b_wr_en = 1'b0;
                end else begin
                    b_wr_data = d;
                    b_wr_en   = 1'b1;
                    @(posedge clk);
                    #1;
                    b_wr_en = 1'b0;
                    exp_b[b_tail] = d;
                    b_tail = b_tail + 1;
                    b_count = b_count + 1;
                end
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Normal ordered pop with scoreboard check (steady path).
    // ------------------------------------------------------------------
    task automatic q_pop_check(input integer q);
        reg [7:0] saw;
        begin
            @(posedge clk);
            #1;
            if (q == 1) begin
                if (a_empty) begin
                    $display("EC_FAIL q=A unexpected empty pop");
                    errors = errors + 1;
                    a_rd_en = 1'b0;
                end else begin
                    saw = a_rd_data;
                    a_rd_en = 1'b1;
                    @(posedge clk);
                    #1;
                    a_rd_en = 1'b0;
                    if (saw !== exp_a[a_head]) begin
                        $display("EC_FAIL q=A pop mismatch got=%02h exp=%02h",
                                 saw, exp_a[a_head]);
                        errors = errors + 1;
                    end
                    a_head = a_head + 1;
                    a_count = a_count - 1;
                end
            end else begin
                if (b_empty) begin
                    $display("EC_FAIL q=B unexpected empty pop");
                    errors = errors + 1;
                    b_rd_en = 1'b0;
                end else begin
                    saw = b_rd_data;
                    b_rd_en = 1'b1;
                    @(posedge clk);
                    #1;
                    b_rd_en = 1'b0;
                    if (saw !== exp_b[b_head]) begin
                        $display("EC_FAIL q=B pop mismatch got=%02h exp=%02h",
                                 saw, exp_b[b_head]);
                        errors = errors + 1;
                    end
                    b_head = b_head + 1;
                    b_count = b_count - 1;
                end
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Non-empty simultaneous push+pop batch (steady same-beat ordering).
    // The queue is guaranteed non-empty on entry; the collision bypass must
    // never fire here.
    // ------------------------------------------------------------------
    task automatic q_both_nonempty(input integer q, input [7:0] d);
        reg [7:0] saw;
        begin
            @(posedge clk);
            #1;
            if (q == 1) begin
                a_wr_data = d;
                a_wr_en   = ~a_full;
                a_rd_en   = ~a_empty;
                if (a_wr_en) begin
                    exp_a[a_tail] = d;
                    a_tail = a_tail + 1;
                    a_count = a_count + 1;
                end
                if (a_rd_en) begin
                    saw = a_rd_data;
                    if (saw !== exp_a[a_head]) begin
                        $display("EC_FAIL q=A nonempty-both mismatch got=%02h exp=%02h",
                                 saw, exp_a[a_head]);
                        errors = errors + 1;
                    end
                    a_head = a_head + 1;
                    a_count = a_count - 1;
                end else begin
                    $display("EC_FAIL q=A nonempty-both expected a readable head");
                    errors = errors + 1;
                end
                @(posedge clk);
                #1;
                a_wr_en = 1'b0;
                a_rd_en = 1'b0;
            end else begin
                b_wr_data = d;
                b_wr_en   = ~b_full;
                b_rd_en   = ~b_empty;
                if (b_wr_en) begin
                    exp_b[b_tail] = d;
                    b_tail = b_tail + 1;
                    b_count = b_count + 1;
                end
                if (b_rd_en) begin
                    saw = b_rd_data;
                    if (saw !== exp_b[b_head]) begin
                        $display("EC_FAIL q=B nonempty-both mismatch got=%02h exp=%02h",
                                 saw, exp_b[b_head]);
                        errors = errors + 1;
                    end
                    b_head = b_head + 1;
                    b_count = b_count - 1;
                end else begin
                    $display("EC_FAIL q=B nonempty-both expected a readable head");
                    errors = errors + 1;
                end
                @(posedge clk);
                #1;
                b_wr_en = 1'b0;
                b_rd_en = 1'b0;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // ec_round: ONE empty same-beat collision with the UNIFORM two-step
    // protocol used in BOTH gears (identical cycle schedule):
    //   step 1 collision beat : drive wr+rd together while empty, sample the
    //                           canonical same-beat read port (2ns settle).
    //   capture edge           : DUT samples the collision controls.
    //   step 2 later read beat : one ordinary aligned read sample + pop edge.
    // In CUT gear the word is delivered at step 1 and must not reappear at
    // step 2; in STORE gear step 1 must not show it and step 2 delivers it.
    // ------------------------------------------------------------------
    task automatic ec_round(input integer q, input integer idx, input [7:0] d);
        reg [7:0] same_val;
        reg [7:0] later_val;
        reg [7:0] other_same;
        reg [7:0] other_later;
        integer   same_vis;
        integer   later_hit;
        integer   iso_ok;
        integer   cpre, cpost, lpost;
        integer   exp_vis;
        integer   push_book;
        integer   pop_book;
        reg [47:0]  policy;
        reg [63:0]  note;
        begin
            exp_vis  = (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) ? 1 : 0;
            policy   = (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) ? "CUT" : "STORE";
            note     = (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) ? "bypass" : "store-later";
            same_vis = 0;
            later_hit = 0;
            iso_ok = 1;
            push_book = 0;
            pop_book = 0;

            // ---------------- step 1: collision beat ----------------
            @(posedge clk);
            #1;
            if (q == 1) begin
                if (a_level != 0 || a_empty !== 1'b1) begin
                    $display("EC_FAIL q=A idx=%0d pre-collision not empty level=%0d empty=%b",
                             idx, a_level, a_empty);
                    errors = errors + 1;
                end
                coll_set_a[d] = 1;

                a_wr_data = d;
                a_wr_en   = 1'b1;
                a_rd_en   = 1'b1;
                #2;  // settle the combinational read mux / body read

                same_val    = a_rd_data;
                other_same  = b_rd_data;
                same_vis    = (same_val === d) ? 1 : 0;
                cpre        = a_level;

                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=A stage=COLLISION_SAME idx=%0d wr_en=1 wd=%02h rd_en=1 rd_data=%02h empty=%b level=%0d | <<< EMPTY_COLLISION same_beat_visible=%0d mode=%0d word=%02h",
                        $time, idx, d, same_val, a_empty, a_level,
                        same_vis, EMPTY_MODE, d);
                $display("[WAVE_MARK] mode=%0d q=A idx=%0d t=%0d EMPTY_COLLISION word=%02h same_beat_rd=%02h VISIBLE=%0d mode_policy=%s",
                         EMPTY_MODE, idx, $time, d, same_val, same_vis, policy);

                // collision capture edge
                @(posedge clk);
                #1;
                cpost = a_level;
                a_wr_en = 1'b0;
                a_rd_en = 1'b0;
                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=A stage=POST_COLL_EDGE idx=%0d rd_data=%02h empty=%b level=%0d | after collision capture",
                        $time, idx, a_rd_data, a_empty, a_level);

                if (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) begin
                    if (cpost !== 0 || a_empty !== 1'b1) begin
                        $display("EC_FAIL q=A idx=%0d cut collision changed state level=%0d empty=%b",
                                 idx, cpost, a_empty);
                        errors = errors + 1;
                    end
                end else begin
                    if (cpost !== 1 || a_empty !== 1'b0) begin
                        $display("EC_FAIL q=A idx=%0d store collision post-edge level=%0d empty=%b",
                                 idx, cpost, a_empty);
                        errors = errors + 1;
                    end
                    // Scoreboard books exactly one enqueue for the stored byte.
                    exp_a[a_tail] = d;
                    a_tail = a_tail + 1;
                    a_count = a_count + 1;
                    push_book = 1;
                end

                // ---------------- step 2: uniform later read ----------------
                @(posedge clk);
                #1;
                later_val   = a_rd_data;
                other_later = b_rd_data;
                a_rd_en     = 1'b1;
                #1;
                @(posedge clk);
                #1;
                a_rd_en = 1'b0;
                lpost = a_level;
                later_hit = (later_val === d) ? 1 : 0;

                if (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) begin
                    // The bypassed byte must never come back on a later read.
                    if (later_hit == 1) begin
                        $display("EC_FAIL q=A idx=%0d cut word=%02h reappeared on later read rd=%02h (duplicate accounting)",
                                 idx, d, later_val);
                        errors = errors + 1;
                    end
                    if (lpost != 0) begin
                        $display("EC_FAIL q=A idx=%0d cut later-read left level=%0d", idx, lpost);
                        errors = errors + 1;
                    end
                    if (same_vis == 1)
                        delivery_a[d] = delivery_a[d] + 1;  // single same-beat delivery
                end else begin
                    if (later_hit != 1) begin
                        $display("EC_FAIL q=A idx=%0d store later read got=%02h exp=%02h",
                                 idx, later_val, d);
                        errors = errors + 1;
                    end
                    if (later_val !== exp_a[a_head]) begin
                        $display("EC_FAIL q=A idx=%0d scoreboard head=%02h later=%02h",
                                 idx, exp_a[a_head], later_val);
                        errors = errors + 1;
                    end
                    a_head = a_head + 1;
                    a_count = a_count - 1;
                    if (lpost != 0) begin
                        $display("EC_FAIL q=A idx=%0d store after later read level=%0d", idx, lpost);
                        errors = errors + 1;
                    end
                    delivery_a[d] = delivery_a[d] + 1;      // single later delivery
                    pop_book = 1;
                end

                // Polarity of the canonical same-beat sample must match gear.
                if (same_vis !== exp_vis) begin
                    $display("EC_FAIL q=A idx=%0d same-beat visibility=%0d expected=%0d",
                             idx, same_vis, exp_vis);
                    errors = errors + 1;
                end
                if (EMPTY_MODE == `FIFO_EC_STORE_FORWARD && same_val === d) begin
                    $display("EC_FAIL q=A idx=%0d store gear leaked new word on same beat", idx);
                    errors = errors + 1;
                end

                // Isolation: B's read port at this beat must never carry A's
                // collision words (neither the set nor this exact word).
                if (coll_set_a[other_same] == 1 || coll_set_a[other_later] == 1 ||
                    other_same === d || other_later === d)
                    iso_ok = 0;
                if (iso_ok == 0) begin
                    $display("EC_FAIL q=A idx=%0d cross-queue contamination: B same=%02h later=%02h Aword=%02h",
                             idx, other_same, other_later, d);
                    errors = errors + 1;
                end

                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=A stage=LATER_READ idx=%0d rd_data=%02h later_hit=%0d level=%0d deliveries_word=%0d | note=%s",
                        $time, idx, later_val, later_hit, lpost, delivery_a[d], note);
                $display("[WAVE_MARK] mode=%0d q=A idx=%0d t=%0d later_rd=%02h LATER_HIT=%0d delivery=%0d iso=%0d",
                         EMPTY_MODE, idx, $time, later_val, later_hit, delivery_a[d], iso_ok);
                $display("EC_EVENT mode=%0d q=1 idx=%0d word=%02h same=%02h later=%02h same_vis=%0d later_hit=%0d cpre=%0d cpost=%0d lpost=%0d policy=%s push=%0d pop=%0d iso=%0d",
                         EMPTY_MODE, idx, d, same_val, later_val, same_vis, later_hit,
                         cpre, cpost, lpost, policy, push_book, pop_book, iso_ok);
                events_a = events_a + 1;
            end else begin
                // ---------------- q == 2 : Queue B (symmetric) ----------------
                if (b_level != 0 || b_empty !== 1'b1) begin
                    $display("EC_FAIL q=B idx=%0d pre-collision not empty level=%0d empty=%b",
                             idx, b_level, b_empty);
                    errors = errors + 1;
                end
                coll_set_b[d] = 1;

                b_wr_data = d;
                b_wr_en   = 1'b1;
                b_rd_en   = 1'b1;
                #2;

                same_val    = b_rd_data;
                other_same  = a_rd_data;
                same_vis    = (same_val === d) ? 1 : 0;
                cpre        = b_level;

                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=B stage=COLLISION_SAME idx=%0d wr_en=1 wd=%02h rd_en=1 rd_data=%02h empty=%b level=%0d | <<< EMPTY_COLLISION same_beat_visible=%0d mode=%0d word=%02h",
                        $time, idx, d, same_val, b_empty, b_level,
                        same_vis, EMPTY_MODE, d);
                $display("[WAVE_MARK] mode=%0d q=B idx=%0d t=%0d EMPTY_COLLISION word=%02h same_beat_rd=%02h VISIBLE=%0d mode_policy=%s",
                         EMPTY_MODE, idx, $time, d, same_val, same_vis, policy);

                @(posedge clk);
                #1;
                cpost = b_level;
                b_wr_en = 1'b0;
                b_rd_en = 1'b0;
                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=B stage=POST_COLL_EDGE idx=%0d rd_data=%02h empty=%b level=%0d | after collision capture",
                        $time, idx, b_rd_data, b_empty, b_level);

                if (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) begin
                    if (cpost !== 0 || b_empty !== 1'b1) begin
                        $display("EC_FAIL q=B idx=%0d cut collision changed state level=%0d empty=%b",
                                 idx, cpost, b_empty);
                        errors = errors + 1;
                    end
                end else begin
                    if (cpost !== 1 || b_empty !== 1'b0) begin
                        $display("EC_FAIL q=B idx=%0d store collision post-edge level=%0d empty=%b",
                                 idx, cpost, b_empty);
                        errors = errors + 1;
                    end
                    exp_b[b_tail] = d;
                    b_tail = b_tail + 1;
                    b_count = b_count + 1;
                    push_book = 1;
                end

                @(posedge clk);
                #1;
                later_val   = b_rd_data;
                other_later = a_rd_data;
                b_rd_en     = 1'b1;
                #1;
                @(posedge clk);
                #1;
                b_rd_en = 1'b0;
                lpost = b_level;
                later_hit = (later_val === d) ? 1 : 0;

                if (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) begin
                    if (later_hit == 1) begin
                        $display("EC_FAIL q=B idx=%0d cut word=%02h reappeared on later read rd=%02h (duplicate accounting)",
                                 idx, d, later_val);
                        errors = errors + 1;
                    end
                    if (lpost != 0) begin
                        $display("EC_FAIL q=B idx=%0d cut later-read left level=%0d", idx, lpost);
                        errors = errors + 1;
                    end
                    if (same_vis == 1)
                        delivery_b[d] = delivery_b[d] + 1;
                end else begin
                    if (later_hit != 1) begin
                        $display("EC_FAIL q=B idx=%0d store later read got=%02h exp=%02h",
                                 idx, later_val, d);
                        errors = errors + 1;
                    end
                    if (later_val !== exp_b[b_head]) begin
                        $display("EC_FAIL q=B idx=%0d scoreboard head=%02h later=%02h",
                                 idx, exp_b[b_head], later_val);
                        errors = errors + 1;
                    end
                    b_head = b_head + 1;
                    b_count = b_count - 1;
                    if (lpost != 0) begin
                        $display("EC_FAIL q=B idx=%0d store after later read level=%0d", idx, lpost);
                        errors = errors + 1;
                    end
                    delivery_b[d] = delivery_b[d] + 1;
                    pop_book = 1;
                end

                if (same_vis !== exp_vis) begin
                    $display("EC_FAIL q=B idx=%0d same-beat visibility=%0d expected=%0d",
                             idx, same_vis, exp_vis);
                    errors = errors + 1;
                end
                if (EMPTY_MODE == `FIFO_EC_STORE_FORWARD && same_val === d) begin
                    $display("EC_FAIL q=B idx=%0d store gear leaked new word on same beat", idx);
                    errors = errors + 1;
                end

                if (coll_set_b[other_same] == 1 || coll_set_b[other_later] == 1 ||
                    other_same === d || other_later === d)
                    iso_ok = 0;
                if (iso_ok == 0) begin
                    $display("EC_FAIL q=B idx=%0d cross-queue contamination: A same=%02h later=%02h Bword=%02h",
                             idx, other_same, other_later, d);
                    errors = errors + 1;
                end

                if (wf_fd != 0)
                    $fdisplay(wf_fd,
                        "T=%0d q=B stage=LATER_READ idx=%0d rd_data=%02h later_hit=%0d level=%0d deliveries_word=%0d | note=%s",
                        $time, idx, later_val, later_hit, lpost, delivery_b[d], note);
                $display("[WAVE_MARK] mode=%0d q=B idx=%0d t=%0d later_rd=%02h LATER_HIT=%0d delivery=%0d iso=%0d",
                         EMPTY_MODE, idx, $time, later_val, later_hit, delivery_b[d], iso_ok);
                $display("EC_EVENT mode=%0d q=2 idx=%0d word=%02h same=%02h later=%02h same_vis=%0d later_hit=%0d cpre=%0d cpost=%0d lpost=%0d policy=%s push=%0d pop=%0d iso=%0d",
                         EMPTY_MODE, idx, d, same_val, later_val, same_vis, later_hit,
                         cpre, cpost, lpost, policy, push_book, pop_book, iso_ok);
                events_b = events_b + 1;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Main scenario: identical script in both gears.
    // ------------------------------------------------------------------
    initial begin
        errors   = 0;
        events_a = 0;
        events_b = 0;
        a_head = 0; a_tail = 0; a_count = 0;
        b_head = 0; b_tail = 0; b_count = 0;
        for (k = 0; k < 256; k = k + 1) begin
            coll_set_a[k]  = 0; coll_set_b[k]  = 0;
            delivery_a[k]  = 0; delivery_b[k]  = 0;
        end

        a_wr_en = 1'b0; a_wr_data = 8'h00; a_rd_en = 1'b0;
        b_wr_en = 1'b0; b_wr_data = 8'h00; b_rd_en = 1'b0;
        rst_n   = 1'b0;

        // Waveform dump + annotated excerpt (literal paths per gear).
        if (EMPTY_MODE == `FIFO_EC_CUT_THROUGH) begin
            $dumpfile("data/runs/ec_cut.vcd");
            wf_fd = $fopen("data/runs/ec_wave_cut.txt", "w");
        end else begin
            $dumpfile("data/runs/ec_store.vcd");
            wf_fd = $fopen("data/runs/ec_wave_store.txt", "w");
        end
        $dumpvars(0, tb_empty_collision);
        if (wf_fd != 0) begin
            $fdisplay(wf_fd, "# Empty same-beat collision waveform excerpt");
            $fdisplay(wf_fd, "# EMPTY_MODE=%0d  (0=STORE_FORWARD store-forward, 1=CUT_THROUGH cut-through)",
                      EMPTY_MODE);
            $fdisplay(wf_fd, "# Canonical same-beat sample: 2ns after driving wr+rd, before the capture edge.");
            $fdisplay(wf_fd, "# Lines marked '<<< EMPTY_COLLISION' are the collision beats; VISIBLE is the gear verdict.");
        end

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
        #1;

        $display("EC_START mode=%0d policy_gear=%0d (0=STORE_FORWARD,1=CUT_THROUGH) queues=A,B",
                 EMPTY_MODE, EMPTY_MODE);

        // S0: non-empty steady fill/drain warm-up on BOTH queues.
        for (k = 0; k < 6; k = k + 1) q_push(1, 8'h20 + k[7:0]);
        for (k = 0; k < 6; k = k + 1) q_pop_check(1);
        for (k = 0; k < 5; k = k + 1) q_push(2, 8'hC0 + k[7:0]);
        for (k = 0; k < 5; k = k + 1) q_pop_check(2);
        if (a_level != 0 || a_empty !== 1'b1 || b_level != 0 || b_empty !== 1'b1) begin
            $display("EC_FAIL S0 warm-up not empty A lvl=%0d emp=%b B lvl=%0d emp=%b",
                     a_level, a_empty, b_level, b_empty);
            errors = errors + 1;
        end

        // S1: eight CONSECUTIVE empty-collision rounds on queue A.
        for (k = 0; k < 8; k = k + 1) ec_round(1, k, 8'h10 + k[7:0]);

        // S2: interspersed non-empty steady same-beat batch on A.
        for (k = 0; k < 3; k = k + 1) q_push(1, 8'h30 + k[7:0]);
        for (k = 0; k < 6; k = k + 1) q_both_nonempty(1, 8'h38 + k[7:0]);
        for (k = 0; k < 3; k = k + 1) q_pop_check(1);
        if (a_level != 0 || a_empty !== 1'b1) begin
            $display("EC_FAIL S2 A batch residual level=%0d empty=%b", a_level, a_empty);
            errors = errors + 1;
        end

        // S3: more empty collisions on A AFTER non-empty traffic.
        for (k = 0; k < 3; k = k + 1) ec_round(1, 10 + k, 8'h40 + k[7:0]);

        // S4: four consecutive empty collisions on queue B (its own 对拍).
        for (k = 0; k < 4; k = k + 1) ec_round(2, 20 + k, 8'hB0 + k[7:0]);

        // S5: interspersed non-empty steady batch on B.
        for (k = 0; k < 3; k = k + 1) q_push(2, 8'hD0 + k[7:0]);
        for (k = 0; k < 5; k = k + 1) q_both_nonempty(2, 8'hD8 + k[7:0]);
        for (k = 0; k < 3; k = k + 1) q_pop_check(2);
        if (b_level != 0 || b_empty !== 1'b1) begin
            $display("EC_FAIL S5 B batch residual level=%0d empty=%b", b_level, b_empty);
            errors = errors + 1;
        end

        // S6: isolation canary -- B is LIVE with [EE,EF] at its head while
        // A runs four more empty collisions. B's read port must stay EE and
        // A's words must never appear on B.
        q_push(2, 8'hEE);
        q_push(2, 8'hEF);
        for (k = 0; k < 4; k = k + 1) begin
            ec_round(1, 30 + k, 8'h50 + k[7:0]);
            #1;
            if (b_rd_data !== 8'hEE) begin
                $display("EC_FAIL S6 B canary head changed got=%02h exp=EE while A collision idx=%0d",
                         b_rd_data, 30 + k);
                errors = errors + 1;
            end
            $display("EC_CANARY mode=%0d q=B canary=EE seen=%02h ok=%0d",
                     EMPTY_MODE, b_rd_data, (b_rd_data === 8'hEE) ? 1 : 0);
            if (wf_fd != 0)
                $fdisplay(wf_fd,
                    "T=%0d q=B stage=CANARY_DURING_A idx=%0d b_rd_data=%02h (expect EE) | isolation-canary A-collision",
                    $time, 30 + k, b_rd_data);
        end
        q_pop_check(2);  // EE
        q_pop_check(2);  // EF
        if (b_level != 0 || b_empty !== 1'b1) begin
            $display("EC_FAIL S6 B canary drain residual level=%0d empty=%b", b_level, b_empty);
            errors = errors + 1;
        end

        // S7: global exactly-once accounting audit for every collision word.
        for (k = 0; k < 256; k = k + 1) begin
            if (coll_set_a[k] === 1 && delivery_a[k] !== 1) begin
                $display("EC_FAIL A collision word=%02h delivery_count=%0d (must be exactly 1)",
                         k, delivery_a[k]);
                errors = errors + 1;
            end
            if (coll_set_b[k] === 1 && delivery_b[k] !== 1) begin
                $display("EC_FAIL B collision word=%02h delivery_count=%0d (must be exactly 1)",
                         k, delivery_b[k]);
                errors = errors + 1;
            end
        end
        if (a_count !== 0 || b_count !== 0 || a_head !== a_tail || b_head !== b_tail) begin
            $display("EC_FAIL scoreboard residual A(head=%0d tail=%0d count=%0d) B(head=%0d tail=%0d count=%0d)",
                     a_head, a_tail, a_count, b_head, b_tail, b_count);
            errors = errors + 1;
        end
        if (a_level != 0 || a_empty !== 1'b1 || b_level != 0 || b_empty !== 1'b1) begin
            $display("EC_FAIL final occupancy A level=%0d empty=%b B level=%0d empty=%b",
                     a_level, a_empty, b_level, b_empty);
            errors = errors + 1;
        end

        if (wf_fd != 0) begin
            $fdisplay(wf_fd, "# END events A=%0d B=%0d errors=%0d", events_a, events_b, errors);
            $fclose(wf_fd);
        end

        $display("EC_SUMMARY mode=%0d events=%0d qA=%0d qB=%0d errors=%0d",
                 EMPTY_MODE, events_a + events_b, events_a, events_b, errors);
        if (errors == 0)
            $display("EC_PASS mode=%0d events=%0d qA=%0d qB=%0d errors=0",
                     EMPTY_MODE, events_a + events_b, events_a, events_b);
        else
            $display("EC_FAIL mode=%0d errors=%0d events=%0d",
                     EMPTY_MODE, errors, events_a + events_b);
        $finish;
    end
endmodule
