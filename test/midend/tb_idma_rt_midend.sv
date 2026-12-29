// Copyright 2023 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Thomas Benz <tbenz@iis.ee.ethz.ch>
// - Daniel Keller <dankeller@iis.ee.ethz.ch>

`include "idma/typedef.svh"

/// Sanity testbench for the RT midend: checks bypass responses are routed
/// to the bypass output, not lost to the internal sink.
module tb_idma_rt_midend;

    logic clk;
    logic rst_n;

    localparam int unsigned NumEvents = 5;
    localparam int unsigned NumDim    = 3;

    typedef logic [5:0]  axi_id_t;
    typedef logic [31:0] tf_len_t;
    typedef logic [31:0] axi_addr_t;
    typedef logic [31:0] reps_t;
    typedef logic [31:0] strides_t;

    `IDMA_TYPEDEF_FULL_REQ_T(idma_req_t, axi_id_t, axi_addr_t, tf_len_t)
    `IDMA_TYPEDEF_FULL_RSP_T(idma_rsp_t, axi_addr_t)
    `IDMA_TYPEDEF_FULL_ND_REQ_T(idma_nd_req_t, idma_req_t, reps_t, strides_t)

    // Distinct values expose crossed or duplicated dimension inputs.
    localparam idma_d_req_t Dims [NumDim-1] = '{
        '{reps: 32'd2, src_strides: 32'd16,  dst_strides: 32'd32,  scale_strides: '0},
        '{reps: 32'd3, src_strides: 32'd256, dst_strides: 32'd512, scale_strides: '0}
    };

    tf_len_t [NumEvents-1:0] event_counts = '0;
    logic    [NumEvents-1:0] event_ena    = '0;

    // Downstream side: drains nd_req_o and supplies burst_rsp.
    idma_nd_req_t out_req;
    logic         out_req_valid;
    logic         out_req_ready;

    idma_rsp_t    out_rsp;
    logic         out_rsp_valid;
    logic         out_rsp_ready;

    // Bypass side: driven by this TB.
    idma_nd_req_t byp_req;
    logic         byp_req_valid;
    logic         byp_req_ready;

    idma_rsp_t    byp_rsp;
    logic         byp_rsp_valid;
    logic         byp_rsp_ready;

    // Counters to detect routing mismatch.
    int unsigned bypass_req_issued;
    int unsigned bypass_rsp_seen;
    int unsigned internal_rsp_seen;

    clk_rst_gen #(
        .ClkPeriod    ( 1ns ),
        .RstClkCycles ( 1   )
    ) i_clk_rst_gen (
        .clk_o  ( clk   ),
        .rst_no ( rst_n )
    );

    // DUT
    idma_rt_midend #(
        .NumEvents      ( NumEvents      ),
        .EventCntWidth  ( 32'd32         ),
        .NumOutstanding ( 32'd4          ),
        .addr_t         ( axi_addr_t     ),
        .idma_nd_req_t  ( idma_nd_req_t  ),
        .idma_rsp_t     ( idma_rsp_t     )
    ) i_idma_rt_midend (
        .clk_i             ( clk              ),
        .rst_ni            ( rst_n            ),
        .event_counts_i    ( event_counts     ),
        .src_addr_i        ( '0               ),
        .dst_addr_i        ( '0               ),
        .length_i          ( {32'd1, 32'd2, 32'd3, 32'd4, 32'd5} ),
        .src_1d_stride_i   ( {NumEvents{Dims[0].src_strides}} ),
        .dst_1d_stride_i   ( {NumEvents{Dims[0].dst_strides}} ),
        .num_1d_reps_i     ( {NumEvents{Dims[0].reps}}        ),
        .src_2d_stride_i   ( {NumEvents{Dims[1].src_strides}} ),
        .dst_2d_stride_i   ( {NumEvents{Dims[1].dst_strides}} ),
        .num_2d_reps_i     ( {NumEvents{Dims[1].reps}}        ),
        .event_ena_i       ( event_ena        ),
        .event_counts_o    (                  ),
        .nd_req_o          ( out_req          ),
        .nd_req_valid_o    ( out_req_valid    ),
        .nd_req_ready_i    ( out_req_ready    ),
        .burst_rsp_i       ( out_rsp          ),
        .burst_rsp_valid_i ( out_rsp_valid    ),
        .burst_rsp_ready_o ( out_rsp_ready    ),
        .nd_req_i          ( byp_req          ),
        .nd_req_valid_i    ( byp_req_valid    ),
        .nd_req_ready_o    ( byp_req_ready    ),
        .burst_rsp_o       ( byp_rsp          ),
        .burst_rsp_valid_o ( byp_rsp_valid    ),
        .burst_rsp_ready_i ( byp_rsp_ready    )
    );

    // Always accept the downstream request and acknowledge any response stream.
    assign out_req_ready = 1'b1;
    assign byp_rsp_ready = 1'b1;

    // Drive a response one cycle after every accepted request (1:1 order).
    logic out_req_handshake;
    assign out_req_handshake = out_req_valid & out_req_ready;

    clocking bypass_cb @(posedge clk);
        default input #1step output #0;
        input byp_req_ready;
        output byp_req, byp_req_valid;
    endclocking

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_rsp_valid <= 1'b0;
            out_rsp       <= '0;
        end else begin
            // Hold an unconsumed response.
            if (out_rsp_valid && !out_rsp_ready) begin
                out_rsp_valid <= 1'b1;
            end else begin
                out_rsp_valid <= out_req_handshake;
                out_rsp       <= '1;
            end
        end
    end

    // -- Counters ------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bypass_req_issued <= '0;
            bypass_rsp_seen   <= '0;
            internal_rsp_seen <= '0;
        end else begin
            if (byp_req_valid && byp_req_ready) begin
                bypass_req_issued <= bypass_req_issued + 1;
            end else if (out_req_handshake) begin
                // A transfer without a bypass handshake came from an internal event.
                foreach (Dims[d]) begin
                    if (out_req.d_req[d] !== Dims[d])
                        $fatal(1, "d_req[%0d] got (%0d,%0d,%0d) expected (%0d,%0d,%0d) scale=%0d",
                               d, out_req.d_req[d].reps, out_req.d_req[d].src_strides,
                               out_req.d_req[d].dst_strides, Dims[d].reps, Dims[d].src_strides,
                               Dims[d].dst_strides, out_req.d_req[d].scale_strides);
                end
            end
            if (byp_rsp_valid && byp_rsp_ready)
                bypass_rsp_seen <= bypass_rsp_seen + 1;
            // Responses not routed to bypass are internal.
            if (out_rsp_valid && out_rsp_ready && !byp_rsp_valid)
                internal_rsp_seen <= internal_rsp_seen + 1;
        end
    end

    // -- Bypass stimulus -----------------------------------------------
    initial begin : drive_bypass
        automatic idma_nd_req_t request = '0;
        byp_req_valid = 1'b0;
        byp_req       = '0;
        request.burst_req.src_addr = 32'hC000_0000;
        request.burst_req.dst_addr = 32'hD000_0000;

        wait (rst_n === 1'b1);
        @(posedge clk);

        // Issue 8 bypass requests interleaved with the counter traffic.
        for (int i = 0; i < 8; i++) begin
            repeat (3 + (i % 4)) @(bypass_cb);
            request.burst_req.length = 32'h0000_1000 + i;
            bypass_cb.byp_req <= request;
            bypass_cb.byp_req_valid <= 1'b1;
            do @(bypass_cb); while (!bypass_cb.byp_req_ready);
            bypass_cb.byp_req_valid <= 1'b0;
        end
    end

    // -- Main stimulus -------------------------------------------------
    initial begin
        event_counts = {32'd17, 32'd300, 32'd800, 32'd1000, 32'd2000};
        #10ns;
        event_ena    = {1'd1, 1'd1, 1'd1, 1'd1, 1'd1};
        #5000ns;

        // Bounded drain for outstanding bypass responses.
        for (int i = 0; i < 1000; i++) begin
            if (bypass_rsp_seen >= bypass_req_issued) break;
            @(posedge clk);
        end

        // Every bypass request must produce exactly one bypass response.
        if (bypass_rsp_seen != bypass_req_issued) begin
            $fatal(1, "[tb_idma_rt_midend] routing mismatch: issued=%0d seen=%0d",
                   bypass_req_issued, bypass_rsp_seen);
        end

        if (internal_rsp_seen == 0)
            $fatal(1, "[tb_idma_rt_midend] no internal event completed");

        $display("[tb_idma_rt_midend] bypass req: %0d, bypass rsp: %0d, internal rsp: %0d",
                 bypass_req_issued, bypass_rsp_seen, internal_rsp_seen);
        $finish();
    end

endmodule
