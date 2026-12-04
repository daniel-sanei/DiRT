//-----------------------------------------------------------------------------
// File:    axis_pkt_to_stream_extended_unit_test.sv
//
// Description:
// Unit tests for the INT16_COMPLEX_EXTENDED_TX (0x46) and _EOB (0x56) path of
// dsp_tx (deframer, sample FIFO, axis_tx_control, coefficient export) with
// EXTENDED_TX_ENABLE = 1, and one case on a second dsp_tx built with
// EXTENDED_TX_ENABLE = 0.
//
// Checking:
// * Every sample accepted on axis_tx_sample is compared with a reference
//   model built from the packet list of the test: sample value, ext_coef_valid
//   and, when valid, ext_coef. Each real sample carries a unique nonzero code
//   {1, packet uid, sample index}, so idle, error and purge samples (zero) and
//   real samples cannot be confused. The pad sample of an odd packet is a code
//   that is never expected.
// * Contract: {ext_coef_valid, ext_coef} follows the line at the head of the
//   sample FIFO. ext_coef_valid = 1 and ext_coef = that packet's coefficient
//   for every real sample of an extended packet, and ext_coef_valid = 0 for
//   every real sample of a normal or async packet. On idle, error and purge
//   samples only the sample value (zero) is checked: ext_coef_valid may be 1
//   there while an extended line waits at the head. With the parameter off it
//   is 0 on every sample. With nothing queued at the end of a scenario it must
//   be 0.
// * Coefficient windows (ext_coef_ahead_of_first_sample): for bursts queued
//   ahead of their timestamps, ext_coef_valid = 1 and ext_coef = the burst's
//   coefficient on every clock, not only accept cycles, from before the first
//   sample through the last.
// * Timing model: a burst (or a resynchronised packet) whose timestamp is ts
//   plays its first sample on the first accept cycle with system_time > ts and
//   one sample per accept cycle after that. A burst is late when the
//   transmitter is still busy at its timestamp. An async burst (0x20/0x30)
//   queued behind another burst plays as if its timestamp were the first tick
//   after that burst; an async burst sent to an idle transmitter may start
//   on any accept cycle in a stated window, and is then checked sample by
//   sample from its first sample.
// * The status packets (EOB_ACK, LATE, UNDERFLOW, SEQ_ERROR_*) are compared
//   with the statuses the test expects.
//
// The downstream consumer applies one of three cadences: every clock, or one
// sample every other clock (the tx_interleaver cadence) on either phase.
//
// The bench does not use consumption reports (consumption_period is tied to 0
// and consumption reports are disabled).
//
// Waveform: run with +DUMP to write axis_pkt_to_stream_extended_unit_test.vcd.
//
// Watchdog: each test fails if it runs longer than SVUNIT_TIMEOUT (set below
// unless given on the command line), so a stuck bench fails and the run
// continues with the next test.
//
// License: CERN-OHL-P (See LICENSE.md)
//
//-----------------------------------------------------------------------------

// Per-test watchdog used by SVUnit's SVTEST macro (simulation time in ns).
// The longest test takes about 40 us.
`ifndef SVUNIT_TIMEOUT
 `define SVUNIT_TIMEOUT 400_000
`endif

`include "svunit_defines.svh"
`include "drat_protocol.sv"
`include "axis_pkt_to_stream_pkg.sv"

module axis_pkt_to_stream_extended_unit_test;
   timeunit 1ns;
   timeprecision 1ps;

   import drat_protocol::*;
   import svunit_pkg::svunit_testcase;

   string name = "axis_pkt_to_stream_extended_ut";
   svunit_testcase svunit_ut;

   //=========================================================================
   // Constants
   //=========================================================================
   localparam logic [31:0] FLOW_ID = 32'h0000_0A01;
   localparam logic [31:0] STATUS_FLOW_ID = 32'h0102_0304;
   // Second sample of the last beat of an odd packet. Bit 31 is clear, so it
   // never equals a real sample code, and it is not zero.
   localparam logic [31:0] PAD_SAMPLE = 32'h5A5A_A5A5;
   localparam longint NEVER = 64'h7FFF_FFFF_FFFF_FFFF;
   // Clocks before the first sample of a burst queued ahead of its timestamp
   // for which its coefficient must already be valid.
   localparam int COEF_LEAD = 64;

   // Packet type codes, written as literals so the model does not take them
   // from the package under test.
   localparam logic [7:0] T_NORMAL     = 8'h00;
   localparam logic [7:0] T_NORMAL_EOB = 8'h10;
   localparam logic [7:0] T_EXT        = 8'h46;
   localparam logic [7:0] T_EXT_EOB    = 8'h56;
   localparam logic [7:0] T_ASYNC      = 8'h20; // Timestamp beat present, ignored
   localparam logic [7:0] T_ASYNC_EOB  = 8'h30;
   localparam logic [7:0] T_UNKNOWN    = 8'h40; // Not accepted by the deframer

   // Status codes (payload bits 63:32).
   localparam logic [31:0] ST_EOB_ACK   = 32'h1;
   localparam logic [31:0] ST_UNDERFLOW = 32'h2;
   localparam logic [31:0] ST_SEQ_START = 32'h4;
   localparam logic [31:0] ST_SEQ_MID   = 32'h8;
   localparam logic [31:0] ST_LATE      = 32'h10;

   // axis_deframer state values, used only to confirm that a reset test
   // reached the intended state before the reset.
   localparam int DF_HEADER  = 0;
   localparam int DF_TIME    = 1;
   localparam int DF_PAYLOAD = 2;
   localparam int DF_PURGE   = 3;
   localparam int DF_COEF    = 4;

   //=========================================================================
   // Clock, reset and system time
   //=========================================================================
   logic        clk = 1'b0;
   logic        rst = 1'b1;
   logic [63:0] system_time = 64'd0;

   always #5 clk = ~clk;

   // Free running; never reset, so time keeps increasing across tests.
   always @(posedge clk) system_time <= system_time + 64'd1;

   initial begin
      if ($test$plusargs("DUMP")) begin
         $dumpfile("axis_pkt_to_stream_extended_unit_test.vcd");
         $dumpvars(0, axis_pkt_to_stream_extended_unit_test);
      end
   end

   //=========================================================================
   // CSRs and downstream cadence
   //=========================================================================
   logic deframer_enable;
   logic control_enable;
   logic policy_next_packet;
   // 0: traffic goes to the EXTENDED_TX_ENABLE = 1 instance, 1: to the = 0 one.
   logic sel_off;

   typedef enum int {CAD_FULL, CAD_HALF0, CAD_HALF1} cadence_t;
   cadence_t cadence;
   logic sink_tready;

   // CAD_HALF0 accepts on even system_time, CAD_HALF1 on odd.
   assign sink_tready = (cadence == CAD_FULL) ? 1'b1 :
                        (cadence == CAD_HALF0) ? ~system_time[0] : system_time[0];

   //=========================================================================
   // Buses
   //=========================================================================
   axis_t #(.WIDTH(64)) src(.clk(clk));
   axis_t #(.WIDTH(64)) pkt_on(.clk(clk));
   axis_t #(.WIDTH(64)) pkt_off(.clk(clk));
   axis_t #(.WIDTH(32)) smp_on(.clk(clk));
   axis_t #(.WIDTH(32)) smp_off(.clk(clk));
   axis_t #(.WIDTH(64)) st_on(.clk(clk));
   axis_t #(.WIDTH(64)) st_off(.clk(clk));

   logic        run_on, run_off;
   logic        cv_on, cv_off;
   logic [31:0] coef_on, coef_off;

   assign pkt_on.tdata   = src.tdata;
   assign pkt_on.tlast   = src.tlast;
   assign pkt_on.tvalid  = src.tvalid & ~sel_off;
   assign pkt_off.tdata  = src.tdata;
   assign pkt_off.tlast  = src.tlast;
   assign pkt_off.tvalid = src.tvalid & sel_off;
   assign src.tready     = sel_off ? pkt_off.tready : pkt_on.tready;

   assign smp_on.tready  = sink_tready;
   assign smp_off.tready = sink_tready;
   assign st_on.tready   = 1'b1;
   assign st_off.tready  = 1'b1;

   // Observed outputs of the selected instance.
   logic [31:0] obs_data;
   logic        obs_valid;
   logic        obs_cv;
   logic [31:0] obs_coef;
   logic [63:0] obs_st_data;
   logic        obs_st_valid;
   logic        obs_st_last;

   assign obs_data     = sel_off ? smp_off.tdata  : smp_on.tdata;
   assign obs_valid    = sel_off ? smp_off.tvalid : smp_on.tvalid;
   assign obs_cv       = sel_off ? cv_off         : cv_on;
   assign obs_coef     = sel_off ? coef_off       : coef_on;
   assign obs_st_data  = sel_off ? st_off.tdata   : st_on.tdata;
   assign obs_st_valid = sel_off ? st_off.tvalid  : st_on.tvalid;
   assign obs_st_last  = sel_off ? st_off.tlast   : st_on.tlast;

   //=========================================================================
   // Units under test: the real dsp_tx, parameter on and parameter off
   //=========================================================================
   dsp_tx #(
            .TX_DATA_FIFO_SIZE(10),
            .TX_STATUS_FIFO_SIZE(5),
            .IQ_WIDTH(16),
            .USE_ULTRA(1'b0),
            .EXTENDED_TX_ENABLE(1'b1)
            )
   dut_on (
           .clk(clk),
           .rst(rst),
           .csr_tx_deframer_enable(deframer_enable),
           .csr_tx_status_enable(1'b1),
           .csr_tx_consumption_enable(1'b0),
           .csr_tx_control_enable(control_enable),
           .csr_tx_consumption_period(8'd0),
           .csr_tx_status_flow_id(STATUS_FLOW_ID),
           .csr_tx_consumption_flow_id(STATUS_FLOW_ID),
           .csr_tx_error_policy_next_packet(policy_next_packet),
           .system_time(system_time),
           .run(run_on),
           .ext_coef_valid(cv_on),
           .ext_coef(coef_on),
           .axis_tx_sample(smp_on),
           .axis_tx_packet(pkt_on),
           .axis_tx_status_packet(st_on)
           );

   dsp_tx #(
            .TX_DATA_FIFO_SIZE(10),
            .TX_STATUS_FIFO_SIZE(5),
            .IQ_WIDTH(16),
            .USE_ULTRA(1'b0),
            .EXTENDED_TX_ENABLE(1'b0)
            )
   dut_off (
            .clk(clk),
            .rst(rst),
            .csr_tx_deframer_enable(deframer_enable),
            .csr_tx_status_enable(1'b1),
            .csr_tx_consumption_enable(1'b0),
            .csr_tx_control_enable(control_enable),
            .csr_tx_consumption_period(8'd0),
            .csr_tx_status_flow_id(STATUS_FLOW_ID),
            .csr_tx_consumption_flow_id(STATUS_FLOW_ID),
            .csr_tx_error_policy_next_packet(policy_next_packet),
            .system_time(system_time),
            .run(run_off),
            .ext_coef_valid(cv_off),
            .ext_coef(coef_off),
            .axis_tx_sample(smp_off),
            .axis_tx_packet(pkt_off),
            .axis_tx_status_packet(st_off)
            );

   //=========================================================================
   // Reference model state
   //=========================================================================
   typedef struct {
      logic [7:0]  ptype;
      logic [7:0]  seq;
      longint      ts;
      int          n;     // Samples
      logic [31:0] coef;  // Beat 2 bits 31:0 (extended types only)
      logic [31:0] rsvd;  // Beat 2 bits 63:32 (extended types only)
      int          uid;
   } pkt_t;

   typedef struct packed {
      logic [31:0] data;
      logic        cv;
      logic [31:0] coef;
   } exp_sample_t;

   // A run of samples that plays without a gap from its first accept cycle
   // after ts. Samples due after cut are not played (control disabled).
   // With flex set (async burst sent to an idle transmitter) the run starts
   // on the first accept cycle after ts that carries a nonzero sample, and
   // must have started by the accept cycle at latest.
   typedef struct {
      longint ts;
      longint cut;
      int     count;
      int     label;
      bit     flex;
      longint latest;
   } seg_t;

   // On every clock from t0 to t1, ext_coef_valid = 1 and ext_coef = coef.
   typedef struct {
      longint      t0;
      longint      t1;
      logic [31:0] coef;
      int          label;
   } cwin_t;

   pkt_t        pkts[$];
   exp_sample_t exp_q[$];
   seg_t        segs[$];
   cwin_t       cwins[$];
   int          uid_next = 1;
   int          coef_next = 0;
   longint      scenario_end;

   // Active segment
   int          cur_left;
   longint      cur_cut;
   int          cur_label;
   int          cur_index;

   // Statuses
   logic [63:0] got_st[$];
   logic [63:0] exp_st[$];
   logic [63:0] exp_st_mask[$];
   bit          exp_st_opt[$];
   int          st_beat;

   // Monitor control and counts
   logic        mon_enable = 1'b0;
   int          mon_errors;
   int          n_real, n_idle, n_status;
   int          tot_real = 0, tot_idle = 0, tot_status = 0;
   // Stall observers (see below)
   int          idle_in_time;
   int          idle_in_coef;

   //=========================================================================
   // Model helpers
   //=========================================================================
   function automatic bit model_is_ext(input logic [7:0] t);
      return (t == T_EXT) || (t == T_EXT_EOB);
   endfunction

   // Length field: 16-byte header (24 for extended TX) plus 4 bytes per sample.
   function automatic logic [15:0] model_length(input pkt_t p);
      return (model_is_ext(p.ptype) ? 16'd24 : 16'd16) + 16'(4 * p.n);
   endfunction

   function automatic logic [31:0] sample_value(input int uid, input int k);
      return {1'b1, uid[14:0], k[15:0]};
   endfunction

   function automatic longint now();
      return longint'(system_time);
   endfunction

   function automatic longint step();
      return (cadence == CAD_FULL) ? 64'sd1 : 64'sd2;
   endfunction

   // First accept cycle with system_time > ts.
   function automatic longint first_accept(input longint ts);
      longint t;
      t = ts + 1;
      if ((cadence == CAD_HALF0) && t[0]) t = t + 1;
      if ((cadence == CAD_HALF1) && !t[0]) t = t + 1;
      return t;
   endfunction

   function automatic longint last_accept(input longint ts, input int total);
      return first_accept(ts) + step() * (total - 1);
   endfunction

   function automatic longint at_parity(input longint t, input int par);
      return (t[0] == par[0]) ? t : t + 1;
   endfunction

   // Distinct nonzero coefficients with both halves changing.
   function automatic logic [31:0] new_coef();
      logic [15:0] ci, cq;
      coef_next = coef_next + 1;
      ci = 16'h1000 + 16'(coef_next * 16'h0353);
      cq = 16'hF000 - 16'(coef_next * 16'h0171);
      return {ci, cq};
   endfunction

   function automatic int add_pkt(input logic [7:0] ptype, input logic [7:0] seq, input longint ts,
                                  input int n, input logic [31:0] coef, input logic [31:0] rsvd = 32'h0);
      pkt_t p;
      p.ptype = ptype;
      p.seq = seq;
      p.ts = ts;
      p.n = n;
      p.coef = coef;
      p.rsvd = rsvd;
      p.uid = uid_next;
      uid_next = uid_next + 1;
      pkts.push_back(p);
      return pkts.size() - 1;
   endfunction

   // One burst: sequence numbers from 0, packet timestamps advance by one
   // cadence step per sample, the last packet takes the EOB type. Bit i of
   // normal_mask makes packet i a normal (0x00/0x10) packet.
   function automatic void add_burst(output int h[$], input longint ts, input int lens[$],
                                     input logic [31:0] coefs[$], input int normal_mask = 0);
      longint t;
      bit last, normal;
      logic [7:0] ty;
      t = ts;
      h.delete();
      for (int i = 0; i < lens.size(); i++) begin
         last = (i == lens.size() - 1);
         normal = normal_mask[i];
         ty = normal ? (last ? T_NORMAL_EOB : T_NORMAL) : (last ? T_EXT_EOB : T_EXT);
         h.push_back(add_pkt(ty, 8'(i), t, lens[i], coefs[i]));
         t = t + step() * lens[i];
      end
   endfunction

   // One async burst (0x20 packets, 0x30 last), sequence numbers from 0. The
   // timestamp field is written but the transmitter ignores it.
   function automatic void add_async_burst(output int h[$], input int lens[$], input longint ts_field);
      h.delete();
      for (int i = 0; i < lens.size(); i++) begin
         h.push_back(add_pkt((i == lens.size() - 1) ? T_ASYNC_EOB : T_ASYNC, 8'(i), ts_field,
                             lens[i], 32'h0));
      end
   endfunction

   function automatic int total_samples(input int h[$]);
      int s;
      s = 0;
      foreach (h[i]) s = s + pkts[h[i]].n;
      return s;
   endfunction

   function automatic longint burst_end(input int h[$]);
      return last_accept(pkts[h[0]].ts, total_samples(h));
   endfunction

   // Expect the samples of packets h to play contiguously from the first
   // accept cycle after ts.
   function automatic void expect_play(input longint ts, input int h[$], input int label,
                                       input longint cut = NEVER);
      seg_t s;
      exp_sample_t e;
      pkt_t p;
      longint last;
      s.ts = ts;
      s.cut = cut;
      s.count = 0;
      s.label = label;
      s.flex = 1'b0;
      s.latest = 0;
      foreach (h[i]) begin
         p = pkts[h[i]];
         for (int k = 0; k < p.n; k++) begin
            e.data = sample_value(p.uid, k);
            e.cv = model_is_ext(p.ptype) && !sel_off;
            e.coef = p.coef;
            exp_q.push_back(e);
            s.count = s.count + 1;
         end
      end
      segs.push_back(s);
      last = last_accept(ts, s.count);
      if (last > scenario_end) scenario_end = last;
   endfunction

   // Async burst sent to an idle transmitter: expect it to start on an accept
   // cycle in (earliest, latest], then play contiguously.
   function automatic void expect_play_async(input longint earliest, input longint latest,
                                             input int h[$], input int label);
      expect_play(earliest, h, label);
      segs[segs.size() - 1].flex = 1'b1;
      segs[segs.size() - 1].latest = latest;
      bump_end(latest + step() * total_samples(h));
   endfunction

   // Expect the coefficient of burst h (taken from its first packet) on every
   // clock from t0 through the burst's last sample.
   function automatic void expect_coef_window(input longint t0, input int h[$], input int label);
      cwin_t w;
      w.t0 = t0;
      w.t1 = burst_end(h);
      w.coef = pkts[h[0]].coef;
      w.label = label;
      cwins.push_back(w);
      bump_end(w.t1);
   endfunction

   function automatic void expect_status(input logic [31:0] code, input logic [31:0] low,
                                         input logic [31:0] low_mask = 32'hFFFF_FFFF,
                                         input bit optional = 1'b0);
      exp_st.push_back({code, low});
      exp_st_mask.push_back({32'hFFFF_FFFF, low_mask});
      exp_st_opt.push_back(optional);
   endfunction

   function automatic void expect_eob_ack(input int h, input bit optional = 1'b0);
      expect_status(ST_EOB_ACK, {24'h0, pkts[h].seq}, 32'hFFFF_FFFF, optional);
   endfunction

   function automatic void expect_late(input int h);
      expect_status(ST_LATE, {24'h0, pkts[h].seq});
   endfunction

   function automatic void bump_end(input longint t);
      if (t > scenario_end) scenario_end = t;
   endfunction

   function automatic void clear_model();
      pkts.delete();
      exp_q.delete();
      segs.delete();
      cwins.delete();
      got_st.delete();
      exp_st.delete();
      exp_st_mask.delete();
      exp_st_opt.delete();
      cur_left = 0;
      cur_cut = NEVER;
      cur_label = 0;
      cur_index = 0;
      scenario_end = 0;
      mon_errors = 0;
      idle_in_time = 0;
      idle_in_coef = 0;
   endfunction

   //=========================================================================
   // Monitors
   //=========================================================================
   // The monitors run in always blocks, so they record a failure with the
   // testcase's fail() method directly. The FAIL_* macros call give_up(),
   // which blocks its caller forever: a task that cannot run in a function and
   // would stop the monitor process for the rest of the run. fail() raises the
   // error count, and SVUnit then ends the running test as failed.
   function automatic void mon_fail(input string msg);
      mon_errors = mon_errors + 1;
      if (mon_errors <= 10) begin
         `ERROR(msg);
      end
      if (mon_errors == 1) begin
         void'(svunit_ut.fail("sample_monitor", 1'b1, "model mismatch", `__FILE__, `__LINE__, msg));
      end
   endfunction

   // One accepted sample on axis_tx_sample.
   function automatic void check_accept();
      longint t;
      exp_sample_t e;
      seg_t s;
      t = now();
      // Control disabled: the rest of the active segment does not play.
      if ((cur_left > 0) && (t > cur_cut)) begin
         repeat (cur_left) void'(exp_q.pop_front());
         cur_left = 0;
      end
      // Next segment starts on the first accept cycle after its timestamp
      // (flex: on the first nonzero sample after it, by its latest cycle).
      if ((cur_left == 0) && (segs.size() > 0) && (t > segs[0].ts)) begin
         if (segs[0].flex && (obs_data === 32'h0)) begin
            if (t > segs[0].latest) begin
               mon_fail($sformatf("t=%0d async segment %0d did not start by %0d",
                                  t, segs[0].label, segs[0].latest));
            end
         end else begin
            s = segs.pop_front();
            if (!s.flex && (t != first_accept(s.ts))) begin
               mon_fail($sformatf("model: segment %0d (ts %0d) due at %0d but previous segment ran to %0d",
                                  s.label, s.ts, first_accept(s.ts), t));
            end
            cur_left = s.count;
            cur_cut = s.cut;
            cur_label = s.label;
            cur_index = 0;
         end
      end
      if (cur_left > 0) begin
         e = exp_q.pop_front();
         cur_left = cur_left - 1;
         if ((obs_data !== e.data) || (obs_cv !== e.cv) || (e.cv && (obs_coef !== e.coef))) begin
            mon_fail($sformatf({"t=%0d segment %0d sample %0d: got data=%h ext_coef_valid=%b ext_coef=%h,",
                                " expected data=%h ext_coef_valid=%b ext_coef=%h"},
                               t, cur_label, cur_index, obs_data, obs_cv, obs_coef, e.data, e.cv, e.coef));
         end
         cur_index = cur_index + 1;
         n_real = n_real + 1;
      end else begin
         // ext_coef_valid follows the FIFO head line, so it may be 1 while an
         // extended line waits for its timestamp or is purged. Only the
         // parameter-off instance must keep it at 0.
         if ((obs_data !== 32'h0) || (sel_off && (obs_cv !== 1'b0))) begin
            mon_fail($sformatf({"t=%0d idle/error sample: got data=%h ext_coef_valid=%b ext_coef=%h,",
                                " expected data=0 (ext_coef_valid=0 with the parameter off)"},
                               t, obs_data, obs_cv, obs_coef));
         end
         n_idle = n_idle + 1;
      end
      // Parameter off: the coefficient output is tied to zero.
      if (sel_off && (obs_coef !== 32'h0)) begin
         mon_fail($sformatf("t=%0d parameter off: ext_coef=%h, expected 0", t, obs_coef));
      end
   endfunction

   // Sample monitor, sampled mid-cycle (inputs change just after posedge).
   always @(negedge clk) begin
      if (mon_enable && obs_valid && sink_tready) begin
         check_accept();
      end
   end

   // Coefficient window monitor: every clock, accept cycle or not.
   always @(negedge clk) begin
      if (mon_enable) begin
         while ((cwins.size() > 0) && (now() > cwins[0].t1)) void'(cwins.pop_front());
         if ((cwins.size() > 0) && (now() >= cwins[0].t0)) begin
            if ((obs_cv !== 1'b1) || (obs_coef !== cwins[0].coef)) begin
               mon_fail($sformatf({"t=%0d coefficient window %0d (%0d to %0d): got ext_coef_valid=%b",
                                   " ext_coef=%h, expected ext_coef_valid=1 ext_coef=%h"},
                                  now(), cwins[0].label, cwins[0].t0, cwins[0].t1, obs_cv, obs_coef,
                                  cwins[0].coef));
            end
         end
      end
   end

   // Status monitor: three-beat packets; keep the payload beat.
   always @(negedge clk) begin
      if (rst) begin
         st_beat = 0;
      end else if (obs_st_valid) begin
         if (st_beat == 0) begin
            if ((obs_st_data[63:56] !== 8'hC0) || (obs_st_data[47:32] !== 16'd24)) begin
               mon_fail($sformatf("status header %h is not a 24-byte STATUS packet", obs_st_data));
            end
            st_beat = 1;
         end else if (st_beat == 1) begin
            st_beat = 2;
         end else begin
            if (obs_st_last !== 1'b1) mon_fail("status payload beat without tlast");
            got_st.push_back(obs_st_data);
            st_beat = 0;
         end
      end
   end

   // Stall observers (preconditions only, not used by the model): count the
   // clocks the parameter-on deframer spends in S_TIME and in S_COEF while
   // its input (the packet FIFO output) has no beat.
   always @(negedge clk) begin
      if (!rst && !dut_on.axis_tx_packet_fifo.tvalid) begin
         if (int'(dut_on.axis_pkt_to_stream_i0.axis_deframer_i.state) == DF_TIME) begin
            idle_in_time = idle_in_time + 1;
         end
         if (int'(dut_on.axis_pkt_to_stream_i0.axis_deframer_i.state) == DF_COEF) begin
            idle_in_coef = idle_in_coef + 1;
         end
      end
   end

   //=========================================================================
   // Stimulus helpers
   //=========================================================================
   // Advance to just after the next posedge (inputs change here).
   task automatic tick(input int n = 1);
      repeat (n) @(posedge clk);
      #1;
   endtask

   // Return just after the posedge that starts cycle t (system_time == t).
   task automatic wait_until(input longint t);
      while (now() < t) tick(1);
   endtask

   task automatic push_beat(input logic [63:0] d, input logic last);
      src.tdata = d;
      src.tlast = last;
      src.tvalid = 1'b1;
      @(posedge clk);
      while (src.tready !== 1'b1) @(posedge clk);
      #1;
      src.tvalid = 1'b0;
      src.tlast = 1'b0;
   endtask

   function automatic void pkt_beats(input int h, output logic [63:0] beats[$]);
      pkt_t p;
      p = pkts[h];
      beats.delete();
      beats.push_back({p.ptype, p.seq, model_length(p), FLOW_ID});
      beats.push_back(64'(p.ts));
      if (model_is_ext(p.ptype)) beats.push_back({p.rsvd, p.coef});
      for (int k = 0; k < p.n; k = k + 2) begin
         beats.push_back({sample_value(p.uid, k),
                          (k + 1 < p.n) ? sample_value(p.uid, k + 1) : PAD_SAMPLE});
      end
   endfunction

   // Whole packet, or a runt of max_beats beats with tlast on its last beat.
   task automatic send_pkt(input int h, input int max_beats = 0);
      logic [63:0] beats[$];
      int nb;
      pkt_beats(h, beats);
      nb = (max_beats > 0) ? max_beats : beats.size();
      for (int b = 0; b < nb; b++) push_beat(beats[b], (b == nb - 1));
   endtask

   // First nb beats of a packet with no tlast (packet left open).
   task automatic send_prefix(input int h, input int nb);
      logic [63:0] beats[$];
      pkt_beats(h, beats);
      for (int b = 0; b < nb; b++) push_beat(beats[b], 1'b0);
   endtask

   task automatic send_all(input int h[$]);
      foreach (h[i]) send_pkt(h[i]);
   endtask

   // Whole packet with gap idle clocks after each of the first stall_beats
   // beats, so the packet FIFO runs empty while the deframer waits for the
   // next header beat.
   task automatic send_pkt_stalled(input int h, input int stall_beats, input int gap);
      logic [63:0] beats[$];
      pkt_beats(h, beats);
      for (int b = 0; b < beats.size(); b++) begin
         push_beat(beats[b], (b == beats.size() - 1));
         if (b < stall_beats) tick(gap);
      end
   endtask

   // Run past the last expected sample, then check that every expected
   // sample played and the statuses match.
   task automatic run_to_completion(input string what);
      int j;
      bit matched;
      wait_until(scenario_end + 64);
      `FAIL_UNLESS_LOG((segs.size() == 0) && (cur_left == 0),
                       $sformatf("%s: %0d segments and %0d samples did not play", what, segs.size(), exp_q.size()))
      // Nothing is queued now, so no head line can hold the flag.
      `FAIL_UNLESS_LOG(obs_cv === 1'b0,
                       $sformatf("%s: ext_coef_valid=%b with no samples queued", what, obs_cv))
      j = 0;
      for (int i = 0; i < exp_st.size(); i++) begin
         matched = (j < got_st.size()) && ((got_st[j] & exp_st_mask[i]) == (exp_st[i] & exp_st_mask[i]));
         `FAIL_UNLESS_LOG(matched || exp_st_opt[i],
                          $sformatf("%s: status %0d expected %h, got %h (%0d received)", what, i, exp_st[i],
                                    (j < got_st.size()) ? got_st[j] : 64'hX, got_st.size()))
         if (matched) begin
            j = j + 1;
            n_status = n_status + 1;
         end
      end
      `FAIL_UNLESS_LOG(j == got_st.size(),
                       $sformatf("%s: %0d unexpected status packets, first %h", what, got_st.size() - j,
                                 (j < got_st.size()) ? got_st[j] : 64'h0))
      got_st.delete();
      exp_st.delete();
      exp_st_mask.delete();
      exp_st_opt.delete();
   endtask

   task automatic reset_dut();
      rst = 1'b1;
      tick(8);
      rst = 1'b0;
      tick(8);
   endtask

   //=========================================================================
   // Build
   //=========================================================================
   function void build();
      svunit_ut = new(name);
   endfunction

   //=========================================================================
   // Setup: reset both instances, defaults, clear the model
   //=========================================================================
   task setup();
      svunit_ut.setup();
      mon_enable = 1'b0;
      sel_off = 1'b0;
      cadence = CAD_FULL;
      deframer_enable = 1'b1;
      control_enable = 1'b1;
      policy_next_packet = 1'b1;
      src.tdata = '0;
      src.tvalid = 1'b0;
      src.tlast = 1'b0;
      n_real = 0;
      n_idle = 0;
      n_status = 0;
      tick(1);
      reset_dut();
      // After the reset, so a status packet still in flight from a test that
      // was ended early (failure or watchdog) is not counted here.
      clear_model();
      // Leave room for timestamps in the past (LATE cases).
      wait_until(now() + 300);
      mon_enable = 1'b1;
   endtask

   //=========================================================================
   // Teardown
   //=========================================================================
   task teardown();
      mon_enable = 1'b0;
      tot_real = tot_real + n_real;
      tot_idle = tot_idle + n_idle;
      tot_status = tot_status + n_status;
      `INFO($sformatf("checked real=%0d idle=%0d status=%0d (run totals real=%0d idle=%0d status=%0d)",
                      n_real, n_idle, n_status, tot_real, tot_idle, tot_status));
      svunit_ut.teardown();
   endtask

   //=========================================================================
   // Unit tests
   //=========================================================================
   `SVUNIT_TESTS_BEGIN

   //-------------------------------------------------------------------------
   // Single-packet and multi-packet extended bursts, odd and even lengths and
   // packet boundaries, every cadence and both timestamp parities.
   //-------------------------------------------------------------------------
   `SVTEST(ext_bursts_all_phases)
      cadence_t cads[3];
      int a[$], b[$], c[$], d[$], e[$];
      int lens[$];
      logic [31:0] coefs[$], k;
      longint ts;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            ts = at_parity(now() + 150, par);
            lens = {1}; coefs = {new_coef()};
            add_burst(a, ts, lens, coefs);
            ts = at_parity(burst_end(a) + 30, par);
            lens = {8}; coefs = {new_coef()};
            add_burst(b, ts, lens, coefs);
            ts = at_parity(burst_end(b) + 30, par);
            k = new_coef();
            lens = {5, 6, 7}; coefs = {k, k, k};
            add_burst(c, ts, lens, coefs);
            ts = at_parity(burst_end(c) + 30, par);
            lens = {2, 3}; coefs = {new_coef(), new_coef()};
            add_burst(d, ts, lens, coefs);
            ts = at_parity(burst_end(d) + 30, par);
            lens = {9}; coefs = {new_coef()};
            add_burst(e, ts, lens, coefs);
            expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[a.size()-1]);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[b.size()-1]);
            expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[c.size()-1]);
            expect_play(pkts[d[0]].ts, d, 4); expect_eob_ack(d[d.size()-1]);
            expect_play(pkts[e[0]].ts, e, 5); expect_eob_ack(e[e.size()-1]);
            send_all(a); send_all(b); send_all(c); send_all(d); send_all(e);
            run_to_completion($sformatf("bursts cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Gapless back-to-back bursts with different coefficients (second
   // timestamp is the first tick after the last sample of the first), and the
   // same with the timestamp one tick early, which must be reported LATE.
   //-------------------------------------------------------------------------
   `SVTEST(ext_back_to_back_and_one_tick_early)
      cadence_t cads[3];
      int a[$], b[$], c[$], d[$], e[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint ts;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            ts = at_parity(now() + 150, par);
            lens = {7, 4}; coefs = {new_coef(), new_coef()};
            add_burst(a, ts, lens, coefs);
            // Gapless: first tick after A's last sample.
            lens = {5}; coefs = {new_coef()};
            add_burst(b, burst_end(a) + 1, lens, coefs);
            lens = {3}; coefs = {new_coef()};
            add_burst(c, at_parity(burst_end(b) + 30, par), lens, coefs);
            // One tick early: C's last sample time.
            lens = {4}; coefs = {new_coef()};
            add_burst(d, burst_end(c), lens, coefs);
            lens = {6}; coefs = {new_coef()};
            add_burst(e, at_parity(burst_end(c) + 60, par), lens, coefs);
            expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[1]);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
            expect_play(pkts[c[0]].ts, c, 3);
            // C's EOB_ACK and D's LATE are raised on consecutive clocks; the
            // status block keeps one packet (existing behavior), so C's
            // EOB_ACK is optional.
            expect_eob_ack(c[0], 1'b1);
            expect_late(d[0]);
            expect_play(pkts[e[0]].ts, e, 5); expect_eob_ack(e[0]);
            send_all(a); send_all(b); send_all(c); send_all(d); send_all(e);
            run_to_completion($sformatf("back-to-back cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Coefficient in place ahead of the first sample. Three extended bursts,
   // each with one coefficient, all queued before the first timestamp. On
   // every clock the burst's coefficient must be valid: for A from COEF_LEAD
   // clocks before its first sample, for B and C from the clock after the
   // previous burst's last sample, through the burst's own last sample, with
   // no dropout at packet boundaries. B follows A gaplessly, so B's
   // coefficient must not appear up to and including A's last sample.
   //-------------------------------------------------------------------------
   `SVTEST(ext_coef_ahead_of_first_sample)
      cadence_t cads[3];
      int a[$], b[$], c[$];
      int lens[$];
      logic [31:0] coefs[$], k;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            k = new_coef();
            lens = {5, 6, 3}; coefs = {k, k, k};
            add_burst(a, at_parity(now() + 200, par), lens, coefs);
            // Gapless: first tick after A's last sample.
            k = new_coef();
            lens = {4, 7}; coefs = {k, k};
            add_burst(b, burst_end(a) + 1, lens, coefs);
            lens = {1}; coefs = {new_coef()};
            add_burst(c, at_parity(burst_end(b) + 30, par), lens, coefs);
            expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[2]);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[1]);
            expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[0]);
            expect_coef_window(first_accept(pkts[a[0]].ts) - COEF_LEAD, a, 1);
            expect_coef_window(burst_end(a) + 1, b, 2);
            expect_coef_window(burst_end(b) + 1, c, 3);
            send_all(a); send_all(b); send_all(c);
            `FAIL_UNLESS_LOG(now() < first_accept(pkts[a[0]].ts) - COEF_LEAD,
                             "stimulus not loaded before the first coefficient window")
            run_to_completion($sformatf("coefficient ahead cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // A different coefficient in each packet of one burst, including zero, all
   // ones, and reserved bits 63:32 all ones (ignored).
   //-------------------------------------------------------------------------
   `SVTEST(ext_per_packet_coefficients)
      cadence_t cads[3];
      int a[$], b[$], c[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint ts;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         cadence = cads[ci];
         ts = at_parity(now() + 150, ci % 2);
         lens = {3, 4, 1, 6, 2};
         coefs = {32'h7FFF_0000, 32'h0000_0000, 32'hFFFF_FFFF, 32'h8000_7FFF, new_coef()};
         add_burst(a, ts, lens, coefs);
         pkts[a[0]].rsvd = 32'hFFFF_FFFF;
         pkts[a[1]].rsvd = 32'hFFFF_FFFF;
         pkts[a[2]].rsvd = 32'hFFFF_FFFF;
         pkts[a[3]].rsvd = 32'hA5A5_5A5A;
         pkts[a[4]].rsvd = 32'hFFFF_FFFF;
         // Zero coefficient, reserved all ones.
         lens = {4}; coefs = {32'h0000_0000};
         add_burst(b, at_parity(burst_end(a) + 30, ci % 2), lens, coefs);
         pkts[b[0]].rsvd = 32'hFFFF_FFFF;
         // All-ones coefficient, reserved zero, gapless after B.
         lens = {3}; coefs = {32'hFFFF_FFFF};
         add_burst(c, burst_end(b) + 1, lens, coefs);
         expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[4]);
         expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
         expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[0]);
         send_all(a); send_all(b); send_all(c);
         run_to_completion($sformatf("per-packet coefficients cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Extended burst followed by a normal burst and the reverse, gapless and
   // with a gap.
   //-------------------------------------------------------------------------
   `SVTEST(ext_normal_transitions)
      cadence_t cads[3];
      int a[$], b[$], c[$], d[$], e[$], f[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            lens = {4, 3}; coefs = {new_coef(), new_coef()};
            add_burst(a, at_parity(now() + 150, par), lens, coefs);
            lens = {5}; coefs = {new_coef()};
            add_burst(b, burst_end(a) + 1, lens, coefs, 'b1);
            lens = {6}; coefs = {new_coef()};
            add_burst(c, burst_end(b) + 1, lens, coefs);
            lens = {2, 3}; coefs = {new_coef(), new_coef()};
            add_burst(d, at_parity(burst_end(c) + 30, par), lens, coefs, 'b11);
            lens = {1}; coefs = {new_coef()};
            add_burst(e, burst_end(d) + 1, lens, coefs);
            lens = {1}; coefs = {new_coef()};
            add_burst(f, burst_end(e) + 1, lens, coefs, 'b1);
            expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[1]);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
            expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[0]);
            // E is one sample played gaplessly after D, so E's EOB_ACK is
            // raised two clocks after D's. The status block is still busy and
            // sends one packet carrying E's payload (existing behavior), so
            // D's EOB_ACK is optional.
            expect_play(pkts[d[0]].ts, d, 4); expect_eob_ack(d[1], 1'b1);
            expect_play(pkts[e[0]].ts, e, 5); expect_eob_ack(e[0]);
            expect_play(pkts[f[0]].ts, f, 6); expect_eob_ack(f[0]);
            send_all(a); send_all(b); send_all(c); send_all(d); send_all(e); send_all(f);
            run_to_completion($sformatf("transitions cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Normal packets inside extended bursts: their samples have
   // ext_coef_valid = 0, the extended packets keep their own coefficients.
   //-------------------------------------------------------------------------
   `SVTEST(normal_packet_inside_ext_burst)
      cadence_t cads[3];
      int a[$], b[$], c[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         cadence = cads[ci];
         // ext, normal, ext EOB
         lens = {4, 3, 5}; coefs = {new_coef(), new_coef(), new_coef()};
         add_burst(a, at_parity(now() + 150, ci % 2), lens, coefs, 'b010);
         // normal, ext, normal EOB
         lens = {3, 2, 4}; coefs = {new_coef(), new_coef(), new_coef()};
         add_burst(b, burst_end(a) + 1, lens, coefs, 'b101);
         // normal, ext EOB
         lens = {2, 2}; coefs = {new_coef(), new_coef()};
         add_burst(c, at_parity(burst_end(b) + 30, ci % 2), lens, coefs, 'b01);
         expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[2]);
         expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[2]);
         expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[1]);
         send_all(a); send_all(b); send_all(c);
         run_to_completion($sformatf("normal inside extended cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // More than 32 FIFO lines queued ahead of playback with alternating
   // coefficients. The deframer runs ahead, so a coefficient taken from the
   // deframer rather than the FIFO head line would be wrong here.
   //-------------------------------------------------------------------------
   `SVTEST(fifo_runahead_alternating_coefficients)
      cadence_t cads[3];
      int a[$], b[$];
      int lens[$];
      logic [31:0] coefs[$], ca, cb;
      int npkt_a, n_a, npkt_b, n_b;
      cads[0] = CAD_HALF0; cads[1] = CAD_HALF1; cads[2] = CAD_FULL;
      for (int ci = 0; ci < 3; ci++) begin
         cadence = cads[ci];
         ca = new_coef();
         cb = new_coef();
         // The deframer takes 3 header beats per packet, so one-sample
         // packets are only sustainable at the interleaver cadence.
         if (cadence == CAD_FULL) begin
            npkt_a = 20; n_a = 3; npkt_b = 12; n_b = 4;
         end else begin
            npkt_a = 40; n_a = 1; npkt_b = 24; n_b = 4;
         end
         lens.delete(); coefs.delete();
         for (int i = 0; i < npkt_a; i++) begin
            lens.push_back(n_a);
            coefs.push_back(i[0] ? cb : ca);
         end
         // Loaded long before the timestamp so the 32-line FIFO is full.
         add_burst(a, at_parity(now() + 500, ci % 2), lens, coefs);
         lens.delete(); coefs.delete();
         for (int i = 0; i < npkt_b; i++) begin
            lens.push_back(n_b);
            coefs.push_back(i[0] ? ca : cb);
         end
         add_burst(b, burst_end(a) + 1, lens, coefs);
         expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[npkt_a-1]);
         expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[npkt_b-1]);
         send_all(a); send_all(b);
         `FAIL_UNLESS_LOG(now() < pkts[a[0]].ts - 100, "stimulus not loaded well before the burst")
         // Precondition: just before playback the 32-line FIFO is full and
         // the deframer holds a further sample beat (more packets queued
         // behind it in the input FIFO).
         wait_until(pkts[a[0]].ts - 4);
         `FAIL_UNLESS_LOG(dut_on.axis_pkt_to_stream_i0.axis_tail.tvalid &&
                          !dut_on.axis_pkt_to_stream_i0.axis_tail.tready,
                          "precondition: sample FIFO not full ahead of playback")
         run_to_completion($sformatf("run-ahead cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // LATE: single-packet and multi-packet extended bursts whose timestamps
   // have passed, under both error policies; then a good burst plays with its
   // own coefficient.
   //-------------------------------------------------------------------------
   `SVTEST(late_bursts_both_policies)
      cadence_t cads[2];
      int a[$], b[$], c[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0;
      for (int pol = 0; pol < 2; pol++) begin
         for (int ci = 0; ci < 2; ci++) begin
            policy_next_packet = pol[0];
            cadence = cads[ci];
            lens = {6}; coefs = {new_coef()};
            add_burst(a, now() - 200, lens, coefs);
            expect_late(a[0]);
            send_all(a);
            tick(60);
            lens = {16, 4}; coefs = {new_coef(), new_coef()};
            add_burst(b, now() - 200, lens, coefs);
            expect_late(b[0]);
            // Next-packet policy evaluates the second packet on its own.
            if (policy_next_packet) expect_late(b[1]);
            send_all(b);
            tick(80);
            lens = {5, 4}; coefs = {new_coef(), new_coef()};
            add_burst(c, at_parity(now() + 150, ci), lens, coefs);
            expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[1]);
            send_all(c);
            run_to_completion($sformatf("late policy=%0d cadence=%0d", pol, ci));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // UNDERFLOW: the second packet of an extended burst arrives after the
   // first has played out. It is purged; the next burst plays.
   //-------------------------------------------------------------------------
   `SVTEST(underflow_mid_burst)
      cadence_t cads[3];
      int a[$], b[$], p0[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int pol = 0; pol < 2; pol++) begin
         for (int ci = 0; ci < 3; ci++) begin
            policy_next_packet = pol[0];
            cadence = cads[ci];
            lens = {10, 4}; coefs = {new_coef(), new_coef()};
            add_burst(a, at_parity(now() + 120, (ci + pol) % 2), lens, coefs);
            p0 = {a[0]};
            expect_play(pkts[a[0]].ts, p0, 1);
            expect_status(ST_UNDERFLOW, 32'h0, 32'h0);
            send_pkt(a[0]);
            wait_until(burst_end(p0) + 20);
            send_pkt(a[1]);
            tick(40);
            lens = {5}; coefs = {new_coef()};
            add_burst(b, at_parity(now() + 120, ci % 2), lens, coefs);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
            send_all(b);
            run_to_completion($sformatf("underflow policy=%0d cadence=%0d", pol, ci));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Sequence error at burst start (first packet seq 5), both policies.
   //-------------------------------------------------------------------------
   `SVTEST(seq_error_burst_start)
      cadence_t cads[2];
      int a[$], b[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint ts;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF1;
      for (int pol = 0; pol < 2; pol++) begin
         for (int ci = 0; ci < 2; ci++) begin
            policy_next_packet = pol[0];
            cadence = cads[ci];
            ts = at_parity(now() + 150, pol);
            a = {add_pkt(T_EXT_EOB, 8'd5, ts, 6, new_coef())};
            expect_status(ST_SEQ_START, {16'h0, 8'd0, 8'd5});
            bump_end(ts);
            lens = {4, 3}; coefs = {new_coef(), new_coef()};
            add_burst(b, at_parity(ts + 60, ci), lens, coefs);
            expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[1]);
            send_all(a); send_all(b);
            run_to_completion($sformatf("seq start policy=%0d cadence=%0d", pol, ci));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Mid-burst sequence error (packet 1 of 4 lost), next-packet policy: the
   // burst resumes at packet 2's own timestamp with packet 2's coefficient.
   //-------------------------------------------------------------------------
   `SVTEST(seq_error_mid_burst_policy_next_packet)
      cadence_t cads[3];
      int a[$], b[$], p0[$], p23[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      policy_next_packet = 1'b1;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            lens = {5, 6, 5, 4}; coefs = {new_coef(), new_coef(), new_coef(), new_coef()};
            add_burst(a, at_parity(now() + 150, par), lens, coefs);
            p0 = {a[0]};
            p23 = {a[2], a[3]};
            expect_play(pkts[a[0]].ts, p0, 1);
            expect_status(ST_SEQ_MID, {16'h0, 8'd1, 8'd2});
            expect_play(pkts[a[2]].ts, p23, 2);
            expect_eob_ack(a[3]);
            lens = {3}; coefs = {new_coef()};
            add_burst(b, at_parity(burst_end(a) + 30, par), lens, coefs);
            expect_play(pkts[b[0]].ts, b, 3); expect_eob_ack(b[0]);
            send_pkt(a[0]); send_pkt(a[2]); send_pkt(a[3]); send_all(b);
            run_to_completion($sformatf("seq mid next-packet cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Mid-burst sequence error, burst policy: the rest of the burst is purged,
   // the next burst plays with its own coefficient.
   //-------------------------------------------------------------------------
   `SVTEST(seq_error_mid_burst_policy_burst)
      cadence_t cads[3];
      int a[$], b[$], p0[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      policy_next_packet = 1'b0;
      for (int ci = 0; ci < 3; ci++) begin
         for (int par = 0; par < 2; par++) begin
            cadence = cads[ci];
            lens = {5, 6, 5, 4}; coefs = {new_coef(), new_coef(), new_coef(), new_coef()};
            add_burst(a, at_parity(now() + 150, par), lens, coefs);
            p0 = {a[0]};
            expect_play(pkts[a[0]].ts, p0, 1);
            expect_status(ST_SEQ_MID, {16'h0, 8'd1, 8'd2});
            lens = {3, 2}; coefs = {new_coef(), new_coef()};
            add_burst(b, at_parity(burst_end(a) + 30, par), lens, coefs);
            expect_play(pkts[b[0]].ts, b, 3); expect_eob_ack(b[1]);
            send_pkt(a[0]); send_pkt(a[2]); send_pkt(a[3]); send_all(b);
            run_to_completion($sformatf("seq mid burst-policy cadence=%0d parity=%0d", ci, par));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // tx_control disabled for 4 clocks mid-packet. The sample accepted in the
   // first disabled clock still plays (the FSM moves at that clock's edge);
   // nothing after it does until the purge ends. Next-packet policy resumes at
   // packet 1's timestamp; burst policy purges to the end of the burst.
   //-------------------------------------------------------------------------
   `SVTEST(tx_control_disable_mid_burst)
      cadence_t cads[3];
      int a[$], b[$], p0[$], p1[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint td;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int pol = 0; pol < 2; pol++) begin
         for (int ci = 0; ci < 3; ci++) begin
            policy_next_packet = pol[0];
            cadence = cads[ci];
            lens = {40, 10}; coefs = {new_coef(), new_coef()};
            add_burst(a, at_parity(now() + 150, ci % 2), lens, coefs);
            p0 = {a[0]};
            p1 = {a[1]};
            td = first_accept(pkts[a[0]].ts) + step() * 10;
            expect_play(pkts[a[0]].ts, p0, 1, td);
            if (policy_next_packet) begin
               expect_play(pkts[a[1]].ts, p1, 2);
               expect_eob_ack(a[1]);
            end
            lens = {6}; coefs = {new_coef()};
            add_burst(b, at_parity(burst_end(a) + 40, ci % 2), lens, coefs);
            expect_play(pkts[b[0]].ts, b, 3); expect_eob_ack(b[0]);
            send_all(a); send_all(b);
            wait_until(td);
            control_enable = 1'b0;
            tick(4);
            control_enable = 1'b1;
            run_to_completion($sformatf("control disable policy=%0d cadence=%0d", pol, ci));
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Deframer disabled while it is stalled in the payload of a long packet.
   // That packet still completes (enable is sampled at the header); packets
   // that arrive while disabled are dropped and their coefficient never
   // appears; after re-enable the next packet plays with its own coefficient.
   //-------------------------------------------------------------------------
   `SVTEST(deframer_disable_mid_packet)
      cadence_t cads[2];
      int a[$], b[$], j[$], n[$];
      int lens[$];
      logic [31:0] coefs[$];
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0;
      for (int ci = 0; ci < 2; ci++) begin
         cadence = cads[ci];
         lens = {100}; coefs = {new_coef()};
         add_burst(a, at_parity(now() + 300, ci), lens, coefs);
         expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[0]);
         send_all(a);
         tick(120);
         `FAIL_UNLESS_LOG(int'(dut_on.axis_pkt_to_stream_i0.axis_deframer_i.state) == DF_PAYLOAD,
                          "precondition: deframer not stalled in the payload")
         deframer_enable = 1'b0;
         lens = {6}; coefs = {new_coef()};
         add_burst(j, pkts[a[0]].ts + 400, lens, coefs);
         lens = {4}; coefs = {new_coef()};
         add_burst(n, pkts[a[0]].ts + 500, lens, coefs, 'b1);
         send_all(j); send_all(n);
         wait_until(burst_end(a) + 40);
         deframer_enable = 1'b1;
         tick(5);
         lens = {7}; coefs = {new_coef()};
         add_burst(b, at_parity(now() + 120, ci), lens, coefs);
         expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
         send_all(b);
         run_to_completion($sformatf("deframer disable cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Reset with the deframer in each state, after an extended burst has
   // played. Then a normal burst (ext_coef_valid = 0) and an extended burst
   // with a new coefficient.
   //-------------------------------------------------------------------------
   `SVTEST(reset_in_each_deframer_state)
      int x[$], z[$], nb[$], y[$];
      int lens[$];
      logic [31:0] coefs[$];
      int want;
      cadence = CAD_HALF1;
      for (int st = 0; st < 5; st++) begin
         lens = {4}; coefs = {new_coef()};
         add_burst(x, at_parity(now() + 120, st % 2), lens, coefs);
         expect_play(pkts[x[0]].ts, x, 1); expect_eob_ack(x[0]);
         send_all(x);
         run_to_completion($sformatf("reset state=%0d before", st));
         // Partial packet, timestamp far ahead so nothing plays before reset.
         case (st)
            0: begin
               want = DF_HEADER;
            end
            1: begin
               want = DF_TIME;
               z = {add_pkt(T_EXT, 8'd0, now() + 10000, 6, new_coef(), 32'hFFFF_FFFF)};
               send_prefix(z[0], 1);
            end
            2: begin
               want = DF_COEF;
               z = {add_pkt(T_EXT_EOB, 8'd0, now() + 10000, 6, new_coef(), 32'hFFFF_FFFF)};
               send_prefix(z[0], 2);
            end
            3: begin
               want = DF_PAYLOAD;
               z = {add_pkt(T_EXT, 8'd0, now() + 10000, 6, new_coef(), 32'hFFFF_FFFF)};
               send_prefix(z[0], 4);
            end
            default: begin
               want = DF_PURGE;
               z = {add_pkt(T_UNKNOWN, 8'd0, now() + 10000, 6, new_coef())};
               send_prefix(z[0], 2);
            end
         endcase
         tick(20);
         `FAIL_UNLESS_LOG(int'(dut_on.axis_pkt_to_stream_i0.axis_deframer_i.state) == want,
                          $sformatf("precondition: deframer state %0d, wanted %0d",
                                    int'(dut_on.axis_pkt_to_stream_i0.axis_deframer_i.state), want))
         reset_dut();
         lens = {3}; coefs = {new_coef()};
         add_burst(nb, at_parity(now() + 120, st % 2), lens, coefs, 'b1);
         lens = {4}; coefs = {new_coef()};
         add_burst(y, burst_end(nb) + 1, lens, coefs);
         expect_play(pkts[nb[0]].ts, nb, 2); expect_eob_ack(nb[0]);
         expect_play(pkts[y[0]].ts, y, 3); expect_eob_ack(y[0]);
         send_all(nb); send_all(y);
         run_to_completion($sformatf("reset state=%0d after", st));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Runt extended packets ending on the header, timestamp and coefficient
   // beat, each after an extended packet and followed by a normal and an
   // extended packet. No stale coefficient or valid flag may carry over.
   //-------------------------------------------------------------------------
   `SVTEST(runt_extended_packets)
      cadence_t cads[2];
      int e[$], r[$], g1[$], g2[$];
      int lens[$];
      logic [31:0] coefs[$];
      logic [7:0] ty;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF1;
      for (int ci = 0; ci < 2; ci++) begin
         cadence = cads[ci];
         for (int nbeat = 1; nbeat <= 3; nbeat++) begin
            for (int eob = 0; eob < 2; eob++) begin
               ty = eob ? T_EXT_EOB : T_EXT;
               lens = {3}; coefs = {new_coef()};
               add_burst(e, at_parity(now() + 150, eob), lens, coefs);
               r = {add_pkt(ty, 8'd0, burst_end(e) + 10, 4, new_coef(), 32'hFFFF_FFFF)};
               lens = {5}; coefs = {new_coef()};
               add_burst(g1, at_parity(burst_end(e) + 30, eob), lens, coefs, 'b1);
               lens = {6}; coefs = {new_coef()};
               add_burst(g2, burst_end(g1) + 1, lens, coefs);
               expect_play(pkts[e[0]].ts, e, 1); expect_eob_ack(e[0]);
               expect_play(pkts[g1[0]].ts, g1, 2); expect_eob_ack(g1[0]);
               expect_play(pkts[g2[0]].ts, g2, 3); expect_eob_ack(g2[0]);
               send_all(e);
               send_pkt(r[0], nbeat);
               send_all(g1); send_all(g2);
               run_to_completion($sformatf("runt beats=%0d type=%h cadence=%0d", nbeat, ty, ci));
            end
         end
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Idle clocks in front of the timestamp, coefficient and first payload
   // beats: the packet source stalls so the packet FIFO runs empty while the
   // deframer waits in S_TIME and in S_COEF, for 0x46 and 0x56 (and in S_TIME
   // for a normal packet). Every packet must still play with its own
   // coefficient. A precondition confirms the deframer was seen waiting in
   // each state with no input beat.
   //-------------------------------------------------------------------------
   `SVTEST(ext_header_beats_with_idle_gaps)
      cadence_t cads[2];
      int a[$], b[$], c[$], all[$];
      int lens[$];
      logic [31:0] coefs[$];
      int gap;
      gap = 8;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF1;
      for (int ci = 0; ci < 2; ci++) begin
         cadence = cads[ci];
         // 0x46 then 0x56, reserved bits all ones.
         lens = {5, 4}; coefs = {new_coef(), new_coef()};
         add_burst(a, at_parity(now() + 400, ci), lens, coefs);
         pkts[a[0]].rsvd = 32'hFFFF_FFFF;
         pkts[a[1]].rsvd = 32'hFFFF_FFFF;
         // Single 0x56, gapless.
         lens = {6}; coefs = {new_coef()};
         add_burst(b, burst_end(a) + 1, lens, coefs);
         // Normal 0x00 then 0x56, gapless.
         lens = {3, 4}; coefs = {new_coef(), new_coef()};
         add_burst(c, burst_end(b) + 1, lens, coefs, 'b01);
         expect_play(pkts[a[0]].ts, a, 1); expect_eob_ack(a[1]);
         expect_play(pkts[b[0]].ts, b, 2); expect_eob_ack(b[0]);
         expect_play(pkts[c[0]].ts, c, 3); expect_eob_ack(c[1]);
         all = {a, b, c};
         foreach (all[i]) begin
            idle_in_time = 0;
            idle_in_coef = 0;
            // Gaps after the header, timestamp, coefficient (extended) and
            // first payload beats.
            send_pkt_stalled(all[i], model_is_ext(pkts[all[i]].ptype) ? 4 : 3, gap);
            `FAIL_UNLESS_LOG(idle_in_time > 0,
                             $sformatf("precondition: packet %0d type %h: deframer never waited in S_TIME",
                                       i, pkts[all[i]].ptype))
            if (model_is_ext(pkts[all[i]].ptype)) begin
               `FAIL_UNLESS_LOG(idle_in_coef > 0,
                                $sformatf("precondition: packet %0d type %h: deframer never waited in S_COEF",
                                          i, pkts[all[i]].ptype))
            end else begin
               `FAIL_UNLESS_LOG(idle_in_coef == 0,
                                $sformatf("packet %0d type %h: deframer entered S_COEF", i, pkts[all[i]].ptype))
            end
            `INFO($sformatf("packet %0d type %h: idle clocks in S_TIME=%0d S_COEF=%0d",
                            i, pkts[all[i]].ptype, idle_in_time, idle_in_coef));
         end
         `FAIL_UNLESS_LOG(now() < pkts[a[0]].ts - 20, "stimulus not loaded before the first burst")
         run_to_completion($sformatf("idle gaps cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Async bursts (0x20/0x30) with the parameter on: alone, and between
   // extended bursts, gapless in both directions. Async samples play with
   // ext_coef_valid = 0; the extended bursts keep their own coefficients.
   //-------------------------------------------------------------------------
   `SVTEST(async_bursts_with_extended)
      cadence_t cads[3];
      int a0[$], e1[$], a1[$], e2[$], a2[$], n[$], e3[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint t0, a1_start, a2_start;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0; cads[2] = CAD_HALF1;
      for (int ci = 0; ci < 3; ci++) begin
         cadence = cads[ci];
         // Alone: an async burst sent to an idle transmitter plays as soon as
         // it reaches the FIFO head. Timestamp field in the past (ignored).
         lens = {4, 3};
         add_async_burst(a0, lens, now() - 100);
         t0 = now();
         expect_play_async(t0, t0 + 60, a0, 1); expect_eob_ack(a0[1]);
         send_all(a0);
         run_to_completion($sformatf("async alone cadence=%0d", ci));
         // Extended, async queued behind it, extended at the first tick after
         // the async burst, async queued behind that, then a normal burst
         // and an extended burst, all gapless.
         lens = {5, 4}; coefs = {new_coef(), new_coef()};
         add_burst(e1, at_parity(now() + 200, ci % 2), lens, coefs);
         a1_start = burst_end(e1) + 1;
         lens = {6};
         add_async_burst(a1, lens, 64'd0);
         lens = {4}; coefs = {new_coef()};
         add_burst(e2, last_accept(a1_start, total_samples(a1)) + 1, lens, coefs);
         a2_start = burst_end(e2) + 1;
         lens = {2, 5};
         add_async_burst(a2, lens, 64'd0);
         lens = {4}; coefs = {new_coef()};
         add_burst(n, last_accept(a2_start, total_samples(a2)) + 1, lens, coefs, 'b1);
         lens = {3, 4}; coefs = {new_coef(), new_coef()};
         add_burst(e3, burst_end(n) + 1, lens, coefs);
         expect_play(pkts[e1[0]].ts, e1, 2); expect_eob_ack(e1[1]);
         expect_play(a1_start, a1, 3);        expect_eob_ack(a1[0]);
         expect_play(pkts[e2[0]].ts, e2, 4); expect_eob_ack(e2[0]);
         expect_play(a2_start, a2, 5);        expect_eob_ack(a2[1]);
         expect_play(pkts[n[0]].ts, n, 6);   expect_eob_ack(n[0]);
         expect_play(pkts[e3[0]].ts, e3, 7); expect_eob_ack(e3[1]);
         send_all(e1); send_all(a1); send_all(e2); send_all(a2); send_all(n); send_all(e3);
         run_to_completion($sformatf("async with extended cadence=%0d", ci));
      end
   `SVTEST_END

   //-------------------------------------------------------------------------
   // Parameter off: extended packets are purged as unknown types, the
   // sideband stays 0 (coefficient output 0), and normal bursts play.
   //-------------------------------------------------------------------------
   `SVTEST(parameter_off_extended_purged)
      cadence_t cads[2];
      int x1[$], x2[$], x3[$], n1[$], n2[$];
      int lens[$];
      logic [31:0] coefs[$];
      longint ts;
      cads[0] = CAD_FULL; cads[1] = CAD_HALF0;
      sel_off = 1'b1;
      for (int ci = 0; ci < 2; ci++) begin
         cadence = cads[ci];
         ts = at_parity(now() + 150, ci);
         x1 = {add_pkt(T_EXT, 8'd0, ts, 6, new_coef(), 32'hFFFF_FFFF)};
         x2 = {add_pkt(T_EXT_EOB, 8'd0, ts, 5, new_coef())};
         lens = {4, 3}; coefs = {new_coef(), new_coef()};
         add_burst(n1, ts, lens, coefs, 'b11);
         lens = {3}; coefs = {new_coef()};
         add_burst(x3, burst_end(n1) + 1, lens, coefs);
         lens = {5}; coefs = {new_coef()};
         add_burst(n2, burst_end(n1) + 1, lens, coefs, 'b1);
         expect_play(pkts[n1[0]].ts, n1, 1); expect_eob_ack(n1[1]);
         expect_play(pkts[n2[0]].ts, n2, 2); expect_eob_ack(n2[0]);
         send_all(x1); send_all(x2); send_all(n1); send_all(x3); send_all(n2);
         run_to_completion($sformatf("parameter off cadence=%0d", ci));
      end
   `SVTEST_END

   `SVUNIT_TESTS_END

endmodule

// dsp_tx.sv sets `default_nettype none and does not restore it, which breaks
// the library files xvlog resolves after it. Compile it here and restore the
// default.
`include "dsp_tx.sv"
`default_nettype wire
