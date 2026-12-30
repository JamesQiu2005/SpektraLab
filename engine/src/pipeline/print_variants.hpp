// print_variants.hpp -- the block `print_direct.cpp` and `print_variants.cpp` fill for
// `shaders/print_variants.h`: what a print may ask for beyond the plain one.
#pragma once
#include <cstdint>

namespace spk {

// Every field four bytes, as there.
struct PrintVariants {
    uint32_t edr, hdr;
    float white, trustWhite;
    float edrP[8];
    float hdrT[6], hdrScale;
    uint32_t maskW, maskH;
    float maskP[7];
};

}  // namespace spk
