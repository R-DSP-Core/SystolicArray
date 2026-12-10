// Copyright 2026
// SPDX-License-Identifier: Apache-2.0

#include "Vcv32e40x_verilator_top.h"

#include <verilated.h>
#if VM_TRACE
#include <verilated_vcd_c.h>
#endif

#include <algorithm>
#include <array>
#include <cstdlib>
#include <cstdint>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

namespace {

// External simulation memory: preserve the original low address map and add
// space for scaled network tensors/model constants. Bus timing is unchanged.

constexpr uint32_t kUartAddress = 0x10000000u;
constexpr uint32_t kTohostAddress = 0x10000004u;
constexpr uint64_t kDefaultTimeoutCycles = 200000u;
constexpr uint32_t kNop = 0x00000013u;

struct BusResponse {
    bool valid = false;
    uint32_t data = 0;
    bool error = false;
};

struct PendingResponse {
    uint64_t due_cycle = 0;
    BusResponse response;
};

std::string argument_value(int argc, char **argv, const std::string &prefix) {
    for (int i = 1; i < argc; ++i) {
        const std::string argument(argv[i]);
        if (argument.rfind(prefix, 0) == 0) {
            return argument.substr(prefix.size());
        }
    }
    return {};
}

bool has_argument(int argc, char **argv, const std::string &argument) {
    for (int i = 1; i < argc; ++i) {
        if (argv[i] == argument) {
            return true;
        }
    }
    return false;
}

uint64_t unsigned_argument(int argc, char **argv, const std::string &prefix,
                           uint64_t default_value) {
    const std::string text = argument_value(argc, argv, prefix);
    if (text.empty()) {
        return default_value;
    }

    char *end = nullptr;
    const unsigned long long value = std::strtoull(text.c_str(), &end, 0);
    if (end == text.c_str() || *end != '\0') {
        std::cerr << "Invalid numeric argument " << prefix << text << '\n';
        std::exit(2);
    }
    return static_cast<uint64_t>(value);
}

uint32_t simulation_memory_bytes(int argc, char **argv) {
    const auto mib = unsigned_argument(argc, argv, "+memory_mib=", 2);
    // MMIO starts at 0x10000000.
    if (mib < 1 || mib > 256) {
        std::cerr << "+memory_mib must be between 1 and 256\n";
        std::exit(2);
    }
    return static_cast<uint32_t>(mib << 20);
}

class Simulator {
  public:
    Simulator(int argc, char **argv)
        : context_(std::make_unique<VerilatedContext>()),
          top_(std::make_unique<Vcv32e40x_verilator_top>(context_.get())),
          memory_bytes_(simulation_memory_bytes(argc, argv)),
          memory_(memory_bytes_ / 4u, kNop) {
        context_->commandArgs(argc, argv);
        timeout_cycles_ = unsigned_argument(argc, argv, "+timeout_cycles=",
                                            kDefaultTimeoutCycles);
        max_response_latency_ = static_cast<uint32_t>(
            unsigned_argument(argc, argv, "+mem_max_latency=", 1u));
        gnt_stall_percent_ = static_cast<uint32_t>(
            unsigned_argument(argc, argv, "+mem_gnt_stall_pct=", 0u));
        random_state_ = static_cast<uint32_t>(
            unsigned_argument(argc, argv, "+mem_seed=", 1u));
        dma_read_latency_ = unsigned_argument(argc, argv, "+dma_read_latency=", 1u);
        dma_axi_debug_ = has_argument(argc, argv, "+dma_axi_debug");
        if (max_response_latency_ == 0u || gnt_stall_percent_ > 99u) {
            std::cerr << "+mem_max_latency must be >= 1 and "
                         "+mem_gnt_stall_pct must be <= 99\n";
            std::exit(2);
        }
        if (random_state_ == 0u) {
            random_state_ = 1u;
        }
        initialize_inputs();

        std::cout << "Memory timing: seed=" << random_state_
                  << " max_latency=" << max_response_latency_
                  << " gnt_stall_pct=" << gnt_stall_percent_
                  << " timeout=" << timeout_cycles_ << '\n';
    }

    ~Simulator() {
#if VM_TRACE
        if (trace_) {
            trace_->close();
        }
#endif
        top_->final();
    }

    void load_builtin_smoke_test() {
        // 5 + 7 == 12; store/load; 5 * 7 == 35; then write PASS.
        static constexpr std::array<uint32_t, 18> program = {
            0x00500093, 0x00700113, 0x002081b3, 0x00001237,
            0x00322023, 0x00022283, 0x00c00313, 0x00629e63,
            0x022083b3, 0x02300413, 0x00839863, 0x10000537,
            0x00100593, 0x00b52223, 0x10000537, 0x00200593,
            0x00b52223, 0x0000006f,
        };
        std::copy(program.begin(), program.end(), memory_.begin());
    }

    bool load_firmware(const std::string &path) {
        std::ifstream input(path);
        if (!input) {
            std::cerr << "Unable to open firmware: " << path << '\n';
            return false;
        }

        std::fill(memory_.begin(), memory_.end(), kNop);
        uint64_t word = 0;
        std::size_t index = 0;
        while (input >> std::hex >> word) {
            if (word > 0xffffffffull) {
                std::cerr << "Invalid word in firmware: 0x" << std::hex << word << '\n';
                return false;
            }
            if (index == memory_.size()) {
                std::cerr << "Firmware exceeds simulation memory\n";
                return false;
            }
            memory_[index++] = static_cast<uint32_t>(word);
        }
        if (!input.eof()) {
            std::cerr << "Malformed hexadecimal firmware: " << path << '\n';
            return false;
        }
        std::cout << "Loading firmware: " << path << '\n';
        return true;
    }

    bool load_binary(const std::string &path, uint64_t address) {
        std::ifstream input(path, std::ios::binary | std::ios::ate);
        const auto length = input.tellg();
        if (length <= 0 || address > memory_bytes_ || address % 4 ||
            static_cast<uint64_t>(length) > memory_bytes_ - address) {
            std::cerr << "Invalid binary RAM image: " << path << '\n';
            return false;
        }
        input.seekg(0);
        std::array<unsigned char, 65536> buffer;
        while (input) {
            input.read(reinterpret_cast<char *>(buffer.data()), buffer.size());
            for (std::streamsize i = 0; i < input.gcount(); ++i, ++address) {
                auto &word = memory_[address / 4];
                const unsigned shift = 8 * (address % 4);
                word = (word & ~(0xffu << shift)) | (uint32_t(buffer[i]) << shift);
            }
        }
        return input.eof() && !input.bad();
    }

    // Optional post-run RAM snapshot for host-side tensor validation. It does
    // not add firmware instructions or simulation cycles to the measurement.
    bool dump_memory(const std::string &path, uint64_t offset, uint64_t length) const {
        if (offset > memory_bytes_ || length > memory_bytes_ - offset || (offset | length) % 4) return false;
        std::ofstream output(path, std::ios::binary);
        for (uint64_t i = offset / 4; i < (offset + length) / 4; ++i) {
            uint32_t word = memory_[i];
            const char bytes[4] = {static_cast<char>(word),
                                  static_cast<char>(word >> 8),
                                  static_cast<char>(word >> 16),
                                  static_cast<char>(word >> 24)};
            output.write(bytes, sizeof(bytes));
        }
        if (!output) {
            std::cerr << "Unable to write RAM snapshot: " << path << '\n';
            return false;
        }
        return true;
    }

    bool enable_trace(const std::string &path) {
#if VM_TRACE
        context_->traceEverOn(true);
        trace_ = std::make_unique<VerilatedVcdC>();
        top_->trace(trace_.get(), 99);
        trace_->open(path.c_str());
        return true;
#else
        (void)path;
        std::cerr << "Tracing was requested, but the model was built without --trace\n";
        return false;
#endif
    }

    int run() {
        // Hold reset for eight complete clock cycles.
        for (int i = 0; i < 8; ++i) {
            tick(false);
        }
        top_->rst_ni = 1;

        while (!finished_ && cycle_count_ < timeout_cycles_) {
            tick(true);
            ++cycle_count_;
        }

        if (!finished_) {
            std::cerr << "CV32E40X VERILATOR C++ TEST: TIMEOUT\n";
            return 1;
        }
        if (exit_status_ != 1u) {
            std::cerr << "CV32E40X VERILATOR C++ TEST: FAIL (code=0x"
                      << std::hex << exit_status_ << ")\n";
            return 1;
        }

        std::cout << "CV32E40X VERILATOR C++ TEST: PASS (cycles="
                  << std::dec << cycle_count_ << ")\n";
        return 0;
    }

  private:
    void initialize_inputs() {
        top_->clk_i = 0;
        top_->rst_ni = 0;
        top_->scan_cg_en_i = 1;
        top_->boot_addr_i = 0x00000000u;
        top_->dm_exception_addr_i = 0x00000180u;
        top_->dm_halt_addr_i = 0x00000100u;
        top_->mhartid_i = 0;
        top_->mimpid_patch_i = 0;
        top_->mtvec_addr_i = 0;
        top_->instr_gnt_i = 0;
        top_->instr_rvalid_i = 0;
        top_->instr_rdata_i = kNop;
        top_->instr_err_i = 0;
        top_->data_gnt_i = 0;
        top_->data_rvalid_i = 0;
        top_->data_rdata_i = 0;
        top_->data_err_i = 0;
        top_->data_exokay_i = 1;
        top_->dma_awready_i = 0;
        top_->dma_wready_i = 0;
        top_->dma_bid_i = 0;
        top_->dma_bresp_i = 0;
        top_->dma_bvalid_i = 0;
        top_->dma_arready_i = 0;
        top_->dma_rid_i = 0;
        top_->dma_rdata_i = 0;
        top_->dma_rresp_i = 0;
        top_->dma_rlast_i = 0;
        top_->dma_rvalid_i = 0;
        top_->time_i = 0;
        top_->irq_i = 0;
        top_->wu_wfe_i = 0;
        top_->clic_irq_i = 0;
        top_->clic_irq_id_i = 0;
        top_->clic_irq_level_i = 0;
        top_->clic_irq_priv_i = 0;
        top_->clic_irq_shv_i = 0;
        top_->fencei_flush_ack_i = 1;
        top_->debug_req_i = 0;
        top_->fetch_enable_i = 1;
    }

    uint32_t random_word() {
        uint32_t value = random_state_;
        value ^= value << 13;
        value ^= value >> 17;
        value ^= value << 5;
        random_state_ = value;
        return value;
    }

    bool grant_request(bool request, std::size_t pending_count) {
        if (!request || pending_count >= kMaxPendingResponses) {
            return false;
        }
        return (random_word() % 100u) >= gnt_stall_percent_;
    }

    uint32_t random_response_latency() {
        return 1u + (random_word() % max_response_latency_);
    }

    void settle_grants() {
        // req必须独立于gnt。先观察请求，再为本周期生成一次稳定的随机
        // grant决定，随后重新求值让组合OBI路径在上升沿前稳定。
        top_->eval();
        top_->instr_gnt_i = grant_request(top_->instr_req_o,
                                          instr_pending_.size());
        top_->data_gnt_i = grant_request(top_->data_req_o,
                                         data_pending_.size());
        top_->eval();
    }

    void drive_dma_axi_inputs() {
        top_->dma_awready_i = !dma_write_active_ && !dma_bvalid_;
        top_->dma_wready_i = dma_write_active_ && !dma_bvalid_;
        top_->dma_bid_i = dma_write_id_;
        top_->dma_bresp_i = dma_bresp_;
        top_->dma_bvalid_i = dma_bvalid_;

        top_->dma_arready_i = dma_reads_.size() < 8u;
        const bool available = !dma_reads_.empty() && dma_reads_.front().due <= cycle_count_;
        top_->dma_rvalid_i = available;
        top_->dma_rid_i = available ? dma_reads_.front().id : 0u;
        const uint32_t addr = available ? dma_reads_.front().addr : 0u;
        const bool valid_addr = addr <= memory_bytes_ - 8u && (addr & 7u) == 0u;
        top_->dma_rdata_i = available && valid_addr
            ? uint64_t(memory_[addr >> 2]) | (uint64_t(memory_[(addr >> 2) + 1u]) << 32) : 0u;
        top_->dma_rresp_i = available && (!valid_addr || dma_reads_.front().error) ? 2u : 0u;
        top_->dma_rlast_i = available && dma_reads_.front().beats_left == 1u;
    }

    void handle_dma_axi_handshakes(bool aw_fire, uint8_t awid,
                                   uint32_t awaddr, uint8_t awlen,
                                   uint8_t awsize, uint8_t awburst,
                                   bool w_fire, uint64_t wdata,
                                   uint8_t wstrb, bool wlast,
                                   bool b_fire, bool ar_fire, uint8_t arid,
                                   uint32_t araddr, uint8_t arlen,
                                   uint8_t arsize, uint8_t arburst,
                                   bool r_fire) {
        if (aw_fire) {
            if (dma_axi_debug_) {
                std::cout << "[DMA AXI] AW addr=0x" << std::hex << awaddr
                          << " len=" << std::dec << (static_cast<unsigned>(awlen) + 1u)
                          << '\n';
            }
            dma_write_active_ = true;
            dma_write_addr_ = awaddr;
            dma_write_beats_left_ = static_cast<uint16_t>(awlen) + 1u;
            dma_write_id_ = awid;
            dma_bresp_ = (awsize == 3u && awburst == 1u &&
                          (awaddr & 7u) == 0u)
                             ? 0u
                             : 2u;
        }

        if (w_fire) {
            const bool expected_last = dma_write_beats_left_ == 1u;
            if (!dma_write_active_ || dma_write_beats_left_ == 0u ||
                wlast != expected_last) {
                dma_bresp_ = 2u;
            }
            if (dma_write_active_ && dma_write_addr_ <= memory_bytes_ - 8u) {
                for (unsigned byte = 0; byte < 8; ++byte) {
                    if ((wstrb >> byte) & 1u) {
                        uint32_t &word = memory_[(dma_write_addr_ + byte) >> 2];
                        const unsigned shift = ((dma_write_addr_ + byte) & 3u) * 8u;
                        const uint32_t mask = 0xffu << shift;
                        word = (word & ~mask) | (uint32_t((wdata >> (byte * 8u)) & 0xffu) << shift);
                    }
                }
            } else {
                dma_bresp_ = 2u;
            }
            if (dma_write_beats_left_ != 0u) {
                --dma_write_beats_left_;
            }
            dma_write_addr_ += 8u;
            if (expected_last) {
                dma_write_active_ = false;
                dma_bvalid_ = true;
                if (dma_axi_debug_) {
                    std::cout << "[DMA AXI] WLAST resp="
                              << static_cast<unsigned>(dma_bresp_) << '\n';
                }
            }
        }

        if (b_fire) {
            dma_bvalid_ = false;
            dma_bresp_ = 0u;
        }

        // 先处理旧响应，再追加本拍AR，保证同ID顺序及同周期收发正确。
        if (r_fire) {
            auto &read = dma_reads_.front();
            --read.beats_left;
            read.addr += 8u;
            if (read.beats_left == 0u) dma_reads_.pop_front();
        }
        if (ar_fire) {
            if (dma_axi_debug_) {
                std::cout << "[DMA AXI] AR addr=0x" << std::hex << araddr
                          << " len=" << std::dec << (unsigned(arlen) + 1u) << '\n';
            }
            dma_reads_.push_back({araddr, uint16_t(unsigned(arlen) + 1u), arid,
                arsize != 3u || arburst != 1u || (araddr & 7u) != 0u,
                cycle_count_ + dma_read_latency_});
        }
    }

    void enqueue_response(std::deque<PendingResponse> &queue,
                          const BusResponse &response) {
        uint64_t due_cycle = cycle_count_ + random_response_latency();
        // OBI响应没有事务ID，保持请求顺序；同一接口每周期最多返回一笔。
        if (!queue.empty() && due_cycle <= queue.back().due_cycle) {
            due_cycle = queue.back().due_cycle + 1u;
        }
        queue.push_back({due_cycle, response});
    }

    BusResponse make_instruction_response(bool request, uint32_t address) const {
        BusResponse response;
        response.valid = request;
        response.error = request &&
                         (address >= memory_bytes_ || (address & 3u) != 0u);
        response.data = address < memory_bytes_ ? memory_[address >> 2] : kNop;
        return response;
    }

    BusResponse make_data_response(bool request, bool write,
                                   uint32_t address) const {
        BusResponse response;
        response.valid = request;
        const bool mmio = address == kUartAddress || address == kTohostAddress;
        response.error = request && address >= memory_bytes_ && !mmio;
        if (request && !write && address < memory_bytes_) {
            response.data = memory_[address >> 2];
        }
        return response;
    }

    void handle_accepted_data_request(bool request, bool write, uint32_t address,
                                      uint8_t byte_enable, uint32_t write_data) {
        if (!request || !write) {
            return;
        }

        if (address < memory_bytes_) {
            uint32_t &word = memory_[address >> 2];
            for (unsigned byte = 0; byte < 4; ++byte) {
                if ((byte_enable >> byte) & 1u) {
                    const uint32_t mask = 0xffu << (byte * 8u);
                    word = (word & ~mask) | (write_data & mask);
                }
            }
            return;
        }

        if (address == kUartAddress) {
            unsigned byte = 0;
            while (byte < 4 && ((byte_enable >> byte) & 1u) == 0u) {
                ++byte;
            }
            if (byte == 4) {
                byte = 0;
            }
            std::cout.put(static_cast<char>((write_data >> (byte * 8u)) & 0xffu));
            std::cout.flush();
        } else if (address == kTohostAddress) {
            exit_status_ = write_data;
            finished_ = true;
        }
    }

    void drive_response_inputs() {
        instr_response_driven_ = !instr_pending_.empty() &&
                                 instr_pending_.front().due_cycle <= cycle_count_;
        data_response_driven_ = !data_pending_.empty() &&
                                data_pending_.front().due_cycle <= cycle_count_;

        const BusResponse instr = instr_response_driven_
                                      ? instr_pending_.front().response
                                      : BusResponse{};
        const BusResponse data = data_response_driven_
                                     ? data_pending_.front().response
                                     : BusResponse{};
        top_->instr_rvalid_i = instr.valid;
        top_->instr_rdata_i = instr.data;
        top_->instr_err_i = instr.error;
        top_->data_rvalid_i = data.valid;
        top_->data_rdata_i = data.data;
        top_->data_err_i = data.error;
    }

    void evaluate_and_dump() {
        top_->eval();
#if VM_TRACE
        if (trace_) {
            trace_->dump(context_->time());
        }
#endif
    }

    void half_cycle(bool clock_high) {
        top_->clk_i = clock_high;
        evaluate_and_dump();
        context_->timeInc(5);
    }

    void tick(bool count_time) {
        top_->clk_i = 0;
        top_->time_i = cycle_count_;
        drive_response_inputs();
        drive_dma_axi_inputs();
        settle_grants();

        const bool instr_request = top_->instr_req_o && top_->instr_gnt_i;
        const uint32_t instr_address = top_->instr_addr_o;
        const bool data_request = top_->data_req_o && top_->data_gnt_i;
        const bool data_write = top_->data_we_o;
        const uint32_t data_address = top_->data_addr_o;
        const uint8_t data_be = top_->data_be_o;
        const uint32_t data_wdata = top_->data_wdata_o;
        const bool dma_aw_fire = top_->dma_awvalid_o && top_->dma_awready_i;
        const uint8_t dma_awid = top_->dma_awid_o;
        const uint32_t dma_awaddr = top_->dma_awaddr_o;
        const uint8_t dma_awlen = top_->dma_awlen_o;
        const uint8_t dma_awsize = top_->dma_awsize_o;
        const uint8_t dma_awburst = top_->dma_awburst_o;
        const bool dma_w_fire = top_->dma_wvalid_o && top_->dma_wready_i;
        const uint64_t dma_wdata = top_->dma_wdata_o;
        const uint8_t dma_wstrb = top_->dma_wstrb_o;
        const bool dma_wlast = top_->dma_wlast_o;
        const bool dma_b_fire = top_->dma_bvalid_i && top_->dma_bready_o;
        const bool dma_ar_fire = top_->dma_arvalid_o && top_->dma_arready_i;
        const uint8_t dma_arid = top_->dma_arid_o;
        const uint32_t dma_araddr = top_->dma_araddr_o;
        const uint8_t dma_arlen = top_->dma_arlen_o;
        const uint8_t dma_arsize = top_->dma_arsize_o;
        const uint8_t dma_arburst = top_->dma_arburst_o;
        const bool dma_r_fire = top_->dma_rvalid_i && top_->dma_rready_o;

        half_cycle(true);
        if (instr_response_driven_) {
            instr_pending_.pop_front();
        }
        if (data_response_driven_) {
            data_pending_.pop_front();
        }
        handle_accepted_data_request(data_request, data_write, data_address,
                                     data_be, data_wdata);
        handle_dma_axi_handshakes(
            dma_aw_fire, dma_awid, dma_awaddr, dma_awlen, dma_awsize,
            dma_awburst, dma_w_fire, dma_wdata, dma_wstrb, dma_wlast,
            dma_b_fire, dma_ar_fire, dma_arid, dma_araddr, dma_arlen,
            dma_arsize, dma_arburst, dma_r_fire);

        if (count_time) {
            if (instr_request) {
                enqueue_response(instr_pending_,
                    make_instruction_response(true, instr_address));
            }
            if (data_request) {
                enqueue_response(data_pending_,
                    make_data_response(true, data_write, data_address));
            }
        } else {
            instr_pending_.clear();
            data_pending_.clear();
        }
        half_cycle(false);
    }

    std::unique_ptr<VerilatedContext> context_;
    std::unique_ptr<Vcv32e40x_verilator_top> top_;
    const uint32_t memory_bytes_;
    std::vector<uint32_t> memory_;
    static constexpr std::size_t kMaxPendingResponses = 32u;
    std::deque<PendingResponse> instr_pending_;
    std::deque<PendingResponse> data_pending_;
    bool instr_response_driven_ = false;
    bool data_response_driven_ = false;
    bool dma_write_active_ = false;
    uint32_t dma_write_addr_ = 0;
    uint16_t dma_write_beats_left_ = 0;
    uint8_t dma_write_id_ = 0;
    bool dma_bvalid_ = false;
    uint8_t dma_bresp_ = 0;
    struct DmaRead {
        uint32_t addr;
        uint16_t beats_left;
        uint8_t id;
        bool error;
        uint64_t due;
    };
    std::deque<DmaRead> dma_reads_;
    uint64_t dma_read_latency_ = 1;
    uint64_t cycle_count_ = 0;
    uint64_t timeout_cycles_ = kDefaultTimeoutCycles;
    uint32_t max_response_latency_ = 1u;
    uint32_t gnt_stall_percent_ = 0u;
    uint32_t random_state_ = 1u;
    uint32_t exit_status_ = 0;
    bool finished_ = false;
    bool dma_axi_debug_ = false;
#if VM_TRACE
    std::unique_ptr<VerilatedVcdC> trace_;
#endif
};

}  // namespace

int main(int argc, char **argv) {
    Simulator simulator(argc, argv);

    const std::string firmware = argument_value(argc, argv, "+firmware=");
    const auto binary = argument_value(argc, argv, "+firmware_bin=");
    if (!binary.empty()) {
        if (!firmware.empty() || !simulator.load_binary(binary, 0)) return 1;
    } else if (firmware.empty()) {
        simulator.load_builtin_smoke_test();
    } else if (!simulator.load_firmware(firmware)) {
        return 1;
    }

    const auto overlay = argument_value(argc, argv, "+input_bin=");
    if (!overlay.empty() && !simulator.load_binary(overlay, unsigned_argument(argc, argv, "+input_addr=", 0))) return 1;

    if (has_argument(argc, argv, "+trace") &&
        !simulator.enable_trace("build/verilator/cv32e40x_verilator_top.vcd")) {
        return 1;
    }

    const int result = simulator.run();
    const std::string memory_dump = argument_value(argc, argv, "+memory_dump=");
    if (!memory_dump.empty() && !simulator.dump_memory(memory_dump,
            unsigned_argument(argc, argv, "+dump_offset=", 0),
            unsigned_argument(argc, argv, "+dump_bytes=", simulation_memory_bytes(argc, argv)))) {
        return 1;
    }
    return result;
}
