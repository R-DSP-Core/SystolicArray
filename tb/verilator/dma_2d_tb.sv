// 64位2D DMA独立回归；只编译dma_2d.sv，不编译旧版同名dma.sv。
module dma_2d_tb;
    import cv32e40x_pkg::*;
    parameter int FIFO_DEPTH = 64;
    parameter int BURST_MAX = 16;
    parameter int READ_LIMIT = 8;
    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0, valid = 0, ready;
    dma_task_t descriptor = '0;
    logic [1:0] status;
    axi4_full_if #(.DATA_WIDTH(64)) axi(.aclk(clk), .areset_n(rst_n));
    logic req_valid, req_ready = 0, req_we, rsp_valid = 0, rsp_ready;
    logic [31:0] req_addr;
    logic [63:0] req_data, rsp_data = 0;
    logic [2:0] shift;
    typedef struct {int beats; int due;} pending_read_t;
    pending_read_t read_queue[$];
    int cycle = 0, r_index = 0, w_index = 0, spm_reads = 0, spm_writes = 0;
    int ar_count = 0, aw_count = 0, w_left = 0, rsp_due = 0, b_due = 0;
    int fail_read = -1, fail_write = -1, max_pending = 0, read_delay = 30;
    bit transposed_test = 0;
    bit b_pending = 0, rsp_pending = 0, stalled_spm = 0;
    bit stall_ar_on_error = 0, stalled_ar_error_seen = 0, check_gaps = 0;
    int row_bytes_test = 0, rows_test = 0, stride_test = 0, mem_offset = 0;
    int last_ar_cycle = -1, consecutive_ar = 0;
    logic [31:0] mem_base = 0, spm_base = 0;

    dma #(.DEPTH(FIFO_DEPTH), .MAX_BEATS_PER_BURST(BURST_MAX),
          .MAX_READ_OUTSTANDING(READ_LIMIT)) dut (
        .clk, .rst_n, .dma_regs(descriptor), .dma_task_valid(valid), .dma_task_ready(ready),
        .status, .m_axi4_full_if(axi), .spm_req_valid(req_valid), .spm_req_ready(req_ready),
        .spm_req_addr(req_addr), .spm_req_wdata(req_data), .spm_req_we(req_we),
        .spm_row_shift(shift), .spm_rsp_valid(rsp_valid), .spm_rsp_ready(rsp_ready),
        .spm_rsp_rdata(rsp_data)
    );

    function automatic logic [63:0] pattern(input int index);
        return 64'hABCDEF0012340000 + 64'(index);
    endfunction

    // 从设备在下降沿驱动、上升沿采样，避免与DUT时序逻辑发生测试平台竞争。
    always @(negedge clk) begin
        axi.arready = read_queue.size() < 8 && (!check_gaps || cycle % 5 != 0);
        if (stall_ar_on_error) begin
            // 接收第一个请求后阻塞AR，直到首个错误响应已经出现并被处理。
            axi.arready = ar_count == 0 || cycle > read_delay + 30;
        end
        axi.rvalid = read_queue.size() != 0 && read_queue[0].due <= cycle;
        axi.rdata = pattern(r_index);
        axi.rlast = read_queue.size() != 0 && read_queue[0].beats == 1;
        axi.rresp = r_index == fail_read ? 2'b10 : 2'b00;
        axi.rid = '0;
        axi.awready = w_left == 0 && !b_pending && cycle % 4 != 0;
        axi.wready = cycle % 3 != 0;
        axi.bvalid = b_pending && cycle >= b_due;
        axi.bresp = aw_count == fail_write ? 2'b10 : 2'b00;
        axi.bid = '0;
        req_ready = cycle % 7 >= 3 && (!stalled_spm || cycle % 160 >= 130);
        rsp_valid = rsp_pending && cycle >= rsp_due;
        rsp_data = pattern(spm_reads - 1);
    end

    assert property (@(posedge clk) disable iff (!rst_n)
        req_valid && !req_ready |=> req_valid && $stable({req_we,req_addr,req_data,shift}));
    assert property (@(posedge clk) disable iff (!rst_n)
        axi.arvalid && !axi.arready |=> axi.arvalid && $stable({axi.araddr,axi.arlen}));
    assert property (@(posedge clk) disable iff (!rst_n)
        axi.awvalid && !axi.awready |=> axi.awvalid && $stable({axi.awaddr,axi.awlen}));
    assert property (@(posedge clk) disable iff (!rst_n)
        axi.wvalid && !axi.wready |=> axi.wvalid && $stable({axi.wdata,axi.wlast}));

    task automatic check_address(input logic [31:0] addr, input int beats);
        logic [31:0] expected;
        expected = mem_base + 32'((mem_offset / row_bytes_test) * stride_test + mem_offset % row_bytes_test);
        assert(addr == expected) else $fatal(1,"Memory address got=%h expected=%h",addr,expected);
        assert(int'(addr[11:0]) + beats*8 <= 4096) else $fatal(1,"Burst crosses 4KB");
        assert(beats*8 <= row_bytes_test - mem_offset % row_bytes_test) else $fatal(1,"Burst crosses row");
        assert(beats <= BURST_MAX) else $fatal(1,"Burst limit");
        mem_offset += beats*8;
    endtask

    always @(posedge clk) if (rst_n) begin
        cycle++;
        assert(int'(dut.fifo_usage) + int'(dut.reserved_read_beats) <= FIFO_DEPTH)
            else $fatal(1,"FIFO reservation overflow");
        assert(int'(dut.read_slots) <= READ_LIMIT) else $fatal(1,"Read slots overflow");
        // 必须先处理当前返回拍，再添加本周期新接收的AR。
        if (axi.rvalid && axi.rready) begin
            assert(read_queue.size() > 0) else $fatal(1,"Unexpected response");
            r_index++;
            read_queue[0].beats--;
            if (read_queue[0].beats == 0) void'(read_queue.pop_front());
            if (axi.rresp != 0 && axi.arvalid && !axi.arready) stalled_ar_error_seen = 1;
        end
        if (axi.arvalid && axi.arready) begin
            pending_read_t request;
            assert(axi.arsize == 3 && axi.arid == 0 && axi.arburst == 1) else $fatal(1,"AR attributes");
            check_address(axi.araddr,int'(axi.arlen)+1);
            request.beats = int'(axi.arlen)+1;
            request.due = cycle + read_delay;
            read_queue.push_back(request);
            if (read_queue.size() > max_pending) max_pending = read_queue.size();
            assert(read_queue.size() <= READ_LIMIT) else $fatal(1,"Accepted outstanding limit");
            if (last_ar_cycle == cycle-1) consecutive_ar++;
            last_ar_cycle = cycle;
            ar_count++;
        end
        if (axi.awvalid && axi.awready) begin
            assert(axi.awsize == 3 && axi.awid == 0 && axi.awburst == 1) else $fatal(1,"AW attributes");
            check_address(axi.awaddr,int'(axi.awlen)+1);
            aw_count++;
            w_left = int'(axi.awlen)+1;
        end
        if (axi.wvalid && axi.wready) begin
            assert(w_left > 0 && axi.wlast == (w_left == 1)) else $fatal(1,"WLAST");
            assert(axi.wdata == pattern(w_index) && axi.wstrb == 8'hFF) else $fatal(1,"W data/strobe");
            w_index++;
            w_left--;
            if (w_left == 0) begin b_pending = 1; b_due = cycle+6; end
        end
        if (axi.bvalid && axi.bready) b_pending = 0;
        if (rsp_valid && rsp_ready) rsp_pending = 0;
        if (req_valid && req_ready) begin
            assert(shift == (transposed_test ? 3'(((req_we ? spm_writes : spm_reads)*8)/row_bytes_test) : 3'd0))
                else $fatal(1,"Row shift got=%0d writes=%0d reads=%0d",shift,spm_writes,spm_reads);
            if (req_we) begin
                assert(req_addr == ((spm_base + 32'(spm_writes*8)) & 32'h000fffff)) else $fatal(1,"SPM write address");
                assert(req_data == pattern(spm_writes)) else $fatal(1,"SPM write data");
                spm_writes++;
            end else begin
                assert(req_addr == ((spm_base + 32'(spm_reads*8)) & 32'h000fffff)) else $fatal(1,"SPM read address");
                assert(!rsp_pending) else $fatal(1,"Multiple SPM reads");
                rsp_pending = 1;
                rsp_due = cycle+5;
                spm_reads++;
            end
        end
    end

    task automatic run_case(input string name, input bit store, input int rowb,
                            input int rows, input int stride,
                            input int read_failure = -1, input int write_failure = -1,
                            input int invalid = 0, input bit stall_spm = 0,
                            input bit block_ar = 0, input bit require_limit = 0,
                            input bit transpose_rows = 1, input bit wrap_spm = 0);
        int waited;
        logic [1:0] expected_status;
        @(negedge clk);
        assert(ready) else $fatal(1,"Previous task not cleaned");
        r_index = 0; w_index = 0; spm_reads = 0; spm_writes = 0;
        ar_count = 0; aw_count = 0; mem_offset = 0; max_pending = 0;
        consecutive_ar = 0; last_ar_cycle = -1; stalled_ar_error_seen = 0;
        fail_read = read_failure; fail_write = write_failure;
        stalled_spm = stall_spm; stall_ar_on_error = block_ar;
        // 阻塞错误测试按每个case的相对周期控制AR。
        if (block_ar) cycle = 0;
        row_bytes_test = rowb; rows_test = rows; stride_test = stride;
        mem_base = 32'hff0; spm_base = wrap_spm ? 32'hffff0 : 32'h10000;
        transposed_test = transpose_rows;
        descriptor.mem_addr = mem_base;
        descriptor.spm_addr = 20'(spm_base);
        descriptor.row_bytes = 16'(rowb);
        descriptor.rows = 16'(rows);
        descriptor.stride = 32'(stride);
        descriptor.dir = store ? 1 : 0;
        descriptor.transposed = transpose_rows;
        case (invalid)
            1: descriptor.mem_addr++;
            2: descriptor.spm_addr += 20'd4;
            3: descriptor.row_bytes++;
            4: descriptor.stride++;
            default: ;
        endcase
        expected_status = rowb != 0 && rows != 0 &&
            (invalid != 0 || read_failure >= 0 || write_failure >= 0) ? 3 : 2;
        valid = 1;
        @(negedge clk);
        valid = 0;
        descriptor = '1;
        waited = 0;
        while (!ready && waited < 100000) begin @(negedge clk); waited++; end
        assert(ready && status == expected_status) else
            $fatal(1,"%s timeout/status ready=%b status=%0d mem=%0d spm=%0d slots=%0d",name,ready,status,dut.mem_state,dut.spm_state,dut.read_slots);
        assert(read_queue.size() == 0 && !rsp_pending && !b_pending && w_left == 0 &&
               dut.fifo_empty && dut.read_slots == 0 && dut.reserved_read_beats == 0 && !axi.arvalid)
            else $fatal(1,"%s leaked transaction/data",name);
        if (expected_status == 2 && rowb != 0 && rows != 0) begin
            assert((store ? w_index : spm_writes) == rowb*rows/8) else $fatal(1,"Missing data");
            assert(mem_offset == rowb*rows) else $fatal(1,"Missing address");
        end
        if (invalid != 0 || rowb == 0 || rows == 0)
            assert(ar_count == 0 && aw_count == 0 && spm_reads == 0 && spm_writes == 0)
                else $fatal(1,"Invalid/empty task issued request");
        if (require_limit) begin
            assert(max_pending == READ_LIMIT) else $fatal(1,"Did not reach read limit: %0d",max_pending);
            if (READ_LIMIT > 1) assert(consecutive_ar > 0) else $fatal(1,"No consecutive AR");
        end
        if (block_ar) assert(stalled_ar_error_seen) else $fatal(1,"Missing blocked AR on error");
        repeat(3) begin
            @(negedge clk);
            assert(ready && status == expected_status) else $fatal(1,"Terminal status not sticky");
        end
        $display("PASS %s cycles=%0d max_outstanding=%0d r=%0d w=%0d",name,waited,max_pending,r_index,w_index);
    endtask

    initial begin
        axi.arready=0; axi.rvalid=0; axi.rdata=0; axi.rlast=0; axi.rresp=0; axi.rid=0;
        axi.awready=0; axi.wready=0; axi.bvalid=0; axi.bresp=0; axi.bid=0;
        repeat(3) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
        assert(ready && status == 0) else $fatal(1,"Reset status");
        run_case("load_tile_8x8",0,8,8,64);
        run_case("store_tile_8x8",1,8,8,64);
        run_case("load_no_transpose",0,32,19,64,-1,-1,0,0,0,0,0);
        run_case("store_no_transpose",1,32,19,64,-1,-1,0,0,0,0,0);
        run_case("transpose_multi_beat_rows",0,32,19,64);
        run_case("transpose_store_multi_beat_rows",1,32,19,64);
        run_case("spm_address_wrap",0,8,8,64,-1,-1,0,0,0,0,1,1);
        run_case("spm_store_address_wrap",1,8,8,64,-1,-1,0,0,0,0,1,1);
        run_case("load_multi_burst_rows",0,264,3,512);
        run_case("store_multi_burst_rows",1,264,3,512);
        run_case("zero_row_bytes",0,0,8,64);
        run_case("zero_rows",1,8,0,64);
        for (int i=1;i<=4;i++) run_case($sformatf("invalid_%0d",i),0,16,8,64,-1,-1,i);
        run_case("first_read_error",0,8,32,64,0);
        run_case("last_read_error",0,8,8,64,7);
        run_case("middle_read_error_stalled_spm",0,264,3,512,3,-1,0,1);
        run_case("middle_read_error",0,264,3,512,21);
        run_case("first_write_error",1,264,3,512,-1,1);
        run_case("middle_write_error",1,264,3,512,-1,2);
        run_case("last_write_error",1,8,1,64,-1,1);
        run_case("stride_zero_load",0,8,8,0);
        run_case("stride_zero_store",1,8,8,0);
        run_case("overlapping_rows",0,24,8,8);
        if (FIFO_DEPTH >= READ_LIMIT) begin
            run_case("max_outstanding",0,8,32,64,-1,-1,0,0,0,1);
            if (READ_LIMIT > 1) run_case("error_with_blocked_ar",0,8,32,64,0,-1,0,0,1);
        end
        run_case("recovery_load",0,72,3,128);
        run_case("recovery_store",1,72,3,128);
        run_case("long_load",0,4096,2,8192);
        run_case("long_store",1,4096,2,8192);
        $display("ALL PASS depth=%0d burst=%0d outstanding=%0d",FIFO_DEPTH,BURST_MAX,READ_LIMIT);
        $finish;
    end
endmodule
