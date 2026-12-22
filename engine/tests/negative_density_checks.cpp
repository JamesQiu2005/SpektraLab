// A known interleaved plane, independent of Metal, the print and the scanner.
#include "negative_density.hpp"
#include <cassert>
#include <limits>
#include <algorithm>

int main() {
    float plane[] = { -1,0,1, 1,2,3, 3,4,5, 5,6,7, 7,8,9, 9,10,11 };
    auto read = [&](size_t start, size_t count, float* dest) {
        assert(start + count <= 18);
        std::copy_n(plane + start, count, dest);
        return true;
    };
    double a, b;
    assert(spk::density_mean(3, 2, 0, 0, 1, read, a) && a == 4);
    assert(spk::density_mean(3, 2, 1, 1, 1, read, b) && b == 6);
    assert(b - a == 2);
    assert(spk::density_mean(3, 2, .5, 0, 0, read, a) && a == 2);
    assert(spk::density_mean(3, 2, .5, .5, 32, read, b) && b == 5);
    assert(!spk::density_mean(0, 2, 0, 0, 1, read, a));
    assert(!spk::density_mean(3, 2, -.1, .5, 1, read, a));
    assert(!spk::density_mean(3, 2, .5, 1.1, 1, read, a));
    assert(!spk::density_mean(3, 2, .5, .5, 33, read, a));
    plane[1] = std::numeric_limits<float>::quiet_NaN();
    assert(!spk::density_mean(3, 2, plane[1], .5, 1, read, a));
    assert(!spk::density_mean(3, 2, 0, 0, 0, read, a));
    assert(!spk::density_mean(3, 2, 1, 1, 0, [](size_t, size_t, float*) { return false; }, b));
}
