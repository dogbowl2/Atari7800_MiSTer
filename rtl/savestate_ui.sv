// SPDX-License-Identifier: MIT
// Savestate UI controller for Atari7800_MiSTer.
// Uses Alt+F7..F10 (Save) and F7..F10 (Load) so F1..F6 remain dedicated to
// Atari console switches (Select, Reset/Start, B&W, Diff L, Diff R, Halt).

module savestate_ui #(
	parameter int INFO_TIMEOUT_BITS = 24,
	parameter [7:0] INFO_BASE       = 8'd13
) (
	input  logic        clk,
	input  logic [10:0] ps2_key,
	input  logic        allow_ss,
	input  logic        joySS,
	input  logic        joyRight,
	input  logic        joyLeft,
	input  logic        joyDown,
	input  logic        joyUp,
	input  logic        joyStart,
	input  logic  [1:0] status_slot,
	input  logic  [1:0] OSD_saveload, // {load, save}
	output logic        ss_save,
	output logic        ss_load,
	output logic        ss_info_req,
	output logic  [7:0] ss_info,
	output logic        statusUpdate,
	output logic  [1:0] selected_slot
);

	logic [1:0] ss_base = 2'd0;
	logic       lastRight = 1'b0;
	logic       lastLeft  = 1'b0;
	logic       lastDown  = 1'b0;
	logic       lastUp    = 1'b0;
	logic [INFO_TIMEOUT_BITS-1:0] InfoWaitcnt = '0;
	logic       slotswitched   = 1'b0;
	logic [1:0] lastOSDsetting = 2'd0;
	logic       old_state      = 1'b0;
	logic       alt            = 1'b0;
	logic [1:0] old_st         = 2'd0;

	assign selected_slot = ss_base;
	wire pressed = ps2_key[9];

	always_ff @(posedge clk) begin
		old_state <= ps2_key[10];
		lastRight <= joyRight;
		lastLeft  <= joyLeft;
		lastDown  <= joyDown;
		lastUp    <= joyUp;

		slotswitched <= 1'b0;
		ss_save      <= 1'b0;
		ss_load      <= 1'b0;
		ss_info_req  <= 1'b0;
		statusUpdate <= 1'b0;

		lastOSDsetting <= status_slot;

		if (allow_ss) begin
			// Keyboard: Alt+F7..F10 save, F7..F10 load
			if (old_state != ps2_key[10]) begin
				case (ps2_key[7:0])
					8'h11: alt <= pressed; // Left/Right Alt
					8'h83: begin ss_save <= pressed & alt; ss_load <= pressed & ~alt; ss_base <= 2'd0; statusUpdate <= 1'b1; end // F7
					8'h0A: begin ss_save <= pressed & alt; ss_load <= pressed & ~alt; ss_base <= 2'd1; statusUpdate <= 1'b1; end // F8
					8'h01: begin ss_save <= pressed & alt; ss_load <= pressed & ~alt; ss_base <= 2'd2; statusUpdate <= 1'b1; end // F9
					8'h09: begin ss_save <= pressed & alt; ss_load <= pressed & ~alt; ss_base <= 2'd3; statusUpdate <= 1'b1; end // F10
					default: ;
				endcase
			end

			if (lastOSDsetting != status_slot) begin
				ss_base      <= status_slot;
				statusUpdate <= 1'b1;
			end

			// Gamepad combo: hold Savestates + Left/Right (slot) or Start+Down/Up (save/load)
			if (joySS) begin
				InfoWaitcnt <= InfoWaitcnt + 1'd1;
				if (InfoWaitcnt[INFO_TIMEOUT_BITS-1]) begin
					ss_info     <= INFO_BASE; // Help text
					ss_info_req <= 1'b1;
					InfoWaitcnt <= '0;
				end
				if (joyRight & ~lastRight & (ss_base < 2'd3)) begin
					ss_base      <= ss_base + 2'd1;
					statusUpdate <= 1'b1;
					slotswitched <= 1'b1;
					InfoWaitcnt  <= '0;
				end
				if (joyLeft & ~lastLeft & (ss_base > 2'd0)) begin
					ss_base      <= ss_base - 2'd1;
					statusUpdate <= 1'b1;
					slotswitched <= 1'b1;
					InfoWaitcnt  <= '0;
				end
				if (joyStart & joyDown & ~lastDown) begin
					ss_save     <= 1'b1;
					InfoWaitcnt <= '0;
				end
				if (joyStart & joyUp & ~lastUp) begin
					ss_load     <= 1'b1;
					InfoWaitcnt <= '0;
				end
			end else begin
				InfoWaitcnt <= '0;
			end

			// OSD triggers
			old_st <= OSD_saveload;
			if (old_st[0] ^ OSD_saveload[0]) ss_save <= OSD_saveload[0];
			if (old_st[1] ^ OSD_saveload[1]) ss_load <= OSD_saveload[1];

			// Info banners:
			// INFO_BASE + 0     : Help
			// INFO_BASE + 1..4  : Slot 1..4 selected
			// INFO_BASE + 5..12 : Save/Load Slot 1..4
			if (slotswitched) begin
				ss_info     <= INFO_BASE + 8'd1 + {6'd0, ss_base};
				ss_info_req <= 1'b1;
			end
			if (ss_load | ss_save) begin
				ss_info     <= INFO_BASE + 8'd5 + {5'd0, ss_base, ss_load};
				ss_info_req <= 1'b1;
			end
		end
	end

endmodule
