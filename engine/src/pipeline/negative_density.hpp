#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

namespace spk {

// The B&W profiles weight each of the three developed layers by 1/3 at
// every wavelength. This measures their contribution above the film base.
// Read only the requested spans, in float elements, even on a full negative.
template<class Read>
bool density_mean(uint32_t width, uint32_t height, double x, double y, uint32_t radius,
                  Read read, double& mean) {
    constexpr uint32_t limit = 32;
    if (!width || !height || !(x >= 0 && x <= 1 && y >= 0 && y <= 1) || radius > limit)
        return false;
    const size_t cx = std::min(size_t(x * width), size_t(width - 1));
    const size_t cy = std::min(size_t(y * height), size_t(height - 1));
    const size_t left = cx > radius ? cx - radius : 0;
    const size_t top = cy > radius ? cy - radius : 0;
    const size_t right = std::min(size_t(width), cx + radius + 1);
    const size_t bottom = std::min(size_t(height), cy + radius + 1);
    const size_t count = (right - left) * 3;
    float row[(2 * limit + 1) * 3];
    double sum = 0;
    for (size_t j = top; j < bottom; ++j) {
        if (!read((j * width + left) * 3, count, row)) return false;
        for (size_t i = 0; i < count; ++i) sum += row[i];
    }
    if (!std::isfinite(sum)) return false;
    mean = sum / double(count * (bottom - top));
    return true;
}

}  // namespace spk
