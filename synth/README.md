# 综合结果

`synth.ys` 使用 Yosys 通用综合（无工艺库），流程：

1. `read_verilog -sv` + `hierarchy -check -top fault_collector_top`
2. `proc; opt; check -assert`
3. `select -assert-none t:$dlatch / t:$latch / t:$sr`（锁存器检查）
4. `async2sync; opt; fsm; opt; memory; opt; techmap; opt; abc; opt`
5. 再次 `select -assert-none t:$dlatch / t:$latch`
6. `stat` + `write_verilog` 输出 `fault_collector_netlist.v`

本机 Yosys 0.23 结果：

* `check` 报告 0 问题
* 两次锁存器断言均为空（`select -assert-none` 未触发 ERROR）
* 寄存器原语只有 `$_DFFE_*` / `$_SDFF*` / `$_SDFFE_*`，无 `$_DLATCH_*`

`fault_collector_netlist.v` 是通用门级网表（AND/NAND/OR/NOR/XOR/XNOR/MUX + DFF），
可直接用于门级仿真或作为映射到具体工艺库的输入。它由脚本生成，重新运行
`scripts/run_synth.bat`（或 `sh scripts/run_synth.sh`）会覆盖。
