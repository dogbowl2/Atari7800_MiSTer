#!/usr/bin/env bash
set -euo pipefail
trap 'rm -rf sim/obj_dir' EXIT

verilator --version
echo "=== Building Verilator 2600 Savestate Testbench ==="
verilator --cc --exe --build -j 0 \
  --top-module Atari7800 \
  -DNO_ARM_MAPPER \
  -Wno-fatal \
  --Mdir sim/obj_dir \
  -Irtl -Irtl/6502 -Irtl/Maria -Irtl/Pokey -Irtl/Minnie -Irtl/SN76489 -Irtl/jt51 -Irtl/RIOT \
  rtl/ss_pkg.sv \
  rtl/6502/mos6502_pkg.sv \
  rtl/6502/mos6502_alu.sv \
  rtl/6502/mos6502_decode.sv \
  rtl/6502/mos6502_dp.sv \
  rtl/6502/mos6502_ctl.sv \
  rtl/6502/mos6502.sv \
  rtl/6502/sally.sv \
  rtl/Pokey/pokey_cells.sv \
  rtl/Pokey/pokey_clkgen.sv \
  rtl/Pokey/pokey_bus.sv \
  rtl/Pokey/pokey_poly.sv \
  rtl/Pokey/pokey_clkdiv.sv \
  rtl/Pokey/pokey_chan.sv \
  rtl/Pokey/pokey_audio.sv \
  rtl/Pokey/pokey_mixer.sv \
  rtl/Pokey/pokey_irq.sv \
  rtl/Pokey/pokey_pots.sv \
  rtl/Pokey/pokey_kbd.sv \
  rtl/Pokey/pokey_serial.sv \
  rtl/Pokey/pokey.sv \
  rtl/Pokey/pokey_adapter.sv \
  rtl/Minnie/minnie_poly.sv \
  rtl/Minnie/minnie_wave.sv \
  rtl/Minnie/minnie_regs.sv \
  rtl/Minnie/minnie_datapath.sv \
  rtl/Minnie/minnie_seq.sv \
  rtl/Minnie/minnie_out.sv \
  rtl/Minnie/minnie.sv \
  rtl/SN76489/sn76489.sv \
  rtl/Maria/DMA.sv \
  rtl/Maria/maria.sv \
  rtl/Maria/control.sv \
  rtl/Maria/video_sync.sv \
  rtl/Maria/line_ram.sv \
  rtl/jt51/jt51_acc.v \
  rtl/jt51/jt51_eg.v \
  rtl/jt51/jt51_exp2lin.v \
  rtl/jt51/jt51_exprom.v \
  rtl/jt51/jt51_kon.v \
  rtl/jt51/jt51_lfo.v \
  rtl/jt51/jt51_lin2exp.v \
  rtl/jt51/jt51_mmr.v \
  rtl/jt51/jt51_mod.v \
  rtl/jt51/jt51_noise_lfsr.v \
  rtl/jt51/jt51_noise.v \
  rtl/jt51/jt51_op.v \
  rtl/jt51/jt51_pg.v \
  rtl/jt51/jt51_phinc_rom.v \
  rtl/jt51/jt51_phrom.v \
  rtl/jt51/jt51_pm.v \
  rtl/jt51/jt51_reg.v \
  rtl/jt51/jt51_sh.v \
  rtl/jt51/jt51_timers.v \
  rtl/jt51/jt51_csr_ch.v \
  rtl/jt51/jt51_csr_op.v \
  rtl/jt51/jt51.v \
  rtl/cache_ram.v \
  rtl/bram.v \
  rtl/composite_out.sv \
  rtl/cart_ram_tdp.sv \
  rtl/cdf_fastjump_table.sv \
  rtl/arm7tdmi/arm7tdmi_pkg.sv \
  rtl/arm_mapper_memory.sv \
  rtl/arm_mapper_controller.sv \
  rtl/arm_mapper_subsystem.sv \
  rtl/arm_mapper_tables.sv \
  rtl/arm_mapper_ram_init.sv \
  rtl/arm_mapper_writeback.sv \
  rtl/arm_mapper_audio.sv \
  rtl/mapper_dpcplus.sv \
  rtl/mapper_cdf.sv \
  rtl/mapper_bus.sv \
  rtl/mapper_fa2.sv \
  rtl/ps2_to_pokey.v \
  rtl/souper.v \
  rtl/detect2600.sv \
  rtl/TIA.sv \
  rtl/cart.sv \
  rtl/cart2600.sv \
  rtl/banks2600.sv \
  rtl/video_mux.sv \
  rtl/ddram.sv \
  rtl/bupchip_peripheral.sv \
  rtl/bupchip_memory.sv \
  rtl/bupchip_asset_ddr.sv \
  rtl/bupchip_subsystem.sv \
  rtl/RIOT/M6532.sv \
  rtl/savestates_2600.sv \
  rtl/top.sv \
  sim/tb_savestate_2600.cpp

echo "=== Running Verilator 2600 Savestate Testbench ==="
./sim/obj_dir/VAtari7800
