// setup_cache.hpp -- the two expensive setup products, kept across rebuilds.
//
// This is a port of three caches on the Python side that the first pass of
// RFC-014 missed, and missing them is felt rather than merely inefficient:
//
//     utils/fused_gamut_cam16._SETUP_CACHE
//     utils/gamut_compression._OUTPUT_CMAX_CACHE
//     runtime/services/spectral_lut_compute.SpectralLUTService.filming_tc_lut_memory
//
// Why it matters. Any parameter outside `LIVE_MUTABLE` rebuilds the pipeline
// -- twelve of the print-layer fields alone, which is most of the right-hand
// panel -- and a rebuild was re-deriving both of these from scratch:
//
//     the CAM16 C_max table   64 x 720 cells x 18 bisections, each running a
//                             full CAM16 inverse: ~830,000 inversions
//     the Hanatos tc_lut      a 192 x 192 x 81 contraction, plus a
//                             192 x 192 ray-polygon remap when input gamut
//                             compression is on (it is, by default)
//
// Measured at 160 ms (-O2) and 250 ms (-O0, which is what Xcode's Debug
// configuration compiles) on every such slider. Neither product depends on
// anything the slider changed.
//
// Both are keyed on exactly what they depend on, so a key collision is a wrong
// picture rather than a slow one -- which is why the tc_lut's key folds in the
// sensitivity itself (that is where the camera's UV/IR cut lands) rather than
// just the stock name.
#pragma once
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "blob.hpp"
#include "cam16.hpp"
#include "colour.hpp"
#include "gpu/gpu.hpp"
#include "hanatos.hpp"
#include "minilab.hpp"
#include "params.hpp"
#include "profile.hpp"

namespace spk {

class SetupCache {
public:
    // Set once before this engine is published to callers.
    bool set_resources_dir(const std::string& dir, std::string& error) {
        cam16_baked_dir_ = dir + "/cam16";
        // On every backend since spk_minilab was ported to Vulkan: off Apple the catalog was never
        // read, so every lookup found no table and the catalogued pairs printed optically.
        return minilab_.init(dir, error);
    }
    const MinilabCatalog& minilab() const { return minilab_; }
    // The CAM16-UCS setup for one output colourspace, table included. Depends
    // on the colourspace and nothing else -- the knee and the lightness
    // compression are per-render constants the kernel reads separately.
    bool cam16(const Colour& colour, const std::string& output_color_space,
               const Cam16Setup*& out, std::string& error);

    // The spectral upsampling LUT. `out` points into the cache and stays
    // valid until this cache is destroyed.
    bool tc_lut(const Colour& colour, const Blob& blob, const Profile& film,
                const SettingsParams& settings, const GamutCompressSpec& compress,
                const Vec& sensitivity, const Vec*& out, size_t& side, std::string& error);

    // Tables a pass reads that were themselves made on the device (`print_direct.cpp`), by the bytes
    // of everything they were made from. Bounded; `drop_device` before the `Gpu` goes, because a
    // handle releases through it.
    gpu::BufferRef device_table(const std::string& key) {
        std::lock_guard<std::mutex> guard(lock_);
        auto it = device_.find(key);
        if (it == device_.end()) return {};
        it->second.used = ++device_clock_;
        return it->second.table;
    }
    void keep_device_table(const std::string& key, const gpu::BufferRef& table, size_t bytes) {
        std::lock_guard<std::mutex> guard(lock_);
        // The one longest unread goes first. All of them went until 2026-12-27, and a couplers slider, whose
        // every step is a curve and a grain of its own, made the print's tables again each few steps.
        while (!device_.empty() && device_bytes_ + bytes > kMaxDeviceBytes) {
            auto old = device_.begin();
            for (auto it = device_.begin(); it != device_.end(); ++it) if (it->second.used < old->second.used) old = it;
            device_bytes_ -= old->second.bytes;
            device_.erase(old);
        }
        Table& at = device_[key];
        device_bytes_ += bytes - at.bytes;
        at = {table, bytes, ++device_clock_};
    }
    // A minilab pair's table, once it is on the device (`device_table`, under the same key): what is
    // read of it besides its values. The file was opened, read and hashed at every rebuild -- 5.6 of
    // the 5.8 ms a tick of any film slider spent before its first pixel (2026-12-23).
    struct MinilabHeld { uint32_t side = 0; float lo[3] = {}, inv_span[3] = {}, least = 0, most = 0; };
    bool minilab_held(const std::string& key, MinilabHeld& out) {
        std::lock_guard<std::mutex> guard(lock_);
        const auto it = minilab_held_.find(key);
        if (it == minilab_held_.end()) return false;
        out = it->second;
        return true;
    }
    void keep_minilab(const std::string& key, const MinilabHeld& held) { std::lock_guard<std::mutex> guard(lock_); minilab_held_[key] = held; }

    // A line of the film's edge print as the canvas takes it (`Pipeline::overscan_imprints`), by everything it was
    // drawn from: 11 ms of type and softening at 45 MP that a tick of any film slider did again. Beside the tables and
    // not among them: at that size it is a quarter of their room, and what does not fit there empties it.
    struct HeldMask { int x = 0, y = 0, w = 0, h = 0; gpu::BufferRef mask; };
    bool ink(const std::string& key, std::vector<HeldMask>& out) {
        std::lock_guard<std::mutex> guard(lock_);
        const auto it = ink_.find(key);
        if (it == ink_.end()) return false;
        out = it->second;
        return true;
    }
    void keep_ink(const std::string& key, const std::vector<HeldMask>& masks, size_t bytes) {
        std::lock_guard<std::mutex> guard(lock_);
        if (ink_bytes_ + bytes > kMaxInkBytes) { ink_.clear(); ink_bytes_ = 0; }
        if (bytes > kMaxInkBytes) return;
        ink_[key] = masks;
        ink_bytes_ += bytes;
    }

    // The film's exposure with its halation, as `film_direct` left it: the last session's that was moving a
    // slider past it, and one for the whole engine: a
    // preview's 60 MB, or a 1:1 region of 45 MP's 193. `key` is everything it was made from.
    static constexpr size_t kMaxExposedBytes = 224u << 20;
    // `bounces`: the half-size sum it is still owed, where it is. `packed`: 8 bytes a pixel, `spk_pack`'s.
    struct Exposed { gpu::BufferRef plane, bounces; };
    Exposed exposed(const std::string& key) {
        std::lock_guard<std::mutex> guard(lock_);
        return key == exposed_key_ ? exposed_ : Exposed{};
    }
    void keep_exposed(const std::string& owner, const std::string& key, const Exposed& planes) {
        std::lock_guard<std::mutex> guard(lock_);
        exposed_owner_ = owner; exposed_key_ = key; exposed_ = planes;
    }
    void release_exposed(const std::string& owner = "") {        // "": whoever's
        std::lock_guard<std::mutex> guard(lock_);
        if (owner.empty() || owner == exposed_owner_) { exposed_owner_.clear(); exposed_key_.clear(); exposed_ = Exposed{}; }
    }

    size_t device_bytes() { std::lock_guard<std::mutex> guard(lock_); return device_bytes_ + ink_bytes_; }
    void drop_device() {
        std::lock_guard<std::mutex> guard(lock_);
        device_.clear(); device_bytes_ = 0;
        ink_.clear(); ink_bytes_ = 0;
        exposed_owner_.clear(); exposed_key_.clear(); exposed_ = Exposed{};
    }

    // For `capabilities`, and for anyone wondering whether a slider was slow
    // because of a miss.
    struct Stats { size_t cam16_entries = 0, lut_entries = 0, hits = 0, misses = 0; };
    Stats stats() const;

private:
    // Four is a user switching between a few stocks; each entry is 884 kB.
    // The Python service keeps exactly one, which makes an A/B between two
    // stocks pay the rebuild every time.
    static constexpr size_t kMaxLuts = 4;

    struct LutEntry {
        std::string key;
        Vec lut;
        size_t side = 0;
    };

    static constexpr size_t kMaxDeviceBytes = size_t(80) << 20;
    struct Table { gpu::BufferRef table; size_t bytes = 0; uint64_t used = 0; };
    std::unordered_map<std::string, Table> device_;
    uint64_t device_clock_ = 0;
    size_t device_bytes_ = 0;
    static constexpr size_t kMaxInkBytes = size_t(32) << 20;
    std::unordered_map<std::string, std::vector<HeldMask>> ink_;
    size_t ink_bytes_ = 0;
    std::string exposed_owner_, exposed_key_;
    Exposed exposed_;
    std::unordered_map<std::string, MinilabHeld> minilab_held_;
    MinilabCatalog minilab_;
    std::string cam16_baked_dir_;
    mutable std::mutex lock_;
    std::unordered_map<std::string, Cam16Setup> cam16_;
    std::vector<LutEntry> luts_;      // most recently used first
    mutable size_t hits_ = 0, misses_ = 0;
};

}  // namespace spk
