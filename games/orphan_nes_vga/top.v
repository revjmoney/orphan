`timescale 1ns / 1ps
// Orphan Games: NES. Slot 0 info ("NES2"), slot 1 the console (orphan_nes_block), slot 14 LEDs, slot 15 fans.
// The cart (PRG + CHR ROM, up to 1 MB each) is in the board's DDR, read through the PS's HP2 port (orphan_bus_hp).
// The picture, sound and pads go through the ARM (browser / CYD); no video pins. Real NES pads can also plug into
// any hashboard connector J1..J9 through a small adapter (orphan_nespad.v has the wiring); register HWPADS picks
// which connector is pad 1 and pad 2 (J1 and J2 after reset). Only a picked connector whose own PLUG pin is
// grounded by an adapter is ever driven (orphan_nespad_ports), and never one in the optional HWNEVER mask; every
// other header pin stays an input. DISCONNECT EVERY HASHBOARD before loading this core.
// MADE BY make_nes_vga.py: the VGA build. J6 + J8 carry VGA and J3 the I2S sound DAC (fixed); pads only on the other
// headers. Every VGA and DAC pin floats until register VIDEO turns it on. Slot 2 = the fake monitor (orphan_vgamon).
// by JMSCNC, makers of RotatoCAM. GPL-2.0-or-later (built together with fpganes, GPL-2).
module top (
    output wire [3:0] leds,
    output wire       fan_pwm,
    input  wire [5:0] fan_tach,
    inout  wire [7:0] vga_p,         // {red 1, red 0, green 1, green 0 (J6 5/11/12/15), blue 1, blue 0, HS, VS (J8)}
    inout  wire [2:0] i2s_p,         // {BCK J3.11, LCK J3.15, DIN J3.12}
    inout  wire       i2s_sck,       // J3.5: held low (the DAC makes its own clock)
    inout  wire [5:0] j_plug,        // J1..J9 pin 5  (PLUG: the adapter ties it to GND), input only
    inout  wire [5:0] j_rxd,         // J1..J9 pin 12 (RXD) <- pad DATA, input only
    inout  wire [5:0] j_txd,         // J1..J9 pin 11 (TXD) -> pad CLOCK
    inout  wire [5:0] j_rst          // J1..J9 pin 15 (RST) -> pad LATCH
);
    wire clk, rstn, we, re;
    wire [15:0] addr;
    wire [31:0] wdata, rd_info, rd_nes, rd_led, rd_fan, rd_mon;
    wire [3:0]  wstrb;
    wire [7:0]  lvl;
    wire [15:0] hw_pads;
    wire [1:0]  hw_drive;
    wire        hw_en, p_latch, p_clock;
    wire [8:0]  plug_in, rxd_in, pad_oe;
    wire [3:0]  port1, port2;
    wire [8:0]  never;
    // the cart's DDR read port (HP2), clocked by the console clock (see orphan_nes_block)
    wire        hp_clk, hp_arvalid, hp_arready, hp_rvalid, hp_rlast, hp_rready;
    wire [31:0] hp_araddr;
    wire [3:0]  hp_arlen;
    wire [63:0] hp_rdata;
    wire [1:0]  hp_rresp;
    orphan_bus_hp u_bus (.clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_wstrb(wstrb),
                     .bus_we(we), .bus_re(re), .bus_rdata(rd_info | rd_nes | rd_led | rd_fan | rd_mon),
                     .hp_clk(hp_clk), .hp_araddr(hp_araddr), .hp_arlen(hp_arlen), .hp_arvalid(hp_arvalid),
                     .hp_arready(hp_arready), .hp_rdata(hp_rdata), .hp_rvalid(hp_rvalid), .hp_rlast(hp_rlast),
                     .hp_rresp(hp_rresp), .hp_rready(hp_rready),
                     .hpw_awaddr(32'd0), .hpw_awlen(4'd0), .hpw_awvalid(1'b0), .hpw_awready(), .hpw_wdata(64'd0),
                     .hpw_wlast(1'b0), .hpw_wvalid(1'b0), .hpw_wready(), .hpw_bresp(), .hpw_bvalid(), .hpw_bready(1'b1));
    ardzy_info #(.SLOT(0), .PROJECT("NES2"), .VERSION(2)) u_info (
        .clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we), .bus_re(re),
        .bus_rdata(rd_info), .leds_n());
    orphan_nes_block #(.SLOT(1)) u_nes (
        .clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we), .bus_re(re), .bus_rdata(rd_nes),
        .level(lvl), .hw_pads(hw_pads), .hw_drive(hw_drive), .hw_enable(hw_en), .hw_port1(port1), .hw_port2(port2), .hw_never(never),
        .hp_clk(hp_clk), .hp_araddr(hp_araddr), .hp_arlen(hp_arlen), .hp_arvalid(hp_arvalid), .hp_arready(hp_arready),
        .hp_rdata(hp_rdata), .hp_rvalid(hp_rvalid), .hp_rlast(hp_rlast), .hp_rresp(hp_rresp), .hp_rready(hp_rready),
        .vga_oe(vga_oe), .dac_oe(dac_oe), .vga(vga), .i2s(i2s));
    wire       vga_oe, dac_oe;
    wire [7:0] vga, vga_in;
    wire [2:0] i2s, i2s_in;
    orphan_vgamon #(.SLOT(2)) u_mon (.clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we),
        .bus_re(re), .bus_rdata(rd_mon), .p_vga(vga_in), .i_vga(vga), .p_i2s(i2s_in), .i_i2s(i2s));
    genvar q;
    generate for (q = 0; q < 8; q = q + 1) begin : vga_io
        IOBUF u_v (.I(vga[q]), .T(!vga_oe), .O(vga_in[q]), .IO(vga_p[q]));
    end
    for (q = 0; q < 3; q = q + 1) begin : i2s_io
        IOBUF u_a (.I(i2s[q]), .T(!dac_oe), .O(i2s_in[q]), .IO(i2s_p[q]));
    end endgenerate
    IOBUF u_sck (.I(1'b0), .T(!dac_oe), .O(), .IO(i2s_sck));

    // ---------------------------------------------------------------- real NES pads on the hashboard connectors
    orphan_nespad_ports u_pads (.clk(clk), .enable(hw_en), .port1(port1), .port2(port2), .plug(plug_in), .rxd(rxd_in), .never(never),
        .latch(p_latch), .pclk(p_clock), .oe(pad_oe), .buttons(hw_pads), .drive(hw_drive));
    // IOBUFs like MIMIK's (proven on the board with PULLTYPE PULLUP): PLUG and RXD never drive (T = 1)
    // pin k of the pad ports is header J1, J2, J4, J5, J7, J9 (k = 0..5); J3, J6 and J8 look empty to the reader and are never driven by it
    assign plug_in[2] = 1'b1, plug_in[5] = 1'b1, plug_in[7] = 1'b1;
    assign rxd_in[2] = 1'b1, rxd_in[5] = 1'b1, rxd_in[7] = 1'b1;
    IOBUF u_p0 (.I(1'b0), .T(1'b1), .O(plug_in[0]), .IO(j_plug[0]));
    IOBUF u_d0 (.I(1'b0), .T(1'b1), .O(rxd_in[0]), .IO(j_rxd[0]));
    IOBUF u_c0 (.I(p_clock), .T(!pad_oe[0]), .O(), .IO(j_txd[0]));
    IOBUF u_l0 (.I(p_latch), .T(!pad_oe[0]), .O(), .IO(j_rst[0]));
    IOBUF u_p1 (.I(1'b0), .T(1'b1), .O(plug_in[1]), .IO(j_plug[1]));
    IOBUF u_d1 (.I(1'b0), .T(1'b1), .O(rxd_in[1]), .IO(j_rxd[1]));
    IOBUF u_c1 (.I(p_clock), .T(!pad_oe[1]), .O(), .IO(j_txd[1]));
    IOBUF u_l1 (.I(p_latch), .T(!pad_oe[1]), .O(), .IO(j_rst[1]));
    IOBUF u_p2 (.I(1'b0), .T(1'b1), .O(plug_in[3]), .IO(j_plug[2]));
    IOBUF u_d2 (.I(1'b0), .T(1'b1), .O(rxd_in[3]), .IO(j_rxd[2]));
    IOBUF u_c2 (.I(p_clock), .T(!pad_oe[3]), .O(), .IO(j_txd[2]));
    IOBUF u_l2 (.I(p_latch), .T(!pad_oe[3]), .O(), .IO(j_rst[2]));
    IOBUF u_p3 (.I(1'b0), .T(1'b1), .O(plug_in[4]), .IO(j_plug[3]));
    IOBUF u_d3 (.I(1'b0), .T(1'b1), .O(rxd_in[4]), .IO(j_rxd[3]));
    IOBUF u_c3 (.I(p_clock), .T(!pad_oe[4]), .O(), .IO(j_txd[3]));
    IOBUF u_l3 (.I(p_latch), .T(!pad_oe[4]), .O(), .IO(j_rst[3]));
    IOBUF u_p4 (.I(1'b0), .T(1'b1), .O(plug_in[6]), .IO(j_plug[4]));
    IOBUF u_d4 (.I(1'b0), .T(1'b1), .O(rxd_in[6]), .IO(j_rxd[4]));
    IOBUF u_c4 (.I(p_clock), .T(!pad_oe[6]), .O(), .IO(j_txd[4]));
    IOBUF u_l4 (.I(p_latch), .T(!pad_oe[6]), .O(), .IO(j_rst[4]));
    IOBUF u_p5 (.I(1'b0), .T(1'b1), .O(plug_in[8]), .IO(j_plug[5]));
    IOBUF u_d5 (.I(1'b0), .T(1'b1), .O(rxd_in[8]), .IO(j_rxd[5]));
    IOBUF u_c5 (.I(p_clock), .T(!pad_oe[8]), .O(), .IO(j_txd[5]));
    IOBUF u_l5 (.I(p_latch), .T(!pad_oe[8]), .O(), .IO(j_rst[5]));
    orphan_leds #(.SLOT(14)) u_leds (
        .clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we), .bus_re(re), .bus_rdata(rd_led),
        .auto_lvl({lvl, lvl, lvl, lvl}), .vu(lvl), .lfo(lvl), .leds_n(leds));
    orphan_fan #(.SLOT(15)) u_fan (
        .clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we), .bus_re(re),
        .bus_rdata(rd_fan), .fan_pwm(fan_pwm), .fan_tach(fan_tach));
endmodule
