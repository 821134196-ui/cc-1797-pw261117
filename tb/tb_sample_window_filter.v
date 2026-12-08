//==============================================================================
// tb_sample_window_filter.v
//
// 定向 + 黄金模型自检平台。CNT_W=4（16 拍绕回一次），SEQ_W=16，DEPTH=4。
//
// 时间对齐约定（重要）：
//   clk 上升沿位于 t=35+10*b（beat b 的采样沿）；激励记录 b 在其前一个
//   negedge（t=30+10*b）由 driver 装入。checker 在 beat b 上升沿的 active
//   区快照 DUT“边沿前”状态——即本拍判定实际使用的 cnt/窗口/FIFO 队首。
//   因此 trace 第 b 行的 cnt == b mod 16，配置切换行恰好落在 cnt=0 的拍。
//
// 80 拍场景（每拍 in_valid=1，in_seq 恒等于 beat 号，便于波形对照序号）：
//
//   拍 0..15   生效窗口 A=[2,12)（复位默认 RST_WIN_*）
//     - 拍0/1：cnt=0/1 在窗外 -> 窗丢 seq0/1
//     - 拍2..5：cnt=2(闭边)..5，下游 ready=0 连续停 4 拍；
//                从空队列依次收下 seq2..5，count 1->2->3->4，无损无溢出
//     - 拍6..11：ready=1，满队每拍同拍弹出+压入 -> 不记溢出；
//                拍6..11 握手输出 seq2..7
//     - 拍12：cnt=12 恰为开边 end -> seq12 窗丢；拍13..15 窗外 seq13..15
//     - 拍0 写入 B=[12,4)（跨零绕回窗），拍15(cnt=15) 回零沿提交
//
//   拍 16..31  生效窗口 B=[12,4)（cnt>=12 或 cnt<4）
//     - 拍16..19：cnt=0..3 命中 -> seq16..19；拍20 cnt=4==end 开边 -> seq20 窗丢
//     - 拍21..27：cnt=5..11 窗外 seq21..27
//     - 拍28..31：cnt=12==start 闭边..15 命中；ready 自拍28 拉低
//     - 拍24 写入 C=[0,8)，拍31 回零沿提交
//
//   拍 32..47  生效窗口 C=[0,8)
//     - 拍32/33：cnt=0/1 命中但 FIFO 已满(seq28..31)且 ready=0 ->
//                真正装不下，只丢新事件 seq32/33，overflow=2
//     - 拍34..37：ready=1，满队同拍出入，输出 seq28..31 并换入 seq34..37
//     - 拍38/39：输出 seq34/35，接收 seq38/39
//     - 拍40：cnt=8==end -> seq40 窗丢；拍40 写入空窗 D=[5,5)
//     - 拍40..43 排空 seq36..39；拍44..47 窗外 seq44..47
//     - 拍47 回零沿提交 D
//
//   拍 48..63  生效窗口 D=[5,5) 空窗口：16 条全部窗外丢弃(seq48..63)，
//              FIFO 始终为空；拍56 写入 E=[0,15)，拍63 回零沿提交
//
//   拍 64..79  生效窗口 E=[0,15)
//     - 拍64 cnt=0 命中入队 seq64；拍65..78 每拍同拍出/入
//     - 拍65..79 连续每拍一条输出 seq64..78（15 条，序号连续）
//     - 拍79 cnt=15==end(15) 开边 -> seq79 窗丢，同时输出队尾 seq78
//
// 期望输出顺序（39 条）：2..11, 16..19, 28..31, 34..39, 64..78
// 期望计数：窗外丢弃 39，溢出丢弃 2，输出 39；80 条事件全部对账。
//
// 产物：sim/wave.vcd、sim/trace.csv、sim/handshake.txt、sim/result.txt、sim.log
//==============================================================================
`timescale 1ns/1ps

module tb_sample_window_filter;

    localparam integer CNT_W = 4;
    localparam integer SEQ_W = 16;
    localparam integer DEPTH = 4;
    localparam integer N     = 80;

    //--------------------------------------------------------------------------
    // 时钟与 DUT 接口
    //--------------------------------------------------------------------------
    reg clk = 1'b0;
    always #5 clk = ~clk;          // 10ns 周期；上升沿 t=5,15,25,35,...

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

    sample_window_filter #(
        .CNT_W         (CNT_W),
        .SEQ_W         (SEQ_W),
        .DEPTH         (DEPTH),
        .RST_WIN_START (4'd2),
        .RST_WIN_END   (4'd12)
    ) dut (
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
    // 波形转储与轨迹文件
    //--------------------------------------------------------------------------
    initial begin
        $dumpfile("sim/wave.vcd");
        $dumpvars(0, tb_sample_window_filter);
    end

    integer trace_fd;
    integer hs_fd;
    integer res_fd;
    initial begin
        trace_fd = $fopen("sim/trace.csv", "w");
        hs_fd    = $fopen("sim/handshake.txt", "w");
        res_fd   = $fopen("sim/result.txt", "w");
        $fwrite(trace_fd,
          "beat,phase,cnt,ws,we,ps,pe,cfg_wr,cs,ce,in_valid,in_seq,hit,ready,out_valid,head_seq,hs,hs_seq,push,pop,ovf,windrop,count_pre,count_post,drop_win,drop_ovf\n");
        $fwrite(hs_fd, "beat,seq\n");
    end

    //--------------------------------------------------------------------------
    // 激励表
    //--------------------------------------------------------------------------
    reg               s_valid [0:N-1];
    reg [SEQ_W-1:0]   s_seq   [0:N-1];
    reg               s_ready [0:N-1];
    reg               s_cfgwr [0:N-1];
    reg [CNT_W-1:0]   s_cs    [0:N-1];
    reg [CNT_W-1:0]   s_ce    [0:N-1];

    reg [SEQ_W-1:0]   exp_out [0:63];
    integer           exp_out_n;
    integer           k;

    initial begin : init_tables
        exp_out_n = 0;
        for (k = 0; k < N; k = k + 1) begin
            s_valid[k] = 1'b1;
            s_seq[k]   = k[SEQ_W-1:0];          // 序号 == 到达拍号
            s_ready[k] = 1'b1;
            s_cfgwr[k] = 1'b0;
            s_cs[k]    = 4'd0;
            s_ce[k]    = 4'd0;
        end
        // 下游连续停四拍：拍 2..5（从空队列开始的无损接收）
        for (k = 2; k <= 5; k = k + 1) s_ready[k] = 1'b0;
        // 下游连续停六拍：拍 28..33（前 4 拍填满，后 2 拍真实溢出）
        for (k = 28; k <= 33; k = k + 1) s_ready[k] = 1'b0;

        // 配置写入 pending；分别在拍 15/31/47/63 的回零沿提交
        s_cfgwr[0]  = 1'b1;  s_cs[0]  = 4'd12; s_ce[0]  = 4'd4;   // B 绕回窗
        s_cfgwr[24] = 1'b1;  s_cs[24] = 4'd0;  s_ce[24] = 4'd8;   // C [0,8)
        s_cfgwr[40] = 1'b1;  s_cs[40] = 4'd5;  s_ce[40] = 4'd5;   // D 空窗
        s_cfgwr[56] = 1'b1;  s_cs[56] = 4'd0;  s_ce[56] = 4'd15;  // E [0,15)

        // 显式期望输出序列（39 条）
        for (k = 2;  k <= 11; k = k + 1) exp_out[exp_out_n++] = k[SEQ_W-1:0];
        for (k = 16; k <= 19; k = k + 1) exp_out[exp_out_n++] = k[SEQ_W-1:0];
        for (k = 28; k <= 31; k = k + 1) exp_out[exp_out_n++] = k[SEQ_W-1:0];
        for (k = 34; k <= 39; k = k + 1) exp_out[exp_out_n++] = k[SEQ_W-1:0];
        for (k = 64; k <= 78; k = k + 1) exp_out[exp_out_n++] = k[SEQ_W-1:0];
    end

    //--------------------------------------------------------------------------
    // 激励驱动：3 个 negedge（t=10/20/30）后于 t=30 释放同步复位，
    // 同一 negedge 装载记录 0；之后每拍 negedge 装载下一条记录。
    // 记录 b 在 t=30+10b 装载，被 t=35+10b 的 posedge（beat b）采样。
    //--------------------------------------------------------------------------
    initial begin : driver
        rst_n     = 1'b0;
        in_valid  = 1'b0;
        in_seq    = {SEQ_W{1'b0}};
        cfg_wr    = 1'b0;
        cfg_start = 4'd2;
        cfg_end   = 4'd12;
        out_ready = 1'b0;

        repeat (3) @(negedge clk);   // 第 3 个 negedge 在 t=30
        rst_n = 1'b1;

        for (k = 0; k < N; k = k + 1) begin
            in_valid  = s_valid[k];
            in_seq    = s_seq[k];
            cfg_wr    = s_cfgwr[k];
            cfg_start = s_cs[k];
            cfg_end   = s_ce[k];
            out_ready = s_ready[k];
            @(negedge clk);
        end

        in_valid  = 1'b0;            // 收尾
        cfg_wr    = 1'b0;
        out_ready = 1'b1;
    end

    //--------------------------------------------------------------------------
    // 黄金窗口函数（与 RTL 同语义，独立书写交叉验证）
    //--------------------------------------------------------------------------
    function automatic ref_hit;
        input [CNT_W-1:0] c;
        input [CNT_W-1:0] s;
        input [CNT_W-1:0] e;
        begin
            if (s == e)
                ref_hit = 1'b0;
            else if (s < e)
                ref_hit = (c >= s) && (c < e);
            else
                ref_hit = (c >= s) || (c < e);
        end
    endfunction

    //--------------------------------------------------------------------------
    // 自检 checker
    //--------------------------------------------------------------------------
    integer b;
    integer errs;
    integer hs_count;
    integer exp_win_d;
    integer exp_ovf_d;
    integer exp_cnt;
    integer exp_q [0:255];
    integer exp_push_i;
    integer exp_pop_i;
    integer phase;
    integer hs_seq_i;
    integer row_hs_seq;
    integer head_seq_log;

    // 边沿前快照（在 posedge active 区读取，NBA 更新前）
    reg [CNT_W-1:0] c_cnt, c_ws, c_we, c_ps, c_pe;
    reg             c_hit, c_push, c_pop, c_ovf, c_wind;
    reg [2:0]       c_cpre;
    reg             c_outv, hs;
    reg [SEQ_W-1:0] c_outseq;

    initial begin : check_proc
        errs       = 0;
        hs_count   = 0;
        exp_win_d  = 0;
        exp_ovf_d  = 0;
        exp_cnt    = 0;
        exp_push_i = 0;
        exp_pop_i  = 0;

        wait (rst_n === 1'b1);
        @(posedge clk);              // t=35 = beat 0 采样沿

        for (b = 0; b < N; b = b + 1) begin
            if (b != 0) @(posedge clk);   // 对齐到 beat b 采样沿

            // ---- 边沿前状态快照（DUT NBA 尚未生效）----
            c_cnt    = dut.cnt_r;
            c_ws     = dut.win_start_r;
            c_we     = dut.win_end_r;
            c_ps     = dut.pend_start_r;
            c_pe     = dut.pend_end_r;
            c_hit    = dut.hit;
            c_push   = dut.push;
            c_pop    = dut.pop;
            c_ovf    = dut.ovf_drop;
            c_wind   = dut.win_drop;
            c_cpre   = dut.count_r;
            c_outv   = dut.out_valid;
            c_outseq = dut.out_seq;
            hs       = c_outv && out_ready;

            phase = (b < 16) ? 0 : (b < 32) ? 1 : (b < 48) ? 2 : (b < 64) ? 3 : 4;
            head_seq_log = c_outv ? c_outseq : {SEQ_W{1'b0}};

            // ---- 1) 窗口判定逐拍交叉验证 ----
            if (c_hit !== ref_hit(c_cnt, c_ws, c_we)) begin
                $display("ERROR beat %0d: hit mismatch cnt=%0d win=[%0d,%0d) dut=%b ref=%b",
                         b, c_cnt, c_ws, c_we, c_hit, ref_hit(c_cnt,c_ws,c_we));
                errs = errs + 1;
            end

            // ---- 2) 输出握手 + 序号/顺序核对 ----
            if (hs) begin
                hs_seq_i = c_outseq;
                row_hs_seq = hs_seq_i;
                if (hs_count >= exp_out_n) begin
                    $display("ERROR beat %0d: unexpected output seq %0d (too many)", b, hs_seq_i);
                    errs = errs + 1;
                end else if (hs_seq_i !== exp_out[hs_count]) begin
                    $display("ERROR beat %0d: output seq mismatch #%0d got %0d expected %0d",
                             b, hs_count, hs_seq_i, exp_out[hs_count]);
                    errs = errs + 1;
                end
                if (exp_pop_i >= exp_push_i || exp_q[exp_pop_i] !== hs_seq_i) begin
                    $display("ERROR beat %0d: FIFO order mismatch got %0d golden head (idx %0d)",
                             b, hs_seq_i, exp_pop_i);
                    errs = errs + 1;
                end
                $fwrite(hs_fd, "%0d,%0d\n", b, hs_seq_i);
                exp_pop_i = exp_pop_i + 1;
                hs_count  = hs_count + 1;
            end else begin
                row_hs_seq = -1;
            end

            // ---- 3) 黄金模型：pop / push / 两类丢弃 ----
            begin : golden
                integer g_pop, g_room, g_hit, g_accept, g_ovf, g_win;
                g_hit    = ref_hit(c_cnt, c_ws, c_we);
                g_pop    = (exp_cnt != 0) && out_ready;
                g_room   = (exp_cnt < DEPTH) || g_pop;
                g_accept = in_valid && g_hit && g_room;
                g_ovf    = in_valid && g_hit && !g_room;
                g_win    = in_valid && !g_hit;

                if (hs !== g_pop || c_pop !== g_pop) begin
                    $display("ERROR beat %0d: pop mismatch hs=%b dut_pop=%b golden=%b cntpre=%0d ready=%b",
                             b, hs, c_pop, g_pop, c_cpre, out_ready);
                    errs = errs + 1;
                end
                if (c_push !== g_accept) begin
                    $display("ERROR beat %0d: push mismatch dut=%b golden=%b cnt=%0d hit=%b ready=%b countpre=%0d",
                             b, c_push, g_accept, c_cnt, c_hit, out_ready, c_cpre);
                    errs = errs + 1;
                end
                if (c_ovf !== g_ovf) begin
                    $display("ERROR beat %0d: ovf-drop mismatch dut=%b golden=%b", b, c_ovf, g_ovf);
                    errs = errs + 1;
                end
                if (c_wind !== g_win) begin
                    $display("ERROR beat %0d: win-drop mismatch dut=%b golden=%b", b, c_wind, g_win);
                    errs = errs + 1;
                end

                if (g_accept) begin
                    exp_q[exp_push_i] = in_seq;
                    exp_push_i = exp_push_i + 1;
                    exp_cnt = exp_cnt + 1;
                end
                if (g_pop) exp_cnt = exp_cnt - 1;
                exp_win_d = exp_win_d + g_win;
                exp_ovf_d = exp_ovf_d + g_ovf;
            end

            // ---- 4) 定向场景断言 ----
            if (b >= 2 && b <= 5) begin
                #1;
                if (fifo_count !== (b - 1)) begin
                    $display("ERROR beat %0d: stop-phase count post=%0d expected %0d", b, fifo_count, b-1);
                    errs = errs + 1;
                end
                if (drop_overflow_cnt !== 32'd0) begin
                    $display("ERROR beat %0d: overflow during initial 4-beat stop", b);
                    errs = errs + 1;
                end
            end
            if (b == 5) begin
                #1;
                if (fifo_count !== 4'd4) begin
                    $display("ERROR beat5: expected count=4 got %0d", fifo_count);
                    errs = errs + 1;
                end
                $display("[phase1] beat5 : 4-beat stop from empty -> 4 stored (seq2..5), ovf=%0d win=%0d",
                         drop_overflow_cnt, drop_window_cnt);
            end
            if (b >= 6 && b <= 11) begin
                if (!(hs && c_push && !c_ovf)) begin
                    $display("ERROR beat %0d: expected full same-cycle push/pop without ovf", b);
                    errs = errs + 1;
                end
            end
            if (b == 11) begin
                #1;
                if (drop_overflow_cnt !== 32'd0) begin
                    $display("ERROR beat11: false overflow during full push/pop drain");
                    errs = errs + 1;
                end
                $display("[phase1] beat11: full same-cycle in/out x6, overflow=%0d; output seq2..7",
                         drop_overflow_cnt);
            end
            if (b == 32 || b == 33) begin
                if (!c_ovf) begin
                    $display("ERROR beat %0d: expected real overflow drop", b);
                    errs = errs + 1;
                end
            end
            if (b == 33) begin
                #1;
                if (drop_overflow_cnt !== 32'd2) begin
                    $display("ERROR beat33: overflow count expected 2 got %0d", drop_overflow_cnt);
                    errs = errs + 1;
                end
                if (fifo_count !== 4'd4) begin
                    $display("ERROR beat33: count should stay 4 got %0d", fifo_count);
                    errs = errs + 1;
                end
                $display("[phase2] beat33: true overflow drops seq32/33, ovf=%0d; queue retains seq28..31",
                         drop_overflow_cnt);
            end
            // 配置切换必须对齐计数器回零拍
            if (b == 15 && !(c_cnt === 4'd15 && c_ws === 4'd2 && c_we === 4'd12)) begin
                $display("ERROR beat15: pre-wrap active should be A[2,12), got cnt=%0d [%0d,%0d)", c_cnt,c_ws,c_we);
                errs = errs + 1;
            end
            if (b == 16 && !(c_cnt === 4'd0 && c_ws === 4'd12 && c_we === 4'd4)) begin
                $display("ERROR beat16: B not active at zero beat, got cnt=%0d [%0d,%0d)", c_cnt,c_ws,c_we);
                errs = errs + 1;
            end
            if (b == 32 && !(c_cnt === 4'd0 && c_ws === 4'd0 && c_we === 4'd8)) begin
                $display("ERROR beat32: C not active at zero beat, got cnt=%0d [%0d,%0d)", c_cnt,c_ws,c_we);
                errs = errs + 1;
            end
            if (b == 48 && !(c_cnt === 4'd0 && c_ws === 4'd5 && c_we === 4'd5)) begin
                $display("ERROR beat48: empty D not active at zero beat, got cnt=%0d [%0d,%0d)", c_cnt,c_ws,c_we);
                errs = errs + 1;
            end
            if (b == 64 && !(c_cnt === 4'd0 && c_ws === 4'd0 && c_we === 4'd15)) begin
                $display("ERROR beat64: E not active at zero beat, got cnt=%0d [%0d,%0d)", c_cnt,c_ws,c_we);
                errs = errs + 1;
            end
            // 边界语义抽查
            if (b == 2  && c_hit !== 1'b1) begin $display("ERROR beat2: closed start cnt=2 must hit"); errs=errs+1; end
            if (b == 11 && c_hit !== 1'b1) begin $display("ERROR beat11: cnt=11 < end12 must hit"); errs=errs+1; end
            if (b == 12 && c_hit !== 1'b0) begin $display("ERROR beat12: cnt=12 == open end must miss"); errs=errs+1; end
            if (b == 20 && c_hit !== 1'b0) begin $display("ERROR beat20: cnt=4 == open end of wrap B must miss"); errs=errs+1; end
            if (b == 28 && c_hit !== 1'b1) begin $display("ERROR beat28: cnt=12 == closed start of wrap B must hit"); errs=errs+1; end
            if (b >= 48 && b <= 63 && c_hit !== 1'b0) begin
                $display("ERROR beat%0d: empty window D must miss", b); errs = errs + 1;
            end
            if (b == 64 && c_hit !== 1'b1) begin $display("ERROR beat64: E start cnt=0 must hit"); errs=errs+1; end
            if (b == 79 && c_hit !== 1'b0) begin $display("ERROR beat79: cnt=15 == end E must miss"); errs=errs+1; end

            // ---- 5) NBA 后状态对账 ----
            #1;
            if (fifo_count !== exp_cnt[3:0]) begin
                $display("ERROR beat %0d: fifo_count dut=%0d golden=%0d", b, fifo_count, exp_cnt);
                errs = errs + 1;
            end
            if (drop_window_cnt !== exp_win_d[31:0]) begin
                $display("ERROR beat %0d: drop_window dut=%0d golden=%0d", b, drop_window_cnt, exp_win_d);
                errs = errs + 1;
            end
            if (drop_overflow_cnt !== exp_ovf_d[31:0]) begin
                $display("ERROR beat %0d: drop_ovf dut=%0d golden=%0d", b, drop_overflow_cnt, exp_ovf_d);
                errs = errs + 1;
            end

            // ---- 6) 写 CSV 轨迹 ----
            $fwrite(trace_fd,
              "%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d\n",
              b, phase, c_cnt, c_ws, c_we, c_ps, c_pe,
              cfg_wr, cfg_start, cfg_end,
              in_valid, in_seq, c_hit, out_ready,
              c_outv, head_seq_log, hs, row_hs_seq,
              c_push, c_pop, c_ovf, c_wind, c_cpre, fifo_count,
              drop_window_cnt, drop_overflow_cnt);
        end

        // ---- 最终汇总与判定 ----
        #20;
        $fclose(trace_fd);
        $fclose(hs_fd);

        $display("------------------------------------------------------------");
        $display("SIM SUMMARY: beats=%0d handshakes=%0d (expected %0d)", N, hs_count, exp_out_n);
        $display("  drop_window   = %0d (expected 39)", drop_window_cnt);
        $display("  drop_overflow = %0d (expected 2)",  drop_overflow_cnt);
        $display("  golden win/ovf = %0d / %0d", exp_win_d, exp_ovf_d);
        $display("  residual fifo count = %0d (expected 0)", fifo_count);

        if (errs == 0 && hs_count == exp_out_n &&
            drop_window_cnt == 32'd39 && drop_overflow_cnt == 32'd2 &&
            fifo_count == 4'd0) begin
            $display("==== TEST PASSED ====");
            $fwrite(res_fd, "PASS\nerrors=%0d\nhandshakes=%0d\ndrop_window=%0d\ndrop_overflow=%0d\n",
                    errs, hs_count, drop_window_cnt, drop_overflow_cnt);
        end else begin
            $display("==== TEST FAILED: %0d checker errors ====", errs);
            $fwrite(res_fd, "FAIL\nerrors=%0d\nhandshakes=%0d\ndrop_window=%0d\ndrop_overflow=%0d\n",
                    errs, hs_count, drop_window_cnt, drop_overflow_cnt);
        end
        $fclose(res_fd);
        $display("------------------------------------------------------------");
        $finish;
    end

    // 看门狗
    initial begin
        #20000;
        $display("ERROR: watchdog timeout");
        $fclose(trace_fd);
        $fclose(hs_fd);
        $fclose(res_fd);
        $finish;
    end

endmodule
