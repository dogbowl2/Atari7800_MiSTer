// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jamie Blanks

// Two-channel bridge onto the MiSTer DDR3 window.
//
// The framework port is one shared resource with an untagged response: beats
// come back in order with nothing saying who asked. The bridge owns that rule
// so its consumers do not have to. It records the requesting channel when the
// command is accepted, not when a beat returns, so a channel that is reset
// mid-transaction cannot have its beats delivered to the other one.
//
//   ch_req    ____/‾‾‾‾‾‾‾‾‾‾‾‾\________________   held until ack
//   ch_ack    _______________/‾\________________   command accepted
//   ch_rvalid ____________________/‾\___/‾\_____   one pulse per beat, in order
//
// A channel holds ch_req until it sees ch_ack, then counts ch_len beats on
// ch_rvalid for a read. A write returns no beats and is finished at ch_ack.
// One transaction is outstanding at a time.
//
// Nothing outside this module can recover a transaction that never finishes.
// The response is untagged, so a consumer waiting on its last beat cannot tell
// "slow" from "never", and the rule above - no new command until the current
// one has returned every beat - means one lost beat stops both channels for
// good, not just the one that asked. Measured: drop a single beat under the
// BupChip and the asset cache waits for it forever, the ARM stalls inside a
// read that never completes, and the PCM FIFO drains to silence while the rest
// of the core carries on. So the bridge bounds the wait itself: a transaction
// that goes quiet for TIMEOUT cycles is abandoned, the channel that owns it is
// told, and the port is released. QUARANTINE then holds off the next command
// long enough that a beat which merely arrived late cannot be counted against
// it.
module ddram
#(
	// ~114 us at 71.58 MHz. Far longer than any legitimate DDR3 answer, even
	// with the HPS holding the window, and far shorter than the 85 ms the PCM
	// FIFO carries - so a timeout is inaudible and only a real stall trips it.
	parameter int TIMEOUT    = 8191,
	parameter int QUARANTINE = 63
)
(
	input  logic        clk,
	input  logic        reset,

	// MiSTer DDR3 port
	output logic        DDRAM_CLK,
	input  logic        DDRAM_BUSY,
	output logic [7:0]  DDRAM_BURSTCNT,
	output logic [28:0] DDRAM_ADDR,
	input  logic [63:0] DDRAM_DOUT,
	input  logic        DDRAM_DOUT_READY,
	output logic        DDRAM_RD,
	output logic [63:0] DDRAM_DIN,
	output logic [7:0]  DDRAM_BE,
	output logic        DDRAM_WE,

	// Channel 1
	input  logic [28:0] ch1_addr,
	input  logic [63:0] ch1_din,
	input  logic  [7:0] ch1_be,
	input  logic  [7:0] ch1_len,
	input  logic        ch1_req,
	input  logic        ch1_rnw,
	output logic        ch1_ack,
	output logic [63:0] ch1_dout,
	output logic        ch1_rvalid,

	// Channel 2
	input  logic [28:0] ch2_addr,
	input  logic [63:0] ch2_din,
	input  logic  [7:0] ch2_be,
	input  logic  [7:0] ch2_len,
	input  logic        ch2_req,
	input  logic        ch2_rnw,
	output logic        ch2_ack,
	output logic [63:0] ch2_dout,
	output logic        ch2_rvalid,

	// Channel 3 (Savestates & Rewind)
	input  logic [28:0] ch3_addr,
	input  logic [63:0] ch3_din,
	input  logic  [7:0] ch3_be,
	input  logic  [7:0] ch3_len,
	input  logic        ch3_req,
	input  logic        ch3_rnw,
	output logic        ch3_ack,
	output logic [63:0] ch3_dout,
	output logic        ch3_rvalid,

	// One pulse when this channel's outstanding transaction was abandoned. The
	// consumer must re-issue; nothing was written to it and no more beats are
	// coming.
	output logic        ch1_timeout,
	output logic        ch2_timeout,
	output logic        ch3_timeout
);
	assign DDRAM_CLK = clk;

	// Read data is broadcast unchanged; only the valid is routed. Data without
	// a valid is harmless, and this keeps a 64-bit mux off the return path.
	assign ch1_dout = DDRAM_DOUT;
	assign ch2_dout = DDRAM_DOUT;
	assign ch3_dout = DDRAM_DOUT;

	logic       presented;      // a command is on the wires, not yet taken
	logic       presented_rnw;
	logic [7:0] presented_len;
	logic [1:0] owner;          // channel the outstanding transaction belongs to (0=ch1, 1=ch2, 2=ch3)
	logic [7:0] beats_left;
	logic [$clog2(TIMEOUT+1)-1:0] watchdog;
	logic [$clog2(QUARANTINE+1)-1:0] quarantine;
	logic       expired;

	// The port takes whatever is presented on the first cycle it is not busy.
	wire accept = presented && !DDRAM_BUSY;

	// Beats are not gated on DDRAM_BUSY: the port can raise busy for the next
	// command while it is still returning the previous one's data.
	wire beat = DDRAM_DOUT_READY && beats_left != 8'd0;

	// Priority: ch1 > ch2 > ch3.
	wire [1:0] next_owner = ch1_req ? 2'd0 : (ch2_req ? 2'd1 : 2'd2);

	// Something is outstanding: either presented and not yet taken, or taken
	// and still owing beats. Both are waits the port can fail to end.
	wire outstanding = presented || beats_left != 8'd0;

	assign ch1_ack     = accept  && (owner == 2'd0);
	assign ch2_ack     = accept  && (owner == 2'd1);
	assign ch3_ack     = accept  && (owner == 2'd2);
	assign ch1_rvalid  = beat    && (owner == 2'd0);
	assign ch2_rvalid  = beat    && (owner == 2'd1);
	assign ch3_rvalid  = beat    && (owner == 2'd2);
	assign ch1_timeout = expired && (owner == 2'd0);
	assign ch2_timeout = expired && (owner == 2'd1);
	assign ch3_timeout = expired && (owner == 2'd2);

	always_ff @(posedge clk) begin
		if (reset) begin
			presented <= 1'b0;
			presented_rnw <= 1'b1;
			presented_len <= 8'd1;
			owner <= 2'd0;
			// Beats already in flight still arrive after a reset. Leaving the
			// count at zero drops them, so no channel is given an rvalid for a
			// transaction that no longer exists.
			beats_left <= 8'd0;
			watchdog <= '0;
			quarantine <= '0;
			expired <= 1'b0;
			DDRAM_RD <= 1'b0;
			DDRAM_WE <= 1'b0;
			DDRAM_ADDR <= '0;
			DDRAM_BURSTCNT <= 8'd1;
			DDRAM_DIN <= '0;
			DDRAM_BE <= '0;
		end else begin
			expired <= 1'b0;

			if (quarantine != '0)
				quarantine <= quarantine - 1'b1;

			// Restarted by any forward progress, so only a stall reaches the
			// limit - a slow but advancing burst never does.
			if (!outstanding || accept || beat)
				watchdog <= '0;
			else if (watchdog == TIMEOUT[$bits(watchdog)-1:0]) begin
				watchdog <= '0;
				expired <= 1'b1;
				presented <= 1'b0;
				beats_left <= 8'd0;
				quarantine <= QUARANTINE[$bits(quarantine)-1:0];
				DDRAM_RD <= 1'b0;
				DDRAM_WE <= 1'b0;
			end else
				watchdog <= watchdog + 1'b1;

			if (beat)
				beats_left <= beats_left - 8'd1;

			if (accept) begin
				presented <= 1'b0;
				DDRAM_RD <= 1'b0;
				DDRAM_WE <= 1'b0;
				if (presented_rnw)
					beats_left <= presented_len;
			end else if (!presented && beats_left == 8'd0 && quarantine == '0 &&
				!expired && (ch1_req || ch2_req || ch3_req)) begin
				presented <= 1'b1;
				owner <= next_owner;
				case (next_owner)
					2'd0: begin
						presented_rnw  <= ch1_rnw;
						presented_len  <= ch1_len;
						DDRAM_ADDR     <= ch1_addr;
						DDRAM_DIN      <= ch1_din;
						DDRAM_BURSTCNT <= ch1_len;
						DDRAM_BE       <= ch1_rnw ? 8'hff : ch1_be;
						DDRAM_RD       <= ch1_rnw;
						DDRAM_WE       <= !ch1_rnw;
					end
					2'd1: begin
						presented_rnw  <= ch2_rnw;
						presented_len  <= ch2_len;
						DDRAM_ADDR     <= ch2_addr;
						DDRAM_DIN      <= ch2_din;
						DDRAM_BURSTCNT <= ch2_len;
						DDRAM_BE       <= ch2_rnw ? 8'hff : ch2_be;
						DDRAM_RD       <= ch2_rnw;
						DDRAM_WE       <= !ch2_rnw;
					end
					default: begin
						presented_rnw  <= ch3_rnw;
						presented_len  <= ch3_len;
						DDRAM_ADDR     <= ch3_addr;
						DDRAM_DIN      <= ch3_din;
						DDRAM_BURSTCNT <= ch3_len;
						DDRAM_BE       <= ch3_rnw ? 8'hff : ch3_be;
						DDRAM_RD       <= ch3_rnw;
						DDRAM_WE       <= !ch3_rnw;
					end
				endcase
			end
		end
	end
endmodule
