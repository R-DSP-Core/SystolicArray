// Single-clock FIFO with a combinational head (no empty-queue bypass).
// push_i is accepted only when !full_o; pop_i only when !empty_o.
// When full, a simultaneous pop does not allow a replacement push on that
// edge. This conservative policy matches the scheduler's original FIFO.
module sync_fifo #(
    parameter int unsigned DATA_WIDTH = 32,
    parameter int unsigned DEPTH = 16,
    localparam int unsigned COUNT_WIDTH = (DEPTH > 0) ? $clog2(DEPTH + 1) : 1
)(
    input  logic clk,
    input  logic rst_n,
    input  logic push_i,
    input  logic [DATA_WIDTH-1:0] data_i,
    input  logic pop_i,
    output logic [DATA_WIDTH-1:0] data_o,
    output logic empty_o,
    output logic full_o,
    output logic [COUNT_WIDTH-1:0] usage_o
);
    localparam int unsigned PTR_WIDTH = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    logic [DATA_WIDTH-1:0] storage [0:DEPTH-1];
    logic [PTR_WIDTH-1:0] read_ptr, write_ptr;
    logic push_fire, pop_fire;

    function automatic logic [PTR_WIDTH-1:0] next_ptr(
        input logic [PTR_WIDTH-1:0] ptr
    );
        if (ptr == PTR_WIDTH'(DEPTH-1))
            return '0;
        return ptr + PTR_WIDTH'(1);
    endfunction

    assign empty_o = (usage_o == '0);
    assign full_o = (usage_o == COUNT_WIDTH'(DEPTH));
    assign data_o = empty_o ? '0 : storage[read_ptr];
    assign push_fire = rst_n && push_i && !full_o;
    assign pop_fire = rst_n && pop_i && !empty_o;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_ptr <= '0;
            write_ptr <= '0;
            usage_o <= '0;
        end else begin
            if (push_fire) begin
                storage[write_ptr] <= data_i;
                write_ptr <= next_ptr(write_ptr);
            end
            if (pop_fire)
                read_ptr <= next_ptr(read_ptr);
            case ({push_fire, pop_fire})
                2'b10: usage_o <= usage_o + COUNT_WIDTH'(1);
                2'b01: usage_o <= usage_o - COUNT_WIDTH'(1);
                default: ;
            endcase
        end
    end

    initial begin
        assert (DATA_WIDTH > 0 && DEPTH > 0)
            else $fatal(1, "sync_fifo requires positive DATA_WIDTH and DEPTH");
    end
endmodule
