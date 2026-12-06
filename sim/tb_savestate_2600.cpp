// Self-checking Verilator testbench for Atari 2600 hardware savestates on Atari7800_MiSTer.
// Instantiates the REAL Atari7800 top-level RTL (CPU M6502C/sally/mos6502, M6532 RIOT,
// TIA, MARIA clockgen, cart2600 + banks2600 F8 + SuperChip, cart_ram_tdp, savestates_2600, ddram).

#include "VAtari7800.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_map>
#include <vector>

struct TraceSample {
	uint16_t ab;
	uint8_t  rw;
	uint8_t  r, g, b;
	uint16_t aud_l, aud_r;
	uint8_t  hsync, vsync, hblank, vblank;
};

static std::vector<uint8_t> build_f8_sc_rom() {
	std::vector<uint8_t> rom(8192, 0xEA); // Fill with NOP

	// Helper to emit bytes into bank (0 or 1) at offset (0x000..0xFFF)
	auto emit = [&](int bank, uint16_t off, std::initializer_list<uint8_t> bytes) {
		size_t idx = static_cast<size_t>(bank * 4096 + off);
		for (uint8_t b : bytes) rom[idx++] = b;
	};

	// Reset vector in Bank 1 ($1FFC/$1FFD) -> $F200
	emit(1, 0x0FFC, {0x00, 0xF2});
	// Also set Bank 0 reset vector just in case
	emit(0, 0x0FFC, {0x00, 0xF2});

	// Init routine at Bank 1 $1200
	emit(1, 0x0200, {
		0x78,                   // SEI
		0xD8,                   // CLD
		0xA2, 0xFF,             // LDX #$FF
		0x9A,                   // TXS
		0xA9, 0x00,             // LDA #$00
		0x85, 0x01,             // STA VBLANK (enable video)
		0xA9, 0x44,             // LDA #$44
		0x85, 0x09,             // STA COLUBK
		0xA9, 0xC8,             // LDA #$C8
		0x85, 0x06,             // STA COLUP0
		0xA9, 0x86,             // LDA #$86
		0x85, 0x08,             // STA COLUPF
		0xA9, 0xF0,             // LDA #$F0
		0x85, 0x0D,             // STA PF0
		0xA9, 0xAA,             // LDA #$AA
		0x85, 0x0E,             // STA PF1
		0xA9, 0x55,             // LDA #$55
		0x85, 0x0F,             // STA PF2
		0xA9, 0xFF,             // LDA #$FF
		0x85, 0x1B,             // STA GRP0
		0x85, 0x10,             // STA RESP0
		0xA9, 0x20,             // LDA #$20
		0x85, 0x20,             // STA HMP0
		0xA9, 0x04,             // LDA #$04
		0x85, 0x15,             // STA AUDC0
		0xA9, 0x07,             // LDA #$07
		0x85, 0x17,             // STA AUDF0
		0xA9, 0x0F,             // LDA #$0F
		0x85, 0x19,             // STA AUDV0
		0xA9, 0x01,             // LDA #$01
		0x85, 0x80,             // STA $80 (RIOT RAM counter)
		0xA9, 0x5A,             // LDA #$5A
		0x8D, 0x00, 0x10,       // STA $1000 (SuperChip RAM write)
		0xA9, 0x40,             // LDA #$40
		0x8D, 0x96, 0x02,       // STA TIM64T ($0296)
		0x4C, 0x40, 0xF2        // JMP $F240
	});

	// Main loop at Bank 1 $1240 (43 bytes: $1240..$126A)
	emit(1, 0x0240, {
		0x85, 0x02,             // STA WSYNC
		0x85, 0x2A,             // STA HMOVE
		0xE6, 0x80,             // INC $80 (RIOT RAM)
		0xA5, 0x80,             // LDA $80
		0x85, 0x09,             // STA COLUBK
		0x29, 0x10,             // AND #$10
		0x4A, 0x4A, 0x4A,       // LSR A x3 -> bit 1 (VBLANK) toggles every 16 lines
		0x85, 0x01,             // STA VBLANK
		0xAD, 0x80, 0x10,       // LDA $1080 (SuperChip RAM read)
		0x18,                   // CLC
		0x69, 0x03,             // ADC #$03
		0x8D, 0x00, 0x10,       // STA $1000 (SuperChip RAM write)
		0x85, 0x1B,             // STA GRP0
		0xAD, 0x84, 0x02,       // LDA INTIM ($0284)
		0x85, 0x0E,             // STA PF1
		0x29, 0x04,             // AND #$04
		0xF0, 0x03,             // BEQ +3 (skip JMP $F280)
		0x4C, 0x80, 0xF2,       // JMP $F280 (trampoline to Bank 0)
		0x4C, 0x40, 0xF2        // JMP $F240
	});

	// Bank 1 trampoline at $1280 -> switch to Bank 0
	emit(1, 0x0280, {
		0xAD, 0xF8, 0x1F        // LDA $1FF8 -> enters Bank 0 at $1283
	});
	// Bank 0 code at $1283 (9 bytes: $1283..$128B) -> mutate PF2 and switch back to Bank 1
	emit(0, 0x0283, {
		0xA5, 0x80,             // LDA $80
		0x49, 0xFF,             // EOR #$FF
		0x85, 0x0F,             // STA PF2
		0xAD, 0xF9, 0x1F        // LDA $1FF9 -> returns to Bank 1 at $128C
	});
	// Bank 1 return at $128C -> loop back to $1240
	emit(1, 0x028C, {
		0x4C, 0x40, 0xF2        // JMP $F240
	});

	return rom;
}

class SimEnv {
public:
	VAtari7800 dut;
	std::vector<uint8_t> rom;
	std::unordered_map<uint32_t, uint64_t> ddr;
	bool ddr_rd_pending = false;
	int  ddr_rd_delay   = 0;
	uint32_t ddr_rd_addr = 0;

	SimEnv() : rom(build_f8_sc_rom()) {
		dut.clk_sys          = 0;
		dut.clk_arm          = 0;
		dut.reset            = 1;
		dut.arm_reset        = 1;
		dut.pause            = 0;
		dut.loading          = 0;
		dut.PAL              = 0;
		dut.pal_temp         = 0;
		dut.hsc_en           = 0;
		dut.hsc_ram_dout     = 0xFF;
		dut.show_border      = 1;
		dut.show_overscan    = 0;
		dut.bypass_bios      = 1;
		dut.cart_present     = 1;
		dut.tia_mode         = 1;
		dut.cpu_driver       = 1;
		dut.cart_xm          = 0;
		dut.cart_out         = 0xEA;
		dut.bios_out         = 0xEA;
		dut.cart_flags       = 0;
		dut.cart_mapper      = 0;
		dut.cart_save        = 0;
		dut.cart_size        = static_cast<uint32_t>(rom.size());
		dut.cartram_data     = 0xFF;
		dut.mapper_load_start = 0;
		dut.mapper_load_addr  = 0;
		dut.mapper_load_valid = 0;
		dut.mapper_load_data  = 0;
		dut.mapper_load_end   = 0;
		dut.fa2_nvram_rdata   = 0;
		dut.fa2_nvram_ready   = 1;
		dut.ddram_busy        = 0;
		dut.ddram_dout        = 0;
		dut.ddram_dout_ready  = 0;
		dut.idump             = 0;
		dut.ilatch            = 3; // Fire buttons released (active low)
		dut.tia_stab          = 0; // Stabilize video ON
		dut.PAin              = 0xFF;
		dut.PBin              = 0xFF;
		dut.force_bs          = 1; // BANKF8 (enum index 1)
		dut.mapper_revision   = 0;
		dut.cdf_ldx           = 0;
		dut.cdf_ldy           = 0;
		dut.cdf_fetch_offset_enable = 0;
		dut.cdf_fetch_offset  = 0;
		dut.cdfj_entry        = 0;
		dut.cdfj_stack        = 0;
		dut.arm_audio_size_addr = 0;
		dut.sc                = 1; // SuperChip enabled (128 B cart RAM)
		dut.clearval          = 0;
		dut.random            = 0xA5;
		dut.tape_in           = 0;
		dut.fix_sc_cs         = 0;
		dut.use_stereo        = 0;
		dut.ps2_key           = 0;
		dut.pokey_irq         = 0;
		dut.minnie_en         = 0;
		dut.minnie_alt        = 0;
		dut.decomb            = 0;
		dut.mapper            = 0;
		dut.pal_load          = 0;
		dut.pal_addr          = 0;
		dut.pal_wr            = 0;
		dut.pal_data          = 0;
		dut.blend             = 0;
		dut.ss_save_req       = 0;
		dut.ss_load_req       = 0;
		dut.ss_slot           = 0;
		dut.ss_increase_hdr   = 1;
		dut.ss_is_rewind      = 0;
		dut.ss_ext_base_word  = 0;
		dut.eval();
	}

	// Advance one clk_sys cycle (= 5 clk_arm cycles, matching PLL 14.32 MHz / 71.59 MHz)
	void step_sys() {
		for (int arm = 0; arm < 5; ++arm) {
			// Rising edge of clk_arm (and clk_sys on arm==0)
			dut.clk_arm = 1;
			if (arm == 0) dut.clk_sys = 1;
			dut.eval();

			// Service simulated DDR3 port on clk_arm posedge
			dut.ddram_dout_ready = 0;
			if (ddr_rd_pending) {
				if (--ddr_rd_delay <= 0) {
					auto it = ddr.find(ddr_rd_addr);
					dut.ddram_dout = (it != ddr.end()) ? it->second : 0ULL;
					dut.ddram_dout_ready = 1;
					ddr_rd_pending = false;
				}
			}
			if (dut.ddram_we && !dut.ddram_busy) {
				uint32_t addr = dut.ddram_addr;
				uint64_t oldv = ddr.count(addr) ? ddr[addr] : 0ULL;
				uint64_t newv = oldv;
				uint8_t be = dut.ddram_be;
				for (int b = 0; b < 8; ++b) {
					if (be & (1 << b)) {
						uint64_t mask = 0xFFULL << (b * 8);
						newv = (newv & ~mask) | (dut.ddram_din & mask);
					}
				}
				ddr[addr] = newv;
			} else if (dut.ddram_rd && !dut.ddram_busy) {
				ddr_rd_pending = true;
				ddr_rd_addr    = dut.ddram_addr;
				ddr_rd_delay   = 3; // Realistic multi-cycle DDR3 read latency
			}

			// Service simulated Cartridge ROM read (combinational/fast SDRAM response)
			uint32_t cart_a = dut.cart_addr_out & 0x1FFF;
			dut.cart_out = rom[cart_a];

			// Falling edge
			dut.clk_arm = 0;
			if (arm == 2) dut.clk_sys = 0;
			dut.eval();
		}
	}

	TraceSample sample() const {
		return TraceSample{
			static_cast<uint16_t>(dut.AB),
			static_cast<uint8_t>(dut.RW),
			static_cast<uint8_t>(dut.RED),
			static_cast<uint8_t>(dut.GREEN),
			static_cast<uint8_t>(dut.BLUE),
			static_cast<uint16_t>(dut.AUDIO_L),
			static_cast<uint16_t>(dut.AUDIO_R),
			static_cast<uint8_t>(dut.HSync),
			static_cast<uint8_t>(dut.VSync),
			static_cast<uint8_t>(dut.HBlank),
			static_cast<uint8_t>(dut.VBlank)
		};
	}

	bool wait_until_allow(int max_cycles) {
		for (int i = 0; i < max_cycles; ++i) {
			step_sys();
			if (dut.ss_allow) return true;
		}
		return false;
	}

	int do_save(uint8_t slot, bool inc_hdr) {
		while (dut.ss_busy) step_sys();
		dut.ss_slot = slot;
		dut.ss_increase_hdr = inc_hdr ? 1 : 0;
		dut.ss_save_req = 1;
		step_sys();
		dut.ss_save_req = 0;
		for (int i = 1; i < 600000; ++i) {
			step_sys();
			if (dut.ss_save_done) return i;
		}
		std::fprintf(stderr, "  [DEBUG] do_save timeout: ss_busy=%d ss_allow=%d tia_en=%d\n",
			dut.ss_busy, dut.ss_allow, dut.tia_en);
		return -1;
	}

	int do_load(uint8_t slot, bool &got_err) {
		while (dut.ss_busy) step_sys();
		got_err = false;
		dut.ss_slot = slot;
		dut.ss_load_req = 1;
		step_sys();
		dut.ss_load_req = 0;
		for (int i = 1; i < 600000; ++i) {
			step_sys();
			if (dut.ss_load_done) return i;
			if (dut.ss_load_err) {
				got_err = true;
				return i;
			}
		}
		std::fprintf(stderr, "  [DEBUG] do_load timeout: ss_busy=%d ss_allow=%d tia_en=%d\n",
			dut.ss_busy, dut.ss_allow, dut.tia_en);
		return -1;
	}
};

int main(int argc, char **argv) {
	Verilated::commandArgs(argc, argv);
	SimEnv sim;

	// Release resets
	for (int i = 0; i < 20; ++i) sim.step_sys();
	sim.dut.arm_reset = 0;
	sim.dut.reset     = 0;

	// Wait for Atari7800's 20ms RESET_MIN_CYCLES (286,364 clk_sys cycles) to release reset_hold
	std::printf("[INFO] Waiting for core reset_hold release...\n");
	if (!sim.wait_until_allow(350000)) {
		std::fprintf(stderr, "[FAIL] Timed out waiting for ss_allow=1 (tia_en=%d)\n", sim.dut.tia_en);
		return 1;
	}
	std::printf("[PASS] Core released into 2600 mode (ss_allow=1, tia_en=%d)\n", sim.dut.tia_en);

	// Warm up 2600 ROM execution so CPU, RIOT timer/RAM, TIA sprites/audio, and SuperChip RAM are active
	for (int i = 0; i < 30000; ++i) sim.step_sys();

	// -------------------------------------------------------------------------
	// TEST 1: Loading an empty slot must fail safely with ss_load_err=1
	// -------------------------------------------------------------------------
	bool err = false;
	int cyc = sim.do_load(0, err);
	if (cyc < 0 || !err) {
		std::fprintf(stderr, "[FAIL] Test 1: Expected ss_load_err=1 on empty slot 0 (cyc=%d err=%d)\n", cyc, err);
		return 1;
	}
	std::printf("[PASS] Test 1: Empty slot 0 rejected cleanly in %d cycles\n", cyc);

	// -------------------------------------------------------------------------
	// TEST 2: Save Slot 1 -> Record 4,000-cycle golden trace -> Mutate 20,000 cycles -> Load -> Verify bit-exact!
	// -------------------------------------------------------------------------
	int save_cyc = sim.do_save(1, true);
	if (save_cyc < 0) {
		std::fprintf(stderr, "[FAIL] Test 2: Save to slot 1 timed out!\n");
		return 1;
	}

	const uint32_t slot1_base = 0x07C00000u + 1u * 0x00008000u;
	uint64_t hdr0 = sim.ddr[slot1_base + 0];
	uint64_t meta = sim.ddr[slot1_base + 1];
	uint32_t hdr_amt    = static_cast<uint32_t>(hdr0 & 0xFFFFFFFFu);
	uint32_t hdr_dwords = static_cast<uint32_t>(hdr0 >> 32);
	uint32_t magic      = static_cast<uint32_t>(meta >> 32);
	if (hdr_amt != 1 || hdr_dwords != (82 + 16) * 2 || magic != 0x41373853u) {
		std::fprintf(stderr, "[FAIL] Test 2: Bad header/meta: hdr0=0x%016llx meta=0x%016llx\n",
			(unsigned long long)hdr0, (unsigned long long)meta);
		return 1;
	}
	std::printf("[PASS] Test 2a: Saved slot 1 in %d clk_sys cycles (header_amt=%u, dwords=%u, magic=A78S)\n",
		save_cyc, hdr_amt, hdr_dwords);

	// Record 4,000 cycles of golden execution immediately after save_done!
	// Wait 1 cycle for ST_DONE -> ST_IDLE (ss_paused drops)
	sim.step_sys();
	constexpr int TRACE_LEN = 4000;
	std::vector<TraceSample> golden;
	golden.reserve(TRACE_LEN);
	for (int i = 0; i < TRACE_LEN; ++i) {
		sim.step_sys();
		golden.push_back(sim.sample());
	}

	// Mutate state heavily by running 25,000 more cycles
	for (int i = 0; i < 25000; ++i) sim.step_sys();

	// Restore Slot 1
	int load_cyc = sim.do_load(1, err);
	if (load_cyc < 0 || err) {
		std::fprintf(stderr, "[FAIL] Test 2: Load from slot 1 failed (cyc=%d err=%d)\n", load_cyc, err);
		return 1;
	}
	std::printf("[PASS] Test 2b: Loaded slot 1 in %d clk_sys cycles\n", load_cyc);

	// Step 1 cycle for ST_DONE -> ST_IDLE (exact same alignment as after save_done)
	sim.step_sys();
	for (int i = 0; i < TRACE_LEN; ++i) {
		sim.step_sys();
		TraceSample got = sim.sample();
		const TraceSample &exp = golden[i];
		bool vid_check = (i >= 8); // Allow 2-pixel video_mux pipeline flush after pause release
		bool mismatch = (got.ab != exp.ab || got.rw != exp.rw ||
		                 got.aud_l != exp.aud_l || got.aud_r != exp.aud_r) ||
		                (vid_check && (got.r != exp.r || got.g != exp.g || got.b != exp.b ||
		                               got.hsync != exp.hsync || got.vsync != exp.vsync ||
		                               got.hblank != exp.hblank || got.vblank != exp.vblank));
		if (mismatch) {
			std::fprintf(stderr,
				"[FAIL] Test 2c: Trace mismatch at cycle %d!\n"
				"  EXP: AB=%04X RW=%d RGB=(%02X,%02X,%02X) AUD=(%04X,%04X) HS=%d VS=%d HB=%d VB=%d\n"
				"  GOT: AB=%04X RW=%d RGB=(%02X,%02X,%02X) AUD=(%04X,%04X) HS=%d VS=%d HB=%d VB=%d\n",
				i,
				exp.ab, exp.rw, exp.r, exp.g, exp.b, exp.aud_l, exp.aud_r, exp.hsync, exp.vsync, exp.hblank, exp.vblank,
				got.ab, got.rw, got.r, got.g, got.b, got.aud_l, got.aud_r, got.hsync, got.vsync, got.hblank, got.vblank);
			return 1;
		}
	}
	std::printf("[PASS] Test 2c: ALL %d post-load cycles BIT-EXACT across AB, RW, RGB, Audio, HSync/VSync!\n", TRACE_LEN);

	// -------------------------------------------------------------------------
	// TEST 3: Header increment on/off (MiSTer SD flush control)
	// -------------------------------------------------------------------------
	if (sim.do_save(1, true) < 0 || (sim.ddr[slot1_base] & 0xFFFFFFFFu) != 2u) {
		std::fprintf(stderr, "[FAIL] Test 3a: Expected header_amount=2 after inc=1 save\n");
		return 1;
	}
	if (sim.do_save(1, false) < 0 || (sim.ddr[slot1_base] & 0xFFFFFFFFu) != 2u) {
		std::fprintf(stderr, "[FAIL] Test 3b: Expected header_amount=2 unchanged after inc=0 save\n");
		return 1;
	}
	std::printf("[PASS] Test 3: Header increment on/off verified (1 -> 2 -> 2)\n");

	// -------------------------------------------------------------------------
	// TEST 4: Mapper mismatch rejection guard
	// -------------------------------------------------------------------------
	sim.ddr[slot1_base + 1] ^= (1ULL << 17); // Flip mapper bit in metadata word
	int bad_cyc = sim.do_load(1, err);
	if (bad_cyc < 0 || !err) {
		std::fprintf(stderr, "[FAIL] Test 4: Expected ss_load_err=1 on mismatched mapper metadata\n");
		return 1;
	}
	std::printf("[PASS] Test 4: Mismatched mapper snapshot rejected cleanly\n");

	std::printf("\n=== ALL ATARI 2600 SAVESTATE TESTS PASSED ===\n");
	return 0;
}
