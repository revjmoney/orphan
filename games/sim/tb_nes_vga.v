`timescale 1ns/1ps
// NES VGA build: the real console, DDR cart model with random delays, and an independent VGA monitor + DAC model that
// only sees the cable. The monitor writes two 546 x 480 pictures (one sample per console clock) from the sync edges alone.
// The bus reads the frame buffer (hold + 12288 pops) at the same time, as the page does.
//   +define+IMG="file" +define+FLAGS=<hex> +define+FRAMES=<n>
module tb;
  reg clk = 0; always #5 clk = ~clk;
  reg rstn = 1; reg [15:0] addr = 0; reg [31:0] wdata = 0; reg we = 0, re = 0;
  wire [31:0] rd_nes, rd_mon; wire [7:0] level, vga; wire [2:0] i2s; wire vga_oe, dac_oe;
  wire hp_clk, hp_arvalid, hp_rready; wire [31:0] hp_araddr; wire [3:0] hp_arlen;
  reg  hp_arready = 0, hp_rvalid = 0, hp_rlast = 0; reg [63:0] hp_rdata = 0;
  orphan_nes_block #(.SLOT(1)) dut (.clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we),
    .bus_re(re), .bus_rdata(rd_nes), .level(level), .hw_pads(16'd0), .hw_drive(2'd0), .hw_enable(), .hw_port1(),
    .hw_port2(), .hw_never(), .hp_clk(hp_clk), .hp_araddr(hp_araddr), .hp_arlen(hp_arlen), .hp_arvalid(hp_arvalid),
    .hp_arready(hp_arready), .hp_rdata(hp_rdata), .hp_rvalid(hp_rvalid), .hp_rlast(hp_rlast), .hp_rresp(2'd0),
    .hp_rready(hp_rready), .vga_oe(vga_oe), .dac_oe(dac_oe), .vga(vga), .i2s(i2s));
  orphan_vgamon #(.SLOT(2)) mon (.clk(clk), .rstn(rstn), .bus_addr(addr), .bus_wdata(wdata), .bus_we(we), .bus_re(re),
    .bus_rdata(rd_mon), .p_vga(8'hFF), .i_vga(vga), .p_i2s(3'd0), .i_i2s(i2s));
  task wr(input [3:0] s, input [9:0] i, input [31:0] v); begin @(posedge clk); addr <= {s, i, 2'b00}; wdata <= v; we <= 1; @(posedge clk); we <= 0; end endtask
  task rd(input [3:0] s, input [9:0] i, output [31:0] v); begin @(posedge clk); addr <= {s, i, 2'b00}; re <= 1; @(posedge clk); re <= 0;
    @(posedge clk); v = rd_nes | rd_mon; repeat (3) @(posedge clk); end endtask

  localparam BASE = 20'h1A000;
  function [8:0] perm(input [8:0] p); perm = (p * 9'd167 + 9'd101); endfunction
  reg [63:0] cart [0:262143];
  reg [63:0] phys [0:262143];
  integer k, f, n, seed, lat, beats; reg [31:0] v, v2, a; reg busy = 0;
  always @(posedge hp_clk) if (!busy && hp_arvalid && !hp_arready) begin
    lat = $urandom(seed) % 8; repeat (lat) @(posedge hp_clk);
    hp_arready <= 1; a = hp_araddr; beats = hp_arlen + 1; busy = 1; @(posedge hp_clk); hp_arready <= 0;
    lat = 4 + $urandom(seed) % 37; repeat (lat) @(posedge hp_clk);
    while (beats > 0) begin
      hp_rdata <= phys[{a[20:12] - BASE[8:0], a[11:3]}]; hp_rvalid <= 1; hp_rlast <= (beats == 1);
      @(posedge hp_clk); hp_rvalid <= 0; hp_rlast <= 0; a = a + 8; beats = beats - 1;
      lat = $urandom(seed) % 4; if (beats > 0) repeat (lat) @(posedge hp_clk);
    end
    busy = 0;
  end

  // a picture that is different in every frame, row and column, instead of the game's (which starts black)
  reg [5:0] fpic; integer ffr = 0;
  always @(*) fpic = dut.cycle[5:0] ^ {dut.scanline[4:0], 1'b0} ^ dut.cycle[8:3] ^ ffr[5:0] ^ {3'd0, dut.scanline[7:5]};
  always @(posedge dut.nclk) if (dut.run_nes && dut.scanline == 240 && dut.cycle == 1) ffr = ffr + 7;
  always @(fpic) force dut.color = fpic;
  // and a sawtooth instead of the game's sound: the DAC must hear exactly the averaged steps
  reg [15:0] saw = 0; always @(posedge dut.nclk) saw <= saw + 1;
  always @(saw) force dut.sample = {1'b0, saw[15:1]};
  // ---- every bus copy of a finished frame is compared with the true picture of that frame
  reg [5:0] gold [0:61439]; reg [5:0] shown [0:61439]; integer gx;
  always @(posedge dut.nclk) if (dut.run_nes) begin
    if (dut.scanline < 240 && dut.cycle >= 1 && dut.cycle <= 256) gold[dut.scanline * 256 + dut.cycle - 1] = dut.color;
    if (dut.scanline == 240 && dut.cycle == 0) begin if (dut.cap && (!dut.hold || dut.vm_first)) for (gx = 0; gx < 61440; gx = gx + 1) shown[gx] = gold[gx]; end
  end

  // ---- the monitor: only the cable
  wire hs = vga[1], vs = vga[0]; wire [5:0] rgb = vga[7:2];
  real th = 0, tv = 0, hp_min = 1e12, hp_max = 0, vp_min = 1e12, vp_max = 0, tw; integer vn = 0, hn = 0, lines = 0, lbad = 0, cf = 0;
  integer px, ln; real t0;
  always @(negedge hs) begin
    if (hn > 0) begin tw = $realtime - th; if (tw < hp_min) hp_min = tw; if (tw > hp_max) hp_max = tw; end
    th = $realtime; hn = hn + 1; lines = lines + 1;
  end
  always @(negedge vs) begin
    if (vn > 0) begin tw = $realtime - tv; if (tw < vp_min) vp_min = tw; if (tw > vp_max) vp_max = tw; if (lines != 524) lbad = lbad + 1; end
    tv = $realtime; vn = vn + 1; lines = 0;
  end
  real PX; initial PX = 46.6666666667;                        // 682 of these = one line
  integer bad, tot, frn; reg [5:0] e; reg [5:0] cap [0:262143]; reg [11:0] pq; reg vsf = 0; always @(negedge vs) vsf = ~vsf;
  task dith(input [5:0] c, input integer x, input integer y, output [5:0] o); integer m, t, ch; begin
    pq = palq[c]; t = (y & 1) ? ((x & 1) ? 1 : 3) : ((x & 1) ? 2 : 0);
    o = {2'd0, 2'd0, 2'd0};
    o[5:4] = (pq[11:8] + t) >> 2; o[3:2] = (pq[7:4] + t) >> 2; o[1:0] = (pq[3:0] + t) >> 2; end endtask
  reg [11:0] palq [0:63];
  task watch(input [8*24:1] name, input check); begin      // one whole frame, after the next VSYNC
    @(negedge vs); repeat (33) @(negedge hs);
    bad = 0; tot = 0;
    for (ln = 0; ln < 480; ln = ln + 1) begin
      @(negedge hs); #(PX * 123.5);
      for (px = 0; px < 546; px = px + 1) begin cap[ln * 546 + px] = rgb; if (px < 545) #(PX); end
    end
    if (check) begin
      for (ln = 0; ln < 480; ln = ln + 1) for (px = 0; px < 512; px = px + 1) begin
        dith(snap[(ln >> 1) * 256 + (px >> 1)], px, ln, e);
        tot = tot + 1; if (e !== cap[ln * 546 + 17 + px]) bad = bad + 1; end
      $display("%0s: %0d of %0d picture dots wrong", name, bad, tot);
    end
    f = $fopen(name, "w"); for (px = 0; px < 262080; px = px + 1) $fdisplay(f, "%02x", cap[px]); $fclose(f);
  end endtask
  reg [5:0] snap [0:61439]; integer sx;
  always @(negedge vs) begin #100000; for (sx = 0; sx < 61440; sx = sx + 1) snap[sx] = shown[sx]; end   // what this frame must show

  // ---- the DAC: MSB first, one BCK after the LCK edge
  reg lr = 0; integer bn = 99, nsmp = 0, lerr = 0, slots = 0; reg [15:0] ws, wl; integer smin = 99999, smax = -99999;
  always @(posedge i2s[2]) begin
    if (lr && !i2s[1]) begin if (nsmp > 2 && slots != 64) lerr = lerr + 1; slots = 0; end
    slots = slots + 1;
    if (i2s[1] != lr) bn = 0;
    else if (bn < 16) begin ws = {ws[14:0], i2s[0]}; bn = bn + 1;
      if (bn == 16) begin if (!i2s[1]) wl = ws; else begin nsmp = nsmp + 1; if (wl !== ws) lerr = lerr + 1;
        if ($signed(ws) < smin) smin = $signed(ws); if ($signed(ws) > smax) smax = $signed(ws); end end end
    lr = i2s[1];
  end

  integer popbad = 0, pops = 0, frames0; real ft = 0, fmin = 1e12, fmax = 0; integer fcount = 0;
  always @(posedge dut.nclk) if (dut.run_nes && dut.at_end) begin
    if (fcount > 3) begin tw = $realtime - ft; if (tw < fmin) fmin = tw; if (tw > fmax) fmax = tw; end
    ft = $realtime; fcount = fcount + 1; end
  reg [5:0] held [0:61439]; reg [31:0] fl;
  initial begin
    seed = 1; $readmemh(`IMG, cart); $readmemh("sim/vga_pal.hex", palq);
    for (k = 0; k < 262144; k = k + 1) phys[{perm(k[17:9]), k[8:0]}] = cart[k];
    wr(1, 0, 0); wr(1, 2, `FLAGS); repeat (300) @(posedge clk);
    if (vga_oe || dac_oe) $display("FAIL: pins driven after reset");
    wr(1, 11, 9'h020); wr(1, 23, 3); repeat (2) @(posedge clk);
    if (vga_oe || !dac_oe) $display("FAIL: J6 in HWNEVER must keep the VGA pins off"); else $display("HWNEVER keeps VGA off: ok");
    wr(1, 11, 0); wr(1, 23, 3); repeat (2) @(posedge clk); if (!vga_oe) $display("FAIL: vga_oe");
    wr(1, 13, 0); for (k = 0; k < 512; k = k + 1) wr(1, 14, BASE + perm(k));
    v = 0; while (!v[0]) rd(1, 18, v);
    wr(1, 1, 0); wr(1, 0, 1);
    n = 0;
    while (n < `FRAMES) begin
      repeat (20000) @(posedge clk); rd(1, 6, v);
      if (v[15:0] != n) begin n = v[15:0]; rd(1, 25, v); rd(1, 20, v2);
        $display("frame %0d  miss wait %0d clocks  debt %0d  late %0d  t=%0t", n, v2, v[15:0], v[31:16], $time); $fflush; end
    end
    fork
      begin watch("sim/vga_a.txt", 1); watch("sim/vga_b.txt", 1); end
      begin : popper for (fl = 0; fl < 2; fl = fl + 1) begin
        v = 0; frames0 = dut.swaps; while (dut.swaps == frames0) @(posedge clk);
        wr(1, 0, 5); while (!v[16]) rd(1, 12, v);
        for (k = 0; k < 61440; k = k + 1) held[k] = shown[k];
        wr(1, 4, 0);
        for (k = 0; k < 12288; k = k + 1) begin rd(1, 512, v); repeat (4) @(posedge clk);
          pops = pops + 1;
          if (v[29:0] !== {held[k*5+4], held[k*5+3], held[k*5+2], held[k*5+1], held[k*5]}) popbad = popbad + 1; end
        wr(1, 0, 1); end end
    join
    $display("bus picture words read while the monitor ran: %0d, wrong %0d", pops, popbad);
    wr(1, 23, 8 + 3); watch("sim/vga_bars.txt", 0);
    $display("line %0.2f..%0.2f ns  frame %0.2f..%0.2f ns  bad line counts %0d of %0d frames", hp_min, hp_max, vp_min, vp_max, lbad, vn);
    $display("console frame end to frame end %0.2f..%0.2f ns", fmin, fmax);
    $display("DAC: %0d samples, errors %0d, range %0d..%0d", nsmp, lerr, smin, smax);
    // the fake monitor block says the same
    rd(2, 6, v); $display("VMON line %0d..%0d", v[15:0], v[31:16]); rd(2, 7, v); $display("VMON hsync low %0d", v);
    rd(2, 8, v); $display("VMON frame %0d", v); rd(2, 9, v); $display("VMON vsync low %0d", v);
    rd(2, 10, v); $display("VMON lines %0d", v); rd(2, 13, v); $display("VMON colour in sync %0d", v);
    rd(2, 14, v); $display("VMON sample time %0d", v); rd(2, 15, v); $display("VMON BCKs %0d", v); rd(2, 16, v); $display("VMON samples %0d", v[15:0]);
    wr(2, 1, 0); wr(2, 3, 1017); wr(2, 0, 6);
    v = 0; while (!v[0]) begin repeat (20000) @(posedge clk); rd(2, 5, v); end
    f = $fopen("sim/vmon_cap.txt", "w"); wr(2, 18, 0);
    for (k = 0; k < 2048; k = k + 1) begin rd(2, 512, v); $fdisplay(f, "%08x", v); end $fclose(f);
    $display("VMON capture words %0d", 2048);
    $finish;
  end
endmodule
