#!/usr/bin/env python3
"""绘制当前已接入的NPU架构，生成可编辑SVG及PNG预览。"""
from pathlib import Path
from html import escape
import math
import subprocess
from PIL import Image,ImageDraw,ImageFont
ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'docs/diagrams'
W,H=1820,1550
FONT=subprocess.check_output(['fc-match','-f','%{file}','Noto Sans CJK SC'],text=True)
canvas=Image.new('RGB',(W,H),'#f6f8fc');draw=ImageDraw.Draw(canvas)
svg=[f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">',
 '<title>CV32E40X与64位2D DMA集成的8×8 NPU架构</title>',
 '<desc>当前RTL拓扑：XIF前端、计算/DMA/结果描述符队列、A/B/C SPM、OS/WS脉动阵列及ACC。CPU与DMA独立访问同一外部主存，跨队列依赖由软件显式管理。</desc>',
 '<rect width="100%" height="100%" fill="#f6f8fc"/>']
BLUE='#3564bc';GREEN='#16856d';RED='#c34a58';GRAY='#60718b';INK='#172942'

def text(x,y,s,size=22,color=INK,anchor='middle',bold=False):
    svg.append(f'<text x="{x}" y="{y}" fill="{color}" font-family="Noto Sans CJK SC, sans-serif" font-size="{size}" font-weight="{600 if bold else 400}" text-anchor="{anchor}" dominant-baseline="middle">{escape(s)}</text>')
    font=ImageFont.truetype(FONT,size)
    draw.text((x,y),s,font=font,fill=color,anchor={'middle':'mm','start':'lm','end':'rm'}[anchor])

def rect(x,y,w,h,fill='#ffffff',stroke='#d6dfed',radius=16):
    svg.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{radius}" fill="{fill}" stroke="{stroke}" stroke-width="2"/>')
    draw.rounded_rectangle((x,y,x+w,y+h),radius,fill=fill,outline=stroke,width=2)

def path(points,color=GREEN,dash=False,start=False,end=True,width=3):
    p=' '.join(f'{x},{y}' for x,y in points)
    svg.append(f'<polyline points="{p}" fill="none" stroke="{color}" stroke-width="{width}" stroke-linejoin="round"'+(' stroke-dasharray="9 6"' if dash else '')+'/>')
    for a,b in zip(points,points[1:]):
        if dash:
            length=math.dist(a,b)
            for i in range(0,int(length),15):
                t=i/length;u=min(i+9,length)/length
                draw.line((a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t,a[0]+(b[0]-a[0])*u,a[1]+(b[1]-a[1])*u),fill=color,width=width)
        else:draw.line((a,b),fill=color,width=width)
    def arrow(a,b):
        ang=math.atan2(b[1]-a[1],b[0]-a[0]);r=11
        pts=[b,(b[0]-r*math.cos(ang-.45),b[1]-r*math.sin(ang-.45)),(b[0]-r*math.cos(ang+.45),b[1]-r*math.sin(ang+.45))]
        svg.append('<polygon points="'+' '.join(f'{x},{y}' for x,y in pts)+f'" fill="{color}"/>')
        draw.polygon(pts,fill=color)
    if end:arrow(points[-2],points[-1])
    if start:arrow(points[1],points[0])

def box(x,y,w,h,title,lines=(),tint='#ffffff',color=BLUE):
    rect(x,y,w,h,tint,color)
    text(x+w/2,y+32,title,25,color,bold=True)
    for i,line in enumerate(lines):text(x+w/2,y+69+i*29,line,20)

text(60,45,'CV32E40X + 8×8 脉动阵列 NPU',35,anchor='start',bold=True)
text(60,84,'当前整机实现 · XIF统一控制 · 64位2D DMA · INT8 × INT8 → INT32',21,GRAY,anchor='start')
rect(350,120,1410,970,'#ffffff','#c2d0e5',24)
text(375,143,'NPU 子系统',20,GRAY,anchor='start',bold=True)
# 先绘制连线，节点覆盖线段的端点。
path([(320,250),(400,250)],BLUE,start=True)
text(360,226,'XIF',18,BLUE)
path([(640,250),(720,250)],BLUE,start=True)
text(680,224,'cmd / rsp',17,BLUE)
path([(185,350),(185,620)],GRAY,start=True)
text(205,454,'指令 / LSU',20,GRAY,anchor='start')
text(205,484,'32位 OBI',20,GRAY,anchor='start')
path([(310,720),(380,720)],GREEN,start=True)
text(344,684,'AXI4',18,GREEN)
text(344,751,'64位',18,GREEN)
path([(530,810),(530,900)],GREEN,start=True)
text(550,854,'64位请求 / 响应',18,GREEN,anchor='start')
path([(320,300),(370,300),(370,410),(400,410)],GRAY,start=True)
# 控制通路：计算发射同时控制SPM读取和阵列推进。
path([(890,425),(890,490),(1110,490),(1110,620)],BLUE,dash=True)
text(1030,466,'取数 / skew / 模式 / enable',18,BLUE)
path([(890,490),(805,490),(805,600)],BLUE,dash=True)
path([(805,565),(735,565),(735,820),(760,820)],BLUE,dash=True)
path([(1210,425),(1210,520),(530,520),(530,620)],BLUE,dash=True,start=True)
text(550,551,'描述符 valid/ready',18,BLUE,anchor='start')
text(550,581,'DONE / ERROR',18,BLUE,anchor='start')
path([(1530,425),(1530,620)],BLUE,dash=True)
text(1549,492,'结果地址 / 行列掩码',18,BLUE,anchor='start')
# SPM数据路由。
path([(680,965),(720,965),(720,665),(760,665)],GREEN,start=True)
path([(720,820),(760,820)],GREEN,start=True)
path([(530,1020),(530,1060),(1575,1060),(1575,1020)],GREEN,start=True)
text(1090,1040,'偏置搬入 / INT32结果搬出 · 64位',19,GREEN)
path([(1000,665),(1080,665)],GREEN)
text(1040,641,'8×INT8',17,GREEN)
path([(1000,820),(1040,820),(1040,760),(1080,760)],GREEN)
text(1130,858,'INT8权重 / WS预装载',17,GREEN)
path([(1360,710),(1440,710)],GREEN)
text(1400,679,'8×INT32',17,GREEN)
path([(1575,830),(1575,900)],GREEN,start=True)
text(1595,868,'读—加—写',18,GREEN,anchor='start')
# 核心模块。
box(60,170,260,180,'CV32E40X CPU',['RV32IM · XIF扩展','配置 / 提交 / WAIT','im2col、池化、量化'],'#edf3ff')
box(400,190,240,130,'XIF 前端',['accelerator_ctl','Issue / Commit / Result'],'#edf3ff')
box(400,350,240,125,'性能计数器',['LSU → 32位MMIO','任务 / DMA / ACC统计'],'#f0f3f8',GRAY)
rect(720,170,1000,255,'#f4f7fe','#9db5db')
text(745,198,'systolic_scheduler',25,BLUE,anchor='start',bold=True)
text(745,235,'ADDR / SIZE持久配置 · SUBMIT快照 · 独立NPU_WAIT / DMA_WAIT',20,GRAY,anchor='start')
box(760,265,260,140,'计算任务 FIFO ×16',['OS / WS发射与预取','OS跨K / WS跨M'],'#ffffff')
box(1080,265,260,140,'DMA任务 FIFO ×16',['完整任务单在途','握手出队，完成另计'],'#ffffff')
box(1400,265,280,140,'结果描述符 FIFO ×16',['保存任务与ACC地址','关联排出结果'],'#ffffff')
box(60,620,250,190,'外部主存',['指令 / 张量 / 权重','CPU与DMA共享地址空间','仿真：C++ RAM模型'],'#f0f3f8',GRAY)
box(380,620,300,190,'2D DMA',['64位 AXI4 · 8 B/拍','最多8个读burst · 每个≤16拍','数据FIFO：64×64 bit','主存stride / 自动逐行移位'],'#eaf8f3',GREEN)
box(380,900,300,120,'SPM路由 + 适配器',['A/B/C地址译码、读响应归属','64位分发 / bank旋转'],'#eaf8f3',GREEN)
box(760,600,240,120,'A-SPM · 2 KiB',['8 banks × 256 × INT8','软件划分ping / pong'],'#eaf8f3',GREEN)
box(760,760,240,120,'B-SPM · 32 KiB',['8 banks × 4096 × INT8','权重分组驻留'],'#eaf8f3',GREEN)
box(1080,620,280,210,'8×8 脉动阵列',['输入skew → 64个PE','OS / WS · PE双缓冲','INT8乘法 / INT32部分和','输出deskew / 列间对齐','峰值 64 MAC/周期'],'#eaf8f3',GREEN)
box(1440,620,270,210,'ACC 适配器',['结果请求FIFO：64项','每项最多8个INT32结果','偏置 / 跨K累加','原子读—加—写'],'#fff4e7','#b57a20')
box(1440,900,270,120,'C / ACC-SPM · 8 KiB',['8 banks × 256 × INT32','偏置、部分和、最终结果'],'#fff4e7','#b57a20')
# 图例与实现边界。
path([(60,1134),(125,1134)],BLUE,dash=True);text(140,1134,'控制 / 状态',20,BLUE,anchor='start')
path([(345,1134),(410,1134)],GREEN,start=True);text(425,1134,'数据传输',20,GREEN,anchor='start')
text(700,1134,'反压：ACC FIFO满 → scheduler暂停阵列与skew流水线',21,RED,anchor='start')
# 综合来自 dc_500mhz_20261120；整网来自 lenet_dma_native 和 mlperf_edge。
def spec_card(x, width, title, rows, color):
    rect(x,1170,width,286,'#ffffff','#c2d0e5')
    text(x+20,1200,title,24,color,anchor='start',bold=True)
    for index, row in enumerate(rows):
        text(x+20,1240+33*index,row,19,INK,anchor='start')

spec_card(60,530,'逻辑综合 · CPU + NPU 整机',[
    'TSMC 28 nm HPC+ · TT / 0.9 V / 25 °C',
    '单元与宏面积 0.45945 mm² · SRAM 宏 0.23903 mm²',
    '扣除 CPU 核后 0.44592 mm²（含互连及计数器）',
    '整机功耗估算 84.86 mW · CPU 核 4.64 mW',
    '500 MHz 目标 · 最差 setup 余量 +0.024 ps',
    '最差 hold 余量 −158.11 ps · 仍有 48,152 处违例',
],BLUE)
spec_card(610,525,'计算、存储与传输峰值',[
    'INT8 × INT8 → INT32 · 64 个 MAC 并行',
    '500 MHz 折算　32 GMAC/s = 64 GOPS',
    'DMA 单向峰值　8 B/周期 = 4.0 GB/s',
    'A、B 各读 8 B/周期 · 阵列每拍可输出 32 B',
    'SPM 共 42 KiB · 32 颗 1R1W SRAM 宏',
    'DMA 数据 FIFO 512 B · 跨队列依赖由软件管理',
],GREEN)
spec_card(1155,605,'整网 RTL 实测 · 端到端',[
    'LeNet-5　CPU 4,000,515 → NPU 路径 288,380 周期',
    '加速 13.87× · 0.577 ms · 有效算力 0.98 GOPS',
    'ResNet-50 v1.5　224×224 · 完整 53 层卷积 + FC',
    '两图平均 896,617,911 周期 · 1.793 s/图',
    '4.089 GMAC/图 · 有效算力 4.56 GOPS',
    '整网有效算力 / 阵列峰值　LeNet 1.53% · ResNet 7.13%',
],'#895913')
text(60,1485,'周期取自整机 RTL 仿真，含 CPU 准备和后处理。延迟、带宽与 GOPS 按 500 MHz 换算，1 MAC 计 2 次运算。',20,GRAY,anchor='start')
text(60,1519,'综合快照 2026-11-20 · 功耗采用无向量活动率估算 · 500 MHz 尚待布局布线与时序签核。',19,GRAY,anchor='start')
svg.append('</svg>');OUT.mkdir(parents=True,exist_ok=True)
(OUT/'npu_architecture.svg').write_text('\n'.join(svg)+'\n')
canvas.save(OUT/'npu_architecture.png')
print(OUT/'npu_architecture.svg');print(OUT/'npu_architecture.png')
