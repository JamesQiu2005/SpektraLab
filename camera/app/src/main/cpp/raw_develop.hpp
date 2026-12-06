// SPDX-License-Identifier: GPL-3.0-or-later
// Develop Camera's RAW path: Camera2 Bayer data and that frame's corrections -> linear ProPhoto RGB for Develop's
// engine. Pure C++ (no JNI), so it can be tested on a desktop against DNGs from the phone.
#pragma once
#include <cstdint>
#include <utility>
#include <string>
#include <vector>

// One more RAW frame of a burst (raw_burst.cpp): uint16 Bayer samples of a window of the sensor, (ox, oy) its
// top-left on the full sensor (even, so the CFA phase is the full frame's), w x h sites, rowStride bytes per row.
// Its levels, white balance, shading and colour are the burst's first frame's (same exposure, AE/AWB held).
struct BurstFrame {
    const uint8_t* base = nullptr;
    int ox = 0, oy = 0, w = 0, h = 0, rowStride = 0;
};

struct RawInput {
    const uint8_t* base = nullptr;   // uint16 Bayer samples
    int w = 0, h = 0, rowStride = 0, cfa = 0;
    std::vector<float> black;        // 4, 2x2 position order (row * 2 + column)
    float white = 1023;
    std::vector<float> neutral;      // 3
    std::vector<float> fwd;          // 9, white-balanced camera RGB -> XYZ D50, row-major
    std::vector<float> shading;      // gw x gh x 4 (R, G even, G odd, B), or empty
    int gw = 0, gh = 0;
    std::vector<float> dist;         // k1 k2 k3 p1 p2, or empty
    std::vector<float> intr;         // fx fy cx cy s, or empty
    float cropAspect = 0;
    // A virtual lens (a 35 or 50 from a wider one): only the centre 1/zoom of the (aspect-cropped) frame is kept.
    float zoom = 1;
    int maxPixels = 0;
    float targetMedian = 0;          // >0: scale so the median luminance is this (linear)
    // The app's film meter: the viewfinder showed (preview linear) x gain. With previewMedian (the preview's
    // median luminance at the shot) the RAW is scaled by gain x previewMedian / (its own median), so the picture
    // has the brightness the viewfinder showed. Takes precedence over targetMedian.
    float gain = 0;
    float previewMedian = 0;
    // Sensor noise cleanup (Settings, off by default): this frame's noise model, Camera2's SENSOR_NOISE_PROFILE as
    // 8 floats, (S, O) for each 2x2 position (row * 2 + column), where a site's noise is sqrt(S x + O) for x its
    // signal from black (0) to white (1). Empty = no cleanup.
    std::vector<float> noise;
    // Settings > Remove hot pixels: the sensor's hot pixels (find_hot_pixels) replaced from their neighbours before
    // anything else reads the mosaic. Off: RAW frames developed exactly as before.
    bool hotPixels = false;
    // The burst path only: the frames after this one (this one, the whole sensor, is the reference), and this
    // frame's noise model whether or not Settings cleans noise (the merge uses it to tell motion from noise).
    std::vector<BurstFrame> burst;
    std::vector<float> burstNoise;
};

// Multi-frame super-resolution for a virtual lens (raw_burst.cpp): the reference frame (this RawInput) and
// in.burst, aligned tile by tile and merged straight from their Bayer samples onto a grid up to 2x finer than
// the sensor's (kernel regression, which demosaics too), moving things taken from the reference only. Then as
// raw_to_prophoto: colour, the lens straightened, the crop, the exposure. Same output, same errors.
std::vector<float> raw_burst_to_prophoto(const RawInput& in, int& ow, int& oh, std::string& error);

// Hot pixels: sites that read far above everything around them whatever the light, a fixed property of the
// sensor. Camera2's RAW is before the ISP's defect correction, so they are in every frame; in a dark scene the
// meter's gain (up to 64x) lifts them into red, green or white specks once demosaiced (2026-12-05, the 104 mm
// indoors at night). A site is hot when it is above all 8 same-colour neighbours (2 apart) by more than their
// spread and the frame's noise allow, and the 4 sites touching it are not lit more than the ring beyond them:
// light from the scene always spreads over several sites (the lens), a hot pixel never does.
struct HotPixels {
    int w = 0, h = 0;
    std::vector<uint8_t> mask;   // w x h, 1 at a hot site; empty when none were found
    size_t count = 0;
    bool at(int x, int y) const {
        return !mask.empty() && x >= 0 && y >= 0 && x < w && y < h && mask[size_t(y) * w + x] != 0;
    }
};
// The sensor's hot pixels in one frame: base is uint16 Bayer samples, w x h sites, rowStride bytes per row;
// black 4 levels in 2x2 position order.
HotPixels find_hot_pixels(const uint8_t* base, int w, int h, int rowStride, const std::vector<float>& black);

// The value for a hot site (x, y) in sensor sites: the median of its same-colour neighbours (2 apart) that are
// not hot themselves and that sample(xx, yy, out) can read (false off its frame); its own value if none.
template <class Sample>
float hot_pixel_fill(const HotPixels& hot, int x, int y, Sample sample) {
    float v[8];
    int n = 0;
    for (int dy = -2; dy <= 2; dy += 2)
        for (int dx = -2; dx <= 2; dx += 2) {
            float s;
            if ((dx || dy) && !hot.at(x + dx, y + dy) && sample(x + dx, y + dy, s)) v[n++] = s;
        }
    if (n == 0) {
        float s = 0;
        sample(x, y, s);
        return s;
    }
    for (int i = 1; i < n; ++i)   // at most 8: insertion sort
        for (int j = i; j > 0 && v[j - 1] > v[j]; --j) std::swap(v[j - 1], v[j]);
    return (n & 1) ? v[n / 2] : 0.5f * (v[n / 2 - 1] + v[n / 2]);
}

// The cleanup on its own (exposed for the desktop test): `m` holds the mosaic's signals from black (0) to white (1),
// +infinity at saturated sites, which are left alone and never used. Each site becomes an average of the nearby
// sites of its own colour whose (lightly smoothed) signal is within this frame's noise of its own, so noise goes
// and edges and anything brighter or darker than noise stay. An average of sensor values: brightness unchanged.
// `amount` 0..1: how far each site moves to that average (the rest of its own noise stays).
void clean_sensor_noise(std::vector<float>& m, int w, int h, const std::vector<float>& noise, float amount);

// Returns the frame as linear ProPhoto RGB (ow x oh x 3), or an empty vector with [error] set.
std::vector<float> raw_to_prophoto(const RawInput& in, int& ow, int& oh, std::string& error);

// Linear ProPhoto (D50) -> sRGB (D65, Bradford), encoded, into RGBA8 rows (for the quick version).
void prophoto_to_srgb8(const float* px, int w, int h, uint8_t* rgba, int strideBytes);
