//-----------------------------------------------------------------------------
// File:    axis_deframer.sv
//
// Author:  Ian Buckley, Ion Concepts LLC
//
// Description:
// This module unframes DRaT packets, turning header fields into metadata that
// is then associated with individual sample data in the egress FIFO.
// Unsuitable packet types (non 16bit complex), or runt packets that are too short
// are rejected and filtered.
//
// When this block is not enabled it allows in progress deframing to complete but
// then remains idle in the S_HEADER state with upstream TREADY asserted, whilst it
// discards any bus beats with TVALID asserted. Note: This means there should be no
// active stream directed at this block when it is initially enabled as it would be
// possibly to sync to a non header beat in a packet in the process of being discarded.
// 
// License: CERN-OHL-P (See LICENSE.md)
//
//-----------------------------------------------------------------------------

module  axis_deframer
    #(
      // Accept INT16_COMPLEX_EXTENDED_TX* packets and carry their coefficient in the FIFO line.
      parameter bit EXTENDED_TX_ENABLE = 1'b0
      )
    (
     input logic clk,
     input logic rst,
     // Remain quiescent in S_HEADER, accepting and discarding beats if not asserted.
     input       enable_in,
     // Dirt/DRat packetized stream in
     axis_t.slave axis_pkt_in,
     // Exposed FIFO read interface
     axis_t.master axis_tail_out
     );

    import drat_protocol::*;
    import axis_pkt_to_stream_pkg::*;

    // Flag if this is an async stream (else sync)
    logic        async;
    // Flag if this packet has an odd number of smaples.
    logic        odd_length;
    // Flag if this packet indicates end of burst has been reached.
    logic        end_of_burst;
    // Sequence number extracted from header
    logic [7:0]  seq_num;
    // FLowID extracted from header
    logic [31:0] flow_id;
    // Timestamp extracted from header
    logic [63:0] timestamp;
    // Flag if this packet is INT16_COMPLEX_EXTENDED_TX* (always 0 if EXTENDED_TX_ENABLE is clear).
    logic        ext_tx;
    // FIFO output bus is packed struct data
    axis_pkt_to_stream_pkg::pkt_to_stream_fifo_t beat_out;


    // States
    enum         {
                  S_HEADER,
                  S_TIME,
                  S_PAYLOAD,
                  S_PURGE,
                  S_COEF
                  } state;


    always_ff @(posedge clk) begin
        if (rst) begin
            state <= S_HEADER;
            async <= 1'b0;
            flow_id <= 32'h0;
            seq_num <= 8'h0;
            timestamp <= 64'h0;
            end_of_burst <= 1'b0;
            odd_length <= 1'b0;
        end else begin
            automatic drat_protocol::pkt_header_t header =
                drat_protocol::populate_header_no_timestamp(axis_pkt_in.tdata);
            case (state)
                //
                // Sit idle in S_HEADER state waiting for a bus beat marked valid.
                // We assume that this will be the header line of a DRaT packet.
                //
                S_HEADER: begin
                    if (axis_pkt_in.tvalid && enable_in) begin
                        // If the first beat of the packet is also marked as the last
                        // it's basicly malformed but to purge it quickly we just stay in
                        // the S_HEADER state and try again.
                        if (!axis_pkt_in.tlast) begin
                            // Check the type of DRaT packet, if its INT16_COMPLEX and synchronous
                            // then we have time in the next beat. If it's INT16_COMPLEX_ASYNC
                            // then jump straight into payload deframing.
                            if (
                                (header.packet_type == INT16_COMPLEX) ||
                                (header.packet_type == INT16_COMPLEX_EOB) ||
                                (EXTENDED_TX_ENABLE && is_extended_tx_type(header.packet_type))
                                ) begin
                                // Synchronous, get time next.
                                state <= S_TIME;
                                async <= 1'b0;
                            end else if (
                                         (header.packet_type == INT16_COMPLEX_ASYNC) ||
                                         (header.packet_type == INT16_COMPLEX_ASYNC_EOB)
                                         ) begin
                                // Still get the time field for async even though it's ignored
                                // because it's present in the packet
                                state <= S_TIME;
                                async <= 1'b1;
                            end else begin // Implicitly not an INT16_COMPLEX fammily packet
                                state <= S_PURGE;
                            end
                        end // if (!axis_pkt_in.tlast)

                        flow_id <= header.flow_id;
                        seq_num <= header.seq_id;
                        end_of_burst <= (header.packet_type == INT16_COMPLEX_EOB) ||
                                        (header.packet_type == INT16_COMPLEX_ASYNC_EOB) ||
                                        (EXTENDED_TX_ENABLE && (header.packet_type == INT16_COMPLEX_EXTENDED_TX_EOB));
                        odd_length <= axis_pkt_in.tdata[34]; // Complex samples are 32bits.
                    end // if (axis_pkt_in.tvalid)
                end // case: S_HEADER
                //
                // Extract timestamp for synchronous streams.
                //
                S_TIME: begin
                    if (axis_pkt_in.tvalid) begin
                        timestamp <= axis_pkt_in.tdata[63:0];
                        if (axis_pkt_in.tlast) begin
                            // Malformed runt packet, go back idle.
                            state <= S_HEADER;
                        end else if (EXTENDED_TX_ENABLE && ext_tx) begin
                            state <= S_COEF;
                        end else begin
                            state <= S_PAYLOAD;
                        end
                    end
                end // case: S_TIME
                //
                // Coefficient beat of an extended TX packet, captured by ext_coef.
                // Qualified by EXTENDED_TX_ENABLE so that when it is clear this state
                // has no transitions and the state encoding is unchanged.
                //
                S_COEF: begin
                    if (EXTENDED_TX_ENABLE && axis_pkt_in.tvalid) begin
                        if (axis_pkt_in.tlast) begin
                            // Malformed runt packet with no samples, go back idle.
                            state <= S_HEADER;
                        end else begin
                            state <= S_PAYLOAD;
                        end
                    end
                end // case: S_COEF
                //
                // Pass through Payload beats until tlast asserted and passed through
                //
                S_PAYLOAD: begin
                    if (axis_pkt_in.tvalid && axis_pkt_in.tlast && axis_tail_out.tready) begin
                        state <= S_HEADER;
                    end
                end
                //
                // Dump upstream beats until end of packet signalled with TLAST
                //
                S_PURGE: begin
                    if (axis_pkt_in.tvalid) begin
                        if (axis_pkt_in.tlast) begin
                            state <= S_HEADER;
                        end
                    end
                end

            endcase // case (state)
        end // else: !if(rst)
    end // always_ff @ (posedge clk)

    always_comb begin
        automatic drat_protocol::payload_beat_t beat_in = populate_int16_complex_beat(axis_pkt_in.tdata);

        axis_tail_out.tvalid = axis_pkt_in.tvalid && (state == S_PAYLOAD);
        axis_pkt_in.tready = (state == S_PAYLOAD) ? axis_tail_out.tready : 1'b1;
        beat_out.odd = odd_length;
        beat_out.async = async;
        beat_out.eob = end_of_burst;
        beat_out.eop = axis_pkt_in.tlast;
        beat_out.seq_num = seq_num;
        beat_out.flow_id = flow_id;
        beat_out.timestamp = timestamp;
        beat_out.samples.i0 = beat_in.int16_complex.i0;
        beat_out.samples.q0 = beat_in.int16_complex.q0;
        beat_out.samples.i1 = beat_in.int16_complex.i1;
        beat_out.samples.q1 = beat_in.int16_complex.q1;

        // TLAST Unused, FIFO stream is sample not packet oriented.
        // EOP/EOB flags in metadata fields.
        axis_tail_out.tlast = 1'b0;

    end

    //
    // Extended TX packets carry a per-packet coefficient in the beat after the timestamp.
    // It is stored alongside every sample line of that packet in the egress FIFO.
    //
    generate
        if (EXTENDED_TX_ENABLE) begin: extended_tx
            // Coefficient extracted from S_COEF beat
            logic [31:0] ext_coef;
            axis_pkt_to_stream_pkg::pkt_to_stream_ext_fifo_t ext_beat_out;

            always_ff @(posedge clk) begin
                if (rst) begin
                    ext_tx <= 1'b0;
                    ext_coef <= 32'h0;
                end else begin
                    automatic drat_protocol::pkt_header_t header =
                        drat_protocol::populate_header_no_timestamp(axis_pkt_in.tdata);
                    if ((state == S_HEADER) && axis_pkt_in.tvalid && enable_in) begin
                        ext_tx <= is_extended_tx_type(header.packet_type);
                    end
                    if ((state == S_COEF) && axis_pkt_in.tvalid) begin
                        ext_coef <= axis_pkt_in.tdata[31:0];
                    end
                end
            end

            always_comb begin
                ext_beat_out.ext_valid = ext_tx;
                ext_beat_out.coef = ext_coef;
                ext_beat_out.base = beat_out;

                axis_tail_out.tdata = ext_beat_out;
            end
        end else begin: no_extended_tx
            assign ext_tx = 1'b0;

            always_comb begin
                axis_tail_out.tdata = beat_out;
            end
        end
    endgenerate

endmodule // axis_deframer
