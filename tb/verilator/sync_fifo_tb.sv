module sync_fifo_case #(
    parameter int DEPTH = 3,
    parameter int PAYLOAD_WIDTH = 32
)(output bit done = 0);
    typedef struct packed {
        logic [7:0] tag;
        logic signed [PAYLOAD_WIDTH-1:0] payload;
    } item_t;
    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0, push = 0, pop = 0, empty, full;
    item_t data_in, data_out;
    logic [$clog2(DEPTH+1)-1:0] usage_count;
    item_t expected[$];
    int accepted = 0, removed = 0, both = 0, full_attempts = 0, empty_attempts = 0;

    sync_fifo #(.DATA_WIDTH($bits(item_t)), .DEPTH(DEPTH)) dut(
        .clk, .rst_n, .push_i(push), .data_i(data_in), .pop_i(pop),
        .data_o(data_out), .empty_o(empty), .full_o(full), .usage_o(usage_count)
    );

    task automatic check_state;
        assert (int'(usage_count) == expected.size()) else $fatal(1, "Occupancy depth=%0d", DEPTH);
        assert (empty == (expected.size() == 0) && full == (expected.size() == DEPTH))
            else $fatal(1, "Flags depth=%0d", DEPTH);
        if (!empty)
            assert (data_out === expected[0]) else $fatal(1, "Order/data depth=%0d", DEPTH);
        else
            assert (data_out === '0) else $fatal(1, "Empty output depth=%0d", DEPTH);
    endtask

    task automatic step(input bit do_push, do_pop, input int value);
        bit accept_push, accept_pop;
        item_t discarded;
        @(negedge clk);
        push = do_push;
        pop = do_pop;
        data_in.tag = 8'(value);
        data_in.payload = PAYLOAD_WIDTH'(-value);
        check_state();
        accept_push = do_push && !full;
        accept_pop = do_pop && !empty;
        if (do_push && full) full_attempts++;
        if (do_pop && empty) empty_attempts++;
        @(posedge clk);
        if (accept_pop) begin discarded = expected.pop_front(); removed++; end
        if (accept_push) begin expected.push_back(data_in); accepted++; end
        if (accept_push && accept_pop) both++;
        #1;
        check_state();
    endtask

    task automatic reset_fifo;
        @(negedge clk);
        rst_n = 0;
        push = 0;
        pop = 0;
        expected.delete();
        #1;
        check_state();
        repeat (2) @(negedge clk);
        rst_n = 1;
    endtask

    initial begin
        reset_fifo();
        step(0, 1, 0);                  // Empty underflow is ignored.
        step(1, 1, 1);                  // No bypass: enqueue only when empty.
        step(0, 0, 0);                  // Head remains stable without pop.
        for (int i = 1; i < DEPTH; i++) step(1, 0, i+1);
        step(1, 0, 123);                // Full overflow is ignored.
        step(1, 1, 456);                // Full pop accepted, replacement refused.
        for (int i = 0; i < DEPTH+2; i++) step(1, 1, 100+i);
        for (int i = 0; i < 2000; i++) begin
            step(($urandom_range(0, 3) != 0), ($urandom_range(0, 3) != 0), i+1000);
            if (i == 999) reset_fifo(); // Discard in-flight entries and reuse.
        end
        repeat (DEPTH+1) step(0, 1, 0);
        assert (accepted > 0 && removed > 0 && full_attempts > 0 && empty_attempts > 0)
            else $fatal(1, "Missing boundary coverage");
        if (DEPTH > 1) assert (both > 0) else $fatal(1, "No simultaneous transfer");
        $display("FIFO PASS depth=%0d width=%0d pushes=%0d pops=%0d both=%0d full_attempts=%0d empty_attempts=%0d",
            DEPTH, $bits(item_t), accepted, removed, both, full_attempts, empty_attempts);
        done = 1;
    end
endmodule

module sync_fifo_tb;
    wire [4:0] done;
    sync_fifo_case #(.DEPTH(1), .PAYLOAD_WIDTH(1)) d1(done[0]);
    sync_fifo_case #(.DEPTH(2), .PAYLOAD_WIDTH(8)) d2(done[1]);
    sync_fifo_case #(.DEPTH(3), .PAYLOAD_WIDTH(32)) d3(done[2]);
    sync_fifo_case #(.DEPTH(16), .PAYLOAD_WIDTH(64)) d16(done[3]);
    sync_fifo_case #(.DEPTH(64), .PAYLOAD_WIDTH(200)) d64(done[4]);
    initial begin
        wait (&done);
        $display("SYNC FIFO ALL PASS");
        $finish;
    end
    initial begin #100000; $fatal(1, "FIFO timeout"); end
endmodule
