// Pair-specific log-positive -> paper-density tables. This is a print transform,
// not a replacement for the measured film or paper material data.
#pragma once
#include "json.hpp"
#include <cstdint>
#include <string>
#include <vector>

namespace spk {

// The toe guard (2026-11-20). A table is indexed by the film's recovered log-positive, and the
// film's base lands on its first lattice point -- the corner the calibration knew least about.
// Measured on the Portra 400 / Portra Endura table: one cell off the neutral axis there moves the
// paper's density by 0.33 (0.04 everywhere the table is smooth), and trilinear interpolation
// carries that onto the axis itself between lattice points. Through the shipping dylib that was:
//   - a grey ramp that is not monotone below -4 EV (12.7, 12.9, 14.2, 13.1, 13.4, 13.0 of 255
//     from -8 to -4.5 EV; the optical print: 12.26 rising to 12.89);
//   - every warm or green shadow from -6.5 to -3 EV on one lifted, flat, partly inverted shelf
//     (skin 15.5 ... 18.0 ... 17.6 of 255, while a neutral at the same exposures is 12.9 ... 14.6);
//   - the film's base grain printed at 2.1 of 255 on black, 13 times the optical print's 0.16,
//     because a single developed grain is a 3-cell step off the axis in one channel.
// Where all three layers sit in the toe the film recorded no colour for a table to place
// (AGENTS.md trap 31), so there the paper prints the negative itself: the pair's own optical
// print, which the table already equals on a grey from -4 EV up (within 0.1 of 255). The weight
// is a smoothstep on the mean of the three log-positives, in density over the film's base (the
// positive is density over Cineon's 0.6): the optical print alone below `Lo` -- 0.09, the ISO
// speed point's 0.1 over base and fog -- and the table alone, to the bit, above `Hi`.
// With it: every ramp of the ten measured is monotone, a grey's grain on black is 0.16, and no
// colour at or above -2 EV moves by a 16-bit code (most not above -3.25; a red that exposes one
// layer is the last to leave, 0.35 of 255 at -2.5 EV, toward the optical print's more saturated
// red). Narrower windows (0.05 .. 0.15, 0.06 .. 0.20) leave the shelf's upper end and a 0.1
// inversion in skin and yellow. `engine/tests/minilab_toe_checks.py` holds these bars.
// Not a property of the profiles and not an edit to the table: the print stage owns it.
constexpr double kMinilabToeDensityLo = 0.09;
constexpr double kMinilabToeDensityHi = 0.24;

struct MinilabTable {
    uint32_t side = 0;
    float lo[3]{}, inv_span[3]{};
    std::vector<float> values;
};

class MinilabCatalog {
public:
    bool init(const std::string& resources_dir, std::string& error);
    // Unsupported pairs remain on their existing optical path. A listed pair
    // with missing/corrupt resources is an error, never an optical substitution.
    bool load(const std::string& film, const std::string& paper, const std::string& space,
              MinilabTable& table, std::string& error) const;
private:
    std::string resources_dir_;
    Json index_;
};
} // namespace spk
