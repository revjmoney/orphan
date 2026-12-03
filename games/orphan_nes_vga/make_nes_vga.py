"""Make the orphan_nes_vga core's sources from orphan_nes (run again whenever orphan_nes changes).
   py -3 make_nes_vga.py
Copies the NES core files unchanged, and writes: orphan_nes_block.v (VGA scanout, console paced by the monitor,
I2S), orphan_vga_pal.v (the same palette the page and the CYD use), top.v and pins.xdc (J6 + J8 = VGA, J3 = sound DAC,
real pads only on J1, J2, J4, J5, J7, J9). by JMSCNC. GPL-2.0-or-later."""
import os
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, '..', 'orphan_nes')


def rd(name):
    return open(os.path.join(SRC, name), encoding='utf-8', newline='').read().replace('\r\n', '\n')


def wr(name, text):
    open(os.path.join(HERE, name), 'w', encoding='utf-8', newline='\n').write(text)


def sub(s, old, new):
    assert s.count(old) == 1, (s.count(old), old[:80])
    return s.replace(old, new)


for f in os.listdir(SRC):
    if f.endswith(('.v', '.py', '.c', '.html', '.svg')) or f.startswith('COPYING'):
        if f not in ('top.v', 'orphan_nes_block.v'):
            shutil.copyfile(os.path.join(SRC, f), os.path.join(HERE, f))

# ---------------------------------------------------------------- palette
text = rd('cydlink.py')
pal = [int(x, 16) for x in re.findall(r'0x[0-9a-f]{4}', text[text.index('PAL555 = ['):text.index('RGB565 =')])]
assert len(pal) == 64
rows = []
for i, v in enumerate(pal):
    c = [round((v >> s & 31) * 12 / 31) for s in (0, 5, 10)]
    rows.append("        6'd%d: q <= 12'h%x%x%x;" % (i, *c))
wr('orphan_vga_pal.v', '''`timescale 1ns / 1ps
// Made by make_nes_vga.py from cydlink.py's PAL555: the NES palette, 0..12 per channel {red, green, blue}.
module orphan_vga_pal (input wire clk, input wire [5:0] a, output reg [11:0] q = 12'd0);
    always @(posedge clk) case (a)
%s
    endcase
endmodule
''' % '\n'.join(rows))

# ---------------------------------------------------------------- the console block
b = rd('orphan_nes_block.v')
b = sub(b, 'module orphan_nes_block', '''// MADE BY make_nes_vga.py from orphan_nes/orphan_nes_block.v (the VGA build): do not edit this copy.
//  23 VIDEO     write/read: [0] drive the VGA pins, [1] drive the DAC pins (both after reset OFF, and never on a
//               connector in HWNEVER), [2] free run (console not paced by the monitor), [3] test pattern,
//               [4] no dither, [6:5] sound gain x1 x2 x4 x8, [7] monitor first: the buffers swap at every
//               frame even while the ARM holds one (the page / CYD picture may then show a seam now and then)
//  24 VIDEO_ID  "VGA1"
//  25 PACE      read: [15:0] catch-up clocks owed now, [31:16] frames that missed the blanking window (late)
module orphan_nes_block''')
b = sub(b, '    output wire        hp_rready\n);', '''    output wire        hp_rready,
    output wire        vga_oe,           // drive J6 + J8
    output wire        dac_oe,           // drive J3
    output wire [7:0]  vga,              // {rgb, hs, vs}
    output wire [2:0]  i2s               // {bck, lck, din}
);
    reg [7:0] vid = 8'd0;
    assign vga_oe = vid[0] && !hw_never[5] && !hw_never[7];
    assign dac_oe = vid[1] && !hw_never[2];''')
# the console clock: whole numbers only. On the chip the fractional 10.5 / 48.875 ran 1.3 % fast and its line time moved
# by 0.7 us (measured by orphan_vgamon 2026-12-01): no use for a monitor. 100 x 9 / 42 = 21.4286 MHz (0.23 % slow,
# 31.42 kHz lines, 59.96 frames a second).
b = sub(b, '.CLKFBOUT_MULT_F(10.5)', '.CLKFBOUT_MULT_F(9.0)')
b = sub(b, '.CLKOUT0_DIVIDE_F(48.875)', '.CLKOUT0_DIVIDE_F(42.0)')
b = sub(b, '21.48 MHz clock (nclk, an MMCM: 100 x 10.5 /\n// 48.875, 0.03 % off a real NES\'s 21.477 MHz)',
        '21.43 MHz clock (nclk, an MMCM: 100 x 9 /\n// 42, 0.23 % under a real NES\'s 21.477 MHz)')
# pacing: the console waits at its frame end for the vertical blanking, and owes the time it spent on cache misses
b = sub(b, '''        if (miss) waiting <= 1'b1;                        // (nes_ce stays at 1)
''', '''        if (miss) waiting <= 1'b1;                        // (nes_ce stays at 1)
        else if (pace_wait) begin end                      // (nes_ce stays at 0)
        else if (nes_ce == 2'd1 && debt != 16'd0 && !waiting) nes_ce <= 2'd3;   // catching up: 3 clocks, not 4
''')
b = sub(b, "    wire reset_nes = !run;\n    wire run_mem = (nes_ce == 2'd0) && !reset_nes;", '''    wire reset_nes = !run;
    // The VGA frame is exactly one NES frame long; a real NES frame is 2 clocks shorter on average, so the console
    // always gets to its frame end a little early and waits for the blanking. Time lost on cache misses is owed
    // (debt) and paid back by steps of 3 clocks; being late at the frame end is owed too.
    wire        vwin;
    wire [15:0] vsince;
    reg  [15:0] debt = 16'd0, late = 16'd0;
    reg         released = 1'b0;
    reg  [1:0]  vm1 = 2'd0, vm2 = 2'd0;
    reg         vf1 = 1'b0, vm_first = 1'b0;
    always @(posedge nclk) begin vm1 <= {vid[3], vid[2]}; vm2 <= vm1; vf1 <= vid[7]; vm_first <= vf1; end
    wire        free_run = vm2[0];
    wire        at_end = (scanline == 9'd240) && (cycle == 9'd0);
    wire        pace_wait = (nes_ce == 2'd0) && at_end && !vwin && !released && !free_run && !reset_nes && !waiting;
    reg         pw_q = 1'b0;
    always @(posedge nclk) begin
        pw_q <= pace_wait;
        if (!at_end || reset_nes) released <= 1'b0;
        if (reset_nes || free_run) debt <= 16'd0;
        else if (nes_ce == 2'd0 && at_end && vwin && !released && !waiting) begin
            released <= 1'b1;
            debt <= pw_q ? 16'd0 : vsince;         // waited for the window: on time. Else: this late
        end
        else if (waiting) begin if (!(&debt)) debt <= debt + 1'b1; end
        else if (nes_ce == 2'd1 && !miss && debt != 16'd0) debt <= debt - 1'b1;
        if (pace_wait && !pw_q && debt != 16'd0) late <= late + 1'b1;
    end
    wire run_mem = (nes_ce == 2'd0) && !reset_nes && !pace_wait;''')
b = sub(b, "if (cap && !hold) begin front <= wb;", "if (cap && (!hold || vm_first)) begin front <= wb;")
# frame buffer read port shared by the bus (first) and the scanout
b = sub(b, '''    always @(posedge clk) fbq0 <= fb0[fb_rd];
    always @(posedge clk) fbq1 <= fb1[fb_rd];
    always @(posedge clk) rd_sel_q <= rd_sel;
    wire [29:0] fbq = rd_sel_q ? fbq1 : fbq0;
''', '''    // The one read port serves the bus first: every move of fb_rd asks for one read, kept in fbq. All other clocks
    // belong to the scanout, which needs 52 words per picture row (about 1 us of every 63).
    reg  [14:0] fb_ask = 15'h7FFF;
    reg  [13:0] v_ad = 14'd0;
    reg  [5:0]  v_n = 6'd52;
    reg         v_bank = 1'b0, v_sel = 1'b1;
    reg         rq1 = 0, rq2 = 0, rq3 = 0;
    wire        v_req;
    wire [7:0]  v_row;
    wire [13:0] v_base;
    wire        bus_need = (fb_ask != {rd_sel, fb_rd});
    wire [13:0] fb_a = bus_need ? fb_rd : v_ad;
    reg         st_bus = 1'b0, st_vid = 1'b0, lb_we = 1'b0;
    reg  [6:0]  st_la = 7'd0, lb_wa = 7'd0;
    reg  [29:0] fbq = 30'd0, lb_wd = 30'd0;
    always @(posedge clk) fbq0 <= fb0[fb_a];
    always @(posedge clk) fbq1 <= fb1[fb_a];
    wire [29:0] fbqx = rd_sel_q ? fbq1 : fbq0;
    always @(posedge clk) begin
        rq1 <= v_req; rq2 <= rq1; rq3 <= rq2;
        st_bus <= bus_need; st_vid <= !bus_need && (v_n != 6'd52);
        rd_sel_q <= bus_need ? rd_sel : v_sel;
        st_la <= {v_bank, v_n};
        if (bus_need) fb_ask <= {rd_sel, fb_rd};
        else if (v_n != 6'd52) begin v_n <= v_n + 1'b1; v_ad <= v_ad + 1'b1; end
        if (rq3 != rq2) begin v_ad <= v_base; v_n <= 6'd0; v_bank <= v_row[0]; v_sel <= fr1_s2; end
        if (st_bus) fbq <= fbqx;
        lb_we <= st_vid; lb_wa <= st_la; lb_wd <= fbqx;
    end
    (* ram_style = "block" *) reg [29:0] lb [0:127];
    wire [6:0]  lb_a;
    reg  [29:0] lb_q = 30'd0;
    always @(posedge clk) if (lb_we) lb[lb_wa] <= lb_wd;
    always @(posedge nclk) lb_q <= lb[lb_a];
    reg  vm_nd1 = 0, vm_nd = 0;
    always @(posedge nclk) begin vm_nd1 <= vid[4]; vm_nd <= vm_nd1; end
    orphan_vga_out u_vga (.clk(nclk), .blank(reset_nes), .pattern(vm2[1]), .nodither(vm_nd), .req(v_req), .row(v_row),
        .base(v_base), .lb_a(lb_a), .lb_q(lb_q), .win(vwin), .since(vsince), .rgb(vga[7:2]), .hs(vga[1]), .vs(vga[0]));
''')
b = sub(b, "    always @(posedge nclk) if (au_we) au[au_wa] <= au_wd;", '''    reg  [15:0] s_dac = 16'd32768;
    reg         s_tick = 1'b0;
    reg  [1:0]  vg1 = 2'd0, vg2 = 2'd0;
    always @(posedge nclk) begin
        vg1 <= vid[6:5]; vg2 <= vg1;
        s_tick <= (au_n == 9'd447);
        if (au_n == 9'd447) s_dac <= au_acc[24:9];
    end
    orphan_i2s_out u_i2s (.clk(nclk), .tick(s_tick), .sample(s_dac), .gain(vg2), .bck(i2s[2]), .lck(i2s[1]), .din(i2s[0]));
    always @(posedge nclk) if (au_we) au[au_wa] <= au_wd;''')
b = sub(b, "begin ctrl <= 3'd0; hw_enable", "begin ctrl <= 3'd0; vid <= 8'd0; hw_enable")
b = sub(b, "                10'd11: hw_never <= bus_wdata[8:0];", "                10'd11: hw_never <= bus_wdata[8:0];\n                10'd23: vid <= bus_wdata[7:0];")
b = sub(b, "                10'd22: bus_rdata <= total;", '''                10'd22: bus_rdata <= total;
                10'd23: bus_rdata <= {24'd0, vid};
                10'd24: bus_rdata <= 32'h56474131;                 // "VGA1"
                10'd25: bus_rdata <= {late, debt};''')
wr('orphan_nes_block.v', b)

# ---------------------------------------------------------------- top + pins
t = rd('top.v')
t = sub(t, '// by JMSCNC', '''// MADE BY make_nes_vga.py: the VGA build. J6 + J8 carry VGA and J3 the I2S sound DAC (fixed); pads only on the other
// headers. Every VGA and DAC pin floats until register VIDEO turns it on. Slot 2 = the fake monitor (orphan_vgamon).
// by JMSCNC''')
t = sub(t, '    inout  wire [8:0] j_plug,', '    inout  wire [7:0] vga_p,         // {red 1, red 0, green 1, green 0 (J6 5/11/12/15), blue 1, blue 0, HS, VS (J8)}\n'
        '    inout  wire [2:0] i2s_p,         // {BCK J3.11, LCK J3.15, DIN J3.12}\n'
        '    inout  wire       i2s_sck,       // J3.5: held low (the DAC makes its own clock)\n'
        '    inout  wire [8:0] j_plug,')
for n in ('j_plug', 'j_rxd', 'j_txd', 'j_rst'):
    t = re.sub(r'inout  wire \[8:0\] %s\b' % n, 'inout  wire [5:0] %s' % n, t)
t = sub(t, 'rd_info, rd_nes, rd_led, rd_fan;', 'rd_info, rd_nes, rd_led, rd_fan, rd_mon;')
t = sub(t, '.bus_rdata(rd_info | rd_nes | rd_led | rd_fan)', '.bus_rdata(rd_info | rd_nes | rd_led | rd_fan | rd_mon)')
t = sub(t, '.hp_rresp(hp_rresp), .hp_rready(hp_rready));', '''.hp_rresp(hp_rresp), .hp_rready(hp_rready),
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
    IOBUF u_sck (.I(1'b0), .T(!dac_oe), .O(), .IO(i2s_sck));''') if t.count('.hp_rresp(hp_rresp), .hp_rready(hp_rready));') == 1 else sys.exit('top')
i, j = t.index('    genvar g;'), t.index('    orphan_leds')
PADS = (1, 2, 4, 5, 7, 9)
t = t[:i] + '''    // pin k of the pad ports is header %s; J3, J6 and J8 look empty to the reader and are never driven by it
    assign plug_in[2] = 1'b1, plug_in[5] = 1'b1, plug_in[7] = 1'b1;
    assign rxd_in[2] = 1'b1, rxd_in[5] = 1'b1, rxd_in[7] = 1'b1;
%s
''' % ('J1, J2, J4, J5, J7, J9 (k = 0..5)', '\n'.join('''    IOBUF u_p%d (.I(1'b0), .T(1'b1), .O(plug_in[%d]), .IO(j_plug[%d]));
    IOBUF u_d%d (.I(1'b0), .T(1'b1), .O(rxd_in[%d]), .IO(j_rxd[%d]));
    IOBUF u_c%d (.I(p_clock), .T(!pad_oe[%d]), .O(), .IO(j_txd[%d]));
    IOBUF u_l%d (.I(p_latch), .T(!pad_oe[%d]), .O(), .IO(j_rst[%d]));''' % ((k, n - 1, k) * 4) for k, n in enumerate(PADS))) + t[j:]
wr('top.v', t)

pin = {}
out = []
for line in rd('pins.xdc').splitlines():
    m = re.search(r'PACKAGE_PIN (\w+) .*get_ports \{j_(plug|txd|rxd|rst)\[(\d)\]\}', line)
    if not m:
        out.append(line)
        continue
    n = int(m[3]) + 1
    pin[n, m[2]] = m[1]
    if n in PADS:
        out.append(line.replace('[%d]' % (n - 1), '[%d]' % PADS.index(n)))
P = '-dict {PACKAGE_PIN %s IOSTANDARD LVCMOS33 PULLTYPE PULLUP} [get_ports {%s}]'
out.append('# VGA: J6 pins 5/11/12/15 = red 1, red 0, green 1, green 0; J8 pins 5/11/12/15 = blue 1, blue 0, HSYNC, VSYNC')
for bit, (n, f) in zip(range(7, -1, -1), [(j, f) for j in (6, 8) for f in ('plug', 'txd', 'rxd', 'rst')]):
    out.append('set_property ' + P % (pin[n, f], 'vga_p[%d]' % bit))
out.append('# sound DAC (PCM5102A) on J3: pin 5 SCK (held low), 11 BCK, 12 DIN, 15 LCK')
for f, port in (('plug', 'i2s_sck'), ('txd', 'i2s_p[2]'), ('rxd', 'i2s_p[0]'), ('rst', 'i2s_p[1]')):
    out.append('set_property ' + P % (pin[3, f], port))
wr('pins.xdc', '\n'.join(out) + '\n')

# ---------------------------------------------------------------- project.json
p = rd('project.json')
p = sub(p, 'Orphan Games: NES console in the FPGA', 'Orphan Games: NES with VGA out + I2S sound')
p = sub(p, '"summary": "', '"summary": "VGA BUILD, not tested with a monitor or a DAC yet: VGA on J6 + J8, PCM5102A sound on J3 (both off until '
        'switched on), pads on J7 and J9 (or J1, J2, J4, J5). DISCONNECT EVERY HASHBOARD and the radio antenna parts. ')
p = sub(p, '    "14":', '    "2": "Fake VGA monitor + fake DAC (orphan_vgamon)",\n    "14":')
wr('project.json', p)
print('ok')
