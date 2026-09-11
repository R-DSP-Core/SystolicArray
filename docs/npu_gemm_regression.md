# NPU GEMM参数化回归

本文记录CV32E40X + DMA + SPM + 8x8 systolic array端到端回归的范围、
运行方法和首次回归中发现的问题。验证侧的修改没有改动任何RTL文件。

## 快速运行

固定一周期主存响应、无grant阻塞：

```sh
make -C tb/verilator npu-regression
```

使用4个固定seed，在最大9周期响应延迟、40% grant随机阻塞下回归：

```sh
make -C tb/verilator npu-random-regression
```

只运行一个自定义时序配置：

```sh
make -C tb/verilator run-program PROGRAM=npu_full \
  SIM_ARGS="+mem_seed=123 +mem_max_latency=5 +mem_gnt_stall_pct=25 +timeout_cycles=1000000"
```

仿真参数含义：

- `+mem_seed=N`：C++主存模型的xorshift32随机种子；
- `+mem_max_latency=N`：每笔指令或数据响应的随机延迟范围为1到N周期；
- `+mem_gnt_stall_pct=N`：请求周期不授予grant的概率，范围0到99；
- `+timeout_cycles=N`：整个Verilator仿真的最大周期数。

响应保持请求顺序，因为当前OBI响应没有事务ID。主存模型会分别保存指令和
数据接口的待响应队列，并在请求真正发生`req && gnt`后才建立响应。

## GEMM覆盖范围

`test_program/src/npu_full.c`连续运行16个case：

- 最小尺寸`1x1x1`；
- `M/N/K`各方向的瘦矩阵；
- 原有非对齐尺寸附近的矩阵；
- `8x8x8`满阵列；
- 全零、全一、单位阵、正数递增、正负数混合、脉冲数据；
- 多个固定seed的小范围有符号随机数据；
- 最后两个case完全相同，用于检查连续执行、clear和旧结果残留。

每个case都会完成：

1. 软件生成按8个bank padding后的A/B布局；
2. CPU计算完整黄金矩阵和32位checksum；
3. DMA把A/B从主存写入A/B SPM；
4. 通过XIF执行CONFIG、LOAD_WEIGHT、COMPUTE；
5. DMA把完整C SPM结果搬回主存；
6. 比较checksum；
7. 对M行、每行全部8个C bank逐元素比较，包括N之外应为零的列。

## 首次回归结果（2026-08-28）

以下配置均通过16/16 case：

| seed | 最大响应延迟 | grant阻塞概率 | 结果 |
|---:|---:|---:|---|
| 1 | 1 | 0% | PASS |
| 1 | 5 | 25% | PASS |
| 2 | 9 | 40% | PASS |
| 3735928559 (`0xdeadbeef`) | 9 | 40% | PASS |
| 305419896 (`0x12345678`) | 9 | 40% | PASS |

在上述已测条件中，没有观察到需要修改RTL的功能错误。

## 过程中遇到的问题

### 1. 原仿真总超时不适合回归

原C++驱动把总超时固定为10000周期。多case程序在case 2打印标题后超时，
看起来像硬件卡死；提高超时后该case和后续case全部通过。原因是裸机UART
打印、CPU黄金计算以及16次完整DMA/NPU流程的累计周期，而不是RTL死锁。

现在默认超时为200000周期，并支持`+timeout_cycles`覆盖。随机回归目标使用
1500000周期。

### 2. COMPUTE返回值bit31存在协议歧义

`accelerator_ctl`把NPU错误表示为`0x80000000 | rsp_data`，但COMPUTE正常
响应本身是32位checksum。合法的负数矩阵checksum也可能置bit31，例如本次
回归出现`0xffffffe6`、`0xffffffd1`和`0xffffffab`。

因此软件不能用`response[31]`区分“正常负checksum”和“硬件错误”。回归对
合法参数不再单独检查bit31，而是同时检查完整checksum和C SPM逐元素结果。
这是接口定义问题，当前没有修改RTL。后续可考虑独立状态寄存器、独立错误位
或让COMPUTE只返回命令状态而不复用数据返回值。

## 尚未覆盖

这套回归是当前单tile GEMM的功能基线，不代表验证已经完备。尚未覆盖：

- `M/N/K > 8`的tiling和K方向部分和累加；
- DMA非法地址、非法长度、busy期间再次START等负向case；
- reset在DMA或COMPUTE执行中间到来；
- CPU普通数据访存与DMA主存访问长期并发时的仲裁公平性；
- SPM容量边界和非零SPM起始row；
- 累加溢出、饱和或量化语义；
- 多outstanding请求（当前DMA和主存仲裁器仍为单outstanding）。

在修改DMA outstanding、主存接口或阵列控制逻辑后，应至少重新运行固定时序
和随机时序两组回归。
