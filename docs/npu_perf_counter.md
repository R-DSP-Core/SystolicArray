# NPU RTL performance counters

The performance monitor is a passive observer. Software controls a measurement
through the 32-bit AXI4-Lite window at `0x4000_0100`; all reported counters are
64-bit saturating values.

## Control

| Address | Name | Definition |
|---|---|---|
| `+0x00` | `CTRL` | write bit 0: start and clear working counters; bit 1: stop and snapshot; bit 2: snapshot without stopping; bit 3: clear all |
| `+0x04` | `STATUS` | bit 0 active; bit 1 snapshot valid; bit 2 overflow; bit 3 latest NPU response error |

Each counter below occupies two words: low 32 bits at the listed offset and high
32 bits at offset `+4`. Reads return the stable snapshot, not a changing working
counter.

| Offset | Counter |
|---:|---|
| `0x08` | measurement cycles |
| `0x10` | systolic controller busy cycles |
| `0x18` | array enabled/advancing cycles |
| `0x20` | cycles with observable DMA AXI/SPM activity |
| `0x28`, `0x30` | AXI read bytes, write bytes (`WSTRB` popcount) |
| `0x38` | `ARVALID && !ARREADY` |
| `0x40` | active read with `RREADY && !RVALID` |
| `0x48` | `RVALID && !RREADY` |
| `0x50` | `AWVALID && !AWREADY` |
| `0x58` | `WVALID && !WREADY` |
| `0x60` | after WLAST, `BREADY && !BVALID` |
| `0x68` | `BVALID && !BREADY` |
| `0x70` | `spm_req_valid && !spm_req_ready` |
| `0x78` | outstanding SPM read with ready but no response |
| `0x80`, `0x88` | accepted NPU commands and responses |
| `0x90` | C-SPM result rows written |
| `0x98` | accepted AXI beats/responses carrying RRESP/BRESP error |

The hardware task-cycle value includes the CPU time needed to issue the STOP
MMIO store. The software `mcycle` interval in `npu_full.c` ends immediately
before that store, so a small constant difference between them is expected.
