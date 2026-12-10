# 波形说明（tb_wave.sv）

`tb/tb_wave.sv` 用整数比时钟生成 `tb_wave.vcd`，四个窗口对应题目要求的三个说明点：

* **W1** 来源归属
* **W2** 清除边界
* **W3** 未确认范围（满载）
* **W4** 释放后逐拍连续发布（补充，对应"确认释放空间后有效摘要可连续每拍发布"）

时钟周期：`src0=10ns`、`src1=14ns`、`src2=22ns`、`mgr=8ns`、`ack=12ns`。
在 GTKWave 中建议加入的信号：

```
tb_wave.dut.clr                清除脉冲
tb_wave.dut.ft / pt / cb       fault_total / panel_total / clear_base
tb_wave.dut.pcnt / pmask       待确认表占用
tb_wave.dut.stall / slo / shi  满载时受影响的来源与序号区间
tb_wave.dut.htot / ftall       held_total / fault_total_all
tb_wave.dut.pv_o / ack_o       三路源 pub_valid / src_ack
tb_wave.dut.outq               每路源未释放代次数
tb_wave.scf / schi             每路源已确认计数 / 水位
tb_wave.dut.sum_valid          发布流
tb_wave.dut.cnf_valid          ack 域回送确认
```

以下数值取自仿真日志（`vvp build/tb_wave.vvp`），可直接在 VCD 中按时间戳定位。

---

## W1  来源归属（t = 476000 ns）

激励：`src0` 发 3 个故障，`src1` 发 2 个，`src2` 发 1 个，三路时钟互不相关。

日志：`fault_total=6 evt=(3,2,1) cnf=(3,2,1)`

逐拍观察点

| 时刻/条件 | 观察信号 | 含义 |
|-----------|----------|------|
| `pv_o[i]` 上升 | 源 i 的冻结摘要 `gen/lo/hi/cnt` | 每路源只在自己的时钟域内部生成区间 |
| `ack_o[i]` 上升拍 | 管理端接纳该摘要 | `src_ack` 只在接纳拍拉高 |
| `scf` 各字段 | `(3,2,1)` | 确认按来源分别计数，没有任何一路被合并 |
| `schi` 各字段 | `src0=2, src1=1, src2=0` | 每路水位是"最后确认的本地序号" |

**归属如何保留**：摘要通道按源分开，摘要字段里同时带 `src/gen/serial`；管理端确认匹配
用三元组，不靠槽位号，因此发布与确认乱序、跨时钟延迟都不会把确认记到别的来源上。

---

## W2  清除边界（t = 5412000 ns 开始）

前置：`cnf_hold=1`，`src0` 一份摘要已发布但确认被扣在 ack 域；随后 `src1` 产生一个新
故障。在 `src1` 的摘要被接纳的那一拍同时：`clear_pulse=1` 且 `cnf_hold=0`，于是
**清除、新事件接纳、旧摘要的迟到确认落在同一拍**。

日志：`clear_base=7 panel_total=1 fault_total=8 pending=0`

逐拍观察点

| 拍 | 信号 | 值 | 含义 |
|----|------|----|------|
| 同拍前 | `fault_total` | 7 | 清除时的故障总数 |
| 同拍 | `clr=1`，`accept=1`，`cnf_ok=1` | — | 三者同拍 |
| 同拍后 | `cb` | 7 | 基线取本拍之前的 `fault_total` |
| 同拍后 | `panel_total` | 0+1=1 | 新故障计入新基线之后 |
| 之后 | `pending_count` | 0 | 迟到确认只释放它自己那份旧摘要 |
| 之后 | `fault_total` | 8 | 计数不回退 |

**清除边界如何保留**：清除只做 `clear_base<=fault_total; panel_total<=0`，不改待确认表、
不改已发布摘要、不碰源端。确认路径只清槽位与翻转释放位。因此：

* 迟到的旧确认**只释放对应摘要**，`panel_total` 不会因此减少或回加；
* 基线之后的故障（这里那 1 个新故障）保留在 `panel_total`；
* 同拍时接纳排在清除之后，新事件属于新基线。

---

## W3  满载与未确认范围（t = 12108000 ns）

前置：`cnf_hold=1`（确认不返回）。先制造四份摘要填满表，再让 `src1` 产生第 5 个故障。

日志：`pending=4 mask=1111 stall=010 lo=...0101...0101... hi=...0101...0101... held=1 all=13`

| 信号 | 值 | 含义 |
|------|----|------|
| `pcnt` / `pmask` | 4 / `1111` | 管理端恰好保留四份待确认摘要 |
| `stall` | `010` | 只有 `src1` 被挡住（另两路空闲） |
| `stall_lo[1]` = `stall_hi[1]` | `4` | 被挡住摘要的序号区间是单点 `[4,4]` |
| `held_total` | 1 | 被挡在源端的故障数 |
| `fault_total` | 12（不变） | 已接纳部分 |
| `fault_total_all` | 13 | **保留故障总数**，满载不丢 |
| `outq[1]` | 1 | src1 有 1 个代次未释放（不会复用） |

之后 `cnf_hold=0`：确认返回，槽位释放，被挡摘要被接纳并逐拍发布，最终
`pending=0 fault_total=13 conf=(6,5,2)`——第 5 个 `src1` 故障没有丢。

**未确认范围如何保留**：`pmask` 给出未确认摘要集合；在满载时用
`stall_mask/stall_lo/stall_hi` 给出被来源端保持的摘要区间，`held_total` 给出其故障数，
`fault_total_all` 保证总数可见。

---

## W4  释放后逐拍连续发布（t = 24844000 ns）

前置：`pub_hold=1, cnf_hold=1` 填满表，然后同时释放。

观察 `sum_valid`：连续多个 `mgr_clk` 为高（自检 testbench T8 中测量到连续 4 拍），
即每拍发布一份摘要。原因是接纳与发布都用"最低空闲槽 + 最低未发布槽"的选择，槽位释放
的下一拍即可接纳新摘要并在同拍发布，流水不中断。

最终 `pending=0 fault_total=17`，全部摘要都得到确认与释放。

---

## 自检用例与窗口对应

| 自检用例 | 对应窗口 |
|----------|----------|
| T1/T2/T3 归属与逐源计数、时钟比变化、序号回绕 | W1 |
| T6 清除 + 新事件 + 迟到确认同拍 | W2 |
| T5 满载四份、第 5 份保持、来源与区间 | W3 |
| T8 释放后逐拍连续发布 | W4 |
