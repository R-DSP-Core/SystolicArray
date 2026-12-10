#!/usr/bin/env python3
"""把网络探索结果写入已有PPA文档，不新建评估文档。"""
from pathlib import Path
import json
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'build/network_exploration'
data=json.loads((OUT/'summary.json').read_text());r=data['runs']
lines=['<!-- network_exploration:start -->','## 2026-11-13：B-SPM 32KiB与多网络探索','',
'**范围：继续使用原32位MMIO DMA、现有CPU/XIF、8×8 INT8阵列、OS/WS及ACC通路。未接入dma_2d。新增网络是已获确认的缩减结构、确定性合成权重基准，不是标准ImageNet网络的实测结果，也不报告识别精度。本轮没有重新综合，本文历史PPA不能直接代表B扩容后的硬件。**','',
'### 实现及验证边界','',
'- B-SPM由8×256×8bit增至8×4096×8bit，即2KiB→32KiB；A维持2KiB、ACC维持8KiB，总SPM为42KiB。完整LeNet FC1的256×120个INT8权重占30KiB，可一次驻留。B仍保持8个bank和原数据宽度，增加的是深度。',
'- 授权的内部RTL改动仅为scratchpad/spm_adapter独立深度、router的B地址范围、scheduler的B地址位宽；共享包恢复旧DMA所需的MEM_FAIL兼容常量。PE、阵列、ACC、旧DMA及dma_2d的哈希与本轮开始相同，没有添加wrapper或绕过模块接口。',
'- 参数保留2KiB对照：顶层B_SPM_DEPTH=256/4096，分别对应2/32KiB；A/ACC不随它改变。软件容量和硬件参数配套编译，非默认配置使用独立对象目录。',
'- 仿真外部主存由128KiB扩到2MiB以容纳新模型和校验张量，旧地址映射及总线延迟不变；LeNet继续使用原链接布局，新网络使用独立link_network.ld。外部模型区不计为新增片内SPM。',
'- CPU先完整执行网络，随后CPU+NPU路径完整执行。计时包含输入布局转换、补零、DMA配置/等待、XIF配置/提交/等待、卷积/FC、残差、池化、量化及输出处理；排除模型生成、加载、初始化、逐元素校验、打印和HTML。每层均保留输出，校验发生在两条路径全部执行结束之后。',
'- CPU以RV32IM、-O2编译，使用同一份预打包INT8权重，普通卷积内层沿输入通道顺序访问，8输出通道展开，跳过输入padding区域；没有故意使用重复坐标除法的低效CPU基线。NPU采用V6布局：OS行内循环移位、WS按K块/M行组织，输入放得下时驻留A并批量提交，否则使用A双缓冲。',
'- 普通卷积默认使用按有效连续行分段、每8字节拼装的打包快路径，底层仍是RV32的32位load/store，没有使用新DMA。BENCH_FAST_PACK=0保留标量对照。默认按M>8选择WS，其余选择OS，同时实测全OS对照；不把此启发式称为最优调度。',
'- 原整机lint通过；scheduler不同队列深度回归和8/32位SPM回归通过。扩容后的32KiB INT8 SPM全地址测试通过8,192次32位读回。LeNet的14个中间张量、三个新网络的146/26/60个CPU及NPU张量分别通过独立Python整数参考；运行中无AXI错误。',
'- 默认访存条件为OBI响应延迟1周期、grant无阻塞，原AXI主存模型不变；这些结果不是DDR或随机DMA延迟结果。诊断固件与正式固件分开，阶段百分比只在诊断运行内计算。','',
'### 网络尺寸及算子覆盖','',
'结构依据：[Torchvision ResNet](https://github.com/pytorch/vision/blob/main/torchvision/models/resnet.py)、[Torchvision AlexNet](https://github.com/pytorch/vision/blob/main/torchvision/models/alexnet.py)、[MobileNet V1原论文](https://arxiv.org/abs/1704.04861)。下面的缩减和整数数值规则是本项目自定义的实验配置。','',
'| 基准 | 输入与通道设置 | 结构/特殊算子 | 名义MAC | 逻辑INT8权重 / 物理预打包字节 |',
'|---|---|---|---:|---:|',
'| LeNet-5 | 28×28×1，6/16卷积通道，120/84/10 FC | 原完整LeNet基准 | 281,640 | 沿用原模型 |']
settings={
'resnet50_small':('32×32×3；stem=4；四级bottleneck宽4/8/16/32，输出16/32/64/128，10类','保留[3,4,6,3]瓶颈和投影残差；54个Conv/FC含4个投影，72个操作节点'),
'alexnet_small':('64×64×3；卷积8/24/48/32/32；FC128/128/10','保留11×11首层、5个卷积和3个FC；末端池化为1×1而非标准6×6'),
'mobilenet_small':('32×32×3；stem=8；pointwise为8/16/16/32/32/64×6/128/128，10类','保留13组depthwise+pointwise、全局平均池化；28个Conv/FC')}
for name,(shape,structure) in settings.items():
 m=json.loads((OUT/'models'/f'{name}.json').read_text())
 lines.append(f"| {name} | {shape} | {structure} | {m['macs']:,} | {m['logical_weights']:,} / {m['packed_weight_bytes']:,} B |")
lines += ['', '新网络使用INT8激活/权重、INT32累加。卷积和FC输出由CPU定点右移、饱和并按节点执行ReLU；BN按已折叠/单位仿射的结构约定处理，没有加载训练BN参数；残差相加后右移1位并ReLU；分类器输出也量化到INT8，未执行softmax。MobileNet使用本项目整数ReLU规则，不能视为标准ReLU6量化模型。标准网络在分辨率、通道、分类头和数值上均与这些基准不同，禁止将下面的加速比外推为标准ImageNet模型性能。','',
'### 正式周期：相同优化软件下的B容量对照','',
'| 网络 | CPU周期（32KiB配置） | NPU周期：B=2KiB | NPU周期：B=32KiB | 32KiB CPU/NPU加速比 | 扩容周期下降，负数为变慢 |',
'|---|---:|---:|---:|---:|---:|']
for name in ['lenet5',*settings]:
 a,b=r[name+'/b2'],r[name+'/b32'];delta=(a['npu_cycles']-b['npu_cycles'])/a['npu_cycles']*100
 lines.append(f"| {name} | {b['cpu_cycles']:,} | {a['npu_cycles']:,} | {b['npu_cycles']:,} | {b['speedup']:.3f}× | {delta:+.2f}% |")
lines += ['', '**容量不是普遍的加速手段。** LeNet FC1从分组搬入变成全权重驻留，减少提交/等待及小DMA；小网络其他层的总权重流量并未随B扩容自动下降。缩减ResNet的扩容配置反而更慢，必须与软件分组策略一起评价。控制实验将同一份2KiB配置ResNet固件放到32KiB硬件执行，NPU周期仍为1,624,029，与2KiB硬件逐周期一致；说明该例的差异来自容量改变后生成的软件策略/代码，而不是B硬件扩容增加传输延迟。该控制实验固件保存在b32_policy_b2捕获中。32KiB按用户要求保留为默认，但这些结果不支持将它视为所有网络的最佳容量。','',
'### 阵列、DMA与ACC活动','',
'以下均来自正式无阶段诊断运行。整网PE利用率=实际有效乘加事件数/(64×NPU整网周期)；忙时利用率只对至少一个PE乘加的周期平均，含已声明有效的补零计算。模型有效GOPS由名义MAC换算，按200MHz归一化，200MHz不是本轮重新签核的频率。','',
'| 网络 | 整网PE利用率 | 忙时PE利用率 | DMA忙/NPU周期 | ACC FIFO满/NPU周期 | 名义有效GOPS @200MHz |',
'|---|---:|---:|---:|---:|---:|']
for name in ['lenet5',*settings]:
 a=r[name+'/b32'];full=a['hardware']['acc_queue_full_cycles']/a['npu_cycles']*100
 lines.append(f"| {name} | {a['physical_pe_utilization']*100:.2f}% | {a['busy_pe_utilization']*100:.2f}% | {a['dma_busy_cycles']/a['npu_cycles']*100:.2f}% | {full:.3f}% | {a['effective_gops_200mhz']:.4f} |")
lines += ['', 'DMA忙、阵列忙、ACC忙可能重叠，不能将这些百分比相加。FIFO满在当前网络整网中占比很小，仍可能限制局部长M连续结果流；本轮没有据此修改ACC。默认低延迟主存下，单纯提高DMA峰值带宽不能消除占主要时间的CPU布局转换。','',
'### 软件阶段定位：诊断固件','',
'下面每项比例的分母是对应诊断固件的NPU总周期，不能与正式周期表混用。阶段不嵌套；搬运项包括同步搬运调用和等待，部分异步启动开销及循环控制归入其他。NPU等待只表示CPU等候时间，不是阵列完整计算时间。诊断插桩本身会改变代码生成和时序。','',
'| 网络 | 打包/补零 | DMA调用及等待（含权重） | XIF配置/提交 | WAIT等待 | 输出量化/整理 | 其他（含池化/残差/控制） |',
'|---|---:|---:|---:|---:|---:|---:|']
for name in settings:
 a=r[name+'/b32_profile'];parts=[sum(x['parts'][i] for x in a['layers']) for i in range(6)];p=[parts[0],parts[1]+parts[5],parts[2],parts[3],parts[4]];p.append(a['npu_cycles']-sum(p))
 lines.append('| '+name+' | '+' | '.join(f'{v/a["npu_cycles"]*100:.1f}%' for v in p)+' |')
lines += ['', '### 定向软件实验与瓶颈结论','',
'| 实验（B=32KiB） | NPU周期 | 参考CPU周期 / 加速比 | 对照意义 |',
'|---|---:|---:|---|']
for name in settings:
 for variant,label in [('b32_scalar','标量打包'),('b32','连续行按字打包'),('b32_os','连续行打包＋全OS')]:
  a=r[name+'/'+variant]
  lines.append(f"| {name}：{label} | {a['npu_cycles']:,} | {a['cpu_cycles']:,} / {a['speedup']:.3f}× | 同一网络、不同软件映射 |")
a=r['mobilenet_small/b32_fast_pack_dw_cpu']
lines.append(f"| mobilenet_small：按字打包＋depthwise回CPU | {a['npu_cycles']:,} | {a['cpu_cycles']:,} / {a['speedup']:.3f}× | 数值完全一致的异构算子分配 |")
lines += ['',
'1. **第一优先级是输入生产。** 逐元素im2col、HWC到V6转换及补零占主要时间，特别是3通道大卷积核首层。连续行按字拼装已验证能显著改善ResNet/AlexNet，但优化后输入生产仍占诊断时间约一半到三分之二。后续应继续缓存/复用窗口、减少重复展开，或设计明确的硬件窗口地址生成；普通2D DMA本身不会自动完成所有im2col、padding与重排。',
'2. **Depthwise与当前稠密阵列映射不匹配。** 当前按通道分组，一个任务N=1，列利用率受限；K=9还会补齐到16。按8列权重布局、32B ACC行搬出会产生大量无效字节，小DMA/小任务开销很高。将depthwise交给CPU后，MobileNet任务从842降至122，整网明显改善；这是无需修改NPU计算RTL即可采用的策略。未来若专门面向MobileNet，应评估depthwise专用映射或专用通路。',
'3. **短M与小层的控制开销。** 缩减ResNet末级空间为1×1，OS仅一行有效；残差、池化和量化仍在CPU。增加B不会扩大这些矩阵维度，也不会自动减少输入打包。任务队列常只有少数项，供给与依赖管理值得继续优化。',
'4. **Dataflow需要按算子实测选择。** 全OS对AlexNet缩减版优于当前简单M阈值的混合策略，见上表；不能将LeNet上“卷积WS更快”的经验直接套到所有网络。可按核大小、K、空间位置数、通道数和输入驻留成本建立每层策略，仍需计入打包和DMA总成本。',
'5. **B扩容应与循环顺序、C容量和配置复用联动。** B虽为32KiB，C仍只有256行，每批能共存的输出组受groups×M限制。当前通用内核没有跨所有M批次长期保留整层权重。后续优先修改循环组织和缓冲区生命周期，再判断4/8/32KiB哪档值得其面积。',
'6. **保留真实访存验证。** 当前低延迟RAM模型没有AR/AW/数据ready阻塞，DMA仍有事务与SPM访问开销。未来应在固定软件下加入真实AXI延迟/带宽模型，再评价64位和outstanding；本轮未使用dma_2d的模块级结果替代整网结果。','',
'### 标准规模资源分析：只计算，不冒充执行结果','',
'以下按公开结构计算卷积/FC名义MAC和INT8矩阵权重，排除BN、偏置、池化、激活等开销；并非训练参数文件大小或完整峰值运行内存。标准ResNet采用Torchvision的V1.5 stride位置，AlexNet采用Torchvision无分组实现，MobileNet采用V1 1.0/224。','',
'| 标准网络 | 输入 / 类别 | 名义MAC | INT8矩阵权重 | 最大单张INT8激活（非峰值live集合） | 最大K对应8输出通道权重块 | 64 MAC/cycle满载理想下界 @200MHz |',
'|---|---|---:|---:|---:|---:|---:|']
for name,s in data['standard_models'].items():
 lines.append(f"| {s['name']} | 224×224×3 / 1000 | {s['macs']:,} | {s['weights']/1048576:.2f} MiB | {s['peak_activation']/1024:.1f} KiB | {s['max_one_8_channel_weight_tile_bytes']/1024:.0f} KiB | {s['ideal_compute_ms_at_200mhz']:.2f} ms |")
lines += ['',
'这些下界假定所有MAC都能填满阵列且完全隐藏搬运，不包含depthwise低利用率、流水填排空和CPU工作，不能作为预测时延。AlexNet仅INT8矩阵权重完整读取一次，在0.8GB/s理想DMA带宽下也需约76.36ms，已超过其满算力计算下界；真实时间还要考虑激活、重复读和依赖。',
'32KiB B能容纳本项目LeNet FC1，但不能容纳标准AlexNet FC1：其权重为9216×4096，约36MiB，一个8输出通道完整K块也要72KiB。标准ResNet的最大此类块为36KiB，同样需要K分块。A仍为2KiB，OS布局也限制单次驻留K块。运行标准网络还需更大的外部模型区、流式输入工作区和完整分块验证，不能将缩减网络加速比直接用于标准规模。','',
'### 文件、复现与证据','',
'```sh',
'# 重新生成缩减网络静态权重、结构和主机清单',
'python3 tools/generate_network_bench.py',
'# 默认：2KiB与32KiB、LeNet及三个缩减网络；每次仿真自动校验并生成观察HTML',
'python3 tools/run_network_exploration.py',
'# 阶段诊断、dataflow和depthwise异构对照',
'python3 tools/run_network_exploration.py --variants b32_profile b32_os --programs resnet50_small alexnet_small mobilenet_small',
'python3 tools/run_network_exploration.py --variants b32_fast_pack_dw_cpu --programs mobilenet_small',
'# 单网络沿用原make流程，自动生成观察界面',
'make -C tb/verilator run-program PROGRAM=resnet50_small PPA_MONITOR=1',
'# 汇总全部通过的捕获并更新本节',
'python3 tools/analyze_network_exploration.py',
'python3 tools/write_network_report.py',
'```','',
'入口C文件是test_program/src/resnet50_small.c、alexnet_small.c、mobilenet_small.c，公共算子和提交逻辑在network_bench.h；生成器为tools/generate_network_bench.py。首次试验发现OS打包遗漏V6行内循环移位，已在软件修正并重跑全部正式对照；失败和中断捕获保留，但不进入性能汇总。',
'机器可读汇总：[summary.json](../build/network_exploration/summary.json)。每次捕获保留匹配ELF、HEX、源码映射、模型清单、RAM、独立参考校验、分层日志、硬件统计和逐周期PE轨迹；已有捕获的硬件统计已冻结到各目录hardware.json，避免同名后续实验覆盖。RTL前后SHA-256在rtl_before.json/rtl_after.json；lint和模块回归日志位于同一实验目录。原始失败捕获不用于计算交付加速比。','',
'观察文件：[LeNet](../build/network_exploration/b32/lenet5.html)、[ResNet缩减版](../build/network_exploration/b32/resnet50_small.html)、[AlexNet缩减版](../build/network_exploration/b32/alexnet_small.html)、[MobileNet缩减版](../build/network_exploration/b32/mobilenet_small.html)。以下为正式主表实际使用的捕获：','']
for name in ['lenet5',*settings]:
 for variant in ['b2','b32']:
  a=r[name+'/'+variant];lines.append(f"- {name}/{variant}：[{Path(a['capture']).name}](../{a['capture']}/performance.json)，ELF SHA-256 `{a['firmware_sha256']}`。")
lines+=['','<!-- network_exploration:end -->','']
report='\n'.join(lines)
p=ROOT/'docs/npu_ppa_evaluation.md';s=p.read_text();start=s.find('<!-- network_exploration:start -->')
if start>=0:s=s[:start]+report
else:s+='\n'+report
note='> **2026-11-13更新**：B-SPM已扩至32KiB，原32位DMA继续使用；多网络性能见本文末尾“B-SPM 32KiB与多网络探索”。本轮未重综合，下面历史面积/功耗不代表扩容后的设计。\n\n'
if note not in s:
 first=s.find('\n');s=s[:first+1]+'\n'+note+s[first+1:]
p.write_text(s)
print('Updated',p)
