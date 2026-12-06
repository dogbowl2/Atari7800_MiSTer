// SPDX-License-Identifier: MIT
// Hardware savestate capture/restore engine for Atari 2600 mode (and extensible to 7800).
// Streams 64-bit words between clk_sys register/BRAM buses and ddram.sv ch3 (clk_arm).

module savestates_2600
	import ss_pkg::*;
(
	input  logic        clk_sys,
	input  logic        reset,
	input  logic        clk_arm,
	input  logic        reset_arm,

	// Control interface (clk_sys)
	input  logic        allow_ss,        // 1 = 2600 mode + supported classic mapper
	input  logic        save_req,        // 1-cycle pulse (manual or rewind)
	input  logic        load_req,        // 1-cycle pulse (manual or rewind)
	input  logic  [1:0] slot,            // 0..3 for manual slots
	input  logic        increase_header, // 1 = increment header_amount (triggers MiSTer SD flush)
	input  logic        is_rewind,       // 1 = rewind slot (uses ext_base_word & skips SD flush header read)
	input  logic [28:0] ext_base_word,   // DDR3 64-bit word base when is_rewind=1

	// Active cart metadata (clk_sys)
	input  logic  [5:0] mapper,
	input  logic        sc,
	input  logic [12:0] cartram_qwords,  // 0..4096 (0 B .. 32 KiB)

	// Pause handshake with top.sv (clk_sys)
	output logic        ss_pause_req,
	input  logic        ss_paused,       // high once CPU/TIA/RIOT/MARIA are cleanly frozen

	// 64-bit register bus (clk_sys)
	output logic        ss_bus_wr,
	output logic  [5:0] ss_bus_index,
	output logic [63:0] ss_bus_din,
	input  logic [63:0] ss_bus_dout,

	// RIOT 128-byte BRAM Port B access (clk_sys)
	output logic        riot_ram_en,
	output logic        riot_ram_wr,
	output logic  [6:0] riot_ram_addr,
	output logic  [7:0] riot_ram_wdata,
	input  logic  [7:0] riot_ram_rdata,

	// Cart RAM Port A mux access while ss_paused=1 (clk_sys)
	output logic        cram_en,
	output logic        cram_wr,
	output logic [16:0] cram_addr,
	output logic  [7:0] cram_wdata,
	input  logic  [7:0] cram_rdata,

	// Status outputs (clk_sys)
	output logic        busy,
	output logic        save_done,
	output logic        load_done,
	output logic        load_err,

	// DDR3 Channel 3 interface (clk_arm domain -> ddram.sv ch3)
	output logic [28:0] ddr_addr,
	output logic [63:0] ddr_din,
	output logic  [7:0] ddr_be,
	output logic  [7:0] ddr_len,
	output logic        ddr_req,
	output logic        ddr_rnw,
	input  logic        ddr_ack,
	input  logic [63:0] ddr_dout,
	input  logic        ddr_rvalid,
	input  logic        ddr_timeout
);

	// =========================================================================
	// 1. clk_sys <-> clk_arm 64-bit DDR3 Toggle-Handshake Bridge
	// =========================================================================
	logic        cmd_toggle_sys = 1'b0;
	logic        cmd_rnw_sys    = 1'b1;
	logic [28:0] cmd_addr_sys   = 29'd0;
	logic [63:0] cmd_wdata_sys  = 64'd0;
	logic        cmd_inflight   = 1'b0;

	logic        rsp_toggle_arm = 1'b0;
	logic [63:0] rsp_rdata_arm  = 64'd0;

	// Synchronizers (clk_sys <-> clk_arm, same PLL 1:5 ratio, 2-FF standard CDC)
	logic cmd_tog_arm1 = 1'b0, cmd_tog_arm2 = 1'b0, cmd_tog_arm_seen = 1'b0;
	logic rsp_tog_sys1 = 1'b0, rsp_tog_sys2 = 1'b0, rsp_tog_sys_seen = 1'b0;

	// clk_arm side FSM
	typedef enum logic [1:0] {
		ARM_IDLE,
		ARM_ISSUE,
		ARM_WAIT_RDATA
	} arm_state_e;
	arm_state_e arm_state = ARM_IDLE;

	always_ff @(posedge clk_arm) begin
		if (reset_arm) begin
			cmd_tog_arm1     <= 1'b0;
			cmd_tog_arm2     <= 1'b0;
			cmd_tog_arm_seen <= 1'b0;
			rsp_toggle_arm   <= 1'b0;
			rsp_rdata_arm    <= 64'd0;
			arm_state        <= ARM_IDLE;
			ddr_req          <= 1'b0;
			ddr_rnw          <= 1'b1;
			ddr_addr         <= 29'd0;
			ddr_din          <= 64'd0;
			ddr_be           <= 8'hFF;
			ddr_len          <= 8'd1;
		end else begin
			cmd_tog_arm1 <= cmd_toggle_sys;
			cmd_tog_arm2 <= cmd_tog_arm1;

			case (arm_state)
				ARM_IDLE: begin
					ddr_req <= 1'b0;
					if (cmd_tog_arm2 != cmd_tog_arm_seen) begin
						cmd_tog_arm_seen <= cmd_tog_arm2;
						ddr_addr <= cmd_addr_sys;
						ddr_din  <= cmd_wdata_sys;
						ddr_rnw  <= cmd_rnw_sys;
						ddr_be   <= 8'hFF;
						ddr_len  <= 8'd1;
						ddr_req  <= 1'b1;
						arm_state <= ARM_ISSUE;
					end
				end

				ARM_ISSUE: begin
					if (ddr_timeout) begin
						// Re-present request cleanly
						ddr_req <= 1'b1;
					end else if (ddr_ack) begin
						ddr_req <= 1'b0;
						if (ddr_rnw) begin
							arm_state <= ARM_WAIT_RDATA;
						end else begin
							rsp_toggle_arm <= ~rsp_toggle_arm;
							arm_state <= ARM_IDLE;
						end
					end
				end

				ARM_WAIT_RDATA: begin
					if (ddr_timeout) begin
						// Re-issue read on timeout
						ddr_req   <= 1'b1;
						arm_state <= ARM_ISSUE;
					end else if (ddr_rvalid) begin
						rsp_rdata_arm  <= ddr_dout;
						rsp_toggle_arm <= ~rsp_toggle_arm;
						arm_state      <= ARM_IDLE;
					end
				end

				default: arm_state <= ARM_IDLE;
			endcase
		end
	end

	// =========================================================================
	// 2. Main Savestate FSM (clk_sys domain)
	// =========================================================================
	typedef enum logic [4:0] {
		ST_IDLE,
		ST_WAIT_PAUSE,
		// Save states
		ST_SAVE_RD_HDR,
		ST_SAVE_WR_META,
		ST_SAVE_REGS_SAMPLE,
		ST_SAVE_REGS_WR,
		ST_SAVE_RIOT_RD,
		ST_SAVE_RIOT_WR,
		ST_SAVE_CRAM_RD,
		ST_SAVE_CRAM_WR,
		ST_SAVE_WR_HDR,
		// Load states
		ST_LOAD_RD_HDR,
		ST_LOAD_RD_META,
		ST_LOAD_REGS_RD,
		ST_LOAD_REGS_WR,
		ST_LOAD_RIOT_RD,
		ST_LOAD_RIOT_WR,
		ST_LOAD_CRAM_RD,
		ST_LOAD_CRAM_WR,
		// Finish
		ST_DONE
	} state_e;

	state_e      state = ST_IDLE;
	logic        op_load;
	logic        op_rewind;
	logic        op_inc_hdr;
	logic [28:0] op_base_word;
	logic [12:0] op_cram_qwords;
	logic [31:0] hdr_amount;

	logic [12:0] word_idx;    // 0..63 (regs), 0..15 (RIOT), 0..4095 (cart RAM)
	logic  [3:0] byte_step;   // 0..8 for 1-cycle BRAM read/write byte packing
	logic [63:0] pack_buf;

	assign busy         = (state != ST_IDLE);
	assign ss_pause_req = (state != ST_IDLE) && (state != ST_DONE);

	// Address calculation helper for manual slot vs rewind
	wire [28:0] manual_base = SS_SLOT_BASE_WORD + ({27'd0, slot} * SS_SLOT_STRIDE_WORD);

	// Total 32-bit DWORDs in snapshot: (2 header/meta + 64 regs + 16 RIOT + cartram_qwords) * 2
	wire [13:0] total_qwords = 14'd82 + {1'b0, op_cram_qwords};
	wire [31:0] total_dwords = {17'd0, total_qwords, 1'b0};

	// DDR transaction helper
	wire ddr_done_pulse = cmd_inflight && (rsp_tog_sys2 != rsp_tog_sys_seen);

	always_ff @(posedge clk_sys) begin
		rsp_tog_sys1 <= rsp_toggle_arm;
		rsp_tog_sys2 <= rsp_tog_sys1;

		// Default single-cycle strobes
		ss_bus_wr   <= 1'b0;
		riot_ram_en <= 1'b0;
		riot_ram_wr <= 1'b0;
		cram_en     <= 1'b0;
		cram_wr     <= 1'b0;
		save_done   <= 1'b0;
		load_done   <= 1'b0;
		load_err    <= 1'b0;

		if (reset) begin
			state            <= ST_IDLE;
			cmd_inflight     <= 1'b0;
			rsp_tog_sys_seen <= rsp_tog_sys2;
			ss_bus_index     <= 6'd0;
			ss_bus_din       <= 64'd0;
			riot_ram_addr    <= 7'd0;
			riot_ram_wdata   <= 8'd0;
			cram_addr        <= 17'd0;
			cram_wdata       <= 8'd0;
		end else begin
			if (ddr_done_pulse) begin
				rsp_tog_sys_seen <= rsp_tog_sys2;
				cmd_inflight     <= 1'b0;
			end

			case (state)
				ST_IDLE: begin
					if (allow_ss && (save_req || load_req)) begin
						op_load        <= load_req && !save_req;
						op_rewind      <= is_rewind;
						op_inc_hdr     <= increase_header;
						op_base_word   <= is_rewind ? ext_base_word : manual_base;
						op_cram_qwords <= cartram_qwords;
						word_idx       <= 13'd0;
						byte_step      <= 4'd0;
						state          <= ST_WAIT_PAUSE;
					end
				end

				ST_WAIT_PAUSE: begin
					if (ss_paused) begin
						if (op_load) begin
							// Start LOAD: read Word 0 header
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word;
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_LOAD_RD_HDR;
						end else if (op_rewind) begin
							// Rewind SAVE: skip reading old header, write metadata directly
							hdr_amount     <= 32'h5245_5731; // "REW1"
							cmd_rnw_sys    <= 1'b0;
							cmd_addr_sys   <= op_base_word + 29'd1;
							cmd_wdata_sys  <= {SS_MAGIC, SS_VERSION, 1'b1, mapper, sc, 2'd0, op_cram_qwords, 1'b0};
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_SAVE_WR_META;
						end else begin
							// Manual SAVE: read existing Word 0 to preserve/increment header_amount
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word;
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_SAVE_RD_HDR;
						end
					end
				end

				// -------------------------------------------------------------
				// SAVE PATH
				// -------------------------------------------------------------
				ST_SAVE_RD_HDR: begin
					if (ddr_done_pulse) begin
						if (op_inc_hdr)
							hdr_amount <= (rsp_rdata_arm[31:0] == 32'hFFFF_FFFF) ? 32'd1 : (rsp_rdata_arm[31:0] + 32'd1);
						else
							hdr_amount <= (rsp_rdata_arm[31:0] == 32'd0) ? 32'd1 : rsp_rdata_arm[31:0];

						cmd_rnw_sys    <= 1'b0;
						cmd_addr_sys   <= op_base_word + 29'd1;
						cmd_wdata_sys  <= {SS_MAGIC, SS_VERSION, 1'b1, mapper, sc, 2'd0, op_cram_qwords, 1'b0};
						cmd_toggle_sys <= ~cmd_toggle_sys;
						cmd_inflight   <= 1'b1;
						state          <= ST_SAVE_WR_META;
					end
				end

				ST_SAVE_WR_META: begin
					if (ddr_done_pulse) begin
						word_idx     <= 13'd0;
						ss_bus_index <= 6'd0;
						state        <= ST_SAVE_REGS_SAMPLE;
					end
				end

				ST_SAVE_REGS_SAMPLE: begin
					// ss_bus_index is stable; capture combinational ss_bus_dout and write to DDR3
					cmd_rnw_sys    <= 1'b0;
					cmd_addr_sys   <= op_base_word + 29'd2 + {16'd0, word_idx};
					cmd_wdata_sys  <= ss_bus_dout;
					cmd_toggle_sys <= ~cmd_toggle_sys;
					cmd_inflight   <= 1'b1;
					state          <= ST_SAVE_REGS_WR;
				end

				ST_SAVE_REGS_WR: begin
					if (ddr_done_pulse) begin
						if (word_idx == 13'd63) begin
							word_idx      <= 13'd0;
							byte_step     <= 4'd0;
							riot_ram_en   <= 1'b1;
							riot_ram_addr <= 7'd0;
							state         <= ST_SAVE_RIOT_RD;
						end else begin
							word_idx     <= word_idx + 13'd1;
							ss_bus_index <= word_idx[5:0] + 6'd1;
							state        <= ST_SAVE_REGS_SAMPLE;
						end
					end
				end

				ST_SAVE_RIOT_RD: begin
					// Synchronous BRAM: address presented on step N, q valid on step N+1
					if (byte_step > 4'd0 && byte_step <= 4'd8) begin
						pack_buf[((byte_step - 4'd1) * 8) +: 8] <= riot_ram_rdata;
					end

					if (byte_step < 4'd7) begin
						riot_ram_en   <= 1'b1;
						riot_ram_addr <= {word_idx[3:0], byte_step[2:0] + 3'd1};
						byte_step     <= byte_step + 4'd1;
					end else if (byte_step == 4'd7) begin
						byte_step <= 4'd8;
					end else begin
						// byte_step == 8: pack_buf[55:0] ready, byte 7 is on riot_ram_rdata right now!
						cmd_rnw_sys    <= 1'b0;
						cmd_addr_sys   <= op_base_word + 29'd66 + {16'd0, word_idx};
						cmd_wdata_sys  <= {riot_ram_rdata, pack_buf[55:0]};
						cmd_toggle_sys <= ~cmd_toggle_sys;
						cmd_inflight   <= 1'b1;
						state          <= ST_SAVE_RIOT_WR;
					end
				end

				ST_SAVE_RIOT_WR: begin
					if (ddr_done_pulse) begin
						if (word_idx == 13'd15) begin
							if (op_cram_qwords == 13'd0) begin
								// No cart RAM: commit Header Word 0 last!
								cmd_rnw_sys    <= 1'b0;
								cmd_addr_sys   <= op_base_word;
								cmd_wdata_sys  <= {total_dwords, hdr_amount};
								cmd_toggle_sys <= ~cmd_toggle_sys;
								cmd_inflight   <= 1'b1;
								state          <= ST_SAVE_WR_HDR;
							end else begin
								word_idx  <= 13'd0;
								byte_step <= 4'd0;
								cram_en   <= 1'b1;
								cram_addr <= 17'd0;
								state     <= ST_SAVE_CRAM_RD;
							end
						end else begin
							word_idx      <= word_idx + 13'd1;
							byte_step     <= 4'd0;
							riot_ram_en   <= 1'b1;
							riot_ram_addr <= {word_idx[3:0] + 4'd1, 3'd0};
							state         <= ST_SAVE_RIOT_RD;
						end
					end
				end

				ST_SAVE_CRAM_RD: begin
					if (byte_step > 4'd0 && byte_step <= 4'd8) begin
						pack_buf[((byte_step - 4'd1) * 8) +: 8] <= cram_rdata;
					end

					if (byte_step < 4'd7) begin
						cram_en   <= 1'b1;
						cram_addr <= {1'b0, word_idx[12:0], byte_step[2:0] + 3'd1};
						byte_step <= byte_step + 4'd1;
					end else if (byte_step == 4'd7) begin
						byte_step <= 4'd8;
					end else begin
						cmd_rnw_sys    <= 1'b0;
						cmd_addr_sys   <= op_base_word + 29'd82 + {16'd0, word_idx};
						cmd_wdata_sys  <= {cram_rdata, pack_buf[55:0]};
						cmd_toggle_sys <= ~cmd_toggle_sys;
						cmd_inflight   <= 1'b1;
						state          <= ST_SAVE_CRAM_WR;
					end
				end

				ST_SAVE_CRAM_WR: begin
					if (ddr_done_pulse) begin
						if (word_idx + 13'd1 == op_cram_qwords) begin
							// Commit Header Word 0 last!
							cmd_rnw_sys    <= 1'b0;
							cmd_addr_sys   <= op_base_word;
							cmd_wdata_sys  <= {total_dwords, hdr_amount};
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_SAVE_WR_HDR;
						end else begin
							word_idx  <= word_idx + 13'd1;
							byte_step <= 4'd0;
							cram_en   <= 1'b1;
							cram_addr <= {1'b0, word_idx[12:0] + 13'd1, 3'd0};
							state     <= ST_SAVE_CRAM_RD;
						end
					end
				end

				ST_SAVE_WR_HDR: begin
					if (ddr_done_pulse) begin
						save_done <= 1'b1;
						state     <= ST_DONE;
					end
				end

				// -------------------------------------------------------------
				// LOAD PATH
				// -------------------------------------------------------------
				ST_LOAD_RD_HDR: begin
					if (ddr_done_pulse) begin
						if (rsp_rdata_arm[31:0] == 32'd0) begin
							// Empty slot — abort without modifying console state
							load_err <= 1'b1;
							state    <= ST_DONE;
						end else begin
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word + 29'd1;
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_LOAD_RD_META;
						end
					end
				end

				ST_LOAD_RD_META: begin
					if (ddr_done_pulse) begin
						// Validate magic, version, 2600 mode bit, and matching mapper
						if (rsp_rdata_arm[63:32] != SS_MAGIC ||
						    rsp_rdata_arm[31:24] != SS_VERSION ||
						    rsp_rdata_arm[23]    != 1'b1 ||
						    rsp_rdata_arm[22:17] != mapper) begin
							load_err <= 1'b1;
							state    <= ST_DONE;
						end else begin
							op_cram_qwords <= rsp_rdata_arm[13:1];
							word_idx       <= 13'd0;
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word + 29'd2;
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_LOAD_REGS_RD;
						end
					end
				end

				ST_LOAD_REGS_RD: begin
					if (ddr_done_pulse) begin
						ss_bus_index <= word_idx[5:0];
						ss_bus_din   <= rsp_rdata_arm;
						ss_bus_wr    <= 1'b1;
						state        <= ST_LOAD_REGS_WR;
					end
				end

				ST_LOAD_REGS_WR: begin
					if (word_idx == 13'd63) begin
						word_idx       <= 13'd0;
						cmd_rnw_sys    <= 1'b1;
						cmd_addr_sys   <= op_base_word + 29'd66;
						cmd_toggle_sys <= ~cmd_toggle_sys;
						cmd_inflight   <= 1'b1;
						state          <= ST_LOAD_RIOT_RD;
					end else begin
						word_idx       <= word_idx + 13'd1;
						cmd_rnw_sys    <= 1'b1;
						cmd_addr_sys   <= op_base_word + 29'd2 + {16'd0, word_idx + 13'd1};
						cmd_toggle_sys <= ~cmd_toggle_sys;
						cmd_inflight   <= 1'b1;
						state          <= ST_LOAD_REGS_RD;
					end
				end

				ST_LOAD_RIOT_RD: begin
					if (ddr_done_pulse) begin
						pack_buf  <= rsp_rdata_arm;
						byte_step <= 4'd0;
						state     <= ST_LOAD_RIOT_WR;
					end
				end

				ST_LOAD_RIOT_WR: begin
					riot_ram_en    <= 1'b1;
					riot_ram_wr    <= 1'b1;
					riot_ram_addr  <= {word_idx[3:0], byte_step[2:0]};
					riot_ram_wdata <= pack_buf[(byte_step[2:0] * 8) +: 8];
					if (byte_step == 4'd7) begin
						if (word_idx == 13'd15) begin
							if (op_cram_qwords == 13'd0) begin
								load_done <= 1'b1;
								state     <= ST_DONE;
							end else begin
								word_idx       <= 13'd0;
								cmd_rnw_sys    <= 1'b1;
								cmd_addr_sys   <= op_base_word + 29'd82;
								cmd_toggle_sys <= ~cmd_toggle_sys;
								cmd_inflight   <= 1'b1;
								state          <= ST_LOAD_CRAM_RD;
							end
						end else begin
							word_idx       <= word_idx + 13'd1;
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word + 29'd66 + {16'd0, word_idx + 13'd1};
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_LOAD_RIOT_RD;
						end
					end else begin
						byte_step <= byte_step + 4'd1;
					end
				end

				ST_LOAD_CRAM_RD: begin
					if (ddr_done_pulse) begin
						pack_buf  <= rsp_rdata_arm;
						byte_step <= 4'd0;
						state     <= ST_LOAD_CRAM_WR;
					end
				end

				ST_LOAD_CRAM_WR: begin
					cram_en    <= 1'b1;
					cram_wr    <= 1'b1;
					cram_addr  <= {1'b0, word_idx[12:0], byte_step[2:0]};
					cram_wdata <= pack_buf[(byte_step[2:0] * 8) +: 8];
					if (byte_step == 4'd7) begin
						if (word_idx + 13'd1 == op_cram_qwords) begin
							load_done <= 1'b1;
							state     <= ST_DONE;
						end else begin
							word_idx       <= word_idx + 13'd1;
							cmd_rnw_sys    <= 1'b1;
							cmd_addr_sys   <= op_base_word + 29'd82 + {16'd0, word_idx + 13'd1};
							cmd_toggle_sys <= ~cmd_toggle_sys;
							cmd_inflight   <= 1'b1;
							state          <= ST_LOAD_CRAM_RD;
						end
					end else begin
						byte_step <= byte_step + 4'd1;
					end
				end

				ST_DONE: begin
					// Release pause cleanly for one cycle before accepting next request
					state <= ST_IDLE;
				end

				default: state <= ST_IDLE;
			endcase
		end
	end

endmodule
