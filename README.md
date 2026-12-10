# 三路异源故障采集、摘要汇总与跨域确认

从空目录交付的可综合 RTL、自检 testbench，以及 Windows 下的仿真/综合命令。

## 目录

```
rtl/fault_cdc_sync.sv         多级同步器
rtl/fault_async_fifo.sv       格雷码指针双时钟 FIFO
rtl/fault_source.sv           单路故障源（各自时钟域）
rtl/fault_mgr.sv              管理端：四份待确认摘要、清除基线、发布
rtl/fault_ack_domain.sv       第三时钟域：接收摘要并回确认
rtl/fault_collector_top.sv    顶层，五组时钟
tb/tb_fault_collector.sv      自检 testbench（100 项检查）
tb/tb_wave.sv                 波形场景生成器（生成 tb_wave.vcd）
synth/synth.ys                Yosys 综合 + 锁存器检查
scripts/*.bat                 Windows 运行脚本
docs/DESIGN.md                方案说明
docs/WAVEFORMS.md             波形逐拍说明
```

## 方案选择

题目要求在两种方案中选一种：

* A：逐条事件跨域
* B：按来源传递代次/水位

**本设计选择 B。** 每条故障不单独跨域；每路源把一段连续的未发布故障冻结成一条摘要
`{generation, seq_lo, seq_hi, count, serial}` 跨域，源端保留代次与水位，管理端保留四份
待确认摘要并回送代次释放。理由、取舍与两种方案的对比见 `docs/DESIGN.md`。

设计上有一个必须说明的边界：源端在同一时刻只允许一份在途摘要（`pub_valid` 高期间不再
合成新摘要），新故障进入下一批。因此三路源同时最多占用 3 个待确认槽，第四槽留有余量；
四槽填满时只可能是"三路在途 + 已发布未确认"或历史未确认摘要，此时再请求的来源会被
挡在源端并保持。这也正是"管理端最多保留四份待确认摘要"能够成立的结构性原因。

## 时钟与复位

| 时钟 | 归属 |
|------|------|
| `src0_clk` `src1_clk` `src2_clk` | 三路源，彼此独立 |
| `mgr_clk` | 管理端、待确认表、面板计数 |
| `ack_clk` | 摘要接收与确认回送 |

三路源各有独立 `rst_n`；`mgr_rst_n` 与 `ack_rst_n` 分别对应各自时钟域。
单路源复位在"静止点"受支持（无进行中的握手、无未释放代次），testbench 覆盖该场景。

## 关键规则与实现

* **来源归属**：一路一条摘要通道，来源编号不参与译码即可确定归属；摘要里同时带
  `srс`、`generation`、`serial`，管理端按三元组精确匹配确认。
* **代次不复用**：源端 `out_v[g]` 在摘要冻结时置位，只有管理端回送的该代次释放到达后
  才清除。四代次全部未释放时源端停止发布、继续本地计数，不覆盖、不丢弃。
* **未握手接收的事件由来源端保持**：`pub_valid` 保持高、摘要数据冻结，直到管理端接受
  （`src_ack`）。期间新故障进入下一批。
* **管理端最多四份待确认摘要**：待确认表 4 项；满载时不再置 `src_ack`，源端保持摘要。
  `stall_mask` / `stall_lo` / `stall_hi` 给出被挡住的来源与序号区间，`held_total` 给出
  被挡住的故障数，`fault_total_all = fault_total + held_total` 表明总数不丢。
* **清除只推进基线**：`clear_pulse` 时 `clear_base <= fault_total`、`panel_total <= 0`；
  待确认表与已发布摘要完全不动。确认只释放自己那一项、翻转自己那一位代次释放，
  **不修改任何总数**。因此"旧确认只能释放对应摘要，不能抹掉基线之后的故障"。
* **清除/新事件/迟到确认同拍**：接受在清除之后排序（基线先取本拍之前的 `fault_total`），
  新故障计入新基线；迟到确认只释放旧摘要。T6 用同拍激励验证。
* **确认释放后连续发布**：每拍从最老的已提交未发布项发布一份；槽位释放后可次拍接纳、
  次拍发布，因此有效摘要可逐拍连续发布（T8 观测到连续 4 拍）。

## 运行

### Windows（cmd.exe）

```bat
scripts\run_sim.bat      :: 自检仿真
scripts\run_wave.bat     :: 生成 tb_wave.vcd（可用 GTKWave 打开）
scripts\run_synth.bat    :: Yosys 综合 + 锁存器检查
scripts\run_all.bat      :: 以上全部，并汇总哪些工具缺失
```

脚本找不到 `iverilog` / `yosys` 时打印 `[SKIP] ... not found` 并返回码 2，不会尝试安装。

### Linux/macOS

```bash
sh scripts/run_sim.sh       # 自检仿真
sh scripts/run_wave.sh      # 生成 build/tb_wave.vcd
sh scripts/run_synth.sh     # Yosys 综合 + 锁存器检查
```

等价的手工命令（与 Windows 脚本使用同一组源文件）：

```bash
mkdir -p build
iverilog -g2012 -o build/tb.vvp -s tb_fault_collector \
    rtl/*.sv tb/tb_fault_collector.sv && vvp build/tb.vvp

iverilog -g2012 -o build/wave.vvp -s tb_wave rtl/*.sv tb/tb_wave.sv
(cd build && vvp wave.vvp)   # 生成 build/tb_wave.vcd

yosys -s synth/synth.ys
```

## 工具与验证状态

本机已有工具：

| 工具 | 版本 | 用途 | 状态 |
|------|------|------|------|
| Icarus Verilog | 11.0 | 仿真 | 已运行，100/100 检查通过 |
| Yosys | 0.23 | 综合 / 锁存器检查 | 已运行，`check` 0 问题，无 `$dlatch`/`$latch`/`$sr` |
| GTKWave | 未安装 | 波形查看 | **未验证**（已生成 `tb_wave.vcd`，但本机无法打开查看） |

未验证项：波形仅以 VCD 形式产出，未在本机用 GTKWave 目视核对；`docs/WAVEFORMS.md`
中的逐拍说明来自仿真日志与信号层次，而非 GUI 截图。Windows 下`.bat` 脚本未在真实
Windows 环境执行（本机为 Linux），命令与源文件路径与已实际跑通的 Linux 流程一致。

## Testbench 覆盖

| 用例 | 内容 |
|------|------|
| T1 | 三路异步源 5/3/2 事件，逐源核对累计计数、确认数、水位 |
| T2 | 运行中改变三路时钟分频比，并发突发 |
| T3 | 4 位序号回绕（每路超过 16 个事件） |
| T4 | 单路源（src1）独立复位，其余两路继续运行 |
| T5 | 待确认表满 4 份，第 5 份被挡在源端；检查来源与序号区间、`held_total`、`fault_total` 不变 |
| T6 | 清除 + 新事件 + 迟到确认**同一拍**；检查基线、面板计数与摘要不被误删 |
| T7 | 注入过期/重复确认，总数与待确认表不受影响 |
| T8 | 解除发布阻塞后，摘要逐拍连续发布（观测到连续 4 拍），随后排空 |
| T9 | 三路独立随机故障流持续约 2000 个事件；逐源核对累计计数、确认数、总数与排空状态 |

计数宽度：`CNT_W=10`（源端计数/摘要计数）、`CNT_W+1=11`（管理端总数），超过即按模回绕；
T9 的长时间随机流会跨越回绕点，检查按同宽度取模比较。

全程不采集现场告警：所有断言基于每路的 `evt_count`（累计）、`confirmed_count`、
`confirmed_hi`（水位）以及摘要的握手结果。
