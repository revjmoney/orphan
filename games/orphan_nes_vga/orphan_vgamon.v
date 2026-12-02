`timescale 1ns / 1ps
// Orphan: a fake VGA monitor and a fake I2S DAC inside the FPGA, to test video and sound with nothing plugged in.
// by JMSCNC, makers of RotatoCAM. Copyright (C) 2026 Rev. J. Money. GPL-2.0-or-later.
//
// It knows nothing of the picture generator: it sees only HSYNC, VSYNC, 6 colour lines, BCK, LCK and DIN, sampled
// with the 100 MHz bus clock (a different clock, like a real monitor's), finds the lines and frames from the sync
// edges and samples the colours by time. It can not see voltages: resistors, cable and socket stay untested.
// Registers (word index):
//   0 CTRL   [0] watch the header pins (1) or the same signals inside the chip (0)   [1] 640 dots a line (else 320)
//            [2] write 1: capture from the next frame on   [3] every other line (else every line)
//   1 Y0     first line of the capture (0 = first visible)
//   2 X0     clocks (10 ns) from the HSYNC fall to the first dot     3 STEP  clocks per dot, 8.8 fixed point
//   4 VBP    lines from the VSYNC fall to line 0
//   5 STATUS [0] capture done   [11:1] words captured
//   6 HS_T   line time [15:0] shortest, [31:16] longest since the last read (10 ns)   7 HS_W  HSYNC low time
//   8 VS_T   frame time (10 ns)   9 VS_W  VSYNC low time   10 LINES  lines per frame   11 ID "VMON"
//  12 FRAMES seen   13 BLANKBAD colour seen during either sync (count)
//  14 LCK_T  DAC sample time (10 ns)   15 BCKS  BCK rises per sample   16 AUWP  DAC samples caught (ring of 1024)
//  17 AURD   write: ring read address   18 RDADDR  write: capture read address
//  512..767 read: captured word, address += 1 (5 dots of 6 bits, first dot in [5:0])
//  768..1023 read: sound ring {right, left}, address += 1
module orphan_vgamon #(parameter [3:0] SLOT = 4'd2) (
    input  wire        clk,
    input  wire        rstn,
    input  wire [15:0] bus_addr,
    input  wire [31:0] bus_wdata,
    input  wire        bus_we,
    input  wire        bus_re,
    output reg  [31:0] bus_rdata = 32'd0,
    input  wire [7:0]  p_vga, i_vga,       // {rgb, hs, vs} at the pins / inside
    input  wire [2:0]  p_i2s, i_i2s        // {bck, lck, din}
);
    wire sel = (bus_addr[15:12] == SLOT);
    wire [9:0] idx = bus_addr[11:2];
    reg [3:0]  ctrl = 4'd0;
    reg [9:0]  y0 = 10'd0;
    reg [15:0] x0 = 16'd573, step = 16'd2033;
    reg [5:0]  vbp = 6'd33;
    reg        go = 1'b0;
    reg [7:0]  v1 = 8'hFF, v2 = 8'hFF;
    reg [2:0]  a1 = 3'd0, a2 = 3'd0, a3 = 3'd0;
    always @(posedge clk) begin
        v1 <= ctrl[0] ? p_vga : i_vga; v2 <= v1;
        a1 <= ctrl[0] ? p_i2s : i_i2s; a2 <= a1; a3 <= a2;
    end
    wire [5:0] rgb = v2[7:2];
    wire hs = v2[1], vs = v2[0];
    reg  hs_q = 1'b1, vs_q = 1'b1;
    wire hfall = hs_q & ~hs, hrise = ~hs_q & hs, vfall = vs_q & ~vs, vrise = ~vs_q & vs;

    // ---- timing
    reg [15:0] ht = 16'd0, hmin = 16'hFFFF, hmax = 16'd0, hs_w = 16'd0;
    reg [23:0] vt = 24'd0, vs_t = 24'd0, vs_w = 24'd0;
    reg [11:0] ln = 12'd0, lines = 12'd0;
    reg [15:0] nfr = 16'd0, bad = 16'd0;
    wire       clr = bus_re && sel && idx == 10'd6;
    // ---- capture
    reg        armed = 1'b0, run = 1'b0, done = 1'b0, act = 1'b0;
    reg [15:0] xt = 16'd0;
    reg [23:0] next = 24'd0;
    reg [9:0]  dot = 10'd0;
    reg [2:0]  np = 3'd0;
    reg [29:0] pk = 30'd0;
    reg [11:0] wa = 12'd0;
    reg        we = 1'b0;
    reg [29:0] wd = 30'd0;
    wire [11:0] yl = ln - {6'd0, vbp} - {2'd0, y0};        // picture line counted from y0 (wraps when above it)
    wire       want = run && !yl[11] && !(ctrl[3] && yl[0]);
    always @(posedge clk) begin
        hs_q <= hs; vs_q <= vs; we <= 1'b0;
        ht <= hfall ? 16'd1 : (&ht ? ht : ht + 1'b1);
        if (clr) begin hmin <= 16'hFFFF; hmax <= 16'd0; end
        else if (hfall) begin if (ht < hmin) hmin <= ht; if (ht > hmax) hmax <= ht; end
        if (hrise) hs_w <= ht;
        vt <= vfall ? 24'd1 : (&vt ? vt : vt + 1'b1);
        if (vfall) begin vs_t <= vt; nfr <= nfr + 1'b1; end
        if (vrise) vs_w <= vt;
        if (vfall) begin lines <= ln + hfall; ln <= 12'd0; end
        else if (hfall) ln <= ln + 1'b1;
        if ((!hs || !vs) && rgb != 6'd0) bad <= bad + 1'b1;
        // capture: armed -> (VSYNC fall) -> run until the memory is full or the frame ends
        if (go) begin armed <= 1'b1; run <= 1'b0; done <= 1'b0; act <= 1'b0; end
        else if (vfall && (armed || run)) begin
            if (armed) begin armed <= 1'b0; run <= 1'b1; wa <= 12'd0; end
            else begin run <= 1'b0; done <= 1'b1; end
        end
        if (hfall) begin xt <= 16'd1; next <= {x0, 8'd0}; dot <= 10'd0; np <= 3'd0; act <= want; end
        else if (act) begin
            xt <= xt + 1'b1;
            if (xt >= next[23:8]) begin
                next <= next + {8'd0, step};
                dot <= dot + 1'b1;
                if (np == 3'd4) begin wd <= {rgb, pk[29:6]}; we <= 1'b1; np <= 3'd0; end
                else begin pk <= {rgb, pk[29:6]}; np <= np + 1'b1; end
                if (dot == (ctrl[1] ? 10'd639 : 10'd319)) act <= 1'b0;
            end
        end
        if (we) begin
            wa <= wa + 1'b1;
            if (wa == 12'd2047) begin run <= 1'b0; done <= 1'b1; act <= 1'b0; end
        end
    end
    (* ram_style = "block" *) reg [29:0] cap [0:2047];
    reg [10:0] rda = 11'd0;
    reg [29:0] capq = 30'd0;
    always @(posedge clk) if (we && !wa[11]) cap[wa[10:0]] <= wd;
    always @(posedge clk) capq <= cap[rda];

    // ---- the fake DAC: 16 bit I2S, MSB one BCK after the LCK change, DIN taken at the BCK rise
    wire bck = a2[2], lck = a2[1], din = a2[0];
    reg  lck_r = 1'b0;
    reg [5:0]  nb = 6'd63;
    reg [15:0] sh = 16'd0, left = 16'd0;
    reg [15:0] lt = 16'd0, lck_t = 16'd0;
    reg [7:0]  nbck = 8'd0, bcks = 8'd0;
    reg [15:0] auw = 16'd0;
    reg        auwe = 1'b0;
    reg [31:0] auwd = 32'd0;
    always @(posedge clk) begin
        auwe <= 1'b0;
        lt <= &lt ? lt : lt + 1'b1;
        if (a3[1] && !lck) begin lck_t <= lt; lt <= 16'd1; end
        if (bck && !a3[2]) begin
            lck_r <= lck;
            nbck <= nbck + 1'b1;
            if (lck_r && !lck) begin bcks <= nbck; nbck <= 8'd1; end
            if (lck != lck_r) nb <= 6'd0;                              // this rise still belongs to the old word
            else if (nb < 6'd16) begin
                sh <= {sh[14:0], din}; nb <= nb + 1'b1;
                if (nb == 6'd15) begin
                    if (!lck) left <= {sh[14:0], din};
                    else begin auwe <= 1'b1; auwd <= {sh[14:0], din, left}; end
                end
            end
        end
        if (auwe) auw <= auw + 1'b1;
    end
    (* ram_style = "block" *) reg [31:0] ring [0:1023];
    reg [9:0]  aura = 10'd0;
    reg [31:0] ringq = 32'd0;
    always @(posedge clk) if (auwe) ring[auw[9:0]] <= auwd;
    always @(posedge clk) ringq <= ring[aura];

    always @(posedge clk) begin
        go <= 1'b0;
        if (bus_we && sel) case (idx)
            10'd0: begin ctrl <= bus_wdata[3:0]; go <= bus_wdata[2]; end
            10'd1: y0 <= bus_wdata[9:0];
            10'd2: x0 <= bus_wdata[15:0];
            10'd3: step <= bus_wdata[15:0];
            10'd4: vbp <= bus_wdata[5:0];
            10'd17: aura <= bus_wdata[9:0];
            10'd18: rda <= bus_wdata[10:0];
            default: ;
        endcase
        if (bus_re) begin
            if (!sel) bus_rdata <= 32'd0;
            else if (idx[9:8] == 2'b10) begin bus_rdata <= {2'b00, capq}; rda <= rda + 1'b1; end
            else if (idx[9:8] == 2'b11) begin bus_rdata <= ringq; aura <= aura + 1'b1; end
            else case (idx)
                10'd0: bus_rdata <= {28'd0, ctrl};
                10'd5: bus_rdata <= {19'd0, wa, done};
                10'd6: bus_rdata <= {hmax, hmin};
                10'd7: bus_rdata <= {16'd0, hs_w};
                10'd8: bus_rdata <= {8'd0, vs_t};
                10'd9: bus_rdata <= {8'd0, vs_w};
                10'd10: bus_rdata <= {20'd0, lines};
                10'd11: bus_rdata <= 32'h564D4F4E;             // "VMON"
                10'd12: bus_rdata <= {16'd0, nfr};
                10'd13: bus_rdata <= {16'd0, bad};
                10'd14: bus_rdata <= {16'd0, lck_t};
                10'd15: bus_rdata <= {24'd0, bcks};
                10'd16: bus_rdata <= {16'd0, auw};
                default: bus_rdata <= 32'd0;
            endcase
        end
    end
endmodule
