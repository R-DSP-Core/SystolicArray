// CPU OBI address router for normal memory, DMA registers and performance
// monitor registers. One outstanding request is allowed because OBI responses
// do not carry transaction IDs.
module npu_mmio_router import cv32e40x_pkg::*;
#(
    parameter logic [31:0] DMA_BASE  = 32'h4000_0000,
    parameter int unsigned DMA_SIZE  = 32,
    parameter logic [31:0] PERF_BASE = 32'h4000_0100,
    parameter int unsigned PERF_SIZE = 256
) (
    input logic clk, input logic rst_n,
    input logic cpu_req_i, output logic cpu_gnt_o,
    input logic [31:0] cpu_addr_i, input logic [3:0] cpu_be_i,
    input logic cpu_we_i, input logic [31:0] cpu_wdata_i,
    input logic [1:0] cpu_memtype_i, input logic [2:0] cpu_prot_i,
    input logic cpu_dbg_i, input logic [5:0] cpu_atop_i,
    output logic cpu_rvalid_o, output logic [31:0] cpu_rdata_o,
    output logic cpu_err_o, output logic cpu_exokay_o,
    cv32e40x_if_c_obi.master m_cpu_mem_if,
    cv32e40x_if_c_obi.master m_dma_cfg_if,
    cv32e40x_if_c_obi.master m_perf_cfg_if
);
    typedef enum logic [1:0] {TARGET_MEMORY,TARGET_DMA,TARGET_PERF} target_e;
    target_e selected_target, response_target_q;
    logic outstanding_q, selected_response_valid, cpu_accept;
    logic dma_hit, perf_hit;

    assign dma_hit=(cpu_addr_i&(32'hffff_ffff<<$clog2(DMA_SIZE)))==
                   (DMA_BASE&(32'hffff_ffff<<$clog2(DMA_SIZE)));
    assign perf_hit=(cpu_addr_i&(32'hffff_ffff<<$clog2(PERF_SIZE)))==
                    (PERF_BASE&(32'hffff_ffff<<$clog2(PERF_SIZE)));
    always_comb begin
        if(perf_hit) selected_target=TARGET_PERF;
        else if(dma_hit) selected_target=TARGET_DMA;
        else selected_target=TARGET_MEMORY;
    end
    always_comb begin
        unique case(response_target_q)
            TARGET_DMA:selected_response_valid=m_dma_cfg_if.s_rvalid.rvalid;
            TARGET_PERF:selected_response_valid=m_perf_cfg_if.s_rvalid.rvalid;
            default:selected_response_valid=m_cpu_mem_if.s_rvalid.rvalid;
        endcase
    end
    assign cpu_accept=cpu_req_i&&cpu_gnt_o;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin response_target_q<=TARGET_MEMORY; outstanding_q<=0; end
        else if(cpu_accept) begin response_target_q<=selected_target; outstanding_q<=1; end
        else if(outstanding_q&&selected_response_valid) outstanding_q<=0;
    end

    always_comb begin
        m_cpu_mem_if.s_req.req=0; m_dma_cfg_if.s_req.req=0; m_perf_cfg_if.s_req.req=0;
        m_cpu_mem_if.req_payload='0; m_dma_cfg_if.req_payload='0; m_perf_cfg_if.req_payload='0;
        m_cpu_mem_if.req_payload.addr=cpu_addr_i; m_dma_cfg_if.req_payload.addr=cpu_addr_i; m_perf_cfg_if.req_payload.addr=cpu_addr_i;
        m_cpu_mem_if.req_payload.atop=cpu_atop_i; m_dma_cfg_if.req_payload.atop=cpu_atop_i; m_perf_cfg_if.req_payload.atop=cpu_atop_i;
        m_cpu_mem_if.req_payload.we=cpu_we_i; m_dma_cfg_if.req_payload.we=cpu_we_i; m_perf_cfg_if.req_payload.we=cpu_we_i;
        m_cpu_mem_if.req_payload.be=cpu_be_i; m_dma_cfg_if.req_payload.be=cpu_be_i; m_perf_cfg_if.req_payload.be=cpu_be_i;
        m_cpu_mem_if.req_payload.wdata=cpu_wdata_i; m_dma_cfg_if.req_payload.wdata=cpu_wdata_i; m_perf_cfg_if.req_payload.wdata=cpu_wdata_i;
        m_cpu_mem_if.req_payload.memtype=cpu_memtype_i; m_dma_cfg_if.req_payload.memtype=cpu_memtype_i; m_perf_cfg_if.req_payload.memtype=cpu_memtype_i;
        m_cpu_mem_if.req_payload.prot=cpu_prot_i; m_dma_cfg_if.req_payload.prot=cpu_prot_i; m_perf_cfg_if.req_payload.prot=cpu_prot_i;
        m_cpu_mem_if.req_payload.dbg=cpu_dbg_i; m_dma_cfg_if.req_payload.dbg=cpu_dbg_i; m_perf_cfg_if.req_payload.dbg=cpu_dbg_i;
        cpu_gnt_o=0;
        if(!outstanding_q&&cpu_req_i) unique case(selected_target)
            TARGET_DMA:begin m_dma_cfg_if.s_req.req=1; cpu_gnt_o=m_dma_cfg_if.s_gnt.gnt; end
            TARGET_PERF:begin m_perf_cfg_if.s_req.req=1; cpu_gnt_o=m_perf_cfg_if.s_gnt.gnt; end
            default:begin m_cpu_mem_if.s_req.req=1; cpu_gnt_o=m_cpu_mem_if.s_gnt.gnt; end
        endcase
    end
    always_comb begin
        cpu_rvalid_o=0; cpu_rdata_o='0; cpu_err_o=0; cpu_exokay_o=0;
        if(outstanding_q) unique case(response_target_q)
            TARGET_DMA:begin cpu_rvalid_o=m_dma_cfg_if.s_rvalid.rvalid; cpu_rdata_o=m_dma_cfg_if.resp_payload.rdata; cpu_err_o=m_dma_cfg_if.resp_payload.err[0]; cpu_exokay_o=m_dma_cfg_if.resp_payload.exokay; end
            TARGET_PERF:begin cpu_rvalid_o=m_perf_cfg_if.s_rvalid.rvalid; cpu_rdata_o=m_perf_cfg_if.resp_payload.rdata; cpu_err_o=m_perf_cfg_if.resp_payload.err[0]; cpu_exokay_o=m_perf_cfg_if.resp_payload.exokay; end
            default:begin cpu_rvalid_o=m_cpu_mem_if.s_rvalid.rvalid; cpu_rdata_o=m_cpu_mem_if.resp_payload.rdata; cpu_err_o=m_cpu_mem_if.resp_payload.err[0]; cpu_exokay_o=m_cpu_mem_if.resp_payload.exokay; end
        endcase
    end
    initial begin
        assert(DMA_SIZE>0 && (DMA_SIZE&(DMA_SIZE-1))==0);
        assert(PERF_SIZE>0 && (PERF_SIZE&(PERF_SIZE-1))==0);
        assert((DMA_BASE&(DMA_SIZE-1))==0 && (PERF_BASE&(PERF_SIZE-1))==0);
        assert((DMA_BASE+DMA_SIZE<=PERF_BASE)||(PERF_BASE+PERF_SIZE<=DMA_BASE));
    end
endmodule
