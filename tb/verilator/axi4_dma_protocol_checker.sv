// 仿真协议检查：写侧单任务在途，读侧支持同ID顺序返回的多个burst。
module axi4_dma_protocol_checker #(
  parameter int DATA_WIDTH=32,
  parameter int READ_LIMIT=8
) (
  input logic clk_i,
  input logic rst_ni,
  input logic [7:0] awid_i,
  input logic [31:0] awaddr_i,
  input logic [2:0] awsize_i,
  input logic [7:0] awlen_i,
  input logic [1:0] awburst_i,
  input logic awvalid_i,
  input logic awready_i,
  input logic [DATA_WIDTH-1:0] wdata_i,
  input logic [DATA_WIDTH/8-1:0] wstrb_i,
  input logic wlast_i,
  input logic wvalid_i,
  input logic wready_i,
  input logic [7:0] bid_i,
  input logic [1:0] bresp_i,
  input logic bvalid_i,
  input logic bready_i,
  input logic [7:0] arid_i,
  input logic [31:0] araddr_i,
  input logic [2:0] arsize_i,
  input logic [7:0] arlen_i,
  input logic [1:0] arburst_i,
  input logic arvalid_i,
  input logic arready_i,
  input logic [7:0] rid_i,
  input logic [DATA_WIDTH-1:0] rdata_i,
  input logic [1:0] rresp_i,
  input logic rlast_i,
  input logic rvalid_i,
  input logic rready_i
);
  logic write_active_q, write_response_due_q;
  logic [8:0] write_beats_q;
  logic [7:0] write_id_q;
  typedef struct packed {logic [8:0] beats;logic [7:0] id;} read_request_t;
  read_request_t read_requests[$];
  logic aw_stall_q, w_stall_q, ar_stall_q, b_stall_q, r_stall_q;
  logic [52:0] aw_payload_q;
  logic [DATA_WIDTH+DATA_WIDTH/8:0] w_payload_q;
  logic [52:0] ar_payload_q;
  logic [9:0] b_payload_q;
  logic [DATA_WIDTH+10:0] r_payload_q;
  longint unsigned aw_count_q, w_count_q, b_count_q;
  longint unsigned ar_count_q, r_count_q;
  longint unsigned aw_stall_cycles_q, w_stall_cycles_q;
  longint unsigned ar_stall_cycles_q, r_stall_cycles_q, b_stall_cycles_q;

  function automatic logic crosses_4k(
    input logic [31:0] addr,
    input logic [7:0] len,
    input logic [2:0] size
  );
    logic [32:0] last_byte;
    begin
      last_byte = {1'b0, addr} + (({25'b0, len} + 1'b1) << size) - 1'b1;
      crosses_4k = addr[31:12] != last_byte[31:12];
    end
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_active_q       <= 1'b0;
      write_response_due_q <= 1'b0;
      write_beats_q        <= '0;
      write_id_q           <= '0;
      read_requests.delete();
      aw_stall_q <= 1'b0; w_stall_q <= 1'b0; ar_stall_q <= 1'b0;
      b_stall_q <= 1'b0; r_stall_q <= 1'b0;
      aw_payload_q <= '0; w_payload_q <= '0; ar_payload_q <= '0;
      b_payload_q <= '0; r_payload_q <= '0;
      aw_count_q <= 0; w_count_q <= 0; b_count_q <= 0;
      ar_count_q <= 0; r_count_q <= 0;
      aw_stall_cycles_q <= 0; w_stall_cycles_q <= 0;
      ar_stall_cycles_q <= 0; r_stall_cycles_q <= 0;
      b_stall_cycles_q <= 0;
    end else begin
      if (aw_stall_q && (!awvalid_i ||
          {awid_i, awaddr_i, awsize_i, awlen_i, awburst_i} != aw_payload_q))
        $fatal(1, "AXI DMA: AWVALID/payload changed while stalled");
      if (w_stall_q && (!wvalid_i ||
          {wdata_i, wstrb_i, wlast_i} != w_payload_q))
        $fatal(1, "AXI DMA: WVALID/payload changed while stalled");
      if (ar_stall_q && (!arvalid_i ||
          {arid_i, araddr_i, arsize_i, arlen_i, arburst_i} != ar_payload_q))
        $fatal(1, "AXI DMA: ARVALID/payload changed while stalled");
      if (b_stall_q && (!bvalid_i || {bid_i, bresp_i} != b_payload_q))
        $fatal(1, "AXI VIP: BVALID/payload changed while stalled");
      if (r_stall_q && (!rvalid_i ||
          {rid_i, rdata_i, rresp_i, rlast_i} != r_payload_q))
        $fatal(1, "AXI VIP: RVALID/payload changed while stalled");

      aw_stall_q <= awvalid_i && !awready_i;
      w_stall_q  <= wvalid_i && !wready_i;
      ar_stall_q <= arvalid_i && !arready_i;
      b_stall_q  <= bvalid_i && !bready_i;
      r_stall_q  <= rvalid_i && !rready_i;
      aw_payload_q <= {awid_i, awaddr_i, awsize_i, awlen_i, awburst_i};
      w_payload_q  <= {wdata_i, wstrb_i, wlast_i};
      ar_payload_q <= {arid_i, araddr_i, arsize_i, arlen_i, arburst_i};
      b_payload_q  <= {bid_i, bresp_i};
      r_payload_q  <= {rid_i, rdata_i, rresp_i, rlast_i};
      if (awvalid_i && !awready_i) aw_stall_cycles_q <= aw_stall_cycles_q + 1;
      if (wvalid_i  && !wready_i)  w_stall_cycles_q  <= w_stall_cycles_q + 1;
      if (arvalid_i && !arready_i) ar_stall_cycles_q <= ar_stall_cycles_q + 1;
      if (rvalid_i  && !rready_i)  r_stall_cycles_q  <= r_stall_cycles_q + 1;
      if (bvalid_i  && !bready_i)  b_stall_cycles_q  <= b_stall_cycles_q + 1;

      if (awvalid_i && awready_i) begin
        aw_count_q <= aw_count_q + 1;
        if (write_active_q || write_response_due_q) $fatal(1, "AXI DMA: overlapping AW");
        if (awsize_i != 3'($clog2(DATA_WIDTH/8))) $fatal(1, "AXI DMA: bad AWSIZE");
        if (awburst_i != 2'b01) $fatal(1, "AXI DMA: bad AWBURST");
        if ((awaddr_i % (DATA_WIDTH/8)) != 0) $fatal(1, "AXI DMA: unaligned AWADDR");
        if (crosses_4k(awaddr_i, awlen_i, awsize_i)) $fatal(1, "AXI DMA: AW crosses 4KB");
        write_active_q <= 1'b1;
        write_beats_q  <= {1'b0, awlen_i} + 9'd1;
        write_id_q     <= awid_i;
      end

      if (wvalid_i && wready_i) begin
        w_count_q <= w_count_q + 1;
        if (!write_active_q || write_beats_q == 0) $fatal(1, "AXI DMA: W without AW");
        if (wlast_i != (write_beats_q == 9'd1)) $fatal(1, "AXI DMA: bad WLAST");
        if (write_active_q && write_beats_q != 0) begin
          write_beats_q <= write_beats_q - 9'd1;
          if (write_beats_q == 9'd1) begin
            write_active_q       <= 1'b0;
            write_response_due_q <= 1'b1;
          end
        end
      end

      if (bvalid_i && bready_i) begin
        b_count_q <= b_count_q + 1;
        if (!write_response_due_q) $fatal(1, "AXI DMA: early B response");
        if (bid_i != write_id_q) $fatal(1, "AXI DMA: BID mismatch");
        write_response_due_q <= 1'b0;
      end

      // 同周期先消费响应再记录新AR；当前DMA的读响应延迟至少一拍。
      if (rvalid_i && rready_i) begin
        r_count_q <= r_count_q + 1;
        if (read_requests.size()==0) $fatal(1,"AXI DMA: R without AR");
        if (rid_i != read_requests[0].id) $fatal(1,"AXI DMA: RID mismatch");
        if (rlast_i != (read_requests[0].beats==1)) $fatal(1,"AXI DMA: bad RLAST");
        read_requests[0].beats--;
        if(read_requests[0].beats==0)void'(read_requests.pop_front());
      end
      if (arvalid_i && arready_i) begin
        read_request_t request;
        ar_count_q <= ar_count_q + 1;
        if (arsize_i != 3'($clog2(DATA_WIDTH/8))) $fatal(1,"AXI DMA: bad ARSIZE");
        if (arburst_i != 2'b01) $fatal(1,"AXI DMA: bad ARBURST");
        if ((araddr_i % (DATA_WIDTH/8)) != 0) $fatal(1,"AXI DMA: unaligned ARADDR");
        if (crosses_4k(araddr_i,arlen_i,arsize_i)) $fatal(1,"AXI DMA: AR crosses 4KB");
        request.beats={1'b0,arlen_i}+9'd1;request.id=arid_i;
        read_requests.push_back(request);
        if(read_requests.size()>READ_LIMIT)$fatal(1,"AXI DMA: too many outstanding reads");
      end
    end
  end

  final begin
    $display("AXI DMA CHECKER PASS: AW=%0d W=%0d B=%0d AR=%0d R=%0d",
             aw_count_q, w_count_q, b_count_q, ar_count_q, r_count_q);
    $display("AXI DMA STALL CYCLES: AW=%0d W=%0d B=%0d AR=%0d R=%0d",
             aw_stall_cycles_q, w_stall_cycles_q, b_stall_cycles_q,
             ar_stall_cycles_q, r_stall_cycles_q);
  end
endmodule
