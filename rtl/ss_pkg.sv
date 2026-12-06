// SPDX-License-Identifier: MIT
// Savestate bus definitions & 2600/7800 snapshot layout constants.

package ss_pkg;

	// Magic & format version stored in DDR3 Word 1 of every snapshot.
	localparam logic [31:0] SS_MAGIC   = 32'h4137_3853; // "A78S"
	localparam logic  [7:0] SS_VERSION = 8'd1;

	// DDR3 64-bit word base addresses (byte_addr >> 3).
	//   ch1 ARM ROM shadow : 29'h0600_0000 (byte 0x3000_0000)
	//   ch2 BupChip assets : 29'h0700_0000 (byte 0x3800_0000)
	//   ch3 Rewind ring    : 29'h0740_0000 (byte 0x3A00_0000, 64 MiB)
	//   ch3 Manual slots   : 29'h07C0_0000 (byte 0x3E00_0000, 4 x 256 KiB)
	localparam logic [28:0] SS_SLOT_BASE_WORD   = 29'h07C0_0000;
	localparam logic [28:0] SS_SLOT_STRIDE_WORD = 29'h0000_8000; // 256 KiB = 32768 qwords
	localparam logic [28:0] SS_REW_BASE_WORD    = 29'h0740_0000; // 0x3A00_0000

	// 64-bit register bus index map (0..63 = 512 bytes)
	//   0..31  : System + 2600 (CPU, RIOT, TIA, Cart2600)
	//   32..63 : Reserved for Phase 2 Atari 7800 (MARIA, POKEY, Cart7800)
	localparam logic [5:0] SS_SYS_TOP    = 6'd0;

	localparam logic [5:0] SS_CPU_0      = 6'd1;
	localparam logic [5:0] SS_CPU_1      = 6'd2;
	localparam logic [5:0] SS_CPU_2      = 6'd3;
	localparam logic [5:0] SS_CPU_3      = 6'd4;
	localparam logic [5:0] SS_CPU_4      = 6'd5;

	localparam logic [5:0] SS_RIOT_0     = 6'd6;
	localparam logic [5:0] SS_RIOT_1     = 6'd7;

	localparam logic [5:0] SS_TIA_WREG_0 = 6'd8;  // wreg[ 0.. 7]
	localparam logic [5:0] SS_TIA_WREG_1 = 6'd9;  // wreg[ 8..15]
	localparam logic [5:0] SS_TIA_WREG_2 = 6'd10; // wreg[16..23]
	localparam logic [5:0] SS_TIA_WREG_3 = 6'd11; // wreg[24..31]
	localparam logic [5:0] SS_TIA_WREG_4 = 6'd12; // wreg[32..39]
	localparam logic [5:0] SS_TIA_WREG_5 = 6'd13; // wreg[40..47]
	localparam logic [5:0] SS_TIA_WREG_6 = 6'd14; // wreg[48..55]
	localparam logic [5:0] SS_TIA_WREG_7 = 6'd15; // wreg[56..63]

	localparam logic [5:0] SS_TIA_INT_0  = 6'd16; // rreg, in_sr, clockgen, horiz_gen
	localparam logic [5:0] SS_TIA_INT_1  = 6'd17; // hmove_gen, playfield, ball, misc
	localparam logic [5:0] SS_TIA_INT_2  = 6'd18; // mis0, mis1, hgap/hblank/blank f_cells, hmclr/cxclr
	localparam logic [5:0] SS_TIA_INT_3  = 6'd19; // pl1, col/lum, row/column
	localparam logic [5:0] SS_TIA_INT_4  = 6'd20; // pl2, video_stabilize[26:0]
	localparam logic [5:0] SS_TIA_INT_5  = 6'd21; // audio0, audio1
	localparam logic [5:0] SS_TIA_INT_6  = 6'd22; // video_stabilize[48:27]

	localparam logic [5:0] SS_CART26_0   = 6'd24; // cart2600 + active classic mapper regs
	localparam logic [5:0] SS_CART26_1   = 6'd25; // reserved for future 2600 mapper expansion

endpackage
