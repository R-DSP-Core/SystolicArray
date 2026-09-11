interface axi4_lite_if #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 32
)
(
    input logic aclk,
    input logic areset_n
);
    initial begin
        assert (DATA_WIDTH == 32 || DATA_WIDTH == 64);
    end

    logic [ADDR_WIDTH - 1:0] awaddr, araddr;
    // logic [2:0] awprot, arprot;
    logic awvalid, awready;

    logic [DATA_WIDTH - 1:0] wdata, rdata;
    // logic [DATA_WIDTH/8-1:0] wstrb;
    logic wvalid, wready;

    logic bvalid, bready;
    logic [1:0] bresp;

    logic arvalid, arready;
    logic rvalid, rready;
    // AXI read response: OKAY/EXOKAY/SLVERR/DECERR.
    logic [1:0]rresp;

    modport master(
        // 写地址
        output awaddr,
        // output awprot,
        output awvalid,
        input awready,

        // 写数据
        output wdata,
        // output wstrb,
        output wvalid,
        input wready,

        // 写响应
        input bvalid,
        output bready,
        input bresp,

        // 读地址
        output araddr,
        // output arprot,
        output arvalid,
        input arready,

        // 读数据
        input rdata,
        input rresp,
        input rvalid,
        output rready
    );

    modport slave(
        input awaddr,
        // input awprot,
        input awvalid,
        output awready,

        input wdata,
        // input wstrb,
        input wvalid,
        output wready,

        output bvalid,
        input bready,
        output bresp,

        input araddr,
        // input arprot,
        input arvalid,
        output arready,

        output rdata,
        output rresp,
        output rvalid,
        input rready
    );
    // modport master
    //    (
    //    output s_req, req_payload,
    //    input  s_gnt, s_rvalid, resp_payload
    //    );
  
    // modport monitor
    //    (
    //    input  s_req, req_payload,
    //           s_gnt, s_rvalid, resp_payload
    //    );

    // modport slave 
    //     (
    //     input  s_req,
    //     input  req_payload,

    //     output s_gnt,
    //     output s_rvalid,
    //     output resp_payload
    //     );

endinterface : axi4_lite_if


interface axi4_full_if #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ID_WIDTH = 8
)
(
    input logic aclk,
    input logic areset_n
);
    initial begin
        assert (DATA_WIDTH == 32 || DATA_WIDTH == 64);
    end

    logic [ADDR_WIDTH - 1:0] awaddr, araddr;
    // logic [2:0] awprot, arprot;
    logic awvalid, awready;

    logic [DATA_WIDTH - 1:0] wdata, rdata;
    logic [DATA_WIDTH/8-1:0] wstrb;
    logic wvalid, wready;

    logic [ID_WIDTH-1:0] awid, bid;
    logic [ID_WIDTH-1:0] arid, rid;
    logic [2:0] awsize, arsize;
    logic [7:0] awlen, arlen;
    logic [1:0] awburst, arburst;

    logic wlast, rlast;

    logic bvalid, bready;

    // 也可以为3位
    logic [1:0] bresp;

    logic arvalid, arready;
    logic rvalid, rready;
    // AXI read response: OKAY/EXOKAY/SLVERR/DECERR.
    logic [1:0]rresp;

    modport master(
        // 写地址
        output awid,
        output awaddr,
        // output awprot,
        output awsize,
        output awlen,
        output awburst,
        output awvalid,
        input awready,

        // 写数据
        output wdata,
        output wstrb,
        output wlast,
        output wvalid,
        input wready,

        // 写响应
        input bvalid,
        output bready,
        input bid,
        input bresp,

        // 读地址
        output arid,
        output araddr,
        output arsize,
        output arlen,
        output arburst,
        // output arprot,
        output arvalid,
        input arready,

        // 读数据
        input rid,
        input rlast,
        input rdata,
        input rresp,
        input rvalid,
        output rready
    );

    modport slave(
        input awid,
        input awaddr,
        input awsize,
        input awlen,
        input awburst,
        // input awprot,
        input awvalid,
        output awready,


        input wdata,
        input wstrb,
        input wlast,
        input wvalid,
        output wready,

        output bvalid,
        input bready,
        output bid,
        output bresp,

        input arid,
        input araddr,
        input arsize,
        input arlen,
        input arburst,
        // input arprot,
        input arvalid,
        output arready,

        output rid,
        output rlast,
        output rdata,
        output rresp,
        output rvalid,
        input rready
    );
    // modport master
    //    (
    //    output s_req, req_payload,
    //    input  s_gnt, s_rvalid, resp_payload
    //    );
  
    // modport monitor
    //    (
    //    input  s_req, req_payload,
    //           s_gnt, s_rvalid, resp_payload
    //    );

    // modport slave 
    //     (
    //     input  s_req,
    //     input  req_payload,

    //     output s_gnt,
    //     output s_rvalid,
    //     output resp_payload
    //     );

endinterface : axi4_full_if
