//==============================================================================
// sample_window_filter.v
//
// 带序号事件的半开采样窗过滤器 + 4 深弹性 FIFO。
//
// 需求要点（对应 testbench 中的定向场景）：
//   * 采样源每拍都可能送来一条事件，接口没有 in_ready，源永远不被反压；
//     本模块每拍都消费 in_valid（有效时）。
//   * 事件在到达当拍用“当前生效窗口”判定一次，之后不再重新判定；
//     已收入 FIFO 的事件即使随后窗口切换也照常流出。
//   * 窗口是自由运行计数器 cnt（CNT_W 位，按 2**CNT_W 自然绕回）上的
//     半开区间 [win_start, win_end)，圆环语义：
//         start < end : start <= cnt <  end            （普通区间）
//         start > end : cnt >= start || cnt < end      （跨过零绕回）
//         start == end: 空窗口，任何事件都不通过
//     边界：cnt == start 是闭边，事件落入窗内（接收）；
//           cnt == end   是开边，事件算窗外（丢弃并计 window 丢弃数）。
//   * 配置通过 cfg_wr/cfg_start/cfg_end 写入 pending 寄存器；
//     当计数器走到最后一个值（cnt == CNT_MAX，下一拍回到 0）的那个时钟沿，
//     pending 配置提交到 active 寄存器——即“窗口配置在计数器回到零的那拍
//     生效”。若同一拍恰好 cfg_wr，则直接采用新配置（不会漏掉这次写入）。
//   * FIFO 深度 DEPTH（默认 4），FWFT（首字直出）输出，valid/ready 握手：
//         pop = out_valid && out_ready
//     当拍能否入队：count < DEPTH 或 当拍发生 pop（满队同拍出入腾出一格）。
//     满队且当拍有 pop 时 push 被接受，绝不误报溢出；
//     确实没有空位（满且无 pop）时只丢新来的事件，计入 overflow 丢弃数。
//   * 窗外丢弃与溢出丢弃分别计数（32 位饱和? 不，自然回绕；仿真时长内不会溢出）。
//
// 全部时序逻辑在同一个 posedge clk  always 块中对所有寄存器赋值，
// 组合判定为纯函数，FIFO 为同步写/组合读存储器——综合不会产生锁存器。
//==============================================================================
`timescale 1ns/1ps

module sample_window_filter #(
    parameter integer CNT_W          = 8,   // 计数器位宽（仿真 TB 用 4 加速绕回）
    parameter integer SEQ_W          = 16,  // 事件序号位宽
    parameter integer DEPTH          = 4,   // FIFO 深度（需求：最多存四条）
    parameter [CNT_W-1:0] RST_WIN_START = 0,
    parameter [CNT_W-1:0] RST_WIN_END   = ((1 << CNT_W) - 1) // 上电默认 [0,MAX)
) (
    input  wire              clk,
    input  wire              rst_n,        // 同步低电平复位

    // ---- 采样源事件流：每拍至多一条，永不反压（无 in_ready）----
    input  wire              in_valid,
    input  wire [SEQ_W-1:0]  in_seq,

    // ---- 窗口配置（cfg_wr 脉冲锁存，下一次计数器回零时生效）----
    input  wire              cfg_wr,
    input  wire [CNT_W-1:0]  cfg_start,
    input  wire [CNT_W-1:0]  cfg_end,

    // ---- 状态观测口 ----
    output wire [CNT_W-1:0]  cnt,          // 当前拍计数器值（判定所用值）
    output wire [CNT_W-1:0]  win_start,    // 当前生效窗口左端点（闭）
    output wire [CNT_W-1:0]  win_end,      // 当前生效窗口右端点（开）

    // ---- 下游输出：FWFT valid/ready，空闲且 ready 时每拍一条 ----
    output wire              out_valid,
    output wire [SEQ_W-1:0]  out_seq,
    input  wire              out_ready,

    // ---- 分类丢弃计数（分别统计）----
    output wire [31:0]       drop_window_cnt, // 落在采样窗外的事件数
    output wire [31:0]       drop_overflow_cnt,// 窗内但 FIFO 装不下的新事件数
    output wire [3:0]        fifo_count       // 当前占用 0..DEPTH
);

    localparam [CNT_W-1:0] CNT_MAX   = {CNT_W{1'b1}};
    localparam integer     PTR_W     = $clog2(DEPTH);   // DEPTH=4 -> 2
    localparam [PTR_W:0]   DEPTH_C   = DEPTH;           // 占用计数比较用
    localparam [PTR_W-1:0] PTR_LAST  = DEPTH - 1;       // DEPTH 取 2 的幂(=4)

    //--------------------------------------------------------------------------
    // 计数器 + 两级窗口配置（pending -> active，回零沿提交）
    //--------------------------------------------------------------------------
    reg [CNT_W-1:0] cnt_r;
    reg [CNT_W-1:0] pend_start_r, pend_end_r;
    reg [CNT_W-1:0] win_start_r, win_end_r;

    always @(posedge clk) begin
        if (!rst_n) begin
            cnt_r        <= {CNT_W{1'b0}};
            pend_start_r <= RST_WIN_START;
            pend_end_r   <= RST_WIN_END;
            win_start_r  <= RST_WIN_START;
            win_end_r    <= RST_WIN_END;
        end else begin
            // 自由计数，位宽自然绕回（CNT_W=4 时每 16 拍回零一次）
            cnt_r <= cnt_r + 1'b1;

            // 配置写入先进入 pending
            if (cfg_wr) begin
                pend_start_r <= cfg_start;
                pend_end_r   <= cfg_end;
            end

            // 计数器在本拍为 CNT_MAX：下一拍回到 0，
            // 此刻把 pending 提交为 active，使新窗口在“回到零的那拍”生效。
            if (cnt_r == CNT_MAX) begin
                win_start_r <= cfg_wr ? cfg_start : pend_start_r;
                win_end_r   <= cfg_wr ? cfg_end   : pend_end_r;
            end
        end
    end

    assign cnt       = cnt_r;
    assign win_start = win_start_r;
    assign win_end   = win_end_r;

    //--------------------------------------------------------------------------
    // 半开窗口判定（纯组合函数；start==end 定义为空窗口）
    //--------------------------------------------------------------------------
    function automatic win_hit_f;
        input [CNT_W-1:0] c;
        input [CNT_W-1:0] s;
        input [CNT_W-1:0] e;
        begin
            if (s == e)
                win_hit_f = 1'b0;                         // 空窗口
            else if (s < e)
                win_hit_f = (c >= s) && (c < e);          // [s, e)
            else
                win_hit_f = (c >= s) || (c < e);          // 绕回 [s,MAX] U [0,e)
        end
    endfunction

    wire hit      = win_hit_f(cnt_r, win_start_r, win_end_r);
    wire win_drop = in_valid && !hit;

    //--------------------------------------------------------------------------
    // 4 深环形 FIFO（FWFT：队首组合直出）
    //--------------------------------------------------------------------------
    reg [SEQ_W-1:0] mem [0:DEPTH-1];
    reg [PTR_W-1:0] wr_ptr_r;
    reg [PTR_W-1:0] rd_ptr_r;
    reg [PTR_W:0]   count_r;        // 0..DEPTH，位宽 PTR_W+1（DEPTH=4 -> 3 bit）

    assign out_valid = (count_r != {(PTR_W+1){1'b0}});
    assign out_seq   = mem[rd_ptr_r];

    wire pop = out_valid && out_ready;

    // 当拍有空位，或满队但同拍发生弹出（腾出一格），即可接收新事件。
    wire room_this_cycle = (count_r < DEPTH_C) || pop;
    wire push            = in_valid && hit && room_this_cycle;
    // 窗内但确实装不下（满且无同拍弹出）：只丢这一条新事件。
    wire ovf_drop        = in_valid && hit && !room_this_cycle;

    always @(posedge clk) begin
        if (!rst_n) begin
            wr_ptr_r <= {PTR_W{1'b0}};
            rd_ptr_r <= {PTR_W{1'b0}};
            count_r  <= {(PTR_W+1){1'b0}};
        end else begin
            if (push) begin
                mem[wr_ptr_r] <= in_seq;
                if (wr_ptr_r == PTR_LAST)
                    wr_ptr_r <= {PTR_W{1'b0}};
                else
                    wr_ptr_r <= wr_ptr_r + 1'b1;
            end

            if (pop) begin
                if (rd_ptr_r == PTR_LAST)
                    rd_ptr_r <= {PTR_W{1'b0}};
                else
                    rd_ptr_r <= rd_ptr_r + 1'b1;
            end

            case ({push, pop})
                2'b10:   count_r <= count_r + 1'b1;
                2'b01:   count_r <= count_r - 1'b1;
                default: count_r <= count_r;            // 00 或 11（满队同拍出入）
            endcase
        end
    end

    assign fifo_count = {1'b0, count_r};                 // 最大 4，[3:0] 足够

    //--------------------------------------------------------------------------
    // 分类丢弃计数器
    //--------------------------------------------------------------------------
    reg [31:0] drop_win_r;
    reg [31:0] drop_ovf_r;

    always @(posedge clk) begin
        if (!rst_n) begin
            drop_win_r <= 32'd0;
            drop_ovf_r <= 32'd0;
        end else begin
            if (win_drop) drop_win_r <= drop_win_r + 32'd1;
            if (ovf_drop) drop_ovf_r <= drop_ovf_r + 32'd1;
        end
    end

    assign drop_window_cnt   = drop_win_r;
    assign drop_overflow_cnt = drop_ovf_r;

endmodule
