`timescale 1ns / 1ps
// Orphan Games: the NES console (fpganes by Ludvig Strigeus) as an Orphan FPGA block.
// by JMSCNC, makers of RotatoCAM. Copyright (C) 2026 Rev. J. Money. GPL-2.0-or-later (this file), so it can be
// built together with fpganes (GPL-2). The NES core itself: Copyright (c) 2012-2013 Ludvig Strigeus, GPL-2.
//
// Clocks: the bus runs at 100 MHz (clk); the console runs on its own 21.43 MHz clock (nclk, an MMCM: 100 x 9 /
// 42, 0.23 % under a real NES's 21.477 MHz), one CPU/PPU step every 4th nclk, exactly like fpganes on its board.
// Everything that crosses between the two clocks goes through synchronizers (toggle handshakes, gray counters).
//
// The ARM's view (word index in the slot):
//   0 CTRL      [0] run (0 = console held in reset)   [1] freeze the frame buffer at the next frame start
//               [2] hold: the newest whole picture stays readable (double buffer, every frame; see 12 FRONT)
//   1 PADS      [7:0] pad 1, [15:8] pad 2; bit 0 A, 1 B, 2 Select, 3 Start, 4 Up, 5 Down, 6 Left, 7 Right
//   2 MAPPER    iNES mapper flags (see nesrom.py): {has_chr_ram, mirroring, chr_size, prg_size, mapper}
//   3 (unused)  read 0 (the old block RAM cart's upload counter)
//   4 FB_ADDR   write: frame buffer read pointer (word)        5 AU_ADDR  write: audio read pointer (word)
//   6 STATUS    read: [15:0] frames finished, [27:16] audio write pointer (words of 2 samples), [28] frozen
//   7 ID        "NES2" (the cart is in the DDR; "NES1" was the 64 KB + 32 KB block RAM cart)
//   8 LEVEL     read: average audio level (for meters / LEDs)
//   9 HWPADS    real NES pads on hashboard connectors (orphan_nespad.v)
//               write: [0] enable, [7:4] pad 1's connector, [11:8] pad 2's connector (1..9 = J1..J9)
//                      after reset: OFF (main.py turns it on), pad 1 on J1, pad 2 on J2
//               read:  [15:0] their buttons (PADS layout), [17:16] pads being read (adapter present),
//                      [24] enable
//  10 HWPADS2   read: [3:0] pad 1 connector, [7:4] pad 2 connector
//  11 HWNEVER   write/read: [8:0] connectors (bit n-1 = Jn) that are never driven or read, whatever else is set.
//               After the FPGA loads: none (disconnect every hashboard before loading this core).
//               The console sees PADS | these buttons, so browser and real pads work together.
//  12 FRONT     read: [15:0] whole pictures finished into the front buffer, [16] hold acknowledged (the front
//               buffer is now the one 512..767 reads and the console will not touch it), [17] that buffer.
//               Double buffer: the console draws into one buffer while the other holds the last whole picture;
//               they swap at every frame end unless the ARM holds. To read every frame (60 a second): wait for
//               [15:0] to change, set CTRL[2], wait for [16], read 12288 words, clear CTRL[2].
//               (An older core reads 0 here: [16] never comes, use the freeze handshake.)
//  13 PTADDR    write: [8:0] next page table entry
//  14 PTDATA    write: [19:0] physical page number (4 KB) of cart page PTADDR, PTADDR += 1
//  15 PROBE     write: [20:0] cart byte offset (multiple of 8): the FPGA reads those 8 bytes from the DDR itself
//               read: [0] flips when the probe is done   16 / 17: its bytes 0..3 / 4..7
//  18 CACHE     read: [0] caches cleared (tags swept since CTRL[0] went to 0), [1] a DDR read on its way
//  19 MISSES    read: cache misses in the last whole frame [15:0]; [31:16] PRG part of them
//  20 STALL     read: console clocks (21.48 MHz) spent waiting for the DDR in the last whole frame
//  21 ERRORS    read: DDR reads answered with an error (since the FPGA loaded)
//  22 TOTAL     read: all cache misses since the FPGA loaded
//
// THE CART lives in the board's DDR memory (main.py: locked memory + this page table), 2 MB: PRG ROM at cart
// offset 0 (up to 1 MB), CHR ROM at 0x100000 (up to 1 MB). The FPGA reads it through the PS's HP2 port, clocked by
// the console clock itself (21.48 MHz: no clock crossing, easy timing at the PS edge). Two caches in block RAM,
// 32-byte lines: PRG 32 KB (indexed by the CPU's window A14..13, so the 32 KB the CPU sees never push each other
// out), CHR 16 KB (the PPU's window A12..10 + ROM A13). On a miss the console simply waits: its 4-step clock enable
// stops until the line is in (about 1 us); nothing inside the NES can tell, the picture goes to the frame buffer.
// CHR RAM carts (flags bit 15) keep their 32 KB CHR RAM in block RAM, as before.
//
//   512..767    read:  frame buffer word at FB_ADDR, FB_ADDR += 1: 5 pixels of 6 bits, pixel 0 in [5:0]
//                      (256 x 240 pixels = 12288 words, NES palette index; the panel turns it into colour)
//   768..1023   read:  audio word at AU_ADDR, AU_ADDR += 1: 2 signed 16-bit samples, 47.95 kHz, older in [15:0]
// MADE BY make_nes_vga.py from orphan_nes/orphan_nes_block.v (the VGA build): do not edit this copy.
//  23 VIDEO     write/read: [0] drive the VGA pins, [1] drive the DAC pins (both after reset OFF, and never on a
//               connector in HWNEVER), [2] free run (console not paced by the monitor), [3] test pattern,
//               [4] no dither, [6:5] sound gain x1 x2 x4 x8, [7] monitor first: the buffers swap at every
//               frame even while the ARM holds one (the page / CYD picture may then show a seam now and then)
//  24 VIDEO_ID  "VGA1"
//  25 PACE      read: [15:0] catch-up clocks owed now, [31:16] frames that missed the blanking window (late)
module orphan_nes_block #(parameter [3:0] SLOT = 4'd1) (
    input  wire        clk,
    input  wire        rstn,
    input  wire [15:0] bus_addr,
    input  wire [31:0] bus_wdata,
    input  wire        bus_we,
    input  wire        bus_re,
    output reg  [31:0] bus_rdata = 32'd0,
    output wire [7:0]  level,
    input  wire [15:0] hw_pads,     // buttons from real pads (orphan_nespad), bus clock
    input  wire [1:0]  hw_drive,    // pads being read
    output reg         hw_enable = 1'b0,
    output reg  [3:0]  hw_port1 = 4'd1,
    output reg  [3:0]  hw_port2 = 4'd2,
    output reg  [8:0]  hw_never = 9'h000,    // optional: main.py sets it from ORPHAN_NES_PADS_NEVER
    // the cart's DDR read port (AXI3 read channels of the PS's HP2), clocked by hp_clk = the console clock
    output wire        hp_clk,
    output reg  [31:0] hp_araddr = 32'd0,
    output reg  [3:0]  hp_arlen = 4'd0,
    output reg         hp_arvalid = 1'b0,
    input  wire        hp_arready,
    input  wire [63:0] hp_rdata,
    input  wire        hp_rvalid,
    input  wire        hp_rlast,
    input  wire [1:0]  hp_rresp,
    output wire        hp_rready,
    output wire        vga_oe,           // drive J6 + J8
    output wire        dac_oe,           // drive J3
    output wire [7:0]  vga,              // {rgb, hs, vs}
    output wire [2:0]  i2s               // {bck, lck, din}
);
    reg [7:0] vid = 8'd0;
    assign vga_oe = vid[0] && !hw_never[5] && !hw_never[7];
    assign dac_oe = vid[1] && !hw_never[2];
    wire sel = (bus_addr[15:12] == SLOT);
    wire [9:0] idx = bus_addr[11:2];

    // ---------------------------------------------------------------- console clock
    wire fb_o, fb_i, n_o, nclk, locked;
    MMCME2_BASE #(.CLKIN1_PERIOD(10.0), .CLKFBOUT_MULT_F(9.0), .DIVCLK_DIVIDE(1), .CLKOUT0_DIVIDE_F(42.0)) u_mmcm (
        .CLKIN1(clk), .CLKFBIN(fb_i), .CLKFBOUT(fb_o), .RST(1'b0), .PWRDWN(1'b0), .CLKOUT0(n_o), .LOCKED(locked));
    BUFG u_bfb (.I(fb_o), .O(fb_i));
    BUFG u_bn (.I(n_o), .O(nclk));
    assign hp_clk = nclk;
    assign hp_rready = 1'b1;              // a read is only asked for when there is room for it

    // ---------------------------------------------------------------- bus side registers
    reg [2:0]  ctrl = 3'd0;
    reg [15:0] pads = 16'd0;
    reg [31:0] mapper_flags = 32'd0;
    reg [8:0]  ptw = 9'd0;                   // page table write pointer
    reg [20:0] probe_off = 21'd0;
    reg        probe_req = 1'b0;
    reg [13:0] fb_rd = 14'd0;
    reg [10:0] au_rd = 11'd0;

    // ---------------------------------------------------------------- console side: inputs from the bus
    reg [2:0] ctrl_s1 = 0, ctrl_s2 = 0;
    reg [15:0] pads_s1 = 0, pads_s2 = 0;
    reg [15:0] pads_all = 16'd0;                  // browser pads | real pads, registered in clk before crossing
    always @(posedge clk) pads_all <= pads | hw_pads;
    reg [31:0] mf_s1 = 0, mf_s2 = 0;
    reg pr_r1 = 0, pr_r2 = 0, pr_r3 = 0;
    always @(posedge nclk) begin
        ctrl_s1 <= ctrl; ctrl_s2 <= ctrl_s1;
        pads_s1 <= pads_all; pads_s2 <= pads_s1;
        mf_s1 <= mapper_flags; mf_s2 <= mf_s1;
        pr_r1 <= probe_req; pr_r2 <= pr_r1; pr_r3 <= pr_r2;
    end
    reg  clean = 1'b0;                    // every cache tag cleared since CTRL[0] went to 0
    wire run = ctrl_s2[0] & locked & clean;
    wire freeze = ctrl_s2[1];
    wire hold = ctrl_s2[2];

    // ---------------------------------------------------------------- the console
    reg  [1:0] nes_ce = 2'd0;
    reg        waiting = 1'b0;            // a cache miss: the console stands still until the line is in
    wire       miss, fill_done;
    always @(posedge nclk) begin
        if (miss) waiting <= 1'b1;                        // (nes_ce stays at 1)
        else if (pace_wait) begin end                      // (nes_ce stays at 0)
        else if (nes_ce == 2'd1 && debt != 16'd0 && !waiting) nes_ce <= 2'd3;   // catching up: 3 clocks, not 4
        else if (waiting) begin if (fill_done) begin waiting <= 1'b0; nes_ce <= 2'd0; end end   // the step again
        else nes_ce <= nes_ce + 1'b1;
    end
    wire reset_nes = !run;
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
    wire run_mem = (nes_ce == 2'd0) && !reset_nes && !pace_wait;
    wire run_nes = (nes_ce == 2'd3) && !reset_nes;

    wire [8:0]  cycle, scanline;
    wire [15:0] sample;
    wire [5:0]  color;
    wire        joypad_strobe;
    wire [1:0]  joypad_clock;
    wire [21:0] memory_addr;
    wire        memory_read_cpu, memory_read_ppu, memory_write;
    wire [7:0]  memory_dout;
    reg  [7:0]  memory_din_cpu = 8'd0, memory_din_ppu = 8'd0;
    reg  [7:0]  joypad_bits = 8'd0, joypad_bits2 = 8'd0;
    reg  [1:0]  last_joypad_clock = 2'd0;
    wire [31:0] dbgadr;
    wire [1:0]  dbgctr;
    wire [2:0]  memory_win;
    always @(posedge nclk) begin
        if (joypad_strobe) begin joypad_bits <= pads_s2[7:0]; joypad_bits2 <= pads_s2[15:8]; end
        if (!joypad_clock[0] && last_joypad_clock[0]) joypad_bits <= {1'b0, joypad_bits[7:1]};
        if (!joypad_clock[1] && last_joypad_clock[1]) joypad_bits2 <= {1'b0, joypad_bits2[7:1]};
        last_joypad_clock <= joypad_clock;
    end
    NES nes(nclk, reset_nes, run_nes, mf_s2, sample, color, joypad_strobe, joypad_clock,
            {joypad_bits2[0], joypad_bits[0]}, 5'b11111, memory_addr, memory_read_cpu, memory_din_cpu,
            memory_read_ppu, memory_din_ppu, memory_write, memory_dout, cycle, scanline, dbgadr, dbgctr, memory_win);

    // ---------------------------------------------------------------- cart (DDR + caches) + console memory
    // The core's 22-bit address: [21] = 0 PRG; [21:20] = 10 CHR; 11 + [19:18] = 00 VRAM, 10 CPU RAM, 11 cart RAM.
    wire        chr_ram_cart = mf_s2[15];
    wire        is_prg = !memory_addr[21];
    wire        is_chr = memory_addr[21:20] == 2'b10;
    wire [9:0]  pidx = {memory_win[1:0], memory_addr[12:5]};                    // PRG line: CPU window + ROM A12..5
    wire [8:0]  cidx = {memory_addr[13], memory_win[2:0], memory_addr[9:5]};    // CHR line: ROM A13 + PPU window + A9..5
    wire [15:0] want = {1'b1, memory_addr[19:5]};                               // tag: valid + ROM line
    (* ram_style = "block" *) reg [63:0] pc_d [0:4095];      // PRG cache 32 KB: 1024 lines x 4 words
    (* ram_style = "block" *) reg [63:0] cc_d [0:2047];      // CHR cache 16 KB: 512 lines x 4 words
    (* ram_style = "block" *) reg [15:0] pc_t [0:1023];
    (* ram_style = "block" *) reg [15:0] cc_t [0:511];
    (* ram_style = "block" *) reg [7:0]  chr [0:32767];      // CHR RAM (CHR RAM carts only)
    (* ram_style = "block" *) reg [7:0]  ram [0:16383];      // VRAM 2 KB, CPU RAM 2 KB, cart RAM 8 KB
    (* ram_style = "block" *) reg [19:0] pt [0:511];         // cart page -> physical page (written by the bus clock)
    wire [13:0] ram_a = (memory_addr[19:18] == 2'b00) ? {3'b000, memory_addr[10:0]} :
                        (memory_addr[19:18] == 2'b10) ? {3'b001, memory_addr[10:0]} : {1'b1, memory_addr[12:0]};
    wire        nes_we = run_mem && memory_write;
    reg  [63:0] pc_q = 64'd0, cc_q = 64'd0;
    reg  [15:0] pc_tq = 16'd0, cc_tq = 16'd0;
    reg  [7:0]  q_chr = 8'd0, q_ram = 8'd0;
    // the fill engine's write ports (the console stands still while they write)
    reg         d_we = 1'b0, d_chr = 1'b0;
    reg  [11:0] d_wa = 12'd0;
    reg  [63:0] d_wd = 64'd0;
    reg         t_wep = 1'b0, t_wec = 1'b0;
    reg  [9:0]  t_wa = 10'd0;
    reg  [15:0] t_wd = 16'd0;
    always @(posedge nclk) begin
        if (d_we && !d_chr) pc_d[d_wa] <= d_wd;
        pc_q <= pc_d[{pidx, memory_addr[4:3]}];
    end
    always @(posedge nclk) begin
        if (d_we && d_chr) cc_d[d_wa[10:0]] <= d_wd;
        cc_q <= cc_d[{cidx, memory_addr[4:3]}];
    end
    always @(posedge nclk) begin
        if (t_wep) pc_t[t_wa] <= t_wd;
        pc_tq <= pc_t[pidx];
    end
    always @(posedge nclk) begin
        if (t_wec) cc_t[t_wa[8:0]] <= t_wd;
        cc_tq <= cc_t[cidx];
    end
    always @(posedge nclk) begin
        if (nes_we && is_chr && chr_ram_cart) chr[memory_addr[14:0]] <= memory_dout;
        q_chr <= chr[memory_addr[14:0]];
    end
    always @(posedge nclk) begin
        if (nes_we && !is_prg && !is_chr) ram[ram_a] <= memory_dout;
        q_ram <= ram[ram_a];
    end
    // The read issued at run_mem is in q_* one clock later; latch it for the CPU or the PPU (held until the next).
    // A PRG / CHR ROM read whose line is not in its cache is a miss: nothing is latched, the console waits, and when
    // the line is in, the whole step starts again (run_mem again, now a hit). The address stands still meanwhile:
    // everything inside the NES only moves on run_nes.
    reg rd_cpu = 1'b0, rd_ppu = 1'b0;
    reg [1:0] rd_src = 2'd0;                 // 0 PRG cache, 1 CHR cache, 2 CHR RAM, 3 RAM
    always @(posedge nclk) begin
        rd_cpu <= run_mem && memory_read_cpu;
        rd_ppu <= run_mem && memory_read_ppu;
        rd_src <= is_prg ? 2'd0 : is_chr ? (chr_ram_cart ? 2'd2 : 2'd1) : 2'd3;
    end
    wire [63:0] dq = rd_src[0] ? cc_q : pc_q;
    wire [7:0]  q_rom = dq[{memory_addr[2:0], 3'b000} +: 8];
    wire        hit = rd_src[0] ? (cc_tq == want) : (pc_tq == want);
    assign miss = (rd_cpu || rd_ppu) && !rd_src[1] && !hit && !waiting;
    wire [7:0]  q_any = !rd_src[1] ? q_rom : rd_src[0] ? q_ram : q_chr;
    always @(posedge nclk) begin
        if (rd_cpu && !miss) memory_din_cpu <= q_any;
        if (rd_ppu && !miss) memory_din_ppu <= q_any;
    end

    // ---------------------------------------------------------------- the fill engine (DDR -> cache), console clock
    // A miss: cart offset (PRG at 0, CHR at 1 MB) -> page table -> one burst of 4 x 8 bytes on HP2 -> the line's 4
    // words -> its tag. Also the probe (8 bytes for the ARM, to check the DDR path) and the tag sweep.
    localparam F_IDLE = 3'd0, F_PT = 3'd1, F_PT2 = 3'd2, F_AR = 3'd3, F_R = 3'd4, F_TAG = 3'd5;
    reg [2:0]  fst = F_IDLE;
    reg        f_chr = 1'b0, f_probe = 1'b0;
    reg [14:0] f_line = 15'd0;
    reg [9:0]  f_idx = 10'd0;
    reg [20:0] f_off = 21'd0;
    reg [1:0]  f_beat = 2'd0;
    reg [19:0] pt_q = 20'd0;
    reg [63:0] probe_q = 64'd0;
    reg        probe_ack = 1'b0, f_done = 1'b0;
    reg [10:0] sweep = 11'd0;
    reg [31:0] errors = 32'd0, total = 32'd0;
    assign fill_done = f_done;
    wire probe_go = (pr_r3 != pr_r2);
    reg  probe_pend = 1'b0, miss_pend = 1'b0;   // (a miss while a probe runs waits for it)
    always @(posedge nclk) pt_q <= pt[f_off[20:12]];
    always @(posedge nclk) begin
        d_we <= 1'b0; t_wep <= 1'b0; t_wec <= 1'b0; f_done <= 1'b0;
        if (probe_go) probe_pend <= 1'b1;
        if (miss) miss_pend <= 1'b1;
        if (hp_rvalid && hp_rresp != 2'b00) errors <= errors + 1'b1;
        // tags: swept to 0 while the console is held and no read is on its way; clean after one whole sweep
        if (!ctrl_s2[0]) begin
            if (fst == F_IDLE && !waiting) begin
                t_wep <= 1'b1; t_wec <= 1'b1; t_wa <= sweep[9:0]; t_wd <= 16'd0;
                if (!sweep[10]) sweep <= sweep + 1'b1;
                clean <= sweep[10];
            end else begin sweep <= 11'd0; clean <= 1'b0; end
        end else sweep <= 11'd0;
        case (fst)
            F_IDLE: if (miss || miss_pend) begin
                miss_pend <= 1'b0; f_probe <= 1'b0; f_chr <= rd_src[0]; f_line <= memory_addr[19:5];
                f_idx <= rd_src[0] ? {1'b0, cidx} : pidx;
                f_off <= {rd_src[0], memory_addr[19:5], 5'd0};
                total <= total + 1'b1;
                fst <= F_PT;
            end else if (probe_pend) begin
                probe_pend <= 1'b0; f_probe <= 1'b1; f_off <= {probe_off[20:3], 3'd0}; fst <= F_PT;
            end
            F_PT: fst <= F_PT2;                       // pt_q follows f_off
            F_PT2: begin
                hp_araddr <= {pt_q, f_off[11:0]}; hp_arlen <= f_probe ? 4'd0 : 4'd3; hp_arvalid <= 1'b1;
                f_beat <= 2'd0; fst <= F_AR;
            end
            F_AR: if (hp_arready) begin hp_arvalid <= 1'b0; fst <= F_R; end
            F_R: if (hp_rvalid) begin
                if (f_probe) probe_q <= hp_rdata;
                else begin d_we <= 1'b1; d_chr <= f_chr; d_wa <= {f_idx, f_beat}; d_wd <= hp_rdata; end
                f_beat <= f_beat + 1'b1;
                if (hp_rlast) begin
                    if (f_probe) begin probe_ack <= ~probe_ack; fst <= F_IDLE; end
                    else fst <= F_TAG;
                end
            end
            F_TAG: begin
                t_wep <= !f_chr; t_wec <= f_chr; t_wa <= f_idx; t_wd <= {1'b1, f_line};
                f_done <= 1'b1; fst <= F_IDLE;
            end
            default: fst <= F_IDLE;
        endcase
    end
    // per-frame numbers (latched at every frame end; the bus clock reads them while they stand still)
    reg [15:0] m_all = 16'd0, m_prg = 16'd0, ml_all = 16'd0, ml_prg = 16'd0;
    reg [23:0] st_n = 24'd0, stl = 24'd0;
    always @(posedge nclk) begin
        if (run_nes && scanline == 9'd240 && cycle == 9'd0) begin
            ml_all <= m_all; ml_prg <= m_prg; stl <= st_n; m_all <= 16'd0; m_prg <= 16'd0; st_n <= 24'd0;
        end else begin
            if (miss) begin m_all <= m_all + 1'b1; if (!rd_src[0]) m_prg <= m_prg + 1'b1; end
            if (waiting) st_n <= st_n + 1'b1;
        end
    end

    // ---------------------------------------------------------------- picture: 5 pixels per word, two buffers
    // wb = the buffer being drawn, front = the other one (the last whole picture). At a frame end they swap if the
    // frame was captured and the ARM is not holding the front. The old freeze handshake still works on top.
    (* ram_style = "block" *) reg [29:0] fb0 [0:12287];
    (* ram_style = "block" *) reg [29:0] fb1 [0:12287];
    reg [13:0] fb_wa = 14'd0;
    reg [29:0] pix = 30'd0;
    reg [2:0]  npix = 3'd0;
    reg        cap = 1'b1, frozen = 1'b0;
    reg [15:0] frames = 16'd0, swaps = 16'd0;
    reg        fb_we = 1'b0;
    reg [29:0] fb_wd = 30'd0;
    reg        wb = 1'b0, front = 1'b1, hold_ack = 1'b0, rd_bank = 1'b1;
    always @(posedge nclk) begin
        fb_we <= 1'b0;
        if (!hold) hold_ack <= 1'b0;
        else if (!hold_ack) begin hold_ack <= 1'b1; rd_bank <= front; end
        if (run_nes) begin
            if (scanline == 9'd240 && cycle == 9'd0) begin          // the visible picture just ended
                frames <= frames + 1'b1;
                fb_wa <= 14'd0; npix <= 3'd0; cap <= !freeze; frozen <= freeze;
                if (cap && (!hold || vm_first)) begin front <= wb; wb <= ~wb; swaps <= swaps + 1'b1; end
            end
            if (scanline < 9'd240 && cycle >= 9'd1 && cycle <= 9'd256 && cap) begin
                if (npix == 3'd4) begin
                    fb_wd <= {color, pix[29:6]}; fb_we <= 1'b1; npix <= 3'd0;
                end else begin
                    pix <= {color, pix[29:6]}; npix <= npix + 1'b1;
                end
            end
        end
        if (fb_we) fb_wa <= fb_wa + 1'b1;
    end
    always @(posedge nclk) if (fb_we && !wb) fb0[fb_wa] <= fb_wd;
    always @(posedge nclk) if (fb_we && wb) fb1[fb_wa] <= fb_wd;
    // bus side: read the held buffer while the hold is acknowledged, else the front (freeze handshake)
    reg ha_s1 = 0, ha_s2 = 0, rb_s1 = 1, rb_s2 = 1, fr1_s1 = 1, fr1_s2 = 1;
    always @(posedge clk) begin ha_s1 <= hold_ack; ha_s2 <= ha_s1; rb_s1 <= rd_bank; rb_s2 <= rb_s1;
                                fr1_s1 <= front; fr1_s2 <= fr1_s1; end
    wire rd_sel = ha_s2 ? rb_s2 : fr1_s2;
    reg [29:0] fbq0 = 30'd0, fbq1 = 30'd0;
    reg        rd_sel_q = 1'b0;
    // The one read port serves the bus first: every move of fb_rd asks for one read, kept in fbq. All other clocks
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

    // ---------------------------------------------------------------- sound: average over 448 clocks (47.95 kHz)
    (* ram_style = "block" *) reg [31:0] au [0:2047];
    reg [8:0]  au_n = 9'd0;
    reg [24:0] au_acc = 25'd0;
    reg [15:0] au_lo = 16'd0;
    reg        au_half = 1'b0, au_we = 1'b0;
    reg [31:0] au_wd = 32'd0;
    reg [10:0] au_wa = 11'd0;
    reg [15:0] lvl = 16'd0;
    wire signed [15:0] s16 = {~au_acc[24], au_acc[23:9]};       // unsigned mix -> signed, sum / 512
    always @(posedge nclk) begin
        au_we <= 1'b0;
        if (au_n == 9'd447) begin
            au_n <= 9'd0; au_acc <= {9'd0, sample};
            if (au_half) begin au_wd <= {s16, au_lo}; au_we <= 1'b1; end else au_lo <= s16;
            au_half <= ~au_half;
            lvl <= lvl - (lvl >> 6) + ((s16[15] ? -s16 : s16) >> 6);
        end else begin
            au_n <= au_n + 1'b1; au_acc <= au_acc + sample;
        end
        if (au_we) au_wa <= au_wa + 1'b1;
    end
    reg  [15:0] s_dac = 16'd32768;
    reg         s_tick = 1'b0;
    reg  [1:0]  vg1 = 2'd0, vg2 = 2'd0;
    always @(posedge nclk) begin
        vg1 <= vid[6:5]; vg2 <= vg1;
        s_tick <= (au_n == 9'd447);
        if (au_n == 9'd447) s_dac <= au_acc[24:9];
    end
    orphan_i2s_out u_i2s (.clk(nclk), .tick(s_tick), .sample(s_dac), .gain(vg2), .bck(i2s[2]), .lck(i2s[1]), .din(i2s[0]));
    always @(posedge nclk) if (au_we) au[au_wa] <= au_wd;
    reg [31:0] auq = 32'd0;
    always @(posedge clk) auq <= au[au_rd];
    assign level = lvl[14:7];

    // ---------------------------------------------------------------- console -> bus: gray-coded counters
    function [15:0] g16(input [15:0] b); g16 = b ^ (b >> 1); endfunction
    function [15:0] b16(input [15:0] g); integer i; begin b16[15] = g[15];
        for (i = 14; i >= 0; i = i - 1) b16[i] = b16[i + 1] ^ g[i]; end endfunction
    reg [15:0] fr_g = 0, aw_g = 0, sw_g = 0;
    always @(posedge nclk) begin fr_g <= g16(frames); aw_g <= g16({5'd0, au_wa}); sw_g <= g16(swaps); end
    reg [15:0] fr_s1 = 0, fr_s2 = 0, aw_s1 = 0, aw_s2 = 0, sw_s1 = 0, sw_s2 = 0;
    reg ack_s1 = 0, ack_s2 = 0, frz_s1 = 0, frz_s2 = 0;
    always @(posedge clk) begin
        fr_s1 <= fr_g; fr_s2 <= fr_s1; aw_s1 <= aw_g; aw_s2 <= aw_s1; sw_s1 <= sw_g; sw_s2 <= sw_s1;
        frz_s1 <= frozen; frz_s2 <= frz_s1;
    end
    wire [15:0] fr_b = b16(fr_s2), aw_b = b16(aw_s2), sw_b = b16(sw_s2);
    // slow-changing console values, read as they are (they stand still for a whole frame or longer)
    reg pa_s1 = 0, pa_s2 = 0, cl_s1 = 0, cl_s2 = 0, fb_s1 = 0, fb_s2 = 0;
    always @(posedge clk) begin pa_s1 <= probe_ack; pa_s2 <= pa_s1; cl_s1 <= clean; cl_s2 <= cl_s1;
                                fb_s1 <= (fst != F_IDLE); fb_s2 <= fb_s1; end
    // page table writes (bus clock; the console is held while main.py writes it)
    reg        pt_we = 1'b0;
    reg [8:0]  pt_wa = 9'd0;
    reg [19:0] pt_wd = 20'd0;
    always @(posedge clk) if (pt_we) pt[pt_wa] <= pt_wd;

    // ---------------------------------------------------------------- registers
    always @(posedge clk) begin
        pt_we <= 1'b0;
        if (!rstn) begin ctrl <= 3'd0; vid <= 8'd0; hw_enable <= 1'b0; hw_port1 <= 4'd1; hw_port2 <= 4'd2; hw_never <= 9'h000; end
        else if (bus_we && sel && !idx[9]) begin
            case (idx)
                10'd0: ctrl <= bus_wdata[2:0];
                10'd1: pads <= bus_wdata[15:0];
                10'd2: mapper_flags <= bus_wdata;
                10'd4: fb_rd <= bus_wdata[13:0];
                10'd5: au_rd <= bus_wdata[10:0];
                10'd9: begin hw_enable <= bus_wdata[0];
                             hw_port1 <= (bus_wdata[7:4] >= 4'd1 && bus_wdata[7:4] <= 4'd9) ? bus_wdata[7:4] : 4'd1;
                             hw_port2 <= (bus_wdata[11:8] >= 4'd1 && bus_wdata[11:8] <= 4'd9) ? bus_wdata[11:8] : 4'd2; end
                10'd11: hw_never <= bus_wdata[8:0];
                10'd23: vid <= bus_wdata[7:0];
                10'd13: ptw <= bus_wdata[8:0];
                10'd14: begin pt_we <= 1'b1; pt_wa <= ptw; pt_wd <= bus_wdata[19:0]; ptw <= ptw + 1'b1; end
                10'd15: begin probe_off <= bus_wdata[20:0]; probe_req <= ~probe_req; end
                default: ;
            endcase
        end
        if (bus_re) begin
            if (!sel) bus_rdata <= 32'd0;
            else if (idx[9:8] == 2'b10) begin bus_rdata <= {2'b00, fbq}; fb_rd <= (fb_rd == 14'd12287) ? 14'd0 : fb_rd + 1'b1; end
            else if (idx[9:8] == 2'b11) begin bus_rdata <= auq; au_rd <= au_rd + 1'b1; end
            else case (idx)
                10'd0: bus_rdata <= {29'd0, ctrl};
                10'd1: bus_rdata <= {16'd0, pads};
                10'd2: bus_rdata <= mapper_flags;
                10'd3: bus_rdata <= 32'd0;
                10'd6: bus_rdata <= {3'd0, frz_s2, aw_b[11:0], fr_b};
                10'd7: bus_rdata <= 32'h4E455332;                 // "NES2"
                10'd8: bus_rdata <= {16'd0, lvl};
                10'd9: bus_rdata <= {7'd0, hw_enable, 6'd0, hw_drive, hw_pads};
                10'd10: bus_rdata <= {24'd0, hw_port2, hw_port1};
                10'd11: bus_rdata <= {23'd0, hw_never};
                10'd12: bus_rdata <= {14'd0, rb_s2, ha_s2, sw_b};
                10'd15: bus_rdata <= {31'd0, pa_s2};
                10'd16: bus_rdata <= probe_q[31:0];
                10'd17: bus_rdata <= probe_q[63:32];
                10'd18: bus_rdata <= {30'd0, fb_s2, cl_s2};
                10'd19: bus_rdata <= {ml_prg, ml_all};
                10'd20: bus_rdata <= {8'd0, stl};
                10'd21: bus_rdata <= errors;
                10'd22: bus_rdata <= total;
                10'd23: bus_rdata <= {24'd0, vid};
                10'd24: bus_rdata <= 32'h56474131;                 // "VGA1"
                10'd25: bus_rdata <= {late, debt};
                default: bus_rdata <= 32'd0;
            endcase
        end
    end
endmodule
