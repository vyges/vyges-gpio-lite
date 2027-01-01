// Copyright 2026 Vyges Inc.
// SPDX-License-Identifier: Apache-2.0
//
// vyges-gpio-lite: Lightweight GPIO peripheral with TL-UL slave interface.
// Configurable pin count, per-pin direction, per-pin edge interrupts.

`ifndef GPIO_LITE_SV
`define GPIO_LITE_SV

module gpio_lite
  import tlul_pkg::*;
#(
  parameter int unsigned NUM_PINS = 32
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,

  // TL-UL device port
  input  tlul_pkg::tl_h2d_t   tl_i,
  output tlul_pkg::tl_d2h_t   tl_o,

  // GPIO pins
  input  logic [NUM_PINS-1:0]  gpio_i,
  output logic [NUM_PINS-1:0]  gpio_o,
  output logic [NUM_PINS-1:0]  gpio_oe_o,

  // Interrupt output (active high)
  output logic                 intr_gpio_o
);

  // ---------------------------------------------------------------------------
  // Register offsets
  // ---------------------------------------------------------------------------
  localparam logic [11:0] ADDR_DATA_OUT  = 12'h000;
  localparam logic [11:0] ADDR_DATA_IN   = 12'h004;
  localparam logic [11:0] ADDR_DIR       = 12'h008;
  localparam logic [11:0] ADDR_INTR_EN   = 12'h00C;
  localparam logic [11:0] ADDR_INTR_RISE = 12'h010;
  localparam logic [11:0] ADDR_INTR_FALL = 12'h014;
  localparam logic [11:0] ADDR_INTR_ST   = 12'h018;
  localparam logic [11:0] ADDR_OUT_SET   = 12'h01C;
  localparam logic [11:0] ADDR_OUT_CLR   = 12'h020;

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  logic [NUM_PINS-1:0] reg_data_out;
  logic [NUM_PINS-1:0] reg_dir;
  logic [NUM_PINS-1:0] reg_intr_en;
  logic [NUM_PINS-1:0] reg_intr_rise;
  logic [NUM_PINS-1:0] reg_intr_fall;
  logic [NUM_PINS-1:0] reg_intr_st;

  // ---------------------------------------------------------------------------
  // 2-FF input synchronizer
  // ---------------------------------------------------------------------------
  logic [NUM_PINS-1:0] gpio_sync_q1, gpio_sync_q2;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      gpio_sync_q1 <= '0;
      gpio_sync_q2 <= '0;
    end else begin
      gpio_sync_q1 <= gpio_i;
      gpio_sync_q2 <= gpio_sync_q1;
    end
  end

  // ---------------------------------------------------------------------------
  // Edge detection
  // ---------------------------------------------------------------------------
  logic [NUM_PINS-1:0] gpio_prev;
  logic [NUM_PINS-1:0] rise_detect, fall_detect;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      gpio_prev <= '0;
    end else begin
      gpio_prev <= gpio_sync_q2;
    end
  end

  assign rise_detect = gpio_sync_q2 & ~gpio_prev;
  assign fall_detect = ~gpio_sync_q2 & gpio_prev;

  // ---------------------------------------------------------------------------
  // TL-UL bus decode
  // ---------------------------------------------------------------------------
  logic        tl_req;
  logic        tl_a_ready;
  logic        rsp_valid_q;
  logic        tl_we;
  logic [31:0] tl_addr;
  logic [31:0] tl_wdata;
  logic [3:0]  tl_be;

  // A request is accepted unless a response is still waiting on d_ready
  // (TL-UL: the response must stay valid and unchanged until it is taken).
  assign tl_a_ready = !rsp_valid_q || tl_i.d_ready;
  assign tl_req     = tl_i.a_valid && tl_a_ready;
  assign tl_we    = (tl_i.a_opcode == PutFullData) || (tl_i.a_opcode == PutPartialData);
  assign tl_addr  = tl_i.a_address;
  assign tl_wdata = tl_i.a_data;
  assign tl_be    = tl_i.a_mask;

  // Any opcode other than Get, PutFullData and PutPartialData is not
  // supported: it changes nothing and is answered with an AccessAck carrying
  // d_error.
  // TL-UL byte enables: only lanes whose a_mask bit is set are written.
  logic [31:0]         tl_bmask;
  logic [NUM_PINS-1:0] wmask, wbits;
  assign tl_bmask = {{8{tl_be[3]}}, {8{tl_be[2]}}, {8{tl_be[1]}}, {8{tl_be[0]}}};
  assign wmask    = tl_bmask[NUM_PINS-1:0];
  assign wbits    = tl_wdata[NUM_PINS-1:0] & wmask;

  logic tl_illegal;
  assign tl_illegal = !tl_we && (tl_i.a_opcode != Get);

  // Register offset: the whole 4 KB window is decoded, so offsets above the
  // register map do not alias the registers.
  logic [11:0] addr_sel;
  assign addr_sel = tl_addr[11:0];

  // An offset outside the register map (or not word-aligned) is answered
  // with d_error.
  logic reg_mapped;
  assign reg_mapped = (addr_sel <= ADDR_OUT_CLR) && (addr_sel[1:0] == 2'b00);

  // ---------------------------------------------------------------------------
  // Register read
  // ---------------------------------------------------------------------------
  logic [31:0] rdata;

  always_comb begin
    rdata = 32'h0;
    unique case (addr_sel)
      ADDR_DATA_OUT:  rdata = {{(32-NUM_PINS){1'b0}}, reg_data_out};
      ADDR_DATA_IN:   rdata = {{(32-NUM_PINS){1'b0}}, gpio_sync_q2};
      ADDR_DIR:       rdata = {{(32-NUM_PINS){1'b0}}, reg_dir};
      ADDR_INTR_EN:   rdata = {{(32-NUM_PINS){1'b0}}, reg_intr_en};
      ADDR_INTR_RISE: rdata = {{(32-NUM_PINS){1'b0}}, reg_intr_rise};
      ADDR_INTR_FALL: rdata = {{(32-NUM_PINS){1'b0}}, reg_intr_fall};
      ADDR_INTR_ST:   rdata = {{(32-NUM_PINS){1'b0}}, reg_intr_st};
      ADDR_OUT_SET:   rdata = 32'h0; // write-only
      ADDR_OUT_CLR:   rdata = 32'h0; // write-only
      default:        rdata = 32'h0;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Register write
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      reg_data_out <= '0;
      reg_dir      <= '0;
      reg_intr_en  <= '0;
      reg_intr_rise<= '0;
      reg_intr_fall<= '0;
      reg_intr_st  <= '0;
    end else begin
      // Set interrupt status from edge detection (always, regardless of bus)
      reg_intr_st <= reg_intr_st
                   | (rise_detect & reg_intr_rise)
                   | (fall_detect & reg_intr_fall);

      if (tl_req && tl_we) begin
        unique case (addr_sel)
          ADDR_DATA_OUT:  reg_data_out <= (reg_data_out & ~wmask) | wbits;
          // DATA_IN is read-only
          ADDR_DIR:       reg_dir      <= (reg_dir & ~wmask) | wbits;
          ADDR_INTR_EN:   reg_intr_en  <= (reg_intr_en & ~wmask) | wbits;
          ADDR_INTR_RISE: reg_intr_rise<= (reg_intr_rise & ~wmask) | wbits;
          ADDR_INTR_FALL: reg_intr_fall<= (reg_intr_fall & ~wmask) | wbits;
          ADDR_INTR_ST: begin
            // Write-1-to-clear: clear bits where wdata is 1, preserve new edges
            reg_intr_st <= (reg_intr_st & ~wbits)
                         | (rise_detect & reg_intr_rise)
                         | (fall_detect & reg_intr_fall);
          end
          ADDR_OUT_SET:   reg_data_out <= reg_data_out | wbits;
          ADDR_OUT_CLR:   reg_data_out <= reg_data_out & ~wbits;
          default: ;
        endcase
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Interrupt output
  // ---------------------------------------------------------------------------
  assign intr_gpio_o = |(reg_intr_st & reg_intr_en);

  // ---------------------------------------------------------------------------
  // GPIO output / output-enable
  // ---------------------------------------------------------------------------
  assign gpio_o    = reg_data_out;
  assign gpio_oe_o = reg_dir;

  // ---------------------------------------------------------------------------
  // TL-UL response (next cycle; held while the host stalls d_ready)
  // ---------------------------------------------------------------------------
  logic rsp_we_q;
  logic [31:0] rsp_data_q;
  logic [7:0]  rsp_source_q;
  logic [1:0]  rsp_size_q;
  logic        rsp_error_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rsp_valid_q  <= 1'b0;
      rsp_we_q     <= 1'b0;
      rsp_data_q   <= 32'h0;
      rsp_source_q <= 8'h0;
      rsp_size_q   <= 2'h0;
      rsp_error_q  <= 1'b0;
    end else if (tl_a_ready) begin
      rsp_valid_q  <= tl_req;
      rsp_we_q     <= tl_we || tl_illegal;   // AccessAck
      // A write is answered with data 0: bus FIFOs clear the data of an AccessAck
      // and keep its check bits, so any other data would arrive with wrong ones.
      rsp_data_q   <= (tl_we || tl_illegal) ? 32'h0 : rdata;
      rsp_source_q <= tl_i.a_source;
      rsp_size_q   <= tl_i.a_size;
      rsp_error_q  <= !reg_mapped || tl_illegal;
    end
  end

  // The check bits of the answer: a host that looks at them takes an answer without them for a bus error.
  tl_d2h_t rsp;
  always_comb begin
    rsp                  = '0;
    rsp.a_ready          = tl_a_ready;
    rsp.d_valid          = rsp_valid_q;
    rsp.d_opcode         = rsp_we_q ? AccessAck : AccessAckData;
    rsp.d_size           = rsp_size_q;
    rsp.d_source         = rsp_source_q;
    rsp.d_data           = rsp_data_q;
    rsp.d_error          = rsp_error_q;
    tl_o                 = rsp;
    tl_o.d_user.rsp_intg  = get_rsp_intg(rsp);
    tl_o.d_user.data_intg = get_data_intg(rsp_data_q);
  end

endmodule

`endif // GPIO_LITE_SV
