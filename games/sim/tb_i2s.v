`timescale 1ns/1ps
// orphan_i2s_out alone: a 1 kHz sine in, an independent I2S receiver out; every received sample must be the model's.
module tb;
  reg clk = 0; always #23.333 clk = ~clk;
  reg [8:0] n = 0; reg [15:0] s = 32768; reg tick = 0; integer k = 0; reg [1:0] gain = 0;
  always @(posedge clk) begin tick <= (n == 447); n <= (n == 447) ? 9'd0 : n + 1'b1;
    if (n == 447) begin k = k + 1; s <= 32768 + $rtoi(12000.0 * $sin(6.283185307 * k * 1000.0 / 47832.0)); end end
  wire bck, lck, din;
  orphan_i2s_out dut (.clk(clk), .tick(tick), .sample(s), .gain(gain), .bck(bck), .lck(lck), .din(din));
  // model: dc tracker and saturation in plain integers
  real dc = 0; integer x, e; reg signed [15:0] exp [0:65535]; integer wp = 0;
  always @(posedge clk) if (tick) begin
    e = $rtoi($floor((s * 16384.0 - dc) / 16384.0)); e = e <<< gain; if (e > 32767) e = 32767; if (e < -32768) e = -32768;
    exp[wp] = e; wp = wp + 1; dc = dc + $floor((s * 16384.0 - dc) / 1024.0);
  end
  reg lr = 0; integer b = 99, got = 0, bad = 0, off = 0, lrbad = 0, mn = 99999, mx = -99999, i; reg [15:0] w, wl; reg locked = 0;
  always @(posedge bck) begin
    if (lck != lr) b = 0;
    else if (b < 16) begin w = {w[14:0], din}; b = b + 1;
      if (b == 16 && !lck) wl = w;
      if (b == 16 && lck) begin
        if (wp > 4 && wl !== w) lrbad = lrbad + 1;
        if (wp > 4000) begin got = got + 1;
          if (!locked) for (i = wp - 2; i < wp; i = i + 1) if (!locked && exp[i] === $signed(w)) begin locked = 1; off = wp - i; end
          if (exp[wp - off] !== $signed(w)) bad = bad + 1;
          if ($signed(w) < mn) mn = $signed(w); if ($signed(w) > mx) mx = $signed(w); end end end
    lr = lck;
  end
  initial begin
    #90000000;                                  // the DC tracker settles
    for (gain = 0; gain < 3; gain = gain + 1) begin
      locked = 0; got = 0; bad = 0; mn = 99999; mx = -99999; #1000000; locked = 0; got = 0; bad = 0; #20000000;
      $display("gain %0d: %0d samples, wrong %0d, left != right %0d, range %0d..%0d", gain, got, bad, lrbad, mn, mx); end
    $finish;
  end
endmodule
