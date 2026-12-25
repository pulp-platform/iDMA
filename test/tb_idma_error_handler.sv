// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// Authors:
// - Avinash Kollu

// Error recovery regression for the rw_axi backend. Directed cases cover single events, the
// random part mixes errors, actions and backpressure. Every accepted transfer has to complete
// exactly once, in order, with its own last flag and only after its write responses returned.
// Zero-length transfers are not covered.

module tb_idma_error_handler #(
  parameter int unsigned DataWidth     = 64,
  parameter int unsigned NumAxInFlight = 4,
  parameter int unsigned BufferDepth   = 3,
  parameter int unsigned MemSysDepth   = 0,
  parameter bit          DecoupleRw    = 1'b0,
  parameter bit          Aborts        = 1'b1,
  parameter int unsigned NumRandom     = 400
);

  localparam time         TCK       = 10ns;
  localparam int unsigned AddrWidth = 32;
  localparam int unsigned StrbWidth = DataWidth / 8;
  localparam int unsigned Timeout   = 20000;

  typedef logic [AddrWidth-1:0] addr_t;
  typedef logic [DataWidth-1:0] data_t;
  typedef logic [StrbWidth-1:0] strb_t;

  typedef struct packed {
    addr_t       src;
    addr_t       dst;
    logic [31:0] len;
    logic        last;
    logic        decouple_aw;
  } xfer_t;

  typedef struct packed {
    addr_t         addr;
    axi_pkg::len_t len;
  } burst_t;

  // ── DUT ──
  logic clk, rst_n;
  xfer_t req;
  logic  req_valid, req_ready;
  logic  rsp_valid, rsp_ready, rsp_error, rsp_last;
  axi_pkg::resp_t      rsp_cause;
  idma_pkg::err_type_t rsp_type;
  addr_t               rsp_addr;
  logic                   eh_valid, eh_ready;
  idma_pkg::idma_eh_req_t eh_req;
  burst_t ar, aw;
  logic   ar_valid, ar_ready, aw_valid, aw_ready;
  logic   r_valid, r_ready, r_last, w_valid, w_ready, w_last, b_valid, b_ready;
  axi_pkg::resp_t r_resp, b_resp;
  data_t  r_data, w_data;
  strb_t  w_strb;
  idma_pkg::idma_busy_t busy;

  initial begin
    clk = 1'b0;
    forever #(TCK/2) clk = ~clk;
  end

  idma_backend_synth_rw_axi #(
    .DataWidth     ( DataWidth     ),
    .AddrWidth     ( AddrWidth     ),
    .NumAxInFlight ( NumAxInFlight ),
    .BufferDepth   ( BufferDepth   ),
    .MemSysDepth   ( MemSysDepth   ),
    .ErrorHandling ( 1'b1          )
  ) i_dut (
    .clk_i ( clk ),
    .rst_ni ( rst_n ),
    .req_valid_i ( req_valid ),
    .req_ready_o ( req_ready ),
    .req_length_i ( req.len ),
    .req_src_addr_i ( req.src ),
    .req_dst_addr_i ( req.dst ),
    .req_src_protocol_i ( idma_pkg::AXI ),
    .req_dst_protocol_i ( idma_pkg::AXI ),
    .req_axi_id_i ( '0 ),
    .req_src_burst_i ( axi_pkg::BURST_INCR ),
    .req_src_cache_i ( '0 ),
    .req_src_lock_i ( '0 ),
    .req_src_prot_i ( '0 ),
    .req_src_qos_i ( '0 ),
    .req_src_region_i ( '0 ),
    .req_dst_burst_i ( axi_pkg::BURST_INCR ),
    .req_dst_cache_i ( '0 ),
    .req_dst_lock_i ( '0 ),
    .req_dst_prot_i ( '0 ),
    .req_dst_qos_i ( '0 ),
    .req_dst_region_i ( '0 ),
    .req_decouple_aw_i ( req.decouple_aw ),
    .req_decouple_rw_i ( DecoupleRw ),
    .req_src_max_llen_i ( 3'd2 ),
    .req_dst_max_llen_i ( 3'd2 ),
    .req_src_reduce_len_i ( 1'b1 ),
    .req_dst_reduce_len_i ( 1'b1 ),
    .req_last_i ( req.last ),
    .req_compute_enable_i ( 1'b0 ),
    .req_compute_op_i ( idma_pkg::compute_op_e'('0) ),
    .req_compute_params_i ( '0 ),
    .req_scale_addr_i ( '0 ),
    .rsp_valid_o ( rsp_valid ),
    .rsp_ready_i ( rsp_ready ),
    .rsp_cause_o ( rsp_cause ),
    .rsp_err_type_o ( rsp_type ),
    .rsp_burst_addr_o ( rsp_addr ),
    .rsp_error_o ( rsp_error ),
    .rsp_last_o ( rsp_last ),
    .eh_req_valid_i ( eh_valid ),
    .eh_req_ready_o ( eh_ready ),
    .eh_req_i ( eh_req ),
    .axi_ar_id_o ( ),
    .axi_ar_addr_o ( ar.addr ),
    .axi_ar_len_o ( ar.len ),
    .axi_ar_size_o ( ),
    .axi_ar_burst_o ( ),
    .axi_ar_lock_o ( ),
    .axi_ar_cache_o ( ),
    .axi_ar_prot_o ( ),
    .axi_ar_qos_o ( ),
    .axi_ar_region_o ( ),
    .axi_ar_user_o ( ),
    .axi_ar_valid_o ( ar_valid ),
    .axi_ar_ready_i ( ar_ready ),
    .axi_r_id_i ( '0 ),
    .axi_r_data_i ( r_data ),
    .axi_r_resp_i ( r_resp ),
    .axi_r_last_i ( r_last ),
    .axi_r_user_i ( '0 ),
    .axi_r_valid_i ( r_valid ),
    .axi_r_ready_o ( r_ready ),
    .axi_aw_id_o ( ),
    .axi_aw_addr_o ( aw.addr ),
    .axi_aw_len_o ( aw.len ),
    .axi_aw_size_o ( ),
    .axi_aw_burst_o ( ),
    .axi_aw_lock_o ( ),
    .axi_aw_cache_o ( ),
    .axi_aw_prot_o ( ),
    .axi_aw_qos_o ( ),
    .axi_aw_region_o ( ),
    .axi_aw_atop_o ( ),
    .axi_aw_user_o ( ),
    .axi_aw_valid_o ( aw_valid ),
    .axi_aw_ready_i ( aw_ready ),
    .axi_w_data_o ( w_data ),
    .axi_w_strb_o ( w_strb ),
    .axi_w_last_o ( w_last ),
    .axi_w_user_o ( ),
    .axi_w_valid_o ( w_valid ),
    .axi_w_ready_i ( w_ready ),
    .axi_b_id_i ( '0 ),
    .axi_b_resp_i ( b_resp ),
    .axi_b_user_i ( '0 ),
    .axi_b_valid_i ( b_valid ),
    .axi_b_ready_o ( b_ready ),
    .idma_busy_o ( busy )
  );

  // ── Case configuration ──
  xfer_t       todo [$];                // transfers of the case
  int unsigned req_gap [$];             // idle cycles before each transfer
  bit          rd_err [addr_t];         // beat address answers with SLVERR
  bit          wr_err [addr_t];         // burst address answers with DECERR
  int unsigned r_wait, b_wait;          // cycles before the first beat of a burst / each B
  int unsigned eh_wait;                 // cycles before an action
  idma_pkg::eh_action_e action;
  int unsigned stall_pct, err_pct, abort_pct;
  int unsigned rsp_stall;               // first of eight cycles without rsp_ready, 0: none
  bit          exp_flush;               // the ABORT of the case has to flush

  // ── Scoreboard ──
  string       name;
  int unsigned total_errs, errs;
  xfer_t       open [$];
  bit          tainted [$];
  bit [7:0]    mem [addr_t];
  int unsigned num_acc, num_done, num_rep, num_aw, num_w, num_b;
  int unsigned cycles;

  function automatic void fail(input string msg);
    errs++;
    if (errs <= 3) $display("[EH] %s: %s (t=%0t)", name, msg, $time);
  endfunction

  function automatic bit chance(input int unsigned pct);
    return $urandom_range(99) < pct;
  endfunction

  function automatic bit [7:0] pattern(input addr_t a);
    return a[7:0] ^ a[15:8] ^ {a[19:16], a[23:20]} ^ 8'h5a;
  endfunction

  function automatic addr_t beat_addr(input burst_t burst, input int unsigned beat);
    return (beat == 0) ? burst.addr : ((burst.addr / StrbWidth) + beat) * StrbWidth;
  endfunction

  // ── Request source ──
  int unsigned gap;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      req_valid <= 1'b0;
      req       <= '0;
      gap       <= 0;
    end else if (!req_valid || req_ready) begin
      req_valid <= 1'b0;
      if (todo.size() != 0) begin
        if (gap < req_gap[0]) gap <= gap + 1;
        else begin
          req       <= todo.pop_front();
          req_valid <= 1'b1;
          gap       <= 0;
          void'(req_gap.pop_front());
        end
      end
    end
  end

  // ── Read memory ──
  burst_t      ar_q [$];
  int unsigned r_beat, r_cnt;
  always @(posedge clk or negedge rst_n) begin
    automatic addr_t a;
    if (!rst_n) begin
      ar_q.delete();
      r_beat   = 0;
      r_cnt    = 0;
      r_valid  <= 1'b0;
      r_last   <= 1'b0;
      r_resp   <= axi_pkg::RESP_OKAY;
      r_data   <= '0;
      ar_ready <= 1'b0;
    end else begin
      ar_ready <= !chance(stall_pct);
      if (ar_valid && ar_ready) ar_q.push_back(ar);
      if (r_valid && r_ready) begin
        r_valid <= 1'b0;
        if (r_last) begin
          void'(ar_q.pop_front());
          r_beat = 0;
          r_cnt  = 0;
        end else r_beat++;
      end
      if ((!r_valid || r_ready) && ar_q.size() != 0) begin
        if (r_cnt < r_wait) r_cnt++;
        else if (!chance(stall_pct)) begin
          a = beat_addr(ar_q[0], r_beat);
          r_valid <= 1'b1;
          r_last  <= r_beat == 32'(ar_q[0].len);
          r_resp  <= (rd_err.exists(a) || chance(err_pct)) ? axi_pkg::RESP_SLVERR
                                                           : axi_pkg::RESP_OKAY;
          for (int unsigned i = 0; i < StrbWidth; i++)
            r_data[i*8 +: 8] <= pattern((a / StrbWidth) * StrbWidth + i);
        end
      end
    end
  end

  // ── Write memory ──
  burst_t      aw_q [$], b_q [$];
  int unsigned w_beat, w_done, b_cnt;
  data_t       wd_q [$];
  strb_t       ws_q [$];
  always @(posedge clk or negedge rst_n) begin
    automatic addr_t a;
    if (!rst_n) begin
      aw_q.delete();
      b_q.delete();
      wd_q.delete();
      ws_q.delete();
      w_done   = 0;
      w_beat   = 0;
      b_cnt    = 0;
      b_valid  <= 1'b0;
      b_resp   <= axi_pkg::RESP_OKAY;
      aw_ready <= 1'b0;
      w_ready  <= 1'b0;
    end else begin
      aw_ready <= !chance(stall_pct);
      w_ready  <= !chance(stall_pct);
      if (aw_valid && aw_ready) begin
        aw_q.push_back(aw);
        num_aw++;
      end
      if (w_valid && w_ready) begin
        wd_q.push_back(w_data);
        ws_q.push_back(w_strb);
        if (w_last) begin
          w_done++;
          num_w++;
        end
      end
      while (aw_q.size() != 0 && w_done != 0) begin
        for (int unsigned beat = 0; beat <= 32'(aw_q[0].len); beat++) begin
          a = (beat_addr(aw_q[0], beat) / StrbWidth) * StrbWidth;
          if (wd_q.size() == 0) fail("W burst shorter than its AW");
          else begin
            for (int unsigned i = 0; i < StrbWidth; i++)
              if (ws_q[0][i]) mem[a + i] = wd_q[0][i*8 +: 8];
            void'(wd_q.pop_front());
            void'(ws_q.pop_front());
          end
        end
        b_q.push_back(aw_q.pop_front());
        w_done--;
      end
      if (b_valid && b_ready) begin
        b_valid <= 1'b0;
        b_cnt   = 0;
        num_b++;
      end
      if ((!b_valid || b_ready) && b_q.size() != 0) begin
        if (b_cnt < b_wait) b_cnt++;
        else if (!chance(stall_pct)) begin
          b_valid <= 1'b1;
          b_resp  <= (wr_err.exists(b_q[0].addr) || chance(err_pct)) ? axi_pkg::RESP_DECERR
                                                                     : axi_pkg::RESP_OKAY;
          void'(b_q.pop_front());
        end
      end
    end
  end

  // ── Recovery actions ──
  bit          eh_pend;
  int unsigned eh_cnt;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      eh_valid <= 1'b0;
      eh_req   <= idma_pkg::CONTINUE;
      eh_pend  = 1'b0;
    end else begin
      if (eh_valid && eh_ready) eh_valid <= 1'b0;
      if (rsp_valid && rsp_ready && rsp_error) begin
        eh_pend = 1'b1;
        eh_cnt  = (stall_pct != 0) ? $urandom_range(eh_wait) : eh_wait;
      end
      if (eh_pend) begin
        if (eh_cnt != 0) eh_cnt--;
        else begin
          eh_pend  = 1'b0;
          eh_valid <= 1'b1;
          eh_req   <= (stall_pct != 0) ? idma_pkg::idma_eh_req_t'(chance(abort_pct)) : action;
        end
      end
    end
  end

  // ── Response checks ──
  bit          stalled_q, flushing;
  addr_t       b_open [$];              // write bursts without a response
  logic [AddrWidth+$bits(axi_pkg::resp_t)+$bits(idma_pkg::err_type_t)+1:0] rsp_q;
  always @(posedge clk or negedge rst_n) begin
    automatic bit r_err, b_err, rep, bad;
    if (!rst_n) begin
      rsp_ready <= 1'b0;
      stalled_q = 1'b0;
      flushing  = 1'b0;
      b_open.delete();
    end else begin
      rsp_ready <= !chance(stall_pct) &&
                   !(rsp_stall != 0 && cycles >= rsp_stall && cycles < rsp_stall + 8);
      if (aw_valid && aw_ready) b_open.push_back(aw.addr);
      if (b_valid && b_ready) void'(b_open.pop_front());

      // no byte may be written once a flush started
      if (flushing && w_valid && w_strb != '0) fail("write not masked during a flush");
      if (exp_flush && eh_valid && eh_ready) flushing = 1'b1;
      if (rsp_valid && rsp_ready && !rsp_error) flushing = 1'b0;
      cycles++;
      r_err = r_valid && r_ready && (r_resp != axi_pkg::RESP_OKAY);
      b_err = b_valid && b_ready && (b_resp != axi_pkg::RESP_OKAY);
      rep   = rsp_valid && rsp_ready && rsp_error;

      if (rep) begin
        num_rep++;
        foreach (tainted[i]) tainted[i] = 1'b1;
        if (open.size() == 0) fail("error report without an open transfer");
        else if (rsp_last != open[0].last)
          fail("error report carries the wrong last flag");
        // the event has to leave the bus together with its report, else it is reported again
        if (rsp_type == idma_pkg::BUS_READ && !r_err)  fail("reported read error not consumed");
        if (rsp_type == idma_pkg::BUS_WRITE && !b_err) fail("reported write error not consumed");
      end
      // outside of a flush no error may pass unnoticed
      if (!busy.eh_fsm_busy) begin
        if (r_err && !(rep && rsp_type == idma_pkg::BUS_READ))  fail("read error lost");
        if (b_err && !(rep && rsp_type == idma_pkg::BUS_WRITE)) fail("write error lost");
      end

      if (open.size() != 0 && !busy.eh_cnt_busy) fail("not busy with an open transfer");

      // a stalled response has to stay as it is
      if (stalled_q &&
          (!rsp_valid || {rsp_error, rsp_last, rsp_cause, rsp_type, rsp_addr} != rsp_q))
        fail("stalled response changed");
      stalled_q = rsp_valid && !rsp_ready;
      rsp_q     = {rsp_error, rsp_last, rsp_cause, rsp_type, rsp_addr};

      if (rsp_valid && rsp_ready && !rsp_error) begin
        num_done++;
        if (open.size() == 0) fail("completion without an open transfer");
        else begin
          if (rsp_last != open[0].last) fail("completion carries the wrong last flag");
          if (!tainted[0]) begin
            bad = 1'b0;
            for (int unsigned i = 0; i < open[0].len; i++)
              if (!mem.exists(open[0].dst + i) ||
                  mem[open[0].dst + i] != pattern(open[0].src + i)) bad = 1'b1;
            if (bad) fail("data of an error-free transfer is wrong");
          end
          foreach (b_open[i])
            if (b_open[i] >= (open[0].dst / StrbWidth) * StrbWidth &&
                b_open[i] < open[0].dst + open[0].len)
              fail("completion before the last write response");
          void'(open.pop_front());
          void'(tainted.pop_front());
        end
      end

      if (req_valid && req_ready) begin
        open.push_back(req);
        tainted.push_back(1'b0);
        num_acc++;
      end
    end
  end

  // ── Case runner ──
  task automatic setup(input string n);
    name = n;
    errs = 0;
    rst_n = 1'b0;
    todo.delete(); req_gap.delete(); rd_err.delete(); wr_err.delete();
    open.delete(); tainted.delete(); mem.delete();
    num_acc = 0; num_done = 0; num_rep = 0; num_aw = 0; num_w = 0; num_b = 0;
    r_wait = 0; b_wait = 0; eh_wait = 0; cycles = 0;
    stall_pct = 0; err_pct = 0; abort_pct = 0;
    rsp_stall = 0; exp_flush = 1'b0;
    action = idma_pkg::CONTINUE;
    repeat (2) @(negedge clk);
  endtask

  function automatic void add(input addr_t src, input addr_t dst, input int unsigned len,
                              input bit last, input int unsigned idle = 0,
                              input bit decouple_aw = 1'b0);
    automatic xfer_t t;
    t.src = src; t.dst = dst; t.len = len; t.last = last; t.decouple_aw = decouple_aw;
    todo.push_back(t);
    req_gap.push_back(idle);
  endfunction

  task automatic run(input int unsigned exp_rep = 0, input bit check_rep = 1'b0);
    automatic int unsigned n = todo.size();
    rst_n = 1'b1;
    while ((num_done < n || busy != '0) && cycles < Timeout) @(negedge clk);
    // late events
    repeat (b_wait + 20) @(negedge clk);
    if (num_done != n) fail($sformatf("%0d of %0d transfers completed", num_done, n));
    if (busy != '0) fail($sformatf("still busy (%b)", busy));
    if (num_aw != num_b || num_w != num_b)
      fail($sformatf("open writes: AW %0d W %0d B %0d", num_aw, num_w, num_b));
    if (check_rep && num_rep != exp_rep)
      fail($sformatf("%0d error reports, expected %0d", num_rep, exp_rep));
    total_errs += errs;
  endtask

  localparam addr_t S = 32'h0001_0000;
  localparam addr_t D = 32'h0010_0000;
  localparam int unsigned B = StrbWidth;
  // a burst holds up to four beats (max_llen 2)
  localparam int unsigned Burst = 4 * B;

  initial begin
    automatic int unsigned len;
    automatic addr_t       src, dst;
    rst_n = 1'b0;
    total_errs = 0;

    // write response returns long after the aborted transfer drained
    for (int unsigned i = 0; i < 2; i++) begin
      setup($sformatf("abort_late_b_%0d", i));
      add(S, D + i, 2*B - i, 1'b1);
      rd_err[S + B] = 1'b1; b_wait = 20; action = idma_pkg::ABORT;
      run(1, 1'b1);
    end

    setup("abort_late_b_err");
    add(S, D, 2*B, 1'b1);
    rd_err[S + B] = 1'b1; wr_err[D] = 1'b1; b_wait = 20; action = idma_pkg::ABORT;
    run();

    // the deferred completion belongs to the transfer that failed
    for (int unsigned i = 0; i < 2; i++) begin
      setup($sformatf("last_flag_%0d", i));
      add(S, D, B, 1'b1);
      add(S + 'h1000, D + 'h1000, B, 1'b0);
      add(S + 'h2000, D + 'h2000, B, 1'b1);
      wr_err[D] = 1'b1; action = (i == 0) ? idma_pkg::CONTINUE : idma_pkg::ABORT; eh_wait = 4;
      run(1, 1'b1);
    end

    // an ABORT stops the remaining bursts, a CONTINUE does not
    for (int unsigned i = 0; i < 2; i++) begin
      setup($sformatf("long_%0d", i));
      add(S, D, 40*Burst, 1'b1);
      rd_err[S + Burst] = 1'b1;
      action    = (i == 0) ? idma_pkg::CONTINUE : idma_pkg::ABORT;
      exp_flush = i == 1;
      run(1, 1'b1);
      if ((num_aw < 40) != exp_flush) begin
        fail($sformatf("%0d of 40 bursts issued", num_aw));
        total_errs++;
      end
    end

    // both errors in the same cycle, for every alignment of the two channels
    for (int unsigned i = 0; i < 12; i++) begin
      setup($sformatf("same_cycle_%0d", i));
      add(S, D, B, 1'b1);
      add(S + 'h1000, D + 'h1000, B, 1'b0);
      wr_err[D] = 1'b1; rd_err[S + 'h1000] = 1'b1; b_wait = i; r_wait = 4;
      run(2, 1'b1);
    end

    // more accepted transfers than the write response FIFO holds
    setup("full_pipeline");
    for (int unsigned i = 0; i < 2 * (NumAxInFlight + BufferDepth + MemSysDepth) + 4; i++)
      add(S + 'h1000 * i, D + 'h1000 * i, B, i[0]);
    b_wait = 60;
    run(0, 1'b1);

    // the pipeline fills up behind a failing transfer
    for (int unsigned i = 0; i < 2; i++) begin
      setup($sformatf("full_pipeline_err_%0d", i));
      for (int unsigned t = 0; t < 2 * (NumAxInFlight + BufferDepth + MemSysDepth) + 4; t++)
        add(S + 'h1000 * t, D + 'h1000 * t, B, t[0]);
      wr_err[D] = 1'b1; b_wait = 60; eh_wait = 100;
      action = (i == 0) ? idma_pkg::CONTINUE : idma_pkg::ABORT;
      run(1, 1'b1);
    end

    // a read error arrives while a write response is stalled
    for (int unsigned i = 1; i < 24; i++) begin
      setup($sformatf("stalled_rsp_%0d", i));
      add(S, D, B, 1'b1);
      add(S + 'h1000, D + 'h1000, B, 1'b0);
      rd_err[S + 'h1000] = 1'b1; r_wait = 6; rsp_stall = i;
      run(1, 1'b1);
    end

    // the next request arrives around the abort
    for (int unsigned i = 0; i < 24; i++) begin
      setup($sformatf("abort_new_req_%0d", i));
      add(S, D, B, 1'b1);
      add(S + 'h1000, D + 'h1000, 2*B, 1'b0, i);
      rd_err[S] = 1'b1; action = idma_pkg::ABORT; b_wait = 8; eh_wait = 6;
      run(1, 1'b1);
    end

    // random traffic
    for (int unsigned i = 0; i < NumRandom; i++) begin
      setup($sformatf("random_%0d", i));
      for (int unsigned t = 0; t < 12; t++) begin
        len = chance(30) ? $urandom_range(12*Burst, 1) : $urandom_range(2*Burst, 1);
        src = S + 32'(t) * 'h1000 + $urandom_range(B-1);
        dst = D + 32'(t) * 'h1000 + $urandom_range(B-1);
        add(src, dst, len, chance(50), chance(50) ? 0 : $urandom_range(20), chance(30));
      end
      stall_pct = $urandom_range(60, 1);
      err_pct   = $urandom_range(12);
      abort_pct = Aborts ? $urandom_range(100) : 0;
      b_wait    = $urandom_range(12);
      r_wait    = $urandom_range(6);
      eh_wait   = $urandom_range(8);
      run();
    end

    if (total_errs == 0) $display("[EH] ALL PASS");
    else $fatal(1, "[EH] %0d errors", total_errs);
    $finish;
  end

endmodule
