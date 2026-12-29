// Copyright 2025 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Thomas Benz <tbenz@iis.ee.ethz.ch>

`include "common_cells/registers.svh"
`include "common_cells/assertions.svh"
`include "idma/typedef.svh"
`include "idma/tracer_r_init_rw_axi_rw_obi.svh"
`include "idma/tracer_rw_axi.svh"

/// Implements the tightly-coupled frontend. This module can directly be connected
/// to an accelerator bus in the snitch system
module idma_inst64_top #(
    parameter int unsigned AxiDataWidth    = 32'd0,
    parameter int unsigned AxiAddrWidth    = 32'd0,
    parameter int unsigned AxiUserWidth    = 32'd0,
    parameter int unsigned AxiIdWidth      = 32'd0,
    parameter int unsigned NumAxInFlight   = 32'd3,
    parameter int unsigned DMAReqFifoDepth = 32'd3,
    parameter int unsigned NumChannels     = 32'd1,
    parameter int unsigned NumAddrRules    = 32'd1,
    parameter bit          EnableTcdmObi   = 1'b1,
    parameter int unsigned DMATracing      = 32'd0,
    parameter bit          EnableCompute   = 1'b0,
    parameter idma_pkg::compute_enable_t ComputeOps    = '1,
    parameter idma_pkg::compute_tuning_t ComputeTuning = '1,
    parameter idma_pkg::timing_cuts_t    TimingCuts    = '0,
    parameter type         axi_ar_chan_t   = logic,
    parameter type         axi_aw_chan_t   = logic,
    parameter type         axi_req_t       = logic,
    parameter type         axi_res_t       = logic,
    parameter type         init_req_chan_t = logic,
    parameter type         init_rsp_chan_t = logic,
    parameter type         init_req_t      = logic,
    parameter type         init_rsp_t      = logic,
    parameter type         obi_a_chan_t    = logic,
    parameter type         obi_r_chan_t    = logic,
    parameter type         obi_req_t       = logic,
    parameter type         obi_res_t       = logic,
    parameter type         acc_req_t       = logic,
    parameter type         acc_res_t       = logic,
    parameter type         dma_events_t    = logic,
    parameter type         addr_rule_t     = axi_pkg::xbar_rule_64_t
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    // AXI4 bus
    output axi_req_t    [NumChannels-1:0] axi_req_o,
    input  axi_res_t    [NumChannels-1:0] axi_res_i,
    // OBI interconnect
    output obi_req_t    [NumChannels-1:0] obi_req_o,
    input  obi_res_t    [NumChannels-1:0] obi_res_i,
    // debug output
    output logic        [NumChannels-1:0] busy_o,
    // accelerator interface
    input  acc_req_t                      acc_req_i,
    input  logic                          acc_req_valid_i,
    output logic                          acc_req_ready_o,

    output acc_res_t                      acc_res_o,
    output logic                          acc_res_valid_o,
    input  logic                          acc_res_ready_i,
    // hart id of the frankensnitch
    input  logic [31:0]                   hart_id_i,
    // performance output
    output dma_events_t [NumChannels-1:0] events_o,
    // address decode map, ignored when EnableTcdmObi is 0
    input  addr_rule_t  [NumAddrRules-1:0] addr_map_i
);

    // constants
    localparam int unsigned TfIdWidth    = 32'd32;
    localparam int unsigned TFLenWidth   = AxiAddrWidth;
    localparam int unsigned RepWidth     = 32'd32;
    localparam int unsigned NumDim       = 32'd2;
    localparam int unsigned BufferDepth  = 32'd3;
    localparam int unsigned NumRules     = 32'd5;
    localparam int unsigned AwInFlightCntWidth =
        (NumAxInFlight < 2) ? 32'd1 : $clog2(NumAxInFlight + 1);

    // derived constants and types
    localparam int unsigned StrbWidth    = AxiDataWidth / 32'd8;
    localparam int unsigned OffsetWidth  = $clog2(StrbWidth);
    localparam type addr_t               = logic[AxiAddrWidth-1:0];
    localparam type data_t               = logic[AxiDataWidth-1:0];
    localparam type strb_t               = logic[StrbWidth-1:0];
    localparam type user_t               = logic[AxiUserWidth-1:0];
    localparam type id_t                 = logic[AxiIdWidth-1:0];
    localparam type tf_len_t             = logic[TFLenWidth-1:0];
    localparam type offset_t             = logic[OffsetWidth-1:0];
    localparam type strides_t            = addr_t;
    localparam type reps_t               = logic[RepWidth-1:0];
    localparam type tf_id_t              = logic[TfIdWidth-1:0];

    // iDMA backend types
    `IDMA_TYPEDEF_OPTIONS_T(options_t, id_t)
    `IDMA_TYPEDEF_REQ_T(idma_req_t, tf_len_t, addr_t, options_t, user_t)
    `IDMA_TYPEDEF_ERR_PAYLOAD_T(err_payload_t, addr_t)
    `IDMA_TYPEDEF_RSP_T(idma_rsp_t, err_payload_t)

    // iDMA ND
    `IDMA_TYPEDEF_D_REQ_T(idma_d_req_t, reps_t, strides_t)
    `IDMA_TYPEDEF_ND_REQ_T(idma_nd_req_t, idma_req_t, idma_d_req_t)

    // AXI meta channels
    typedef struct packed {
        axi_ar_chan_t ar_chan;
    } axi_read_meta_channel_t;

    typedef struct packed {
        obi_a_chan_t a_chan;
    } obi_read_meta_channel_t;

    typedef struct packed {
        init_req_chan_t req_chan;
    } init_read_meta_channel_t;

    typedef struct packed {
        axi_read_meta_channel_t  axi;
        obi_read_meta_channel_t  obi;
        init_read_meta_channel_t init;
    } read_meta_channel_t;

    typedef struct packed {
        axi_aw_chan_t aw_chan;
    } axi_write_meta_channel_t;

    typedef struct packed {
        obi_a_chan_t a_chan;
    } obi_write_meta_channel_t;

    typedef struct packed {
        axi_write_meta_channel_t axi;
        obi_write_meta_channel_t obi;
    } write_meta_channel_t;

    // AXI-only meta channels for the EnableTcdmObi = 0 configuration
    typedef struct packed {
        axi_read_meta_channel_t axi;
    } axi_only_read_meta_channel_t;
    typedef struct packed {
        axi_write_meta_channel_t axi;
    } axi_only_write_meta_channel_t;

    // internal AXI channels
    axi_req_t [NumChannels-1:0] axi_read_req, axi_write_req;
    axi_res_t [NumChannels-1:0] axi_read_rsp, axi_write_rsp;

    // internal Init channels
    init_req_t [NumChannels-1:0] init_read_req;
    init_rsp_t [NumChannels-1:0] init_read_rsp;
    logic [NumChannels-1:0][7:0] init_read_req_byte;
    logic [NumChannels-1:0][7:0] init_read_rsq_byte;

    // internal OBI channels
    obi_req_t [NumChannels-1:0] obi_read_req, obi_write_req;
    obi_res_t [NumChannels-1:0] obi_read_rsp, obi_write_rsp;

    // backend signals
    idma_req_t [NumChannels-1:0] idma_req;
    logic      [NumChannels-1:0] idma_req_valid;
    logic      [NumChannels-1:0] idma_req_ready;
    idma_rsp_t [NumChannels-1:0] idma_rsp;
    logic      [NumChannels-1:0] idma_rsp_valid;
    logic      [NumChannels-1:0] idma_rsp_ready;

    // nd signals
    idma_nd_req_t [NumChannels-1:0] idma_nd_req;
    logic         [NumChannels-1:0] idma_nd_req_valid;
    logic         [NumChannels-1:0] idma_nd_req_ready;
    idma_rsp_t    [NumChannels-1:0] idma_nd_rsp;
    logic         [NumChannels-1:0] idma_nd_rsp_valid;
    logic         [NumChannels-1:0] idma_nd_rsp_ready;

    // frontend
    idma_nd_req_t idma_fe_req_d, idma_fe_req_q, idma_fe_req;
    logic         [NumChannels-1:0] idma_fe_req_valid;
    logic         [NumChannels-1:0] idma_fe_req_ready;

    // frontend state
    idma_pkg::compute_options_t idma_fe_compute_q;
    logic                       idma_fe_dmopc;
    logic                       idma_fe_setter;
    logic                       idma_fe_mx_refuse;
    logic [1:0] idma_fe_cfg;
    logic [1:0] idma_fe_init_cfg;
    logic [1:0] idma_fe_status;
    logic [2:0] idma_fe_sel_chan;
    logic       idma_fe_twod;

    // busy signals
    idma_pkg::idma_busy_t [NumChannels-1:0] idma_busy;
    logic                 [NumChannels-1:0] idma_nd_busy;

    // counter signals
    logic   [NumChannels-1:0] issue_id;
    logic   [NumChannels-1:0] retire_id;
    tf_id_t [NumChannels-1:0] next_id;
    tf_id_t [NumChannels-1:0] completed_id;

    // accelerator bus decoupled signals
    acc_res_t acc_res;
    logic     acc_res_valid;
    logic     acc_res_ready;

    // decoder signals
    localparam int unsigned NoIndices = 1;
    logic [NoIndices-1:0] idx_src;
    logic                        idx_src_valid;
    logic                        idx_src_error;
    logic [NoIndices-1:0] idx_dst;
    logic                        idx_dst_valid;
    logic                        idx_dst_error;
    logic [NoIndices-1:0] idx_scale;

    //--------------------------------------
    // Backend instantiation
    //--------------------------------------
    for (genvar c = 0; c < NumChannels; c++) begin : gen_backend
        if (EnableTcdmObi) begin : gen_obi_backend
            idma_backend_r_init_rw_axi_rw_obi #(
                .DataWidth            ( AxiDataWidth                ),
                .AddrWidth            ( AxiAddrWidth                ),
                .UserWidth            ( AxiUserWidth                ),
                .AxiIdWidth           ( AxiIdWidth                  ),
                .NumAxInFlight        ( NumAxInFlight               ),
                .BufferDepth          ( BufferDepth                 ),
                .TFLenWidth           ( TFLenWidth                  ),
                .MemSysDepth          ( 32'd16                      ),
                .CombinedShifter      ( !EnableCompute              ),
                .EnableCompute        ( EnableCompute               ),
                .ComputeOps           ( ComputeOps                  ),
                .ComputeTuning        ( ComputeTuning               ),
                .TimingCuts           ( TimingCuts                  ),
                .RAWCouplingAvail     ( 1'b0                        ),
                .MaskInvalidData      ( 1'b0                        ),
                .HardwareLegalizer    ( 1'b1                        ),
                .RejectZeroTransfers  ( 1'b1                        ),
                .ErrorCap             ( idma_pkg::NO_ERROR_HANDLING ),
                .PrintFifoInfo        ( 1'b0                        ),
                .idma_req_t           ( idma_req_t                  ),
                .idma_rsp_t           ( idma_rsp_t                  ),
                .idma_eh_req_t        ( idma_pkg::idma_eh_req_t     ),
                .idma_busy_t          ( idma_pkg::idma_busy_t       ),
                .axi_req_t            ( axi_req_t                   ),
                .axi_rsp_t            ( axi_res_t                   ),
                .init_req_t           ( init_req_t                  ),
                .init_rsp_t           ( init_rsp_t                  ),
                .obi_req_t            ( obi_req_t                   ),
                .obi_rsp_t            ( obi_res_t                   ),
                .read_meta_channel_t  ( read_meta_channel_t         ),
                .write_meta_channel_t ( write_meta_channel_t        )
            ) i_idma_backend_r_init_rw_axi_rw_obi (
                .clk_i,
                .rst_ni,
                .idma_req_i       ( idma_req       [c] ),
                .req_valid_i      ( idma_req_valid [c] ),
                .req_ready_o      ( idma_req_ready [c] ),
                .idma_rsp_o       ( idma_rsp       [c] ),
                .rsp_valid_o      ( idma_rsp_valid [c] ),
                .rsp_ready_i      ( idma_rsp_ready [c] ),
                .idma_eh_req_i    ( '0                 ),
                .eh_req_valid_i   ( 1'b0               ),
                .eh_req_ready_o   ( /* NC */           ),
                .axi_read_req_o   ( axi_read_req   [c] ),
                .axi_read_rsp_i   ( axi_read_rsp   [c] ),
                .init_read_req_o  ( init_read_req  [c] ),
                .init_read_rsp_i  ( init_read_rsp  [c] ),
                .obi_read_req_o   ( obi_read_req   [c] ),
                .obi_read_rsp_i   ( obi_read_rsp   [c] ),
                .axi_write_req_o  ( axi_write_req  [c] ),
                .axi_write_rsp_i  ( axi_write_rsp  [c] ),
                .obi_write_req_o  ( obi_write_req  [c] ),
                .obi_write_rsp_i  ( obi_write_rsp  [c] ),
                .busy_o           ( idma_busy      [c] )
            );
        end else begin : gen_axi_backend
            idma_backend_rw_axi #(
                .DataWidth            ( AxiDataWidth                  ),
                .AddrWidth            ( AxiAddrWidth                  ),
                .UserWidth            ( AxiUserWidth                  ),
                .AxiIdWidth           ( AxiIdWidth                    ),
                .NumAxInFlight        ( NumAxInFlight                 ),
                .BufferDepth          ( BufferDepth                   ),
                .TFLenWidth           ( TFLenWidth                    ),
                .MemSysDepth          ( 32'd16                        ),
                .CombinedShifter      ( !EnableCompute                ),
                .EnableCompute        ( EnableCompute                 ),
                .ComputeOps           ( ComputeOps                    ),
                .ComputeTuning        ( ComputeTuning                 ),
                .TimingCuts           ( TimingCuts                    ),
                .RAWCouplingAvail     ( 1'b1                          ),
                .MaskInvalidData      ( 1'b0                          ),
                .HardwareLegalizer    ( 1'b1                          ),
                .RejectZeroTransfers  ( 1'b1                          ),
                .ErrorCap             ( idma_pkg::NO_ERROR_HANDLING   ),
                .PrintFifoInfo        ( 1'b0                          ),
                .idma_req_t           ( idma_req_t                    ),
                .idma_rsp_t           ( idma_rsp_t                    ),
                .idma_eh_req_t        ( idma_pkg::idma_eh_req_t       ),
                .idma_busy_t          ( idma_pkg::idma_busy_t         ),
                .axi_req_t            ( axi_req_t                     ),
                .axi_rsp_t            ( axi_res_t                     ),
                .read_meta_channel_t  ( axi_only_read_meta_channel_t  ),
                .write_meta_channel_t ( axi_only_write_meta_channel_t )
            ) i_idma_backend_rw_axi (
                .clk_i,
                .rst_ni,
                .idma_req_i       ( idma_req       [c] ),
                .req_valid_i      ( idma_req_valid [c] ),
                .req_ready_o      ( idma_req_ready [c] ),
                .idma_rsp_o       ( idma_rsp       [c] ),
                .rsp_valid_o      ( idma_rsp_valid [c] ),
                .rsp_ready_i      ( idma_rsp_ready [c] ),
                .idma_eh_req_i    ( '0                 ),
                .eh_req_valid_i   ( 1'b0               ),
                .eh_req_ready_o   ( /* NC */           ),
                .axi_read_req_o   ( axi_read_req   [c] ),
                .axi_read_rsp_i   ( axi_read_rsp   [c] ),
                .axi_write_req_o  ( axi_write_req  [c] ),
                .axi_write_rsp_i  ( axi_write_rsp  [c] ),
                .busy_o           ( idma_busy      [c] )
            );
        end

        axi_rw_join #(
            .axi_req_t  ( axi_req_t ),
            .axi_resp_t ( axi_res_t )
        ) i_axi_rw_join (
            .clk_i,
            .rst_ni,
            .slv_read_req_i   ( axi_read_req   [c] ),
            .slv_read_resp_o  ( axi_read_rsp   [c] ),
            .slv_write_req_i  ( axi_write_req  [c] ),
            .slv_write_resp_o ( axi_write_rsp  [c] ),
            .mst_req_o        ( axi_req_o      [c] ),
            .mst_resp_i       ( axi_res_i      [c] )
        );

        // INIT setup
        if (EnableTcdmObi) begin : gen_init_path
            cc_spill_register #(
                .data_t  ( logic [7:0] )
            ) i_spill_register_init (
                .clk_i,
                .rst_ni,
                .clr_i   ( 1'b0                               ),
                .valid_i ( init_read_req[c].req_valid         ),
                .ready_o ( init_read_rsp[c].req_ready         ),
                .data_i  ( init_read_req[c].req_chan.cfg[7:0] ),
                .valid_o ( init_read_rsp[c].rsp_valid         ),
                .ready_i ( init_read_req[c].rsp_ready         ),
                .data_o  ( init_read_req_byte[c]              )
            );

            assign init_read_rsp[c].rsp_chan.init = {{StrbWidth}{init_read_req_byte[c]}};
        end

        if (EnableTcdmObi) begin : gen_tcdm_obi_port
            logic req_valid, req_write, hold_read_d, hold_read_q;
            logic route_ready, route_valid, rsp_write, rsp_ready;

            // Prefer writes, but keep an already offered read selected until its grant.
            assign req_write = obi_write_req[c].req && !hold_read_q;
            assign hold_read_d = obi_req_o[c].req && !obi_res_i[c].gnt && !req_write;
            `FF(hold_read_q, hold_read_d, 1'b0, clk_i, rst_ni)

            assign obi_req_o[c].req = req_valid && route_ready;

            cc_stream_mux #(
                .data_t       ( obi_a_chan_t ),
                .NumInp       ( 32'd2  )
            ) i_obi_rw_mux (
                .inp_data_i   ( {obi_write_req[c].a,        obi_read_req[c].a     } ),
                .inp_valid_i  ( {obi_write_req[c].req,      obi_read_req[c].req   } ),
                .inp_ready_o  ( {obi_write_rsp[c].gnt,      obi_read_rsp[c].gnt   } ),
                .inp_sel_i    ( req_write                                           ),
                .oup_data_o   ( obi_req_o[c].a                                      ),
                .oup_valid_o  ( req_valid                                           ),
                .oup_ready_i  ( obi_res_i[c].gnt && route_ready                     )
            );

            // OBI replies in grant order. Track the direction of each outstanding request
            // across both ports until its response is accepted, including stalls on R.
            cc_stream_fifo #(
                .FallThrough ( 1'b0              ),
                .Depth       ( 2 * NumAxInFlight ),
                .data_t      ( logic             )
            ) i_obi_routes (
                .clk_i,
                .rst_ni,
                .clr_i   ( 1'b0                                      ),
                .flush_i ( 1'b0                                      ),
                .usage_o (                                           ),
                .data_i  ( req_write                                 ),
                .valid_i ( obi_req_o[c].req && obi_res_i[c].gnt      ),
                .ready_o ( route_ready                               ),
                .data_o  ( rsp_write                                 ),
                .valid_o ( route_valid                               ),
                .ready_i ( obi_res_i[c].rvalid && obi_req_o[c].rready )
            );

            assign obi_req_o[c].rready = route_valid && rsp_ready;
            cc_stream_demux #(
                .NumOup      ( 32'd2 )
            ) i_obi_rw_demux (
                .inp_valid_i ( obi_res_i[c].rvalid && route_valid                 ),
                .inp_ready_o ( rsp_ready                                          ),
                .oup_sel_i   ( rsp_write                                          ),
                .oup_valid_o ( {obi_write_rsp[c].rvalid, obi_read_rsp[c].rvalid} ),
                .oup_ready_i ( {obi_write_req[c].rready, obi_read_req[c].rready} )
            );

            always_comb begin : gen_obi_response
                obi_write_rsp[c].r = obi_res_i[c].r;
                obi_read_rsp[c].r = obi_res_i[c].r;
            end
        end else begin : gen_no_tcdm_obi_port
            // No OBI manager in this topology, so terminate the port.
            assign obi_req_o[c] = '0;
        end

        logic [AwInFlightCntWidth-1:0] aw_inflight_q; // outstanding write counter
        logic                          aw_hs, b_hs; // handshake signals
        assign aw_hs = axi_req_o[c].aw_valid & axi_res_i[c].aw_ready;
        assign b_hs  = axi_res_i[c].b_valid  & axi_req_o[c].b_ready;
        always_ff @(posedge clk_i or negedge rst_ni) begin : proc_aw_inflight
            if (!rst_ni) begin
                aw_inflight_q <= '0;
            end else if (aw_hs & ~b_hs) begin
                aw_inflight_q <= aw_inflight_q + 1'b1;
            end else if (b_hs & ~aw_hs) begin
                aw_inflight_q <= aw_inflight_q - 1'b1;
            end
        end

        // Keep the channel busy until the iDMA backend or midend are busy, or until there's at least one AXI B response to be received.
        assign busy_o[c] = (|idma_busy[c]) | idma_nd_busy[c] | (aw_inflight_q != '0);
    end


    //--------------------------------------
    // 2D Extension
    //--------------------------------------
    for (genvar c = 0; c < NumChannels; c++) begin : gen_nd_midend
        idma_nd_midend #(
            .NumDim        ( NumDim        ),
            .addr_t        ( addr_t        ),
            .idma_req_t    ( idma_req_t    ),
            .idma_rsp_t    ( idma_rsp_t    ),
            .idma_nd_req_t ( idma_nd_req_t ),
            .RepWidths     ( RepWidth      )
        ) i_idma_nd_midend (
            .clk_i,
            .rst_ni,
            .nd_req_i          ( idma_nd_req       [c] ),
            .nd_req_valid_i    ( idma_nd_req_valid [c] ),
            .nd_req_ready_o    ( idma_nd_req_ready [c] ),
            .nd_rsp_o          ( idma_nd_rsp       [c] ),
            .nd_rsp_valid_o    ( idma_nd_rsp_valid [c] ),
            .nd_rsp_ready_i    ( idma_nd_rsp_ready [c] ),
            .burst_req_o       ( idma_req          [c] ),
            .burst_req_valid_o ( idma_req_valid    [c] ),
            .burst_req_ready_i ( idma_req_ready    [c] ),
            .burst_rsp_i       ( idma_rsp          [c] ),
            .burst_rsp_valid_i ( idma_rsp_valid    [c] ),
            .burst_rsp_ready_o ( idma_rsp_ready    [c] ),
            .busy_o            ( idma_nd_busy      [c] )
        );

        cc_stream_fifo_optimal_wrap #(
            .Depth     ( DMAReqFifoDepth ),
            .data_t    ( idma_nd_req_t   ),
            .PrintInfo ( 1'b0            )
        ) i_stream_fifo_optimal_wrap (
            .clk_i,
            .rst_ni,
            .clr_i      ( 1'b0                  ),
            .flush_i    ( 1'b0                  ),
            .usage_o    ( /* NC */              ),
            .data_i     ( idma_fe_req           ),
            .valid_i    ( idma_fe_req_valid [c] ),
            .ready_o    ( idma_fe_req_ready [c] ),
            .data_o     ( idma_nd_req       [c] ),
            .valid_o    ( idma_nd_req_valid [c] ),
            .ready_i    ( idma_nd_req_ready [c] )
        );
    end


    //--------------------------------------
    // ID gen
    //--------------------------------------
    for (genvar c = 0; c < NumChannels; c++) begin : gen_transfer_id_gen
        idma_transfer_id_gen #(
            .IdWidth ( TfIdWidth )
        ) i_idma_transfer_id_gen (
            .clk_i,
            .rst_ni,
            .issue_i     ( issue_id     [c] ),
            .retire_i    ( retire_id    [c] ),
            .next_o      ( next_id      [c] ),
            .completed_o ( completed_id [c] )
        );

        // we are always ready to accept responses
        assign idma_nd_rsp_ready [c] = 1'b1;
        // allocate on push: DMCPY returns next_id in the same cycle the request is queued
        assign issue_id [c] = idma_fe_req_valid[c] & idma_fe_req_ready[c];
        assign retire_id[c] = idma_nd_rsp_valid[c] & idma_nd_rsp_ready[c];
    end


    //--------------------------------------
    // Performance events
    //--------------------------------------
    for (genvar c = 0; c < NumChannels; c++) begin : gen_events
        idma_inst64_events #(
            .DataWidth    ( AxiDataWidth  ),
            .EnableObi    ( EnableTcdmObi ),
            .axi_req_t    ( axi_req_t     ),
            .axi_res_t    ( axi_res_t     ),
            .obi_req_t    ( obi_req_t     ),
            .obi_res_t    ( obi_res_t     ),
            .dma_events_t ( dma_events_t  )
        ) i_idma_inst64_events (
            .clk_i,
            .rst_ni,
            .axi_req_i      ( axi_req_o [c] ),
            .axi_rsp_i      ( axi_res_i [c] ),
            .obi_req_i      ( obi_req_o [c] ),
            .obi_res_i      ( obi_res_i [c] ),
            .busy_i         ( busy_o    [c] ),
            .events_o       ( events_o  [c] )
        );
    end


    //--------------------------------------
    // Spill register for response channel
    //--------------------------------------
    // the response path needs to be decoupled
    cc_spill_register #(
        .data_t       ( acc_res_t )
    ) i_spill_register (
        .clk_i,
        .rst_ni,
        .clr_i   ( 1'b0            ),
        .valid_i ( acc_res_valid   ),
        .ready_o ( acc_res_ready   ),
        .data_i  ( acc_res         ),
        .valid_o ( acc_res_valid_o ),
        .ready_i ( acc_res_ready_i ),
        .data_o  ( acc_res_o       )
    );

    // Address Decode
    if (EnableTcdmObi) begin : gen_tcdm_decode
        cc_addr_decode #(
        .NoIndices  ( NoIndices ),
        .NoRules    ( NumAddrRules   ),
        .addr_t     ( addr_t           ),
        .rule_t     ( addr_rule_t      )
        ) i_idma_src_decode (
        .addr_i           ( idma_fe_req_d.burst_req.src_addr[AxiAddrWidth-1:0] ),
        .addr_map_i       ( addr_map_i                                         ),
        .idx_o            ( idx_src                                            ),
        .dec_valid_o      ( idx_src_valid                                      ),
        .dec_error_o      ( idx_src_error                                      ),
        .en_default_idx_i ( 1'b1                                               ),
        .default_idx_i    ( idma_pkg::ToSoC                                              )
        );
        // address decoder for destination address
        cc_addr_decode #(
        .NoIndices  ( NoIndices ),
        .addr_t     ( addr_t           ),
        .NoRules    ( NumAddrRules   ),
        .rule_t     ( addr_rule_t      )
        ) i_idma_dst_decode (
        .addr_i           ( idma_fe_req_d.burst_req.dst_addr[AxiAddrWidth-1:0] ),
        .addr_map_i       ( addr_map_i                                         ),
        .idx_o            ( idx_dst                                            ),
        .dec_valid_o      ( idx_dst_valid                                      ),
        .dec_error_o      ( idx_dst_error                                      ),
        .en_default_idx_i ( 1'b1                                               ),
        .default_idx_i    ( idma_pkg::ToSoC                                              )
        );
        cc_addr_decode #(
        .NoIndices  ( NoIndices ),
        .addr_t     ( addr_t           ),
        .NoRules    ( NumAddrRules   ),
        .rule_t     ( addr_rule_t      )
        ) i_idma_scale_decode (
        .addr_i           ( idma_fe_req_q.burst_req.scale_addr[AxiAddrWidth-1:0] ),
        .addr_map_i       ( addr_map_i                                           ),
        .idx_o            ( idx_scale                                            ),
        .dec_valid_o      ( /* unused */                                         ),
        .dec_error_o      ( /* unused */                                         ),
        .en_default_idx_i ( 1'b1                                                 ),
        .default_idx_i    ( idma_pkg::ToSoC                                      )
        );
    end else begin : gen_no_tcdm_decode
        // Every address routes to AXI, so addr_map_i and the decode status are unused.
        assign idx_src   = idma_pkg::ToSoC;
        assign idx_dst   = idma_pkg::ToSoC;
        assign idx_scale = idma_pkg::ToSoC;
    end


    //--------------------------------------
    // Instruction decode
    //--------------------------------------
    logic            is_dma_op;
    logic [12*8-1:0] dma_op_name;
    user_t           decoded_user;

    // Helper to avoid parsing the user field inside the always comb block
    if(AxiUserWidth > 32) begin : gen_parseUser64bit
        assign decoded_user[31:0] = acc_req_i.data_arga[31:0];
        assign decoded_user[AxiUserWidth-1:32] = acc_req_i.data_argb[AxiUserWidth-33:0];
    end else begin : gen_parseUser32bit
        assign decoded_user[AxiUserWidth-1:0] = acc_req_i.data_arga[AxiUserWidth-1:0];
    end

    always_comb begin : proc_fe_inst_decode

        // defaults for iDMA job
        idma_fe_req_d                                  = idma_fe_req_q;
        idma_fe_req_d.burst_req.opt.src_protocol       = idma_pkg::AXI;
        idma_fe_req_d.burst_req.opt.dst_protocol       = idma_pkg::AXI;
        idma_fe_req_d.burst_req.opt.axi_id             = '0;
        idma_fe_req_d.burst_req.opt.src.burst          = axi_pkg::BURST_INCR;
        idma_fe_req_d.burst_req.opt.src.cache          = axi_pkg::CACHE_MODIFIABLE;
        idma_fe_req_d.burst_req.opt.src.lock           = 1'b0;
        idma_fe_req_d.burst_req.opt.src.prot           = 3'b0;
        idma_fe_req_d.burst_req.opt.src.qos            = 4'b0;
        idma_fe_req_d.burst_req.opt.src.region         = 4'b0;
        idma_fe_req_d.burst_req.opt.dst.burst          = axi_pkg::BURST_INCR;
        idma_fe_req_d.burst_req.opt.dst.cache          = axi_pkg::CACHE_MODIFIABLE;
        idma_fe_req_d.burst_req.opt.dst.lock           = 1'b0;
        idma_fe_req_d.burst_req.opt.dst.prot           = 3'b0;
        idma_fe_req_d.burst_req.opt.dst.qos            = 4'b0;
        idma_fe_req_d.burst_req.opt.dst.region         = 4'b0;
        idma_fe_req_d.burst_req.opt.beo.decouple_aw    = 1'b0;
        idma_fe_req_d.burst_req.opt.beo.decouple_rw    = 1'b0;
        idma_fe_req_d.burst_req.opt.beo.src_max_llen   = 3'b0;
        idma_fe_req_d.burst_req.opt.beo.dst_max_llen   = 3'b0;
        idma_fe_req_d.burst_req.opt.beo.src_reduce_len = 1'b0;
        idma_fe_req_d.burst_req.opt.beo.dst_reduce_len = 1'b0;
        idma_fe_req_d.burst_req.opt.last               = 1'b0;
        idma_fe_req_d.burst_req.opt.compute            = idma_fe_compute_q;

        // frontend config
        idma_fe_cfg      = '0;
        idma_fe_status   = '0;
        idma_fe_sel_chan = '0;

        // default handshaking
        idma_fe_req_valid =  '0;
        acc_req_ready_o   = 1'b0;
        acc_res_valid     = 1'b0;

        // defaults accelerator bus
        acc_res       = '0;
        acc_res.error = 1'b1;

        // debug signal for simulation / wave
        is_dma_op        = 1'b0;
        dma_op_name      = "Invalid";

        // decode
        if (acc_req_valid_i) begin
            unique casez (acc_req_i.data_op)
                // manipulate the source register
                idma_inst64_snitch_pkg::DMSRC : begin
                    idma_fe_req_d.burst_req.src_addr[31:0] = acc_req_i.data_arga[31:0];
                    idma_fe_req_d.burst_req.src_addr[AxiAddrWidth-1:32] =
                        acc_req_i.data_argb[AxiAddrWidth-1-32:0];
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMSRC";
                end

                // manipulate the destination register
                idma_inst64_snitch_pkg::DMDST : begin
                    idma_fe_req_d.burst_req.dst_addr[31:0] = acc_req_i.data_arga[31:0];
                    idma_fe_req_d.burst_req.dst_addr[AxiAddrWidth-1:32] =
                        acc_req_i.data_argb[AxiAddrWidth-1-32:0];
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMDST";
                end

                // start the DMA
                idma_inst64_snitch_pkg::DMCPYI,
                idma_inst64_snitch_pkg::DMCPY : begin
                    // Parse the transfer parameters from the register or immediate.
                    unique casez (acc_req_i.data_op)
                        idma_inst64_snitch_pkg::DMCPYI : begin
                            idma_fe_cfg      = acc_req_i.data_op[21:20];
                            idma_fe_sel_chan = acc_req_i.data_op[24:22];
                        end
                        idma_inst64_snitch_pkg::DMCPY : begin
                            idma_fe_cfg      = acc_req_i.data_argb[1:0];
                            idma_fe_sel_chan = acc_req_i.data_argb[4:2];
                        end
                        default:;
                    endcase

                    dma_op_name = "DMCPY";
                    is_dma_op   = 1'b1;
                    idma_fe_req_d.burst_req.opt.axi_id = idma_fe_sel_chan;
                    idma_fe_req_d.burst_req.length = acc_req_i.data_arga;

                    // Perform the following sequence:
                    // 1. wait for acc response channel to be ready (pready)
                    // 2. request twod transfer (valid)
                    // 3. wait for twod transfer to be accepted (ready)
                    // 4. send acc response (pvalid)
                    // 5. acknowledge acc request (qready)
                    if (acc_res_ready && idma_fe_mx_refuse) begin
                        // an illegal MX configuration is not launched: id 0 and the error bit
                        acc_res.id      = acc_req_i.id;
                        acc_res_valid   = 1'b1;
                        acc_req_ready_o = 1'b1;
                    end else if (acc_res_ready) begin
                        idma_fe_req_valid[idma_fe_sel_chan] = 1'b1;
                        if (idma_fe_req_ready[idma_fe_sel_chan]) begin
                            acc_res.id      = acc_req_i.id;
                            acc_res.data    = next_id[idma_fe_sel_chan];
                            acc_res.error   = 1'b0;
                            acc_res_valid   = 1'b1;
                            acc_req_ready_o = idma_fe_req_ready[idma_fe_sel_chan];
                        end
                    end
                end

                // use init for memset
                idma_inst64_snitch_pkg::DMINIT : begin
                    // Parse the transfer parameters from the immediate.
                    idma_fe_init_cfg   = acc_req_i.data_op[21:20];
                    idma_fe_sel_chan   = acc_req_i.data_op[24:22];


                    dma_op_name = "DMINIT";
                    is_dma_op   = 1'b1;
                    idma_fe_req_d.burst_req.opt.axi_id       = idma_fe_sel_chan;
                    idma_fe_req_d.burst_req.length           = acc_req_i.data_arga;
                    idma_fe_req_d.burst_req.opt.src_protocol = idma_pkg::INIT;
                    idma_fe_req_d.burst_req.opt.compute      = '0;

                    // save correct value as src addr, depending on cfg
                    case (idma_fe_init_cfg)
                        2'b00 : idma_fe_req_d.burst_req.src_addr[AxiAddrWidth-1:0] = 0;
                        2'b01 : idma_fe_req_d.burst_req.src_addr[AxiAddrWidth-1:0] = 'b11111111;
                        // else: DMSRC already added the value to idma_fe_req_d.burst_req.src_addr[AxiAddrWidth-1:0]
                        default:;
                    endcase

                    // Perform the following sequence:
                    // 1. wait for acc response channel to be ready (pready)
                    // 2. request twod transfer (valid)
                    // 3. wait for twod transfer to be accepted (ready)
                    // 4. send acc response (pvalid)
                    // 5. acknowledge acc request (qready)
                    if (EnableTcdmObi) begin
                        if (acc_res_ready) begin
                            idma_fe_req_valid[idma_fe_sel_chan] = 1'b1;
                            if (idma_fe_req_ready[idma_fe_sel_chan]) begin
                                acc_res.id      = acc_req_i.id;
                                acc_res.data    = next_id[idma_fe_sel_chan];
                                acc_res.error   = 1'b0;
                                acc_res_valid   = 1'b1;
                                acc_req_ready_o = idma_fe_req_ready[idma_fe_sel_chan];
                            end
                        end
                    end else if (acc_res_ready) begin
                        // No INIT read port here; retire the memset with the default error.
                        acc_res.id      = acc_req_i.id;
                        acc_res_valid   = 1'b1;
                        acc_req_ready_o = 1'b1;
                    end
                end

                // status of the DMA
                idma_inst64_snitch_pkg::DMSTATI,
                idma_inst64_snitch_pkg::DMSTAT: begin
                    // Parse the status index from the register or immediate.
                    unique casez (acc_req_i.data_op)
                        idma_inst64_snitch_pkg::DMSTATI : begin
                            idma_fe_status   = acc_req_i.data_op[21:20];
                            idma_fe_sel_chan = acc_req_i.data_op[24:22];
                        end
                        idma_inst64_snitch_pkg::DMSTAT : begin
                            idma_fe_status   = acc_req_i.data_argb[1:0];
                            idma_fe_sel_chan = acc_req_i.data_argb[4:2];
                        end
                        default:;
                    endcase
                    dma_op_name = "DMSTAT";
                    is_dma_op   = 1'b1;

                    // Compose the response
                    acc_res.id    = acc_req_i.id;
                    acc_res.error = 1'b0;
                    case (idma_fe_status)
                        2'b00 : acc_res.data = completed_id[idma_fe_sel_chan];
                        2'b01 : acc_res.data = next_id[idma_fe_sel_chan];
                        2'b10 : acc_res.data = {{{8'd63}{1'b0}}, busy_o[idma_fe_sel_chan]};
                        2'b11 : acc_res.data = {{{8'd63}{1'b0}},
                                                !idma_fe_req_ready[idma_fe_sel_chan]};
                        default:;
                    endcase

                    // Wait for acc response channel to become ready, then ack the
                    // request.
                    if (acc_res_ready) begin
                        acc_res_valid   = 1'b1;
                        acc_req_ready_o = 1'b1;
                    end
                end

                // manipulate the strides
                idma_inst64_snitch_pkg::DMSTR : begin
                    idma_fe_req_d.d_req[0].src_strides = acc_req_i.data_arga;
                    idma_fe_req_d.d_req[0].dst_strides = acc_req_i.data_argb;
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMSTR";
                end

                // manipulate the repetitions
                idma_inst64_snitch_pkg::DMREP : begin
                    idma_fe_req_d.d_req[0].reps = acc_req_i.data_arga;
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMREP";
                end

                // write the user field
                idma_inst64_snitch_pkg::DMUSER : begin
                    // Assign the user bits according to the size of AxiUserWidth
                    idma_fe_req_d.burst_req.user = decoded_user;
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMUSER";
                end

                // latch the on-the-fly compute configuration (registered below) or a setter
                idma_inst64_snitch_pkg::DMOPC : begin
                    unique case (acc_req_i.data_arga[idma_inst64_compute_pkg::Rs1OpcByteLsb +:
                                                     idma_inst64_compute_pkg::Rs1OpcByteWidth])
                        idma_inst64_compute_pkg::OpcMxScaleAddr:
                            idma_fe_req_d.burst_req.scale_addr = addr_t'(
                                idma_inst64_compute_pkg::opc_mx_scale_addr(acc_req_i.data_arga,
                                                                           acc_req_i.data_argb));
                        idma_inst64_compute_pkg::OpcMxScaleStride:
                            idma_fe_req_d.d_req[0].scale_strides = strides_t'(
                                idma_inst64_compute_pkg::opc_mx_scale_stride(acc_req_i.data_arga,
                                                                             acc_req_i.data_argb));
                        default: ;
                    endcase
                    acc_req_ready_o = 1'b1;
                    is_dma_op       = 1'b1;
                    dma_op_name     = "DMOPC";
                end

                default:;
            endcase
        end

        //----------------
        // Address decode
        //----------------

        if (idma_fe_req_d.burst_req.opt.src_protocol != idma_pkg::INIT) begin

            // error handling
            // assign idx_src = (idx_src_error) ? 32'd4 : (idx_src);
            // assign idx_dst = (idx_dst_error) ? 32'd4 : (idx_dst);

            unique casez (idx_src)
                idma_pkg::ToSoC : begin //SoCDMAOut
                    idma_fe_req_d.burst_req.opt.src_protocol = idma_pkg::AXI;
                end
                idma_pkg::TCDMDMA : begin //TCDM
                    idma_fe_req_d.burst_req.opt.src_protocol = idma_pkg::OBI;
                end
                default : begin //SoCDMAOut
                    idma_fe_req_d.burst_req.opt.src_protocol = idma_pkg::AXI;
                end
            endcase
        end
        unique casez (idx_dst)
            idma_pkg::ToSoC : begin //SoCDMAOut
                idma_fe_req_d.burst_req.opt.dst_protocol = idma_pkg::AXI;
            end
            idma_pkg::TCDMDMA : begin //TCDM
                idma_fe_req_d.burst_req.opt.dst_protocol = idma_pkg::OBI;
            end
            default : begin //SoCDMAOut
                idma_fe_req_d.burst_req.opt.dst_protocol = idma_pkg::AXI;
            end
        endcase
        if (idma_fe_req_d.burst_req.user != '0) begin
            idma_fe_req_d.burst_req.opt.dst_protocol = idma_pkg::AXI;
        end
    end

    // twod handling
    assign idma_fe_twod = idma_fe_cfg[1];
    always_comb begin : gen_twod_bypass
        // default: pass-through
        idma_fe_req = idma_fe_req_d;
        if (!idma_fe_twod) begin
            idma_fe_req.d_req[0].reps = 'd1;
        end
    end

    //--------------------------------------
    // State
    //--------------------------------------
    `FF(idma_fe_req_q, idma_fe_req_d, '0)

    // DMOPC persists across transfers until the next DMOPC; reset is a plain copy
    assign idma_fe_dmopc  = acc_req_valid_i & acc_req_ready_o &
                            (acc_req_i.data_op ==? idma_inst64_snitch_pkg::DMOPC);
    assign idma_fe_setter = idma_inst64_compute_pkg::opc_is_setter(
                                acc_req_i.data_arga[idma_inst64_compute_pkg::Rs1OpcByteLsb +:
                                                    idma_inst64_compute_pkg::Rs1OpcByteWidth]);
    `FFL(idma_fe_compute_q,
         idma_inst64_compute_pkg::opc_decode(acc_req_i.data_arga, acc_req_i.data_argb),
         idma_fe_dmopc & ~idma_fe_setter, '0)

    // DMCPY refuses an unelaborated op and an illegal MX copy (snitch.md lists the cases)
    logic idma_fe_mx_twod, idma_fe_op_bad, idma_fe_mx_bad, idma_fe_mx_port_obi;
    assign idma_fe_mx_twod   = (acc_req_i.data_op ==? idma_inst64_snitch_pkg::DMCPYI) ?
                               acc_req_i.data_op[21] : acc_req_i.data_argb[1];
    assign idma_fe_op_bad    = (idma_fe_compute_q.op != idma_pkg::COMPUTE_NONE) &
                               ~idma_pkg::compute_op_supported(ComputeOps, idma_fe_compute_q.op);
    // the scale plane travels on the port of the plane it belongs to (dequant: source)
    assign idma_fe_mx_port_obi =
        ((idma_fe_compute_q.op inside {idma_pkg::COMPUTE_MXDEQUANT,
                                       idma_pkg::COMPUTE_MXDEQUANT_FP16}) ?
         idma_fe_req_d.burst_req.opt.src_protocol :
         idma_fe_req_d.burst_req.opt.dst_protocol) == idma_pkg::OBI;
    assign idma_fe_mx_bad    = ~idma_pkg::mx_elem_legal(idma_fe_compute_q.params.mx.elem_fmt) |
                               (idma_fe_mx_port_obi != (idx_scale == idma_pkg::TCDMDMA)) |
                               (idma_fe_req_q.burst_req.src_addr[OffsetWidth-1:0] != '0) |
                               (idma_fe_req_q.burst_req.dst_addr[OffsetWidth-1:0] != '0) |
                               ((acc_req_i.data_arga &
                                 (idma_pkg::compute_in_bytes(idma_fe_compute_q.op) - 1)) != '0) |
                               ~idma_pkg::compute_out_len_fits(idma_fe_compute_q.op,
                                   64'(acc_req_i.data_arga), TFLenWidth) |
                               (idma_fe_mx_twod & (idma_fe_req_q.d_req[0].reps > 'd1) &
                                ((idma_fe_req_q.d_req[0].src_strides[OffsetWidth-1:0] != '0) |
                                 (idma_fe_req_q.d_req[0].dst_strides[OffsetWidth-1:0] != '0)));
    assign idma_fe_mx_refuse = idma_fe_compute_q.enable & (idma_fe_op_bad |
                               (idma_pkg::compute_op_is_mx(idma_fe_compute_q.op) & idma_fe_mx_bad));


    //--------------------------------------
    // DMA Tracer
    //--------------------------------------
    // only activate tracer if requested
`ifndef SYNTHESIS
    if (DMATracing) begin : gen_tracer
        for (genvar c = 0; c < NumChannels; c++) begin : gen_channels
            // derive the name of the trace file from the hart and channel IDs
            string trace_file;
            initial begin
                // We need to schedule the assignment into a safe region, otherwise
                // `hart_id_i` won't have a value assigned at the beginning of the first
                // delta cycle.
`ifndef VERILATOR
                #0;
`endif
                $sformat(trace_file, "dma_trace_%05x_%05x.log", hart_id_i, c);
            end
            // attach the tracer
            if (EnableTcdmObi) begin : gen_obi_trace
                `IDMA_TRACER_R_INIT_RW_AXI_RW_OBI(
                    gen_backend[c].gen_obi_backend.i_idma_backend_r_init_rw_axi_rw_obi, trace_file);
            end else begin : gen_axi_trace
                `IDMA_TRACER_RW_AXI(
                    gen_backend[c].gen_axi_backend.i_idma_backend_rw_axi, trace_file);
            end
        end
    end
`endif

    //--------------------------------------
    // ASSERTION
    //--------------------------------------
    // The DMUSER field op-code supports axi user field width only up to 64 Bits.
    `ASSERT_INIT(CheckAxiUserField, AxiUserWidth <= 64);

`ifndef SYNTHESIS
    // Every queued or in-flight request holds exactly one id in (completed_id, next_id)
    for (genvar c = 0; c < NumChannels; c++) begin : gen_tf_id_check
        logic   fe_push;
        tf_id_t inflight_q;
        assign fe_push = idma_fe_req_valid[c] & idma_fe_req_ready[c];
        `FF(inflight_q, inflight_q + tf_id_t'(fe_push) - tf_id_t'(retire_id[c]), '0)
        // the guard skips the id wraparound window
        `ASSERT(TfIdMatchesInflight, (next_id[c] > completed_id[c]) |->
                (next_id[c] - completed_id[c] - tf_id_t'(1) == inflight_q), clk_i, !rst_ni)
    end
`endif

    // Every latched DMOPC byte must decode; an unknown byte silently falls back to a copy.
    `ASSERT_NEVER(DmopcUnknownOpcode,
                  idma_fe_dmopc & ~idma_inst64_compute_pkg::opc_known(
                      acc_req_i.data_arga[idma_inst64_compute_pkg::Rs1OpcByteLsb +:
                                          idma_inst64_compute_pkg::Rs1OpcByteWidth]),
                  clk_i, !rst_ni)

    // A DMOPC field crossing bit 31 is unreachable from an RV32 core that sign-extends rs1/rs2.
    if (!idma_inst64_compute_pkg::LayoutRv32Safe) begin : gen_compute_layout_check
        $fatal(1, "idma_inst64_top: the DMOPC operand layout has a field crossing bit 31");
    end

    // A DMOPC field narrower than the type it carries truncates; target/sw ships these widths.
    if (!idma_inst64_compute_pkg::LayoutWidthsDeclared) begin : gen_compute_width_check
        $fatal(1, "idma_inst64_top: the DMOPC operand layout does not match the RTL field widths");
    end

    // Overlapping DMOPC fields alias onto each other and silently corrupt the decode.
    if (!idma_inst64_compute_pkg::LayoutDisjoint) begin : gen_compute_overlap_check
        $fatal(1, "idma_inst64_top: the DMOPC operand layout has overlapping fields");
    end

    // The DMOPC scale setters must keep the scale plane on its 64 B line by construction.
    if ((32'd1 << idma_inst64_compute_pkg::MxScaleAddrUnitLog2) % idma_pkg::MxScaleSlotBytes != 0 ||
        (32'd1 << idma_inst64_compute_pkg::MxScaleStrideUnitLog2) % idma_pkg::MxScaleSlotBytes != 0)
    begin : gen_compute_scale_unit_check
        $fatal(1, "idma_inst64_top: the DMOPC scale setters do not keep 64 B alignment");
    end

    // A compute op the RDL adds but DMOPC never encodes is unreachable, not a plain copy.
    if (!idma_inst64_compute_pkg::ComputeOpsMapped) begin : gen_compute_op_map_check
        $fatal(1, "idma_inst64_top: idma_pkg::compute_op_e value %0d has no DMOPC opcode byte",
               idma_inst64_compute_pkg::UnmappedComputeOp);
    end

endmodule
