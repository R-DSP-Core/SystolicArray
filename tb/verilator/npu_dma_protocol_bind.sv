// 仅在Verilator构建中绑定，不向设计添加功能逻辑。
bind cv32e40x_verilator_top axi4_dma_protocol_checker #(.DATA_WIDTH(64),.READ_LIMIT(8)) dma_checker_i (
  .clk_i,.rst_ni,
  .awid_i(dma_awid_o),.awaddr_i(dma_awaddr_o),.awsize_i(dma_awsize_o),.awlen_i(dma_awlen_o),.awburst_i(dma_awburst_o),
  .awvalid_i(dma_awvalid_o),.awready_i(dma_awready_i),
  .wdata_i(dma_wdata_o),.wstrb_i(dma_wstrb_o),.wlast_i(dma_wlast_o),.wvalid_i(dma_wvalid_o),.wready_i(dma_wready_i),
  .bid_i(dma_bid_i),.bresp_i(dma_bresp_i),.bvalid_i(dma_bvalid_i),.bready_i(dma_bready_o),
  .arid_i(dma_arid_o),.araddr_i(dma_araddr_o),.arsize_i(dma_arsize_o),.arlen_i(dma_arlen_o),.arburst_i(dma_arburst_o),
  .arvalid_i(dma_arvalid_o),.arready_i(dma_arready_i),
  .rid_i(dma_rid_i),.rdata_i(dma_rdata_i),.rresp_i(dma_rresp_i),.rlast_i(dma_rlast_i),.rvalid_i(dma_rvalid_i),.rready_i(dma_rready_o)
);
