//==============================================================================
// tb_random.v — 端口级随机回归（不依赖 DUT 内部层次信号）
//
// 用途：
//   1) 对 RTL 做 4000 拍随机激励（约 15 个 CNT_W=8 绕回周期），随机
//      valid/ready/配置写入，配置端点偏向空窗/绕回/0/255 等边界；
//   2) 同一个 TB 可直接编译 Yosys 综合网表（参数已被摊平为默认 CNT_W=8），
//      做综合后功能等价回归。
//
// 检查方式：TB 内独立黄金模型（计数器 + 两级配置提交 + 4 深队列 + 两类计数），
// 每拍在 posedge active 区采样 DUT 输出端口（cnt/win_start/win_end/
// out_valid/out_seq/fifo_count/两类计数），逐拍比对；握手序号与黄金队列
// 队首比对。任何失配打印 ERROR 并累计；结束打印 RANDOM TEST PASSED/FAILED。
//
// 运行（RTL）：
//   iverilog -g2012 -o sim/rand_rtl.vvp rtl/sample_window_filter.v tb/tb_random.v
//   vvp sim/rand_rtl.vvp
// 运行（综合网表）：
//   iverilog -g2012 -o sim/rand_gate.vvp synth/sample_window_filter_synth.v tb/tb_random.v
//   vvp sim/rand_gate.vvp
//==============================================================================
`timescale 1ns/1ps

module tb_random;

    localparam integer CNT_W = 8;
    localparam integer SEQ_W = 16;
    localparam integer DEPTH = 4;
    localparam integer RB    = 4000;   // 随机拍数

    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg               rst_n;
    reg               in_valid;
    reg [SEQ_W-1:0]  in_seq;
    reg               cfg_wr;
    reg [CNT_W-1:0]   cfg_start;
    reg [CNT_W-1:0]   cfg_end;
    reg               out_ready;

    wire              out_valid;
    wire [SEQ_W-1:0]  out_seq;
    wire [31:0]       drop_window_cnt;
    wire [31:0]       drop_overflow_cnt;
    wire [3:0]        fifo_count;
    wire [CNT_W-1:0]  cnt;
    wire [CNT_W-1:0]  win_start;
    wire [CNT_W-1:0]  win_end;

    // 注意：使用 DUT 默认参数（CNT_W=8），这样同一 TB 也能编译参数已摊平的网表。
    sample_window_filter dut (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_valid         (in_valid),
        .in_seq           (in_seq),
        .cfg_wr           (cfg_wr),
        .cfg_start        (cfg_start),
        .cfg_end          (cfg_end),
        .cnt              (cnt),
        .win_start        (win_start),
        .win_end          (win_end),
        .out_valid        (out_valid),
        .out_seq          (out_seq),
        .out_ready        (out_ready),
        .drop_window_cnt  (drop_window_cnt),
        .drop_overflow_cnt(drop_overflow_cnt),
        .fifo_count       (fifo_count)
    );

    //--------------------------------------------------------------------------
    // 随机激励表（固定种子，可复现）
    //--------------------------------------------------------------------------
    reg               s_valid [0:RB-1];
    reg [SEQ_W-1:0]   s_seq   [0:RB-1];
    reg               s_ready [0:RB-1];
    reg               s_cfgwr [0:RB-1];
    reg [CNT_W-1:0]   s_cs    [0:RB-1];
    reg [CNT_W-1:0]   s_ce    [0:RB-1];

    integer seed;
    integer ev_id;
    integer k;

    initial begin : gen_stim
        seed  = 32'hC0FFEE01;
        ev_id = 0;
        for (k = 0; k < RB; k = k + 1) begin
            s_valid[k] = (($random(seed) & 32'h7) != 0);   // ~7/8 拍有事件
            if (s_valid[k]) begin
                s_seq[k] = ev_id[SEQ_W-1:0];
                ev_id = ev_id + 1;
            end else begin
                s_seq[k] = {SEQ_W{1'b0}};
            end
            s_ready[k] = (($random(seed) & 32'hF) < 10);   // ~62% ready

            s_cfgwr[k] = (($random(seed) & 32'h1F) == 0);  // ~1/32 拍写配置
            case ($random(seed) & 32'hF)
                4'd0:  begin s_cs[k] = 8'd0;   s_ce[k] = 8'd0;   end // 空窗
                4'd1:  begin s_cs[k] = 8'd200; s_ce[k] = 8'd200; end // 空窗
                4'd2:  begin s_cs[k] = 8'd255; s_ce[k] = 8'd0;   end // 绕回
                4'd3:  begin s_cs[k] = 8'd255; s_ce[k] = 8'd1;   end // 绕回
                4'd4:  begin s_cs[k] = 8'd0;   s_ce[k] = 8'd255; end // [0,255)
                4'd5:  begin s_cs[k] = 8'd1;   s_ce[k] = 8'd255; end
                default: begin
                    s_cs[k] = $random(seed);
                    s_ce[k] = $random(seed);
                end
            endcase
        end

        // 强制若干段长停，制造积压/溢出/同拍出入
        for (k = 100;  k <= 105;  k = k + 1) s_ready[k] = 1'b0; // 6 拍
        for (k = 500;  k <= 509;  k = k + 1) s_ready[k] = 1'b0; // 10 拍（必溢出）
        for (k = 2000; k <= 2003; k = k + 1) s_ready[k] = 1'b0; // 4 拍（从空/半空）
        for (k = 3500; k <= 3520; k = k + 1) s_ready[k] = 1'b0; // 21 拍

        // 强制若干边界配置写入
        s_cfgwr[50]   = 1'b1; s_cs[50]   = 8'd5;   s_ce[50]   = 8'd5;    // 空窗
        s_cfgwr[300]  = 1'b1; s_cs[300]  = 8'd250; s_ce[300]  = 8'd10;   // 绕回
        s_cfgwr[1000] = 1'b1; s_cs[1000] = 8'd0;   s_ce[1000] = 8'd1;    // 只含 cnt0
        s_cfgwr[3000] = 1'b1; s_cs[3000] = 8'd128; s_ce[3000] = 8'd128;  // 空窗
        s_cfgwr[3999] = 1'b1; s_cs[3999] = 8'd255; s_ce[3999] = 8'd0;    // 末拍写
    end

    //--------------------------------------------------------------------------
    // 驱动（与定向 TB 相同的 negedge 对齐）
    //--------------------------------------------------------------------------
    initial begin : drv
        rst_n     = 1'b0;
        in_valid  = 1'b0;
        in_seq    = {SEQ_W{1'b0}};
        cfg_wr    = 1'b0;
        cfg_start = 8'd0;
        cfg_end   = 8'd255;
        out_ready = 1'b0;

        repeat (3) @(negedge clk);
        rst_n = 1'b1;

        for (k = 0; k < RB; k = k + 1) begin
            in_valid  = s_valid[k];
            in_seq    = s_seq[k];
            cfg_wr    = s_cfgwr[k];
            cfg_start = s_cs[k];
            cfg_end   = s_ce[k];
            out_ready = s_ready[k];
            @(negedge clk);
        end
        in_valid = 1'b0;
        cfg_wr   = 1'b0;
        out_ready= 1'b1;
    end

    //--------------------------------------------------------------------------
    // 黄金窗口函数
    //--------------------------------------------------------------------------
    function automatic rhit;
        input [CNT_W-1:0] c;
        input [CNT_W-1:0] s;
        input [CNT_W-1:0] e;
        begin
            if (s == e)
                rhit = 1'b0;
            else if (s < e)
                rhit = (c >= s) && (c < e);
            else
                rhit = (c >= s) || (c < e);
        end
    endfunction

    //--------------------------------------------------------------------------
    // 端口级黄金 checker
    //--------------------------------------------------------------------------
    integer b;
    integer errs;
    integer hs_n;
    integer exp_win;
    integer exp_ovf;
    integer ecnt;
    integer eq [0:16383];
    integer qpush;
    integer qpop;
    reg [CNT_W-1:0] gc, gws, gwe, gps, gpe;

    initial begin : chk
        errs    = 0;
        hs_n    = 0;
        exp_win = 0;
        exp_ovf = 0;
        ecnt    = 0;
        qpush   = 0;
        qpop    = 0;
        // 与 DUT 复位默认值一致（CNT_W=8: RST_WIN_START=0, RST_WIN_END=255）
        gc  = 8'd0;
        gws = 8'd0;
        gwe = 8'd255;
        gps = 8'd0;
        gpe = 8'd255;

        wait (rst_n === 1'b1);
        @(posedge clk);

        for (b = 0; b < RB; b = b + 1) begin
            if (b != 0) @(posedge clk);

            begin : beat
                reg [CNT_W-1:0] pc, pws, pwe;
                reg [3:0]       pfc;
                reg             pov, hs;
                reg [SEQ_W-1:0] poseq;

                // 边沿前端口采样
                pc     = cnt;
                pws    = win_start;
                pwe    = win_end;
                pfc    = fifo_count;
                pov    = out_valid;
                poseq  = out_seq;
                hs     = pov && out_ready;

                // 1) 计数器/生效配置必须与黄金两级模型一致（验证回零提交时序）
                if (pc !== gc || pws !== gws || pwe !== gwe) begin
                    if (errs < 30)
                        $display("ERROR b=%0d: cfg/cnt mismatch dut cnt=%0d win=[%0d,%0d) golden cnt=%0d win=[%0d,%0d) wr=%b",
                                 b, pc, pws, pwe, gc, gws, gwe, cfg_wr);
                    errs = errs + 1;
                end

                // 2) 握手序号 vs 黄金队列
                if (hs) begin
                    if (qpop >= qpush || eq[qpop] !== poseq) begin
                        if (errs < 30)
                            $display("ERROR b=%0d: output seq=%0d but golden head idx=%0d (qpop=%0d qpush=%0d)",
                                     b, poseq, qpop, qpop, qpush);
                        errs = errs + 1;
                    end
                    qpop = qpop + 1;
                    hs_n = hs_n + 1;
                end

                // 3) 黄金 FIFO / 分类计数
                begin : model
                    integer ghit, gpop, groom, gacc, govf, gwin;
                    ghit   = rhit(gc, gws, gwe);
                    gpop   = (ecnt != 0) && out_ready;
                    groom  = (ecnt < DEPTH) || gpop;
                    gacc   = in_valid && ghit && groom;
                    govf   = in_valid && ghit && !groom;
                    gwin   = in_valid && !ghit;

                    if (hs !== gpop) begin
                        if (errs < 30)
                            $display("ERROR b=%0d: handshake hs=%b golden_pop=%b outv=%b ready=%b ecnt=%0d",
                                     b, hs, gpop, pov, out_ready, ecnt);
                        errs = errs + 1;
                    end
                    if (pfc !== ecnt[3:0]) begin
                        if (errs < 30)
                            $display("ERROR b=%0d: fifo_count pre? dut=%0d golden=%0d", b, pfc, ecnt);
                        errs = errs + 1;
                    end

                    if (gacc) begin
                        eq[qpush] = in_seq;
                        qpush = qpush + 1;
                        ecnt = ecnt + 1;
                    end
                    if (gpop) ecnt = ecnt - 1;
                    exp_win = exp_win + gwin;
                    exp_ovf = exp_ovf + govf;
                end

                // 4) NBA 后端口计数对账
                #1;
                if (fifo_count !== ecnt[3:0]) begin
                    if (errs < 30)
                        $display("ERROR b=%0d: fifo_count post dut=%0d golden=%0d", b, fifo_count, ecnt);
                    errs = errs + 1;
                end
                if (drop_window_cnt !== exp_win[31:0]) begin
                    if (errs < 30)
                        $display("ERROR b=%0d: drop_window dut=%0d golden=%0d",
                                 b, drop_window_cnt, exp_win);
                    errs = errs + 1;
                end
                if (drop_overflow_cnt !== exp_ovf[31:0]) begin
                    if (errs < 30)
                        $display("ERROR b=%0d: drop_ovf dut=%0d golden=%0d",
                                 b, drop_overflow_cnt, exp_ovf);
                    errs = errs + 1;
                end

                // 5) 推进黄金计数器与两级配置（严格按 RTL 边沿语义）
                if (gc == 8'd255) begin
                    if (cfg_wr) begin
                        gws = cfg_start;
                        gwe = cfg_end;
                    end else begin
                        gws = gps;
                        gwe = gpe;
                    end
                end
                if (cfg_wr) begin
                    gps = cfg_start;
                    gpe = cfg_end;
                end
                gc = gc + 8'd1;
            end

            if (errs >= 200) begin
                $display("ERROR: too many mismatches (%0d), aborting at beat %0d", errs, b);
                $display("==== RANDOM TEST FAILED ====");
                $finish;
            end
        end

        #20;
        $display("------------------------------------------------------------");
        $display("RANDOM SUMMARY: beats=%0d source_events=%0d handshakes=%0d", RB, ev_id, hs_n);
        $display("  drop_window   dut=%0d golden=%0d", drop_window_cnt, exp_win);
        $display("  drop_overflow  dut=%0d golden=%0d", drop_overflow_cnt, exp_ovf);
        $display("  residual fifo=%0d golden=%0d  errors=%0d", fifo_count, ecnt, errs);
        if (errs == 0 && fifo_count === ecnt[3:0] &&
            drop_window_cnt === exp_win[31:0] && drop_overflow_cnt === exp_ovf[31:0])
            $display("==== RANDOM TEST PASSED ====");
        else
            $display("==== RANDOM TEST FAILED ====");
        $display("------------------------------------------------------------");
        $finish;
    end

    initial begin
        #5_000_000;
        $display("ERROR: random watchdog timeout");
        $finish;
    end

endmodule
