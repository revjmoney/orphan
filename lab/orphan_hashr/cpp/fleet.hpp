// [orphan] H4SHR-CH3KR hashrd: the rules for up to three boards at once (chains on J6, J7, J8 in this bitstream):
// which plug may power on, which board a command means, what the fan follows, and whether the shared GO line may
// switch off. Pure logic so it can be tested without hardware. Copyright (C) 2026 Rev. J. Money / JMSCNC.COM, makers of RotatoCAM.
// [Rev. J. Money - 2026] GPL-3.0-or-later.
#pragma once
#include <algorithm>
#include <string>
#include <vector>

struct BoardView {
    int header;                                    // 0..8 = J1..J9
    bool powered;                                  // DC-DC on, chips up
    bool off;                                      // fully off (not starting or stopping)
    int pcb_c, chip_c;                             // -1 = no reading
};

namespace fleet {
constexpr unsigned CHAIN_MASK = 0x0E0;             // the FPGA's CHAIN_MASK (hr_disp.v): J6, J7, J8
inline bool chain_on(int h) { return h >= 0 && h < 9 && (CHAIN_MASK >> h & 1); }
bool may_power_on(const std::vector<BoardView>& v, int h, std::string& why);
int pick(const std::vector<BoardView>& v, int want, std::string& why);   // want -1: the only powered board
int hottest(const std::vector<BoardView>& v);      // the hottest reading of any powered board, -1 none
bool others_on(const std::vector<BoardView>& v, int h);                  // another board not fully off
std::vector<int> off_targets(const std::vector<BoardView>& v, int want); // want -1: every board not off
std::string jname(int h);                          // "J6"

// START MINING ON ALL BOARDS (Rev, 2026-11-27): which boards to power on, at what, and which miners to start
constexpr double S9_VOLTS = 8.6;                   // an S9 with nothing saved: low and safe (board 2's daily setting)
constexpr int S9_MHZ = 300;
constexpr int L3_MHZ = 384;                        // an L3+ with nothing saved: stock clock
struct Plug { int header; bool plugged, chain; std::string kind; bool off; };      // kind "s9", "l3p" or "" (not picked)
struct Remembered { int header; double volts; int mhz; };                         // what it last powered on at
struct PowerStep { int header; std::string kind; double volts; int mhz; };
struct StartPlan { std::vector<PowerStep> power; bool sha = false, scrypt = false; std::vector<std::string> skipped; };
StartPlan start_plan(const std::vector<Plug>& plugs, const std::vector<Remembered>& mem);

// A running miner's boards follow what is powered: one that went off is let go (leave), one powered on later joins
// when join() takes it. Called only by the mining thread. (2026-11-29: an L3+ powered 31 s after mining started sat
// idle, and a board cut while mining kept its lock, so it could not power on again.)
template <class B, class Join, class Leave>
void follow_powered(std::vector<B*>& in, const std::vector<B*>& powered, Join join, Leave leave) {
    for (size_t i = 0; i < in.size();) {
        if (in[i]->powered()) { i++; continue; }
        B* b = in[i];
        in.erase(in.begin() + long(i));
        leave(b);
    }
    for (B* b : powered)
        if (std::find(in.begin(), in.end(), b) == in.end() && join(b)) in.push_back(b);
}
// set_all: every chip that is not OFF; when all of them are OFF, every chip (else the command would do nothing)
template <class Off>
std::vector<int> set_all_chips(int n, Off off) {
    std::vector<int> on, all;
    for (int i = 0; i < n; i++) { all.push_back(i); if (!off(i)) on.push_back(i); }
    return on.empty() ? all : on;
}
// what a clock command saves for START MINING: never "off" (it would replace the tuned clock by 0 MHz)
inline bool remember_clock(const std::string& cmd, bool off, int mhz) { return cmd == "set_all" && !off && mhz > 0; }
}
