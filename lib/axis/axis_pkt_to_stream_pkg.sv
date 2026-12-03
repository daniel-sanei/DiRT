//-----------------------------------------------------------------------------
// File:    axis_pkt_to_stream_pkg.sv.sv
//
// Description:
// Sub-system wide shared definitions for axis_pkt_to_stream
//
//-----------------------------------------------------------------------------

package axis_pkt_to_stream_pkg;
    import drat_protocol::*;
    typedef struct packed
                   {
                       logic odd;
                       logic async;
                       logic eob;
                       logic eop;
                       logic [7:0] seq_num;
                       logic [31:0] flow_id;
                       logic [63:0] timestamp;
                       drat_protocol::int16_complex_t samples;
                   } pkt_to_stream_fifo_t;

    // FIFO line when EXTENDED_TX_ENABLE is set. The base line stays in the LSBs
    // so its fields (e.g. timestamp at [127:64]) do not move.
    typedef struct packed
                   {
                       logic ext_valid; // Line is from an INT16_COMPLEX_EXTENDED_TX* packet
                       logic [31:0] coef; // {coef_i[31:16], coef_q[15:0]} from that packet
                       pkt_to_stream_fifo_t base;
                   } pkt_to_stream_ext_fifo_t;

endpackage : axis_pkt_to_stream_pkg
