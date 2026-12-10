// Isolate OS result export from controller sequencing: inject one product,
// then stop A/B input and switch prop_mode exactly once. Exercise both absent
// and present upstream C data. c_o is now registered: check its value after
// the switch edge, then check the receiver on the following clock edge.
module pe_result_tb;
  import cv32e40x_pkg::*;
  logic clk = 0, rst_n = 0, en = 0;
  logic a_valid = 0, b_valid = 0, c_valid_out;
  logic c_valid_in = 0;
  logic signed [31:0] d_in = 0;
  logic signed [31:0] c_out;
  logic signed [31:0] received_data;
  logic received_valid;
  int incoming_valid = 0;
  int reverse = 0;
  prop_mode_e prop = PROPAGATE;

  pe dut (
    .clk, .rst_n, .en_i(en), .clear_i(1'b0),
    .weight_shift_i(1'b0), .weight_shift_o(),
    .a_valid_i(a_valid), .b_valid_i(b_valid), .c_valid_i(c_valid_in),
    .a_i(8'sd2), .b_i(32'sd3), .d_i(d_in),
    .dataflow_i(OUTPUT_STATIONARY), .prop_mode_i(prop),
    .a_valid_o(), .b_valid_o(), .c_valid_o(c_valid_out),
    .prop_mode_o(), .a_o(), .b_o(), .c_o(c_out)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      received_data <= '0;
      received_valid <= 1'b0;
    end else if (en) begin
      received_data <= c_out;
      received_valid <= c_valid_out;
    end
  end

  task automatic tick;
    #5; clk = 1;
    #5; clk = 0;
  endtask

  initial begin
    if ($value$plusargs("incoming_valid=%d", incoming_valid)) begin end
    if ($value$plusargs("incoming_data=%d", d_in)) begin end
    if ($value$plusargs("reverse=%d", reverse)) begin end
    prop = reverse ? COMPUTE : PROPAGATE;
    c_valid_in = incoming_valid != 0;
    repeat (3) tick();
    rst_n = 1; en = 1; a_valid = 1; b_valid = 1;
    tick();
    $display("Before switch: reverse=%0d accumulated=%0d valid=%0b", reverse,
             reverse ? dut.c1 : dut.c2, reverse ? dut.c1_valid : dut.c2_valid);
    if ((reverse ? dut.c1 : dut.c2) != 6 || !(reverse ? dut.c1_valid : dut.c2_valid))
      $fatal(1, "PE did not accumulate the initial 2*3 product");
    a_valid = 0; b_valid = 0; prop = reverse ? PROPAGATE : COMPUTE;
    tick();
    $display("After switch edge: received=%0d/%0b; registered output=%0d/%0b expected=6/1 incoming=%0d/%0b",
             received_data, received_valid, c_out, c_valid_out, d_in, c_valid_in);
    if (!c_valid_out || c_out != 6)
      $fatal(1, "OS result lost when prop_mode switches: expected valid product 6");
    tick();
    if (!received_valid || received_data != 6)
      $fatal(1, "Receiver did not sample the registered local product");
    tick();
    if (received_valid != c_valid_in || (c_valid_in && received_data != d_in))
      $fatal(1, "Incoming C data/valid did not follow the local product");
    $display("PE RESULT EXPORT PASS (single PE to synchronous receiver; not PE-chain validation)");
    $finish;
  end
endmodule
