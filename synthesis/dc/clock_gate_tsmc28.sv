// Technology mapping for the existing CPU clock-gate abstraction.
// Same low-level latch clock gating semantics; no added NPU logic.
module cv32e40x_clock_gate #(parameter LIB=0)(
  input logic clk_i, en_i, scan_cg_en_i, output logic clk_o
);
  CKLNQD1BWP40P140 u_icg (.CP(clk_i), .E(en_i), .TE(scan_cg_en_i), .Q(clk_o));
endmodule
