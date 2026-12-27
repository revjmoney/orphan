// [orphan] H4SHR-CH3KR hashrd: fan modes. The curve runs the fan until someone moves VIZOR's FAN slider (it writes
// orphan_fan's DUTY register); then the slider rules until the page's CURVE button. While the curve rules, hashrd
// writes the curve's duty into DUTY so the slider shows what the fan really does.
// Copyright (C) 2026 Rev. J. Money / JMSCNC.COM, makers of RotatoCAM. [Rev. J. Money - 2026] GPL-3.0-or-later.
#pragma once
#include <algorithm>

struct FanFollow {
    int seen = -1;                                 // DUTY as hashrd last saw or wrote it
    bool moved(int duty) {                         // true when DUTY changed behind hashrd's back (a slider move)
        bool m = seen >= 0 && duty != seen;
        seen = duty;
        return m;
    }
    void mirror(int duty) { seen = duty; }         // hashrd wrote DUTY itself
};

// Manual never cooks a board (2026-12-26: slider at 10 %, J6 hit its 86 C cut 4 min later and the heater sat a board
// short for 3 h). Up to GUARD_LO the slider rules; above it the fan rises to 100 % at GUARD_HI, under both board cuts.
constexpr int GUARD_LO = 75, GUARD_HI = 84;
inline int fan_guard(int slider, int hottest_c) {
    if (hottest_c <= GUARD_LO) return slider;
    int need = hottest_c >= GUARD_HI ? 100 : 20 + (hottest_c - GUARD_LO) * 80 / (GUARD_HI - GUARD_LO);
    return std::max(slider, need);
}

inline bool fan_curve_ok(int lo_c, int hi_c) { return lo_c >= 20 && hi_c <= 90 && hi_c >= lo_c + 5; }
