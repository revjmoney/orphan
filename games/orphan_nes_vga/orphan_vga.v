`timescale 1ns / 1ps
// Orphan Games: VGA picture and I2S sound for the NES core, straight from the FPGA.
// by JMSCNC, makers of RotatoCAM. Copyright (C) 2026 Rev. J. Money. GPL-2.0-or-later (built together with fpganes).
//
// VGA 640 x 480 at 59.96 Hz from the console clock itself (21.43 MHz), no second clock:
//   one line = 682 clocks = 31.42 kHz, one frame = 524 lines = 357368 clocks = the NES's own frame. The NES's 256
//   pixels are 2 clocks wide and 2 lines tall: 512 x 480 of the 546 x 480 visible clocks, black at both sides.
//   Both syncs are active low. The console is held in step with the monitor (win / since), never the other way
//   round: the timing on the cable is always exactly the same.
// Colour: 2 bits per channel at the pins. Each NES pixel is 2 x 2 screen dots, so the palette's 13 levels per
// channel are drawn as a fixed 2 x 2 dither (nothing flickers).
module orphan_vga_out (
    input  wire        clk,            // console clock, 21.43 MHz
    input  wire        blank,          // black picture (no game running)
    input  wire        pattern,        // colour bars + white frame instead of the game
    input  wire        nodither,
    // line fetch: at every change of req, the 52 words that hold row `row` are wanted in line buffer bank row[0]
    output reg         req = 1'b0,
    output reg  [7:0]  row = 8'd0,
    output reg  [13:0] base = 14'd0,   // first frame buffer word of that row
    output reg  [6:0]  lb_a = 7'd0,    // line buffer read address {bank, word}
    input  wire [29:0] lb_q,           // its word, one clock later
    // console pacing
    output wire        win,            // the console may finish its frame now (vertical blanking)
    output wire [15:0] since,          // clocks since win opened
    output reg  [5:0]  rgb = 6'd0,     // {r1,r0,g1,g0,b1,b0}
    output reg         hs = 1'b1,
    output reg         vs = 1'b1
);
    localparam HT = 682, HVIS = 546, HS0 = 559, HS1 = 641;         // visible, then front porch 13, sync 82, back 41
    localparam VT = 524, VVIS = 480, VS0 = 490, VS1 = 492;
    localparam X0 = 17;                                             // black left of the picture
    reg [9:0] h = 10'd0, v = 10'd0;
    wire      eol = (h == HT - 1);
    always @(posedge clk) begin
        h <= eol ? 10'd0 : h + 1'b1;
        if (eol) v <= (v == VT - 1) ? 10'd0 : v + 1'b1;
    end
    // the console's frame end is allowed from line 481 to 515 (the new picture's first row is fetched on line 523)
    assign win = (v >= 10'd481) && (v < 10'd516);
    reg [15:0] since_r = 16'd0;
    always @(posedge clk) since_r <= win ? since_r + 1'b1 : 16'd0;
    assign since = since_r;

    // row r is shown on lines 2r and 2r + 1 and asked for at the start of line 2r - 1. 256 = 5 x 51 + 1: every row
    // starts one pixel further into its first word, every 5th row one word further
    reg [2:0] ph = 3'd0;               // first pixel's place in the first word, of the row asked for last
    reg [2:0] ph_show = 3'd0;          // of the row being shown
    reg       bank_show = 1'b0;
    always @(posedge clk) if (eol) begin
        if (v == VT - 2) begin row <= 8'd0; base <= 14'd0; ph <= 3'd0; req <= ~req; end
        else if (v[0] == 1'b0 && v < 10'd478) begin
            row <= row + 1'b1; req <= ~req;
            if (ph == 3'd4) begin ph <= 3'd0; base <= base + 14'd52; end
            else begin ph <= ph + 1'b1; base <= base + 14'd51; end
        end
        if (v == VT - 1 || v[0]) begin ph_show <= ph; bank_show <= row[0]; end
    end

    // pixel pipeline: lb_a moves, lb_q one clock later, pix the clock after, colour the one after that
    reg [2:0]  slot = 3'd0;
    reg [29:0] w = 30'd0;
    reg [7:0]  px = 8'd0;
    reg [5:0]  pix = 6'd0;
    reg        a1 = 1'b0, a2 = 1'b0, vis1 = 1'b0, vis2 = 1'b0, x1 = 1'b0, x2 = 1'b0, y1 = 1'b0, y2 = 1'b0;
    reg [5:0]  b1 = 6'd0, b2 = 6'd0;
    wire       act = (v < VVIS) && (h >= X0) && (h < X0 + 512);
    wire [9:0] hx = h - X0;
    always @(posedge clk) begin
        if (h == 10'd2) begin lb_a <= {bank_show, 6'd0}; slot <= ph_show; end
        else if (h == 10'd6) begin w <= lb_q; lb_a <= lb_a + 1'b1; end
        else if (act && hx[0]) begin
            if (slot == 3'd4) begin slot <= 3'd0; w <= lb_q; lb_a <= lb_a + 1'b1; end
            else slot <= slot + 1'b1;
        end
        pix <= w[6 * slot +: 6];
        a1 <= act; a2 <= a1; vis1 <= (v < VVIS) && (h < HVIS); vis2 <= vis1;
        x1 <= hx[0]; x2 <= x1; y1 <= v[0]; y2 <= y1;
        // test pattern: white frame around 640 x 480, 8 bars (hx[8:6])
        b1 <= (h < 2 || h >= HVIS - 2 || v < 2 || v >= VVIS - 2) ? 6'h3F :
              (act ? {{2{~hx[8]}}, {2{~hx[7]}}, {2{~hx[6]}}} : 6'h00);
        b2 <= b1;
    end
    wire [11:0] pal_q;
    orphan_vga_pal u_pal (.clk(clk), .a(pix), .q(pal_q));
    function [1:0] dith(input [3:0] c, input [1:0] t); reg [3:0] s; begin s = c + {2'b00, t}; dith = s[3:2]; end endfunction
    wire [1:0] t = nodither ? 2'd2 : (y2 ? (x2 ? 2'd1 : 2'd3) : (x2 ? 2'd2 : 2'd0));
    reg hs1 = 1'b1, hs2 = 1'b1, vs1 = 1'b1, vs2 = 1'b1;
    always @(posedge clk) begin
        hs1 <= !(h >= HS0 && h < HS1); vs1 <= !(v >= VS0 && v < VS1);
        hs2 <= hs1; vs2 <= vs1; hs <= hs2; vs <= vs2;
        rgb <= !vis2 ? 6'd0 : pattern ? b2 : (a2 && !blank) ?
               {dith(pal_q[11:8], t), dith(pal_q[7:4], t), dith(pal_q[3:0], t)} : 6'd0;
    end
endmodule

// I2S to a PCM5102A (its SCK pin to GND: it makes its own clock from BCK). One sample every 448 console clocks
// (47.83 kHz), BCK = 64 per sample, 7 clocks each. Same sound left and right. DATA and LCK change while BCK falls.
module orphan_i2s_out (
    input  wire        clk,
    input  wire        tick,            // a new sample (every 448 clocks)
    input  wire [15:0] sample,          // the NES's mix, unsigned
    input  wire [1:0]  gain,            // x1, x2, x4, x8
    output reg         bck = 1'b0,
    output reg         lck = 1'b0,
    output reg         din = 1'b0
);
    // take the DC out (a one pole low pass at about 7 Hz, subtracted)
    reg  signed [31:0] dc = 32'sd0;
    wire signed [31:0] x = {2'b00, sample, 14'd0};
    wire signed [31:0] hp = (x - dc) >>> 14;
    wire signed [31:0] g = hp <<< gain;
    reg  signed [15:0] y = 16'sd0, out = 16'sd0;
    reg  [2:0] d7 = 3'd0;
    reg  [5:0] b = 6'd0;
    always @(posedge clk) begin
        if (tick) begin
            dc <= dc + ((x - dc) >>> 10);
            y <= (g > 32'sd32767) ? 16'sd32767 : (g < -32'sd32768) ? -16'sd32768 : g[15:0];
        end
        if (d7 == 3'd6) begin d7 <= 3'd0; b <= b + 1'b1; if (b == 6'd63) out <= y; end
        else d7 <= d7 + 1'b1;
        bck <= (d7 >= 3'd4);
        lck <= b[5];
        din <= (b[4:0] >= 5'd1 && b[4:0] <= 5'd16) ? out[5'd16 - b[4:0]] : 1'b0;
    end
endmodule
