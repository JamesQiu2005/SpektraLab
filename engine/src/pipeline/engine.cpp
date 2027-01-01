// engine.cpp -- the C ABI, and the session behind it.
//
// A port of `service/engine.RenderEngine` and `service/session.RenderSession`,
// with the transport deleted. What that deletion removes, concretely:
//
//   * a 364 MB uncompressed TIFF crossing the boundary on every `open`, in
//     each direction;
//   * `_write_rgba16`, which was 10 ms of a 30.6 ms reprint -- a third of it;
//   * JSON-RPC framing, a workspace directory, and every filename in it.
//
// What it keeps, deliberately: the method surface, the tier names, the
// reply shapes and the two version numbers. The frontend asks the same
// questions and gets the same answers (contract §2), which is what makes this
// a deletion rather than a rewrite.
//
// One thing the in-process boundary lets go of. The Python engine holds an LRU
// over whole sessions (RFC-013 §2) because the wire has no way to express a
// session's lifetime -- a session id is a string and the client may come back
// to it at any time. Here a session *is* a pointer the caller holds, so the
// caller's own retention is the cache, and `spk_session_release` is when it
// ends. The `session_cache` field stays in `capabilities` so the frontend's
// status bar keeps working; it reports the sessions currently open.
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>
#include <vector>

#include "spektralab/spk_engine.h"
#include "file_path.hpp"

#include "blob.hpp"
#include "colour.hpp"
#include "hdr_curves.hpp"
#include "image.hpp"
#include "json.hpp"
#include "latitude_fit.hpp"
#include "params.hpp"
#include "pipeline.hpp"
#include "disk_checkpoint.hpp"
#include "print_lut.hpp"
#include "setup_cache.hpp"
#ifndef __APPLE__
#include "windows_unported.hpp"
#endif

using namespace spk;

namespace {

#ifndef __APPLE__
constexpr const char* kRenderCore = "native-vulkan";
#else
constexpr const char* kRenderCore = "native-metal";
#endif

// API-SPEC §6's three tiers, by long edge in pixels. `live` targets the
// interaction budget for a print-side slider drag; `preview` is deliberately
// large enough to read grain and halation, which are invisible at contact
// sheet scale.
struct Tier {
    const char* name;
    uint32_t long_edge;   // 0 = the frame's own resolution
};
constexpr Tier kTiers[] = {{"live", 1600}, {"preview", 3400}, {"full", 0}};

// RFC-015 P.1: the auto-exposure meter's own resolution. Each tier used to
// meter its own image, so an export was exposed differently from the canvas
// the user approved (up to +0.069 EV of print luminance on real RAWs). The
// session meters once, on the frame downscaled to this long edge and taken
// through decode_input and geometry, and every tier applies that EV. Its own
// constant, so a tier change cannot move auto exposure; when the live tier is
// the same size its image is reused.
constexpr uint32_t kMeterLongEdge = 1600;
// The wire fields upstream of the auto-exposure node: the only ones that can
// change what it meters, so the only ones that re-meter. The film, exposure
// compensation and the method itself leave the cached meter valid.
// `parity_exposure.py` (c5) walks the whole schema to catch a missing one.
constexpr const char* kMeterKeyFields[] = {
    "input_color_space", "input_cctf_decoding",
    "geometry_crop_x", "geometry_crop_y", "geometry_crop_w", "geometry_crop_h",
    "geometry_rotation_deg", "geometry_quarter_turns", "geometry_flip_h", "geometry_flip_v",
};

// The hard cap on a frame's size, as a **pixel count** rather than a
// megapixel figure, because that is what memory scales with: the decoded
// frame, the engine's own copy of it and the three tier images are all linear
// in pixels, and a 3:1 panorama is three times a 1:1 frame at the same
// megapixels.
//
// 14204 x 10652 is the Phase One IQ4 150, and the user set it as the wall:
// "nobody will feed it anything larger". It was 60 MP before, which was a
// number inherited from the Python service (`spektrafilm/service/engine.py`,
// `MAX_MP`, added 2026-08-25) with nothing behind it — and it excluded a
// camera that shipped in 2022 (the A7R V decodes to 60.22 MP).
constexpr uint32_t kMaxFramePixels = 14204u * 10652u;   // 151,301,008 px

const Tier* find_tier(const char* name) {
    if (!name) return nullptr;
    for (const Tier& t : kTiers) if (std::strcmp(t.name, name) == 0) return &t;
    return nullptr;
}

// The `live` tier's long edge is a **session setting** (`io.preview_long_edge`)
// rather than the number in the table above: the app calls it the preview
// resolution and lets the user choose it. The table keeps the default, so a
// caller that never sends the field renders exactly what it always did, and
// the tier's *name* stays what the wire addresses (CONTRACT §1.2.3) -- only
// its size moves.
uint32_t tier_long_edge(const Params& params, const Tier& tier) {
    if (tier.long_edge == 0) return 0;   // `full`: the frame's own resolution
    if (std::strcmp(tier.name, "live") != 0) return tier.long_edge;
    return params.io.preview_long_edge > 0 ? static_cast<uint32_t>(params.io.preview_long_edge)
                                           : tier.long_edge;
}

std::string read_text_file(const std::string& path) {
    std::ifstream in(file_path(path), std::ios::binary);
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

// A per-thread error slot, so `spk_last_error` is meaningful when two threads
// render different tiers at once -- which the engine supports and the Python
// service's numba path never could.
thread_local std::string g_error;

char* dup_json(const Json& j) {
    const std::string text = j.dump();
    char* out = static_cast<char*>(std::malloc(text.size() + 1));
    if (out) std::memcpy(out, text.c_str(), text.size() + 1);
    return out;
}

uint32_t next_id() {
    static std::atomic<uint32_t> counter{1};
    return counter.fetch_add(1);
}

}  // namespace

// ---------------------------------------------------------------------------
// the session
// ---------------------------------------------------------------------------

/// The open-delta key that selects the product's defaults rather than the
/// reference's. Deliberately **not** a `params_schema` row: it picks a set of
/// defaults, it is an open-time decision, and adding a 42nd wire field would
/// put `parity_schema` in the position of reporting a divergence from the
/// Python oracle that is not one.
constexpr const char* kProductDefaultsKey = "product_defaults";

/// What "the product's defaults" means, in one place both `spk_open` and
/// `spk_set_params`'s stock rebuild call.
///
/// Today it is one field. It is a function anyway because the rebuild path has
/// to re-apply every one of them after `init_params` has reset the tree, and a
/// second field added to one site and not the other would show up as a print
/// that changes brightness the first time the user picks a different paper.
static void apply_product_defaults(Params& params, bool product_defaults) {
    if (!product_defaults) return;
    // SpektraLab has no "Print auto compensation" switch, so Camera Exp. Comp.
    // has to move the finished print rather than only the negative's placement
    // on the film curve.
    params.enlarger.print_exposure_compensation = false;
}

struct spk_session {
    spk_engine* engine = nullptr;
    std::string session_id;
    std::string last_light;   // what the last develop's exposure was made from (`negative_for`)
#ifdef __APPLE__
    std::string observed_prefix_key;
    bool checkpoint_after_grain_edit = false;
    ~spk_session() { DiskCheckpoint::shared().release(session_id); }
#endif

    // The source frame at its own resolution, **on the device**. A tier is
    // built from it lazily and a stock change re-renders from it, so it has to
    // be kept -- but keeping it on the host meant a full-frame copy at `open`
    // and a second upload per tier. At 24 MP that was 384 MB of each.
    //
    // `spk_open` is documented not to retain the caller's pointer, so exactly
    // one copy is unavoidable; this makes that copy the upload.
    Image source;
    bool device_input = false;

    Params params;
    std::unique_ptr<Pipeline> pipeline;

    // SpektraLab deliberately does not expose the reference GUI's
    // `print_exposure_compensation` switch. Its Camera Exp. Comp. therefore
    // has to move the finished print's brightness, rather than only moving
    // the negative on the film curve.
    //
    // The caller asks for it **by name**, with `product_defaults` in the open
    // delta (`kProductDefaultsKey`). It used to be inferred from whether the
    // delta happened to carry `preview_long_edge`, which was true of the app
    // and false of the parity clients — so it worked, but the product's colour
    // behaviour hung on the presence of an unrelated field. Moving the preview
    // resolution out of the open delta, which is an ordinary thing for a
    // frontend to do, would have silently restored the reference's
    // compensation and changed every print's brightness with nothing failing.
    bool product_defaults = false;

    // Per tier: the downscaled source, the cached negative, and the result.
    struct TierState {
        Image image;      // the source at this tier
        /// The long edge `image` was built at. Part of the cache key, because
        /// `io.preview_long_edge` is a session setting: a tier map keyed by
        /// name alone would hand back a 1600 px image after the user asked
        /// for 2560 and render the wrong size without failing.
        uint32_t image_long_edge = 0;
        Image negative;   // Tap.CMY_FILM
        bool has_negative = false;
        /// A retired negative's plane, for the next film run to write into
        /// (`retire_negative`). Never read: its pixels are the old picture's.
        Image spare;
        /// RFC-032 §27: the frame `negative`'s film canvas was laid out for,
        /// so a reprint can lay it out again. Zero without overscan.
        uint32_t overscan_frame_w = 0, overscan_frame_h = 0;
        std::optional<double> applied_ev;   // what the node applied to `negative`
        /// API-SPEC §21.5-§21.6 (the owner 2026-11-10): `image`
        /// through the lens -- the diffusion filter and the aberrations, a
        /// pass on the source before the film chain (`Pipeline::lens_source`)
        /// -- and the lens fields it was made with (`lens_key`). Every develop,
        /// reprint and strip of this tier reads it; empty while the lens is
        /// off. The full tier's is file-backed, as the source is.
        Image lensed;
        std::string lens_key;
    };
    std::unordered_map<std::string, TierState> tiers;

    // The frame's one auto-exposure meter, all seven methods (RFC-015 P.1),
    // valid while the upstream fields in `key` are unchanged.
    struct Meter {
        bool valid = false;
        std::string key;
        ExposureEvs evs;
    } meter;

    // RFC-023: the medium probe and the scene statistic behind
    // `spk_scene_latitude`, each kept until something it read changes. The
    // medium is a render of a neutral ramp (§8.1), so it is worth keeping;
    // the scene is one read-back of the meter's frame.
    struct SceneLatitude {
        std::string medium_key, scene_key;
        slm::Medium medium;
        slm::SceneStats scene;
        // RFC-051: the scene after the transform the render applies before
        // the film (Scene Placement's committed curve, the Decode curve), on
        // `scene`'s bins. Read with the scene, keyed with it and the
        // transform; `curved_present` is false when there is no transform.
        bool curved_present = false;
        std::vector<double> curved_histogram;
        std::array<std::vector<double>, 3> curved_channel_histogram;
    } scene_latitude;

    // `spk_session_hdr_curve` (PRD/HDR-PORT-PLAN D1): the replies already
    // made, keyed on the medium's own key (above) plus everything else the
    // curve reads -- Exp. Comp.'s shift of the axis, the headroom, the clip.
    // A handful at most (the canvas asks at one H, an export at the same), so
    // the map is simply dropped when it grows past a few.
    std::unordered_map<std::string, std::string> hdr_curves;

    // RFC-024: the last field `spk_contrast_mask_field` returned. The caller's
    // pointer is into this, valid until the next call on the session.
    std::vector<float> mask_field;

    // RFC-052 §6.4: the scene layers `spk_set_scene_layers` handed over -- the
    // planes (the host's buffers, retained), the gains, the matrix to S and the
    // stamp the wire must name. Replaced whole by the next call, never edited;
    // null before the first. Handed to the pipeline before every film run.
    std::shared_ptr<const SceneLayerSet> scene_layers;

    // API-SPEC §26: the source is a rectangle of a larger frame (`spk_set_region`), and the session renders the
    // region's picture at the full tier alone.
    std::optional<Pipeline::Region> region;

    std::mutex lock;
    Progress progress;
};

// ---------------------------------------------------------------------------
// the engine
// ---------------------------------------------------------------------------

struct spk_engine {
    std::string resources_dir;
    Blob blob;
    Colour colour;
    gpu::Gpu* gpu = nullptr;
    Json neutral_filters;
    // The eight baked print+scan LUTs, loaded lazily and kept: `print_lut.hpp`
    // for what they are and what they deliberately leave out.
    PrintLutLibrary print_luts;
    // One device copy per stock, alongside the host table. Flipping between
    // stocks is the whole point of this path, so re-uploading 431 kB on every
    // flip would be paying for the thing the LUT exists to avoid.
    std::unordered_map<std::string, gpu::BufferRef> print_lut_buffers;
    // The C_max tables `spk_output_transform` hands out, one per destination
    // colour space, as the float32 the caller's kernel reads.
    //
    // Kept here rather than in the `SetupCache` because the cache holds them
    // in float64 -- the bisection needs it -- and because the ABI promises a
    // pointer that stays good for the engine's lifetime. `unordered_map` is
    // node-based, so a pointer into a value survives every later insert; the
    // same property `print_lut_buffers` relies on.
    std::unordered_map<std::string, std::vector<float>> cam16_cmax_f32;
    // Shared by every pipeline this engine builds, which is the point: a
    // slider outside LIVE_MUTABLE rebuilds the pipeline, and neither of these
    // depends on what the slider changed.
    SetupCache setup_cache;
    std::string math_mode;
    std::string cached_capabilities;
    std::string cached_schema;
    std::string cached_memory_report;
    std::vector<spk_session*> sessions;
    // RFC-020 §3.1: the frame the pool's buffers were made for. A pool is a
    // set of planes of *some* frame, and this is what says whether the frame
    // being opened is that one. Guarded by `lock`, like `sessions`.
    bool pool_frame_valid = false;
    uint32_t pool_frame_w = 0, pool_frame_h = 0;
    std::mutex lock;

    ~spk_engine() {
        // Before `delete gpu`, and that ordering is the whole of this
        // destructor. A `BufferRef` releases through the `Gpu` it was
        // allocated from, and members are destroyed *after* the destructor
        // body -- so leaving the cached LUT tables to be cleaned up
        // implicitly called `release` on a deleted backend. It segfaulted at
        // process exit, after every parity case had already passed and been
        // printed, which is exactly the shape of failure a harness does not
        // see.
        print_lut_buffers.clear();
        setup_cache.drop_device();
        delete gpu;
    }

    Json capabilities_json() {
        Json backend = Json::object();
        backend.set("spectral", Json(std::string("native")));
        backend.set("gpu", Json(gpu ? gpu->device_name() : std::string("none")));
        backend.set("gpu_available", Json(gpu != nullptr));
        backend.set("working_precision", Json(std::string("float32")));
        // Contract §6 / RFC-014 §5.1 trap 6: what the engine *loaded*, not
        // what the process could reach. `render_core` was a probe of
        // availability, and that hid a session silently demoted to the CPU
        // while capabilities still said metal.
        backend.set("render_core", Json(std::string(kRenderCore)));
        backend.set("host", Json(std::string("native")));
        backend.set("math_mode", Json(math_mode));
#ifndef __APPLE__
        // These upstream effects still require kernels or Apple services that
        // have not been ported. Defaults stay usable; explicit requests fail.
        Json unported = Json::array();
        // Every effect renders on Vulkan (scan_hdr was the last, 2026-11-19); on Windows the film edge and
        // the date wait for fonts (edge_raster.cpp reads the Linux font folders).
#ifdef _WIN32
        for (const char* feature : {"overscan", "date_imprint"})
            unported.push(Json(std::string(feature)));
#endif
        backend.set("unsupported_features", std::move(unported));
#endif
        // Concurrent entry is safe: there is no numba here, and renders on
        // different tiers hold different locks.
        backend.set("concurrent", Json(true));
        Json cache = Json::object();
        cache.set("entries", Json(double(sessions.size())));
        cache.set("max_entries", Json(double(0)));
        cache.set("enabled", Json(false));
        // The setup cache is what decides whether a non-live slider costs
        // 7 ms or 250, so its hit rate belongs next to the session count
        // rather than in a log.
        const SetupCache::Stats s = setup_cache.stats();
        cache.set("hits", Json(double(s.hits)));
        cache.set("misses", Json(double(s.misses)));
        cache.set("setup_tc_luts", Json(double(s.lut_entries)));
        cache.set("setup_cam16", Json(double(s.cam16_entries)));
        backend.set("session_cache", std::move(cache));

        Json out = Json::object();
        out.set("version", Json(std::string(spk_build_info())));
        out.set("engine", Json(std::string("spektralab-engine")));
        out.set("max_mp", Json(double(kMaxFramePixels) / 1e6));
        out.set("max_pixels", Json(double(kMaxFramePixels)));
        out.set("max_texture_dimension_2d", Json(double(gpu ? gpu->max_texture_dimension_2d() : 0)));
        // The `live` row here is the **default**: capabilities is answered by
        // the engine, before any session exists, and the live tier's size is
        // settable per session (`io.preview_long_edge`). A caller that wants
        // the size it is actually rendering at reads `preview_long_edge` back
        // from `params`, which is what the app does.
        Json tiers = Json::object();
        for (const Tier& t : kTiers) {
            if (t.long_edge) tiers.set(t.name, Json(double(t.long_edge)));
            else tiers.set(t.name, Json());
        }
        out.set("tiers", std::move(tiers));
        out.set("transport_version", Json(double(SPK_TRANSPORT_VERSION)));
        out.set("schema_version", Json(double(SPK_SCHEMA_VERSION)));
        out.set("backend", std::move(backend));
        return out;
    }

    // RFC-020 §3.3. The shape is in the header, next to the entry point, and
    // the one thing worth repeating here is the relationship the caller has to
    // get right: the per-session rows are a breakdown *of* `persistent.bytes`.
    // RFC-019 P6's whole question is what the gap between the arena and the
    // process is, and a report that can be read two ways would answer it two
    // ways.
    Json memory_report_json() {
        const gpu::PoolStats pool = gpu ? gpu->pool_stats() : gpu::PoolStats{};

        Json pool_json = Json::object();
        pool_json.set("total_bytes", Json(double(pool.total_bytes)));
        pool_json.set("live_bytes", Json(double(pool.live_bytes)));
        pool_json.set("free_bytes", Json(double(pool.free_bytes)));
        pool_json.set("pending_bytes", Json(double(pool.pending_bytes)));
        pool_json.set("buffers", Json(double(pool.buffers)));
        pool_json.set("live_buffers", Json(double(pool.live_buffers)));
        pool_json.set("free_buffers", Json(double(pool.free_buffers)));
        pool_json.set("pending_buffers", Json(double(pool.pending_buffers)));
        // The size a `warn` pressure event would keep (RFC-020 §3.2), so a
        // reader can tell "the pool is idle" from "the pool is as big as this
        // frame ever gets".
        pool_json.set("frame_high_water_bytes", Json(double(pool.frame_high_water_bytes)));

        // RFC-020 §3's audit, for `engine/tests/pool_invariants.py`: what the
        // pool handed out, and the three counters that must stay zero. They
        // are properties argued in comments in `metal_gpu.cpp`; a comment
        // cannot fail and these can, which is the whole reason they exist.
        Json audit = Json::object();
        audit.set("allocations", Json(double(pool.audit.allocations)));
        audit.set("reuses", Json(double(pool.audit.reuses)));
        audit.set("persistent_allocations", Json(double(pool.audit.persistent_allocations)));
        audit.set("reuse_bytes_requested", Json(double(pool.audit.reuse_bytes_requested)));
        audit.set("reuse_bytes_taken", Json(double(pool.audit.reuse_bytes_taken)));
        audit.set("reuse_max_taken", Json(double(pool.audit.reuse_max_taken)));
        audit.set("reuse_max_taken_for_request", Json(double(pool.audit.reuse_max_taken_for_request)));
        audit.set("reuse_oversized", Json(double(pool.audit.reuse_oversized)));
        audit.set("pending_held", Json(double(pool.audit.pending_held)));
        audit.set("live_underflows", Json(double(pool.audit.live_underflows)));
        audit.set("over_releases", Json(double(pool.audit.over_releases)));
        audit.set("reclaim_while_encoding", Json(double(pool.audit.reclaim_while_encoding)));
        pool_json.set("audit", std::move(audit));

        // The per-session part of `persistent`: the source every tier reads
        // from and the cached negative every reprint returns. These are the
        // two holdings RFC-020 §1 names as living inside a session, and the
        // ones a frame switch is supposed to give back.
        Json session_rows = Json::array();
        size_t source_bytes = 0, negative_bytes = 0;
        int negative_count = 0;
        for (spk_session* s : sessions) {
            size_t source = 0;
            if (gpu && s->source.buf) source = gpu->size_bytes(s->source.buf.get());
            size_t negatives = 0, lensed = 0;
            int count = 0;
            for (const auto& kv : s->tiers) {
                // API-SPEC §21.5: a tier's source through the lens, when it is
                // a copy of its own (not the source itself: the lens on with
                // every size 0).
                const Image& l = kv.second.lensed;
                if (gpu && l.buf && l.buf.get() != kv.second.image.buf.get()) lensed += gpu->size_bytes(l.buf.get());
                // A retired negative's plane is still held, so it is still reported.
                if (gpu && kv.second.spare.buf) negatives += gpu->size_bytes(kv.second.spare.buf.get());
                if (!kv.second.has_negative || !kv.second.negative.buf || !gpu) continue;
                negatives += gpu->size_bytes(kv.second.negative.buf.get());
                ++count;
            }
            source_bytes += source;
            negative_bytes += negatives;
            negative_count += count;
            Json row = Json::object();
            row.set("session_id", Json(s->session_id));
            row.set("source_bytes", Json(double(source)));
            row.set("cached_negative_bytes", Json(double(negatives)));
            row.set("lensed_source_bytes", Json(double(lensed)));
            // A session caches a negative per tier it has rendered, so this
            // is 0, 1 or 3 -- and 3 is three full planes, which is worth
            // seeing next to the byte count rather than dividing by it.
            row.set("negatives", Json(double(count)));
            session_rows.push(std::move(row));
        }

        Json persistent = Json::object();
        persistent.set("bytes", Json(double(pool.persistent_bytes)));
        persistent.set("buffers", Json(double(pool.persistent_buffers)));
        // A subset of `bytes`, not more of it: the planes whose pages live
        // in a file (RFC-020 §4.7) and are charged about a tenth as much to
        // the process's footprint. A consumer weighing the engine's holdings
        // against a footprint may want to weigh these differently.
        persistent.set("file_backed_bytes", Json(double(pool.file_backed_bytes)));
        persistent.set("file_backed_buffers", Json(double(pool.file_backed_buffers)));
        // Also a subset: the lookup tables the passes read (`SetupCache::device_table`), the engine's and
        // not a session's. They outlive one, so that the next photograph does not make them again; at most 80 MB.
        persistent.set("table_bytes", Json(double(setup_cache.device_bytes())));
        persistent.set("source_bytes", Json(double(source_bytes)));
        persistent.set("cached_negative_bytes", Json(double(negative_bytes)));
        persistent.set("negatives", Json(double(negative_count)));
        persistent.set("sessions", std::move(session_rows));

        Json pressure = Json::object();
        pressure.set("monitor", Json(pool.pressure_monitor));
        pressure.set("warn_events", Json(double(pool.pressure_warn_events)));
        pressure.set("critical_events", Json(double(pool.pressure_critical_events)));
        // The one-shot flag, *not* taken here: `spk_render` takes it, so a
        // report cannot steal the event from the render it belongs to.
        pressure.set("critical_pending", Json(pool.pressure_critical_pending));
        // RFC-020 §3.1's idle form, next to the reactive one it complements:
        // the threshold it is armed at (0 = off) and how many times it has
        // given the pool back.
        pressure.set("idle_trim_seconds", Json(pool.idle_trim_seconds));
        pressure.set("idle_trims", Json(double(pool.idle_trims)));

        Json out = Json::object();
        out.set("total_bytes", Json(double(pool.total_bytes + pool.persistent_bytes)));
        out.set("pool", std::move(pool_json));
        out.set("persistent", std::move(persistent));
        out.set("pressure", std::move(pressure));
        return out;
    }
};

namespace {

// The tier downscale: `utils/preview.resize_for_preview` on device, i.e.
// skimage's anti-aliased `resize(order=1)` with its exact parameters -- a
// separable Gaussian prefilter with sigma = max(0, (factor - 1) / 2) per axis,
// truncate 4.0, ndimage 'mirror' edges, then bilinear at (i + 0.5) * factor -
// 0.5. It is a port and not a different downscale: its output feeds the film
// simulation.
bool downscale(gpu::Gpu* gpu, const Image& src, uint32_t max_size, Image& out, std::string& error) {
    const uint32_t longest = std::max(src.h, src.w);
    if (max_size == 0 || longest <= max_size) { out = src; return true; }
    const double scale = double(max_size) / double(longest);
    const uint32_t oh = std::max(1u, uint32_t(double(src.h) * scale));
    const uint32_t ow = std::max(1u, uint32_t(double(src.w) * scale));
    const double factors[2] = {double(src.h) / double(oh), double(src.w) / double(ow)};

    Image cur = src;
#ifdef __APPLE__
    // Only the pixels that are kept (`spk_zoom_axis`); the passes below are the same numbers, for a
    // backend without that kernel.
    for (uint32_t axis = 0; axis < 2; ++axis) {
        Vec weights;
        const size_t radius = gaussian_kernel_1d(std::max(0.0, (factors[axis] - 1.0) / 2.0), 4.0, weights);
        if (radius == 0) weights.assign(1, 1.0);
        const std::vector<float> row(weights.begin(), weights.end());
        gpu::BufferRef w = gpu->upload(row.data(), row.size() * sizeof(float), error);
        Image next;
        next.h = axis == 0 ? oh : cur.h; next.w = axis == 0 ? cur.w : ow; next.c = 3;
        next.buf = gpu->alloc(next.bytes(), error);
        if (!w || !next.buf) return false;
        const uint32_t meta[5] = {cur.h, cur.w, axis, axis == 0 ? oh : ow, uint32_t(radius)};
        if (!gpu->dispatch("spk_zoom_axis", {gpu::Arg::buf(cur.buf), gpu::Arg::buf(w), gpu::Arg::inline_bytes(meta, 5),
                                             gpu::Arg::buf(next.buf)}, next.pixels(), error)) return false;
        cur = next;
    }
    out = cur;
    return true;
#endif
    for (int axis = 0; axis < 2; ++axis) {
        const double sigma = std::max(0.0, (factors[axis] - 1.0) / 2.0);
        Vec weights;
        const size_t radius = gaussian_kernel_1d(sigma, 4.0, weights);
        if (radius == 0) continue;
        std::vector<float> table(3 * weights.size());
        for (int c = 0; c < 3; ++c)
            for (size_t i = 0; i < weights.size(); ++i)
                table[size_t(c) * weights.size() + i] = float(weights[i]);
        gpu::BufferRef w = gpu->upload(table.data(), table.size() * sizeof(float), error);
        const float ones[3] = {1.0f, 1.0f, 1.0f};
        gpu::BufferRef wt = gpu->upload(ones, sizeof ones, error);
        Image next;
        next.h = cur.h; next.w = cur.w; next.c = 3;
        next.buf = gpu->alloc(cur.bytes(), error);
        if (!w || !wt || !next.buf) return false;
        // accumulate = 1 with acc = the input and weight 1 makes the pass
        // `acc + 1 * conv`, which is not what is wanted -- so the prefilter
        // uses accumulate = 0 and runs one axis at a time.
        const uint32_t meta[6] = {cur.h, cur.w, uint32_t(radius), uint32_t(axis), 0u, 1u};
        if (!gpu->dispatch("spk_sep_fir_acc",
                           {gpu::Arg::buf(cur.buf), gpu::Arg::buf(w), gpu::Arg::buf(cur.buf),
                            gpu::Arg::buf(wt), gpu::Arg::inline_bytes(meta, 6), gpu::Arg::buf(next.buf)},
                           cur.pixels(), error)) return false;
        cur = next;
    }
    out.h = oh; out.w = ow; out.c = 3;
    out.buf = gpu->alloc(out.bytes(), error);
    if (!out.buf) return false;
    const uint32_t meta[4] = {cur.h, cur.w, oh, ow};
    return gpu->dispatch("spk_zoom_bilinear_mirror",
                         {gpu::Arg::buf(cur.buf), gpu::Arg::inline_bytes(meta, 4), gpu::Arg::buf(out.buf)},
                         out.pixels(), error);
}

}  // namespace

// ---------------------------------------------------------------------------
// the C ABI
// ---------------------------------------------------------------------------

extern "C" {

const char* spk_build_info(void) {
    // The build stamp is what a bug report quotes, so it names the three
    // things that decide whether two builds render the same picture: the
    // engine's own version, the compiler date, and the backend math probe.
#ifndef __APPLE__
    static const std::string& info =
        *new std::string(std::string("spektralab-engine 2.0.0 (") + __DATE__ " " __TIME__ ", math=probed)");
#else
    // Never destroyed: a log line may ask for it while `exit()` tears the statics down (colour.cpp).
    static const std::string& info =
        *new std::string(std::string("spektralab-engine 2.0.0 (") + __DATE__ " " __TIME__ ", math=safe)");
#endif
    return info.c_str();
}

const char* spk_last_error(spk_engine* engine) {
    (void)engine;
    return g_error.c_str();
}

void spk_string_free(char* s) { std::free(s); }

spk_engine* spk_engine_create(const char* resources_dir, void* device) {
    g_error.clear();
    if (!resources_dir) { g_error = "resources_dir is null"; return nullptr; }
    auto engine = std::make_unique<spk_engine>();
    engine->resources_dir = resources_dir;
    std::string error;
    if (!engine->setup_cache.set_resources_dir(engine->resources_dir, error)) { g_error = error; return nullptr; }
    if (!engine->blob.open(engine->resources_dir + "/spektralab_constants.bin", error)) {
        g_error = error;
        return nullptr;
    }
    if (!engine->colour.init(engine->blob, error)) { g_error = error; return nullptr; }

    const std::string filters_text = read_text_file(engine->resources_dir + "/neutral_print_filters.json");
    if (!filters_text.empty()) {
        std::string parse_error;
        if (!Json::parse(filters_text, engine->neutral_filters, parse_error)) {
            g_error = "neutral_print_filters.json: " + parse_error;
            return nullptr;
        }
    }
    // The product's own colour films (`engine/resources_product/neutral_print_filters_colour.json`,
    // laid beside spektrafilm's table by both bundle steps): their packs, fitted through this engine
    // the way the reference fits its own (2026-11-15, Portra 160NC/VC and 400NC/VC). A row only
    // fills a film the table does not name -- spektrafilm's rows are never replaced -- and the
    // black-and-white packs stay out of it: the host sends those on the wire per paper grade, and a
    // database row would override the grade.
    const std::string colour_text = read_text_file(engine->resources_dir + "/neutral_print_filters_colour.json");
    if (!colour_text.empty()) {
        Json colour_filters;
        std::string parse_error;
        if (!Json::parse(colour_text, colour_filters, parse_error)) {
            g_error = "neutral_print_filters_colour.json: " + parse_error;
            return nullptr;
        }
        if (!engine->neutral_filters.is_object()) engine->neutral_filters = Json::object();
        for (const auto& [paper, by_illuminant] : colour_filters.fields()) {
            Json paper_rows = engine->neutral_filters.has(paper) ? engine->neutral_filters.at(paper) : Json::object();
            for (const auto& [illuminant, rows] : by_illuminant.fields()) {
                Json ill_rows = paper_rows.has(illuminant) ? paper_rows.at(illuminant) : Json::object();
                for (const auto& [film, row] : rows.fields())
                    if (!ill_rows.has(film)) ill_rows.set(film, row);
                paper_rows.set(illuminant, std::move(ill_rows));
            }
            engine->neutral_filters.set(paper, std::move(paper_rows));
        }
    }

    if (!engine->print_luts.init(engine->resources_dir, error)) { g_error = error; return nullptr; }

#ifndef __APPLE__
    if (device) { g_error = "Windows device-buffer input is not implemented yet; pass null"; return nullptr; }
    engine->gpu = gpu::Gpu::create_vulkan(engine->resources_dir + "/vulkan", error);
#else
    engine->gpu = gpu::Gpu::create_metal(device, engine->resources_dir + "/spektralab.metallib", error);
#endif
    if (!engine->gpu) { g_error = error; return nullptr; }

    // RFC-014 §5.1 trap 1, checked rather than trusted. A build flag is the
    // kind of guard that stops being read; this asks the GPU what it actually
    // compiled, and refuses to start if the answer is fast math.
    std::string detail;
    if (!engine->gpu->check_math_mode(detail)) { g_error = detail; return nullptr; }
    engine->math_mode = detail;

    engine->cached_capabilities = engine->capabilities_json().dump();
    engine->cached_schema = transport_schema().dump();
    return engine.release();
}

void spk_engine_destroy(spk_engine* engine) {
    if (!engine) return;
    {
        std::lock_guard<std::mutex> guard(engine->lock);
        for (spk_session* s : engine->sessions) delete s;
        engine->sessions.clear();
    }
    delete engine;
}

const char* spk_capabilities(spk_engine* engine) {
    if (!engine) return "";
    std::lock_guard<std::mutex> guard(engine->lock);
    // Recomputed rather than served from the cache, because the session count
    // it reports changes -- the status bar reads it to tell "switching frames
    // is slow" from "the cache evicts on every switch".
    engine->cached_capabilities = engine->capabilities_json().dump();
    return engine->cached_capabilities.c_str();
}

const char* spk_params_schema(spk_engine* engine) {
    return engine ? engine->cached_schema.c_str() : "";
}

const char* spk_memory_report(spk_engine* engine) {
    if (!engine) return "";
    // The same lifetime as `spk_capabilities`, and for the same reason: the
    // numbers move, so a cached string would be a report about a moment the
    // caller did not ask about.
    std::lock_guard<std::mutex> guard(engine->lock);
    engine->cached_memory_report = engine->memory_report_json().dump();
    return engine->cached_memory_report.c_str();
}

size_t spk_trim_pool(spk_engine* engine, size_t keep_bytes) {
    // `trim_pool` takes the pool's own lock and frees only what nothing holds: the engine's lock is not
    // taken, so a render on another thread is never waited on (spk_engine.h).
    if (!engine || !engine->gpu) return 0;
    return engine->gpu->trim_pool(keep_bytes);
}

spk_status spk_warm_up(spk_engine* engine, const char* film_stock, const char* print_stock,
                       char** out_json) {
    if (!engine) { g_error = "engine is null"; return SPK_ERR_INVALID_ARG; }
    g_error.clear();
    const auto started = std::chrono::steady_clock::now();

    // RFC-013 §3: pay the fixed per-stock-pair setup while the boot window is
    // up. On this engine there is no interpreter to hide, so what is left is
    // the real work -- the tc_lut contraction and the 46,080-cell C_max
    // bisection -- and it is the same work `open` would otherwise do on the
    // frame the user is waiting for.
    Json steps = Json::array();
    auto step = [&](const char* name, bool ok, double ms, const std::string& detail) {
        Json entry = Json::object();
        entry.set("name", Json(std::string(name)));
        entry.set("ok", Json(ok));
        entry.set("ms", Json(std::round(ms * 100.0) / 100.0));
        if (!detail.empty()) entry.set("error", Json(detail));
        steps.push(std::move(entry));
    };

    const std::string film = film_stock && *film_stock ? film_stock : "kodak_portra_400";
    const std::string print = print_stock && *print_stock ? print_stock : "kodak_portra_endura";

    Params params;
    std::string error;
    auto t0 = std::chrono::steady_clock::now();
    bool ok = init_params(engine->resources_dir, film, print, engine->neutral_filters, params, error);
    step("profiles", ok, std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - t0).count(), ok ? "" : error);

    if (ok) {
        params.settings.working_precision = "float32";
        // `open_frame`'s own output, or the tables made here are another space's.
        params.io.output_color_space = "ProPhoto RGB";
        params.io.output_cctf_encoding = true;
        t0 = std::chrono::steady_clock::now();
        Pipeline pipeline(engine->gpu, &engine->colour, &engine->blob, &engine->setup_cache);
        const bool built = pipeline.build(params, error);
        step("pipeline", built, std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - t0).count(), built ? "" : error);
        ok = built;

        if (built) {
            // Run a small frame all the way through, so every kernel's
            // The compute pipeline exists before the user's first frame
            // needs it.
            //
            // Measured, because the obvious claim for this is wrong: it does
            // *not* take 300 ms off the first reprint. Over seven runs the
            // median first reprint is 83 ms cold and 80 ms warmed. What it
            // removes is the tail -- worst case 160 ms cold against 86 ms
            // warmed -- because a pipeline state built on first use lands on
            // the frame the user is waiting for rather than on the boot
            // window. Worth 4 ms of warm-up for that alone; not worth
            // claiming more than it does.
            t0 = std::chrono::steady_clock::now();
            engine->gpu->begin_frame();
            std::string warm_error;
            // The preview seed does not exercise every full-resolution scatter or grain kernel.
            pipeline.warm_film_tiles();
            // A small frame, but told it came from a *live-tier* one. The two
            // are decoupled on purpose: every blur's sigma is in micrometres
            // divided by the pixel pitch, so a 32 px frame that really was
            // 32 px has a pitch of 1093 um and every blur collapses to a
            // no-op -- warming nothing, in 3.7 ms. At the live tier's pitch
            // the halation and DIR-coupler tails cross into the IIR kernel,
            // which is the one a real frame actually pays for.
            constexpr uint32_t kEdge = 64;
            constexpr uint32_t kLiveLongEdge = 1600;
            std::vector<float> pixels(size_t(kEdge) * kEdge * 3, 0.18f);
            Image seed;
            seed.h = kEdge;
            seed.w = kEdge;
            seed.c = 3;
            seed.buf = engine->gpu->upload(pixels.data(), pixels.size() * sizeof(float), warm_error);
            bool warmed = static_cast<bool>(seed.buf);
            Image negative, rgb;
            if (warmed) {
                pipeline.set_source_long_edge(kLiveLongEdge, kLiveLongEdge);
                warmed = pipeline.run_film(seed, negative, nullptr, warm_error);
                // The print the frame will have: the direct pass and the tables it reads (14 ms of
                // the first picture, 2026-12-27; until then the nodes were warmed, which print nothing).
                bool printed = false;
                if (warmed && pipeline.print_direct_wanted()) {
                    bool declined = false;
                    gpu::BufferRef pixels16 = engine->gpu->alloc(negative.pixels() * 4 * sizeof(uint16_t), warm_error);
                    warmed = pixels16 && pipeline.run_print_direct(negative, pixels16, negative.w, nullptr, declined, warm_error);
                    printed = !declined;
                }
                if (warmed && !printed) warmed = pipeline.run_print(negative, rgb, nullptr, warm_error);
                warmed = warmed && engine->gpu->flush(warm_error);
            }
            engine->gpu->end_frame();
            step("kernels", warmed, std::chrono::duration<double, std::milli>(
                std::chrono::steady_clock::now() - t0).count(), warmed ? "" : warm_error);
        }
    }

    Json out = Json::object();
    out.set("film_stock", Json(film));
    out.set("print_stock", Json(print));
    out.set("already_warm", Json(false));
    out.set("render_core", Json(std::string(kRenderCore)));
    out.set("total_ms", Json(std::round(std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count() * 100.0) / 100.0));
    out.set("steps", std::move(steps));
    if (out_json) *out_json = dup_json(out);
    // A warm-up step that fails is not fatal: the work is simply paid again
    // inside `open`, and the boot window reports it.
    return SPK_OK;
}

namespace {

// Where `open`'s pixels are: a host array (`spk_open`) or a buffer already on
// the device (`spk_open_device`). Exactly one of the two pointers is set.
struct FrameIn {
    const float* host = nullptr;
    void* device = nullptr;
    uint32_t width = 0, height = 0, channels = 0;
};

// Everything the two entry points share. They differ only in how the frame
// reaches the device, and that is one branch below -- not two copies of the
// params and pipeline setup that could drift apart, which is the shape of
// the `spk_render`/`spk_reprint` bug the session harness now pins.
spk_session* open_frame(spk_engine* engine, const FrameIn& frame, const char* params_delta_json,
                        char** out_json) {
    g_error.clear();
    if (frame.channels != 3 && frame.channels != 4) {
        g_error = "input image must have 3 or 4 channels";
        return nullptr;
    }
    if (frame.width == 0 || frame.height == 0) { g_error = "input image is empty"; return nullptr; }
    const uint64_t pixels = uint64_t(frame.width) * uint64_t(frame.height);
    if (pixels > kMaxFramePixels) {
        g_error = "frame is too large: " + std::to_string(pixels) + " px (" +
                  std::to_string(frame.width) + " x " + std::to_string(frame.height) +
                  "), above this build's limit of " + std::to_string(kMaxFramePixels) +
                  " px — the largest frame it renders is a Phase One IQ4 150 (14204 x 10652)";
        return nullptr;
    }
    // And the long edge against the device's own texture limit. The pixel cap
    // above does not imply this one: a 20000 x 7000 panorama is 140 MP and
    // would still be a texture the GPU cannot make, so the frame would render
    // and then have nowhere to be drawn.
    const uint32_t max_edge = engine->gpu ? engine->gpu->max_texture_dimension_2d() : 0;
    const uint32_t long_edge = std::max(frame.width, frame.height);
    if (max_edge && long_edge > max_edge) {
        g_error = "frame is too large for this GPU: its " + std::to_string(long_edge) +
                  " px long edge is above the device's " + std::to_string(max_edge) +
                  " px texture limit";
        return nullptr;
    }

    // RFC-020 §3.1: the frame switch, which is one of the only two occasions
    // the pool gives anything back.
    //
    // A pooled buffer is a plane of *some* frame's render, and the pool has no
    // way to know which; the engine does, so the decision is here and the
    // mechanism is `Gpu::trim_pool`. Either the engine has no session open at
    // all -- so nothing anyone is looking at could be using those buffers --
    // or the frame being opened is a different size from the one they were
    // made for. A 102 MP pool has no business surviving into a 24 MP frame,
    // and §1.2 measured the price of the re-fault as small: what is expensive
    // is not faulting pages back in, it is crossing into the compressor.
    //
    // Deliberately **not** at `end_frame`. Within a session the same sizes
    // come back immediately and the pool is exactly the right structure to
    // hold them; the change is that "keep it" stops meaning "keep it forever".
    {
        bool trim = false, same_shape = false;
        {
            std::lock_guard<std::mutex> guard(engine->lock);
            const bool previous_session_gone = engine->pool_frame_valid && engine->sessions.empty();
            const bool frame_changed = !engine->pool_frame_valid ||
                                       engine->pool_frame_w != frame.width ||
                                       engine->pool_frame_h != frame.height;
            trim = previous_session_gone || frame_changed;
            same_shape = !frame_changed || (engine->pool_frame_valid &&
                engine->pool_frame_w == frame.height && engine->pool_frame_h == frame.width);
            engine->pool_frame_valid = true;
            engine->pool_frame_w = frame.width;
            engine->pool_frame_h = frame.height;
        }
        // Outside the lock: this releases GPU buffers, which is not work to
        // hold the session list across.
        // Portrait and landscape use the same number of bytes in a packed
        // plane. Keep compatible scratch only after a completed device frame,
        // and only inside the backend's working-set budget.
        if (trim && engine->gpu &&
            !(frame.device && same_shape && engine->gpu->can_reuse_frame_storage(pixels * 3 * sizeof(float))))
            engine->gpu->trim_pool(0);
    }

    Json delta = Json::object();
    bool product_defaults = false;
    if (params_delta_json && *params_delta_json) {
        std::string parse_error;
        if (!Json::parse(params_delta_json, delta, parse_error)) {
            g_error = "params_delta: " + parse_error;
            return nullptr;
        }
        // Taken out before validation, because it is not a render parameter
        // and must not become one: it selects a *set of defaults*, it has no
        // schema row, no layer and no range, and `params_schema` stays the 41
        // fields the wire has always had (which is what `parity_schema`
        // checks, field for field, against the Python oracle).
        if (delta.has(kProductDefaultsKey)) {
            const Json& value = delta.at(kProductDefaultsKey);
            if (!value.is_bool()) {
                g_error = std::string(kProductDefaultsKey) + " must be a boolean";
                return nullptr;
            }
            product_defaults = value.as_bool();
            Json rest = Json::object();
            for (const auto& kv : delta.fields())
                if (kv.first != kProductDefaultsKey) rest.set(kv.first, kv.second);
            delta = std::move(rest);
        }
        std::string message, param;
        if (!validate_delta(delta, message, param)) { g_error = message; return nullptr; }
    }

    auto session = std::make_unique<spk_session>();
    session->engine = engine;
    session->device_input = frame.device != nullptr;
    session->session_id = "s" + std::to_string(next_id());

    std::string film = "kodak_portra_400", print = "kodak_portra_endura";
    if (delta.has("film_stock")) film = delta.at("film_stock").as_string();
    if (delta.has("print_stock")) print = delta.at("print_stock").as_string();

    std::string error;
    if (!init_params(engine->resources_dir, film, print, engine->neutral_filters,
                     session->params, error)) { g_error = error; return nullptr; }
    session->product_defaults = product_defaults;
    // The project convention, applied before the delta so an explicit
    // `output_color_space` still wins: ProPhoto RGB in, **ProPhoto RGB out**.
    //
    // RFC-018 §5.1. The render's output is the *working space*, not a display
    // space: the app grades in it and converts once, per destination, in its
    // own output transform. Naming a display space here was the narrowest
    // space coming first, and it is why every grading move used to be clipped
    // at Display P3's cube face before the user ever saw it.
    //
    // A caller that overrides `output_color_space` owns the consequences: the
    // app's transform reads the session's *resolved* space out of this reply's
    // `params.io` and converts from whatever it finds there.
    session->params.io.output_color_space = "ProPhoto RGB";
    session->params.io.output_cctf_encoding = true;
    apply_delta(session->params, delta);
    // After the delta, and in the same order as the stock rebuild in
    // `spk_set_params`, so the two cannot disagree about precedence. Nothing
    // in a delta can reach this field today — it has no schema row — but
    // "the product defaults win" is the rule, and it should be the rule in
    // both places rather than an accident of ordering in one.
    apply_product_defaults(session->params, session->product_defaults);
    session->params.settings.working_precision = "float32";
    if (!digest(session->params, engine->neutral_filters, error)) { g_error = error; return nullptr; }

    // Building tables depends only on the parameters. Prepare them on this
    // thread while the device copies the input, without extending the borrow.
    bool built = false;
    // Construct the callback before borrowing a device buffer. Converting
    // the closure to std::function may itself allocate and throw.
    const std::function<void()> prepare = [&]() noexcept {
        try {
            session->pipeline = std::make_unique<Pipeline>(engine->gpu, &engine->colour, &engine->blob,
                                                           &engine->setup_cache);
            built = session->pipeline->build(session->params, error);
        } catch (...) {
            // No unwind past an in-flight copy. Report the failure after the wait.
            built = false;
        }
    };

    // Uploaded as handed over, alpha and all; `spk_take_rgb` drops the fourth
    // channel on device below. Stripping it on the host would be a full-frame
    // CPU pass -- 543 MB of loads and stores at 45 MP.
    //
    // A device frame always goes through `spk_take_rgb`, even at three
    // channels: the kernel is the copy, and the caller's buffer is only
    // borrowed for this call, so the session must not keep it as its source.
    {
        engine->gpu->begin_frame();
        Image uploaded;
        uploaded.h = frame.height;
        uploaded.w = frame.width;
        uploaded.c = frame.channels;
        const size_t bytes = uploaded.elements() * sizeof(float);
        std::string upload_error;
        if (frame.host && frame.channels == 3) {
            // RFC-020 §4.7: the session's source, in a file rather than in
            // this process's ledger -- 1.362 GB of `phys_footprint` against
            // 0.137 for the same 1.22 GB plane, measured. See
            // `alloc_file_backed`.
            uploaded.buf = engine->gpu->upload_file_backed(frame.host, bytes, upload_error);
            session->source = uploaded;
        } else {
            // The host copy is the 235 ms `spk_open_device` exists to avoid
            // (727 MB at 45 MP); the borrow is no copy at all.
            uploaded.buf = frame.host ? engine->gpu->upload(frame.host, bytes, upload_error)
                                      : engine->gpu->borrow(frame.device, bytes, upload_error);
            Image rgb;
            rgb.h = uploaded.h;
            rgb.w = uploaded.w;
            rgb.c = 3;
            // Written by `spk_take_rgb` below rather than by the host, and
            // file-backed for the same reason as the branch above: it is
            // `session->source`.
            if (uploaded.buf) rgb.buf = engine->gpu->alloc_file_backed(rgb.bytes(), upload_error);
            const uint32_t meta[2] = {uint32_t(uploaded.pixels()), uploaded.c};
            if (!uploaded.buf || !rgb.buf ||
                !engine->gpu->dispatch("spk_take_rgb",
                                       {gpu::Arg::buf(uploaded.buf), gpu::Arg::inline_bytes(meta, 2),
                                        gpu::Arg::buf(rgb.buf)},
                                       uploaded.pixels(), upload_error) ||
                !(frame.device ? engine->gpu->flush_upload(upload_error, prepare)
                               : engine->gpu->flush(upload_error))) {
                engine->gpu->end_frame();
                g_error = upload_error;
                return nullptr;
            }
            session->source = rgb;
        }
        engine->gpu->end_frame();
        if (!session->source.buf) { g_error = upload_error; return nullptr; }
    }

    if (!frame.device) prepare();
    if (!built) { g_error = error.empty() ? "failed to prepare the render pipeline" : error; return nullptr; }

    Json meta = Json::object();
    meta.set("width", Json(double(frame.width)));
    meta.set("height", Json(double(frame.height)));
    meta.set("megapixels", Json(std::round(double(frame.width) * double(frame.height) / 1e4) / 100.0));
    meta.set("source", Json(std::string("<in-process>")));

    // `detected_input` is the service's file sniffing, and the engine no
    // longer opens files: the caller decoded the frame and knows its encoding,
    // so it reports what it passed in. Kept in the reply because the frontend
    // reads it (contract §2's additive fields).
    Json detected = Json::object();
    detected.set("input_color_space", Json(session->params.io.input_color_space));
    detected.set("input_cctf_decoding", Json(session->params.io.input_cctf_decoding));
    detected.set("input_color_space_source", Json(std::string("caller")));

    Json out = Json::object();
    out.set("session_id", Json(session->session_id));
    out.set("meta", std::move(meta));
    out.set("detected_input", std::move(detected));
    out.set("params", read_params(session->params));
    out.set("capabilities", engine->capabilities_json());
    if (out_json) *out_json = dup_json(out);

    spk_session* raw = session.release();
    {
        std::lock_guard<std::mutex> guard(engine->lock);
        engine->sessions.push_back(raw);
    }
    return raw;
}

}  // namespace

spk_session* spk_open(spk_engine* engine, const spk_image* input, const char* params_delta_json,
                      char** out_json) {
    if (!engine || !input || !input->data) { g_error = "engine or image is null"; return nullptr; }
    FrameIn frame;
    frame.host = input->data;
    frame.width = input->width;
    frame.height = input->height;
    frame.channels = input->channels;
    return open_frame(engine, frame, params_delta_json, out_json);
}

spk_session* spk_open_device(spk_engine* engine, const spk_device_image* input,
                             const char* params_delta_json, char** out_json) {
    if (!engine || !input || !input->buffer) { g_error = "engine or buffer is null"; return nullptr; }
    FrameIn frame;
    frame.device = input->buffer;
    frame.width = input->width;
    frame.height = input->height;
    frame.channels = input->channels;
    return open_frame(engine, frame, params_delta_json, out_json);
}

namespace {

// API-SPEC §21.5-§21.6: the wire fields the lens pass reads -- its own, what sets its
// pitch (`Pipeline::lens_pitch_um`: the format, or the overscan gate's), the
// input's transfer function it lenses through, and the highlight boost its
// scatter source takes while that is on. "" while the lens is off.
static std::string lens_key(const Params& params) {
    if (!params.camera.diffusion_filter.active && !params.camera.lens_aberrations.active) return "";
    const bool boost = params.film_render.halation.boost_ev != 0.0;
    const Json values = read_params(params);
    std::string key = "lens:";
    for (const auto& kv : values.fields()) {
        const std::string& n = kv.first;
        const bool take = n.rfind("diffusion_filter_", 0) == 0 ||
                          (n.rfind("lens_", 0) == 0 && n != "lens_blur_um") ||
                          n == "film_format_mm" || n == "overscan_active" || n == "overscan_format" ||
                          n == "overscan_pair" || n == "input_color_space" || n == "input_cctf_decoding" ||
                          (boost && (n == "halation_boost_ev" || n == "exposure_compensation_ev"));
        if (take) key += n + "=" + kv.second.dump() + ";";
    }
    return key;
}

// `image` through the lens, on a pipeline of its own (the pass sets its params
// to the session's, and the session's pipeline may be built for another tier's
// render). `file_backed`: the full tier's copy.
bool lens_image(spk_session* session, const Image& image, bool file_backed, Image& out, std::string& error,
                const Image* reuse = nullptr) {
    Pipeline pl(session->engine->gpu, nullptr, nullptr, nullptr);
    return pl.lens_source(session->params, image, file_backed, out, error, false, reuse);
}

// The tier's source as the film sees it: through the lens when it is on, made
// once per lens setting and kept (`TierState::lensed`).
bool lensed_tier(spk_session* session, spk_session::TierState& state, Image& out, std::string& error) {
    const std::string key = lens_key(session->params);
    if (key.empty()) {
        state.lensed = Image{};
        state.lens_key.clear();
        out = state.image;
        return true;
    }
    if (!(state.lensed.valid() && state.lens_key == key)) {
        // Written over the old setting's copy (one full-tier copy, not two:
        // 585 MB each at 48 MP, and no new pages to fault in on a drag).
        const Image old = state.lensed;
        state.lensed = Image{};
        state.lens_key.clear();
        Image lensed;
        const bool full = state.image.buf.get() == session->source.buf.get();
        if (!lens_image(session, state.image, full, lensed, error, &old)) return false;
        state.lensed = lensed;
        state.lens_key = key;
    }
    out = state.lensed;
    return true;
}

// The source at a tier's resolution, built on first use (and through the lens,
// `lensed_tier`). `open` needs the live tier and nothing else; the preview
// tier is needed only if the user zooms past 100 %, and building both eagerly
// put two full-resolution anti-aliased downscales of a 45 MP frame inside
// every open.
bool tier_image(spk_session* session, const Tier& tier, Image& out, std::string& error) {
    const uint32_t edge = tier_long_edge(session->params, tier);
    spk_session::TierState& state = session->tiers[tier.name];
    if (state.image.valid() && state.image_long_edge == edge) return lensed_tier(session, state, out, error);
    state.lensed = Image{};
    state.lens_key.clear();
    gpu::Gpu* gpu = session->engine->gpu;
    // Already on the device, three channels, from `spk_open`.
    const Image& full = session->source;
    Image scaled;
    if (!downscale(gpu, full, edge, scaled, error)) return false;
    if (scaled.buf.get() == full.buf.get()) {
        // At or below the tier: share the source itself. It is already
        // persistent, and another copy of a 45 MP frame is 543 MB.
        state.image = full;
    } else {
        // The downscale ran in the frame arena; copy the result into a
        // persistent buffer, because a tier image outlives the render that
        // built it and every subsequent render reads it.
        if (!gpu->flush(error)) return false;
        Image kept;
        kept.h = scaled.h; kept.w = scaled.w; kept.c = 3;
        kept.buf = gpu->alloc_persistent(scaled.bytes(), error);
        if (!kept.buf || !gpu->copy(kept.buf.get(), 0, scaled.buf.get(), 0,
                                    scaled.bytes(), error)) return false;
        state.image = kept;
    }
    state.image_long_edge = edge;
    return lensed_tier(session, state, out, error);
}

// `static`, because this sits inside the `extern "C"` block with the entry
// points and a C-linkage function returning a `std::string` is a warning (and
// nothing outside this file calls it).
static std::string meter_key(const Params& params) {
    const Json values = read_params(params);
    std::string key;
    for (const char* name : kMeterKeyFields) key += values.at(name).dump() + ";";
    // API-SPEC §21.5: the meter reads the lensed light.
    return key + lens_key(params);
}

// The frame at the meter's own resolution: what the meter reads, and what
// Scene Latitude's scene statistic reads (RFC-023 §9.1 -- the same sample, so
// its `E = 0` is the meter's).
bool meter_frame(spk_session* session, Image& small, std::string& error) {
    // Reusing the live tier's image is free only while that tier happens to be
    // the meter's own size. With the preview resolution settable that is a
    // runtime question rather than a constant one, so off 1600 this costs one
    // extra downscale of the frame -- once per frame, not once per edit, and
    // `meter_key` already stops it re-firing for a film, exposure or method
    // change. See the note in `params.hpp`: the meter must not follow the
    // preview size, which is the whole reason it has its own constant.
    // Through the lens (API-SPEC §21.5), as every tier's source is: the live
    // tier's own lensed image, or this downscale's.
    if (tier_long_edge(session->params, kTiers[0]) == kMeterLongEdge) return tier_image(session, kTiers[0], small, error);
    Image scaled;
    return downscale(session->engine->gpu, session->source, kMeterLongEdge, scaled, error) &&
           lens_image(session, scaled, false, small, error);
}

// The session's meter, computed on demand -- whichever render or solve needs
// it first -- and kept until an upstream field changes. Needs an open frame.
bool ensure_meter(spk_session* session, std::string& error) {
    const std::string key = meter_key(session->params);
    if (session->meter.valid && session->meter.key == key) return true;
    Image small;
    ExposureEvs evs;
    if (!meter_frame(session, small, error) ||
        !session->pipeline->measure_meter_evs(small, evs, error)) return false;
    session->meter.valid = true;
    session->meter.key = key;
    session->meter.evs = evs;
    return true;
}

// RFC-020 §4: which execution path a session is on. A *different entry point*
// rather than a flag inside the single-pass one (P3) -- the un-striped path
// stays exactly what ships, which is what makes §6's hash comparison mean
// anything -- and one call site each, so the graph cannot drift between them.
bool run_film_for(spk_session* session, const Image& source, Image& negative,
                  Progress* progress, std::string& error) {
    // Strips are for a lower peak, and the film's passes are under theirs (45 MP, 2026-12-23: 3.7 GB
    // whole, 4.8 striped): what those passes can develop, they do, and it is the un-striped picture.
    if (session->params.settings.striped && !session->pipeline->film_direct_wanted()) {
        return session->pipeline->run_film_striped(source, negative, progress, error);
    }
    return session->pipeline->run_film(source, negative, progress, error);
}

bool run_print_for(spk_session* session, const Image& negative, Image& rgb,
                   Progress* progress, std::string& error) {
    if (session->params.settings.striped) {
        return session->pipeline->run_print_striped(negative, rgb, progress, error);
    }
    return session->pipeline->run_print(negative, rgb, progress, error);
}

// A negative that is about to be re-made gives up its pixels and keeps its plane.
//
// The film side ends by copying the negative into a file-backed plane the session
// holds (RFC-020 §4.7). Freeing the old plane and mapping a new one of the same size
// on every film render cost 45.6 ms at 45 MP -- 7.5 % of the render, in page faults
// on a mapping the previous render had just filled (measured 2026-11-11,
// `engine.keep_negative` under `SPEKTRALAB_NODE_TIMINGS`). The plane is the same
// plane; only the pixels change.
//
// Safe to write into because nothing else names it: a negative lives in its
// `TierState` and in locals of calls that hold the session's lock, and both the
// places that retire one hold that lock. Bounded, because the old plane now stays
// mapped while the film side runs: above `kSpareNegativeMaxBytes` (a 61 MP frame is
// 733 MB) the plane is released as before, so RFC-020's 102 MP peak does not grow.
constexpr size_t kSpareNegativeMaxBytes = size_t(1) << 30;

void retire_negative(spk_session::TierState& state) {
    if (state.negative.buf && state.negative.bytes() <= kSpareNegativeMaxBytes && !std::getenv("SPK_NO_SPARE_NEGATIVE"))
        state.spare = std::move(state.negative);
    state.negative = Image{};
    state.has_negative = false;
}

// The fields of the wire no pixel of the film's exposure depends on: its gain, which is given after the
// halation (`film_direct.cpp`), the couplers, the grain, and the print's live ones.
bool acts_after_light(const std::string& name) {
    static const char* const names[] = {"exposure_compensation_ev", "dir_couplers_active", "dir_couplers_amount",
                                        "print_exposure", "m_filter_shift", "y_filter_shift", "preflash_exposure", "filter_shift_scale"};
    if (name.rfind("grain_", 0) == 0) return true;
    for (const char* n : names) if (name == n) return true;
    return false;
}

bool negative_for(spk_session* session, const Tier& tier, Progress* progress, Image& out,
                  std::string& error) {
    // RFC-052 §6.4, for every caller of the negative (a render, the LUT flips,
    // the Digital Intermediate): a wire that names a set the session does not
    // hold develops nothing, cached or not.
    error = scene_layers_mismatch(session->params.camera.scene_layers, session->scene_layers.get());
    if (!error.empty()) return false;
    spk_session::TierState& state = session->tiers[tier.name];
    if (state.has_negative) {
        if (progress) progress->auto_exposure_ev = state.applied_ev;
        out = state.negative;
        return true;
    }
    Image source;
    if (!tier_image(session, tier, source, error)) return false;
    // Every tier's node applies the frame's one EV (RFC-015 P.1).
    // (A region session has no frame to meter, and refuses the wire that asks for it.)
    // Only where a render uses it: `solve` and Scene Latitude measure it themselves when they are asked.
    const CameraParams& camera = session->params.camera;
    if (!session->region && camera.auto_exposure && !ensure_meter(session, error)) return false;
    session->pipeline->set_auto_exposure_ev(
        camera.auto_exposure ? std::optional<double>(session->meter.evs.of(camera.auto_exposure_method))
                             : std::nullopt);
    session->pipeline->set_scene_layers(session->scene_layers);
    Image negative;
    // The plane the negative is kept in, handed to the pass that makes it (`film_direct.cpp`).
    struct Plane { Pipeline* p; ~Plane() { p->set_negative_plane({}); } } plane{session->pipeline.get()};
    session->pipeline->set_negative_plane([&](size_t bytes) -> gpu::BufferRef {
        if (state.spare.buf && state.spare.bytes() == bytes) return std::move(state.spare.buf);
        state.spare = Image{};
        std::string none;
        return session->engine->gpu->alloc_file_backed(bytes, none);
    });
    // What the film's exposure and its halation are made from: everything on the wire but what acts after
    // them. A scene node that reads the exposure (latitude, a layer, the Decode curve) has made its picture
    // from it, so there it counts. The plane is kept from the second develop of the same light on.
    {
        const Json wire = read_params(session->params);
        const bool scene_reads_ev = session->pipeline->scene_reads_exposure();
        Json light = Json::object();
        for (const auto& kv : wire.fields())
            if (!acts_after_light(kv.first) || (scene_reads_ev && kv.first == "exposure_compensation_ev")) light.set(kv.first, kv.second);
        light.set("tier", Json(std::string(tier.name)));
        if (camera.auto_exposure && !session->region) light.set("meter", Json(session->meter.evs.of(camera.auto_exposure_method)));
        std::string key = session->session_id + light.dump();
        if (session->region) {
            const Pipeline::Region& g = *session->region;
            for (uint32_t v : {g.frame_w, g.frame_h, g.x, g.y, g.keep_x, g.keep_y, g.keep_w, g.keep_h}) key += "," + std::to_string(v);
        }
        session->pipeline->set_exposed_key(session->session_id, key, key == session->last_light);
        session->last_light = key;
    }
    if (session->region) {
        if (!session->pipeline->run_film_region(source, *session->region, negative, progress, error)) return false;
    } else {
#ifdef __APPLE__
    const char* checkpoint_mode = std::getenv("SPK_CHECKPOINT_MODE");
    const bool checkpoint_enabled = !session->params.settings.striped &&
        !(checkpoint_mode && std::strcmp(checkpoint_mode, "off") == 0);
    if (checkpoint_enabled) {
        Json key = read_params(session->params);
        // Reconstruct rather than erase: unknown future fields conservatively
        // invalidate. In particular scene_curve and halation's zero crossing
        // are included. Session identity pins the source and loaded resources.
        Json prefix = Json::object();
        for (const auto& kv : key.fields()) {
            if (kv.first != "grain_amount" && kv.first != "grain_active" && kv.first != "grain_sublayers_active"
                && kv.first != "grain_softness_um")
                prefix.set(kv.first, kv.second);
        }
        prefix.set("tier", Json(std::string(tier.name)));
        prefix.set("width", Json(double(source.w))); prefix.set("height", Json(double(source.h)));
        prefix.set("stage", Json(std::string("pre-grain-v1")));
        const std::string cache_key = prefix.dump();
        const bool previously_observed = session->observed_prefix_key == cache_key;
        auto& slot = DiskCheckpoint::shared();
        Image restored;
        CheckpointInfo info;
        const bool hit = slot.restore(session->session_id, cache_key, session->engine->gpu, restored, info);
        if (hit && !session->pipeline->set_overscan_frame(info.frame_w, info.frame_h, error)) return false;
        const bool probe = previously_observed && session->checkpoint_after_grain_edit;
        auto observe = [&](const Image& image, double prefix_ms) {
            session->observed_prefix_key = cache_key;
            if (!probe) return;
            CheckpointInfo saved;
            saved.w = image.w; saved.h = image.h; saved.prefix_ms = prefix_ms;
            session->pipeline->overscan_frame(saved.frame_w, saved.frame_h);
            saved.exposure = session->pipeline->last_auto_exposure_ev();
            slot.save(session->session_id, cache_key, session->engine->gpu, image, saved);
        };
        if (!session->pipeline->run_film_checkpoint(source, negative, hit ? &restored : nullptr,
                                                   hit ? info.exposure : std::nullopt, probe, observe, progress, error)) {
            slot.release(session->session_id); return false;
        }
        session->checkpoint_after_grain_edit = false;
    } else {
        DiskCheckpoint::shared().release(session->session_id);
        session->observed_prefix_key.clear();
        session->checkpoint_after_grain_edit = false;
        if (!run_film_for(session, source, negative, progress, error)) return false;
    }
#else
    if (!run_film_for(session, source, negative, progress, error)) return false;
#endif
    }
    state.applied_ev = session->pipeline->last_auto_exposure_ev();
    session->pipeline->overscan_frame(state.overscan_frame_w, state.overscan_frame_h);
    if (progress) progress->auto_exposure_ev = state.applied_ev;
    // The negative is what every subsequent slider drag reprints from, so it
    // has to outlive the frame arena. Copying it here is also what makes a
    // reprint grain-consistent for free: the realisation is baked in and is
    // never redrawn.
    gpu::Gpu* gpu = session->engine->gpu;
    if (!gpu->flush(error)) return false;
    // What no node's timer sees (`SPEKTRALAB_NODE_TIMINGS`): the copy that keeps the negative.
    const auto keep_started = std::chrono::steady_clock::now();
    Image kept;
    kept.h = negative.h; kept.w = negative.w; kept.c = 3;
    if (session->pipeline->negative_in_place()) {
        state.spare = Image{};
        state.negative = negative;
        state.has_negative = true;
        out = negative;
        return true;
    }
    // The cached negative is the other holding RFC-020 §4.7 names: every
    // reprint reads it, it lives as long as the session, and at the full
    // tier it is the second 1.22 GB plane.
    if (state.spare.buf && state.spare.bytes() == negative.bytes()) kept.buf = std::move(state.spare.buf);
    else kept.buf = gpu->alloc_file_backed(negative.bytes(), error);
    state.spare = Image{};
    if (!kept.buf || !gpu->copy(kept.buf.get(), 0, negative.buf.get(), 0,
                                negative.bytes(), error)) return false;
    if (progress && progress->detailed) {
        if (!gpu->flush(error)) return false;
        progress->node_ms["engine.keep_negative"] += std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - keep_started).count();
    }
    state.negative = kept;
    state.has_negative = true;
    out = kept;
    return true;
}

// The rgba16 result: a fresh buffer with texture-aligned rows, a texture over
// it, and the only reference handed to the caller. RFC-014 §2.2's zero copy,
// and the deletion of `_write_rgba16` -- 10 ms of a 30.6 ms reprint, and a
// 364 MB file at the full tier.
//
// A *fresh* buffer, not a pooled one, and not one kept per tier. The frontend
// keeps the last eight frames' live textures resident so switching frames is
// instant; a buffer the engine reused on the next render of the same tier
// would turn those cached textures into a different photograph without
// anything changing hands. So each render allocates, and the texture's own
// reference to the buffer is what keeps the pixels alive for exactly as long
// as the caller is looking at them.
// Nanoseconds the Mac has been awake. `steady_clock` is `CLOCK_MONOTONIC_RAW`
// in Apple's libc++, which counts sleep: a render measured across a sleep
// reads as one that took all night.
uint64_t awake_ns() {
#if defined(__APPLE__)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
#endif
}

// What `spk_progress` reports about a finished render's time, beside the
// result's `elapsed_ms`. After `end_frame`, on the thread that rendered.
void note_timing(spk_session* session, gpu::Gpu* gpu, uint64_t awake_started) {
    session->progress.awake_ms = double(awake_ns() - awake_started) / 1e6;
    session->progress.gpu = gpu->frame_stats();
}

// The 16-bit rows as the caller's result: a texture over them, holding their one reference.
bool hand_over(gpu::Gpu* gpu, const gpu::BufferRef& buffer, uint32_t w, uint32_t h, uint32_t stride, spk_result* out,
               std::string& error) {
    out->width = w;
    out->height = h;
    out->row_stride_px = stride;
    out->texture = gpu->texture(buffer.get(), w, h, stride, error);
    if (!out->texture) return false;
#ifndef __APPLE__
    // The headless Vulkan result owns a separate CPU copy. The dispatch
    // buffer is released when this function returns.
    out->rgba16 = static_cast<const uint16_t*>(out->texture);
#else
    // Metal textures retain shared storage; this view stays valid for
    // exactly the texture's lifetime without a host readback.
    out->rgba16 = static_cast<const uint16_t*>(gpu->contents(buffer.get()));
#endif
    // The engine's own reference goes with `buffer`: the texture holds one, so the pixels live.
    return true;
}

// A print that needs no plane between the negative and the screen (`print_direct.cpp`). `with`: a pipeline that is
// not the session's (its Digital Intermediate, whatever paper it shows).
bool print_directly(spk_session* session, const Image& negative, spk_result* out, bool& declined, std::string& error,
                    Pipeline* with = nullptr) {
    gpu::Gpu* gpu = session->engine->gpu;
    const uint32_t align = gpu->texture_row_alignment_px();
    const Pipeline::Region* region = session->region ? &*session->region : nullptr;
    const uint32_t w = region ? region->keep_w : negative.w, h = region ? region->keep_h : negative.h;
    const uint32_t stride = ((w + align - 1) / align) * align;
    gpu::BufferRef buffer = gpu->alloc_result(size_t(stride) * h * 4 * sizeof(uint16_t), error);
    if (!buffer || !(with ? with : session->pipeline.get())->run_print_direct(negative, buffer, stride, &session->progress, declined, error, region)) return false;
    return declined || hand_over(gpu, buffer, w, h, stride, out, error);
}

bool materialise(spk_session* session, const Image& rgb, spk_result* out, std::string& error,
                 Pipeline* encoder = nullptr) {
    gpu::Gpu* gpu = session->engine->gpu;
    const uint32_t align = gpu->texture_row_alignment_px();
    const uint32_t stride = ((rgb.w + align - 1) / align) * align;
    const size_t bytes = size_t(stride) * rgb.h * 4 * sizeof(uint16_t);
    gpu::BufferRef buffer = gpu->alloc_result(bytes, error);
    if (!buffer) return false;

    const uint32_t meta[3] = {uint32_t(rgb.pixels()), rgb.w, stride};
    // `encoder` is the pipeline that made `rgb` with its encode deferred (`set_defer_encode`):
    // if it left one pending, this pass does it on the way to 16 bits.
    gpu::BufferRef matrix;
    uint32_t mode = 0;
    bool ok;
    if (encoder && encoder->take_pending_encode(matrix, mode)) {
        const uint32_t meta_e[4] = {meta[0], meta[1], meta[2], mode};
        ok = gpu->dispatch("spk_cctf_to_rgba16",
                           {gpu::Arg::buf(rgb.buf), gpu::Arg::buf(matrix), gpu::Arg::inline_bytes(meta_e, 4),
                            gpu::Arg::buf(buffer)},
                           rgb.pixels(), error) && gpu->flush(error);
    } else {
        ok = gpu->dispatch("spk_to_rgba16",
                           {gpu::Arg::buf(rgb.buf), gpu::Arg::inline_bytes(meta, 3),
                            gpu::Arg::buf(buffer)},
                           rgb.pixels(), error) && gpu->flush(error);
    }
    return ok && hand_over(gpu, buffer, rgb.w, rgb.h, stride, out, error);
}


spk_status render_tier(spk_session* session, const char* tier_name, bool use_reprint,
                       spk_result* out) {
    if (!session || !out) { g_error = "session or result is null"; return SPK_ERR_INVALID_ARG; }
    const Tier* tier = find_tier(tier_name);
    if (!tier) {
        g_error = std::string("unknown tier '") + (tier_name ? tier_name : "(null)") +
                  "'; expected live, preview or full";
        return SPK_ERR_INVALID_ARG;
    }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    std::memset(out, 0, sizeof *out);
    // RFC-052 §6.4: refused before anything runs, reprint included, and as the
    // caller's mistake rather than the GPU's.
    if (std::string mismatch = scene_layers_mismatch(session->params.camera.scene_layers,
                                                     session->scene_layers.get());
        !mismatch.empty()) {
        g_error = mismatch;
        return SPK_ERR_USER;
    }

    if (session->region) {
        if (tier->long_edge != 0) { g_error = "a region session renders the full tier"; return SPK_ERR_USER; }
        if (std::string why = session->pipeline->region_refusal(); !why.empty()) { g_error = "region: " + why; return SPK_ERR_USER; }
    }

    gpu::Gpu* gpu = session->engine->gpu;
    const auto started = std::chrono::steady_clock::now();
    const uint64_t awake_started = awake_ns();
    session->progress = Progress{};
    session->progress.progress_id = "p" + std::to_string(next_id());
    // Opt-in, because turning it on serialises every node. See Progress.
    session->progress.detailed = std::getenv("SPEKTRALAB_NODE_TIMINGS") != nullptr;

    gpu->begin_frame();
    // RFC-020 §3.2, after the frame marker so that an event arriving as this
    // render starts belongs to it. One-shot: the flag describes *this* render,
    // not a state every later one also inherits.
    session->progress.memory_pressure_critical = gpu->take_critical_pressure();
    if (session->progress.memory_pressure_critical) session->engine->setup_cache.release_exposed();
    std::string error;
    const bool had_negative = session->tiers[tier->name].has_negative;
    if (!use_reprint && had_negative) {
        // `spk_render` is the `preview_render(layer: "shoot")` path: it exists
        // to force the film side to run. Without this it returned the cached
        // negative and was identical to `spk_reprint` in everything but the
        // flag it reported -- which happened to look right, because a
        // shoot-layer `set_params` drops the negative before this is reached.
        retire_negative(session->tiers[tier->name]);
    }
    Image negative, rgb;
    // Before anything runs, and from the tier image rather than from whatever
    // the pipeline last saw: a print-layer rebuild hands us a fresh pipeline
    // that has never rendered a frame, and the negative it is about to reprint
    // may be one the *previous* pipeline made.
    Image tier_source;
    bool ok = tier_image(session, *tier, tier_source, error);
    if (ok) session->pipeline->set_source_long_edge(std::max(tier_source.h, tier_source.w),
                                                  std::max(session->source.h, session->source.w));
    if (ok && session->region) {
        const uint32_t edge = std::max(session->region->frame_w, session->region->frame_h);
        session->pipeline->set_source_long_edge(edge, edge);
    }
    if (ok) ok = negative_for(session, *tier, &session->progress, negative, error);
    // After the negative, which a film run lays out for itself: this is for
    // the cached one, whose layout the pipeline may never have made (a
    // print-layer rebuild) or may have replaced with another tier's.
    if (ok) {
        const spk_session::TierState& state = session->tiers[tier->name];
        ok = session->pipeline->set_overscan_frame(state.overscan_frame_w, state.overscan_frame_h, error);
    }
    bool direct = ok && session->pipeline->print_direct_wanted();
    if (direct) {
        bool declined = false;   // a curve its tables cannot hold: the nodes print it
        ok = print_directly(session, negative, out, declined, error);
        direct = !declined;
    }
#ifdef __APPLE__
    // This frame goes nowhere but the canvas buffer, so its encode waits for that pass.
    session->pipeline->set_defer_encode(!session->params.settings.striped);
#endif
    if (ok && !direct) ok = session->region
            ? session->pipeline->run_print_region(negative, *session->region, rgb, &session->progress, error)
            : run_print_for(session, negative, rgb, &session->progress, error);
    session->pipeline->set_defer_encode(false);
    const auto materialise_started = std::chrono::steady_clock::now();
    if (ok && !direct) ok = materialise(session, rgb, out, error, session->pipeline.get());
    if (session->progress.detailed)
        session->progress.node_ms["engine.materialise"] += std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - materialise_started).count();
    gpu->end_frame();

    if (!ok) {
        g_error = error;
        return error == "render cancelled" ? SPK_ERR_CANCELLED : SPK_ERR_GPU;
    }
    out->elapsed_ms = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count();
    note_timing(session, gpu, awake_started);
    out->reprint = use_reprint && had_negative ? 1 : 0;
    out->negative_was_cached = use_reprint && had_negative ? 1 : 0;
    std::snprintf(out->progress_id, sizeof out->progress_id, "%s",
                  session->progress.progress_id.c_str());
    session->progress.done = true;
    return SPK_OK;
}

}  // namespace

spk_status spk_region_plan(spk_session* session, uint32_t frame_width, uint32_t frame_height, spk_region* region,
                           char** out_json) {
    if (!session || !region || frame_width == 0 || frame_height == 0) { g_error = "session or region is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    if (region->keep_width == 0 || region->keep_height == 0 || region->keep_x >= frame_width ||
        region->keep_y >= frame_height || region->keep_width > frame_width - region->keep_x ||
        region->keep_height > frame_height - region->keep_y) {
        g_error = "region: the picture asked for is not in the frame";
        return SPK_ERR_INVALID_ARG;
    }
    if (std::string why = session->pipeline->region_refusal(); !why.empty()) { g_error = "region: " + why; return SPK_ERR_USER; }
    const uint32_t halo = session->pipeline->region_halo(std::max(frame_width, frame_height));
    region->frame_width = frame_width; region->frame_height = frame_height;
    // On the frame's own grid of half-size cells (`Blur::kGrid`), or the region's wide blurs would be made on another.
    region->x = (region->keep_x > halo ? region->keep_x - halo : 0) / Blur::kGrid * Blur::kGrid;
    region->y = (region->keep_y > halo ? region->keep_y - halo : 0) / Blur::kGrid * Blur::kGrid;
    region->width = std::min(frame_width, region->keep_x + region->keep_width + halo) - region->x;
    region->height = std::min(frame_height, region->keep_y + region->keep_height + halo) - region->y;
    if (region->seed == 0) region->seed = 1;
    if (out_json) {
        Json reply = Json::object();
        reply.set("halo", Json(double(halo)));
        *out_json = dup_json(reply);
    }
    return SPK_OK;
}

spk_status spk_set_region(spk_session* session, const spk_region* region) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    if (region) {
        const spk_region& r = *region;
        const bool holds = r.width == session->source.w && r.height == session->source.h &&
            r.x <= r.frame_width && r.width <= r.frame_width - r.x && r.y <= r.frame_height && r.height <= r.frame_height - r.y &&
            r.keep_width > 0 && r.keep_height > 0 && r.keep_x >= r.x && r.keep_y >= r.y &&
            r.keep_x - r.x <= r.width && r.keep_width <= r.width - (r.keep_x - r.x) &&
            r.keep_y - r.y <= r.height && r.keep_height <= r.height - (r.keep_y - r.y);
        if (!holds) { g_error = "region: the session's source is not the rectangle named, or does not hold the picture"; return SPK_ERR_INVALID_ARG; }
    }
    for (auto& kv : session->tiers) retire_negative(kv.second);
    session->region.reset();
    if (region) session->region = Pipeline::Region{region->frame_width, region->frame_height, region->x, region->y,
                                                   region->keep_x, region->keep_y, region->keep_width, region->keep_height,
                                                   region->seed ? region->seed : 1u};
    return SPK_OK;
}

spk_status spk_reprint(spk_session* session, const char* tier, spk_result* out) {
    return render_tier(session, tier, /*use_reprint=*/true, out);
}

spk_status spk_render(spk_session* session, const char* tier, spk_result* out) {
    return render_tier(session, tier, /*use_reprint=*/false, out);
}

}  // extern "C"

// The LUT methods' helpers, outside the C block: they take and return C++
// types, and a C-linkage function that returns a `Json` is a warning today
// and a collision the first time two translation units agree on a name.
namespace {

// One stock's table on the device, uploaded on first use and kept for the
// engine's lifetime. Persistent rather than pooled: 431 kB that every
// subsequent flip reads, in a pool sized for full-frame buffers.
bool lut_buffer_for(spk_engine* engine, const PrintLut& lut, gpu::BufferRef& out,
                    std::string& error) {
    auto it = engine->print_lut_buffers.find(lut.stock);
    if (it != engine->print_lut_buffers.end()) { out = it->second; return true; }
    gpu::BufferRef buffer = engine->gpu->upload_persistent(
        lut.table.data(), lut.table.size() * sizeof(float), error);
    if (!buffer) return false;
    engine->print_lut_buffers[lut.stock] = buffer;
    out = buffer;
    return true;
}

// The mismatch warning PRD §7.3 requires. The table is baked through a
// specific negative's dye spectra as well as through the paper, so a session
// on a different film is an approximation whose error nobody has measured --
// which is worth saying rather than silently answering.
Json film_mismatch_warning(const PrintLut& lut, const std::string& film) {
    if (lut.paired_film == film) return Json();
    return Json("LUT was baked against film '" + lut.paired_film + "' but the session uses '" +
                film + "'; the print+scan chain is coupled to the negative's dye spectra, so "
                "this is an approximation with unmeasured error");
}

// The half both LUT methods share: resolve the stock, take the session's
// negative for `tier`, and leave the table on the device ready to index.
const PrintLut* prepare_lut(spk_session* session, const char* print_stock, const Tier& tier,
                            Image& negative, gpu::BufferRef& table, std::string& error) {
    spk_engine* engine = session->engine;
    const std::string stock = (print_stock && *print_stock) ? print_stock
                                                            : session->params.print_stock;
    const PrintLut* lut = engine->print_luts.get(engine->blob, stock, error);
    if (!lut) return nullptr;
    if (!lut_buffer_for(engine, *lut, table, error)) return nullptr;

    Image tier_source;
    if (!tier_image(session, tier, tier_source, error)) return nullptr;
    // The same ordering `render_tier` uses, and for the same reason: the film
    // side needs the frame's pixel pitch, and a pipeline rebuilt by a
    // print-layer edit has never seen one.
    session->pipeline->set_source_long_edge(std::max(tier_source.h, tier_source.w),
                                              std::max(session->source.h, session->source.w));
    if (!negative_for(session, tier, &session->progress, negative, error)) return nullptr;
    return lut;
}

}  // namespace

extern "C" {

const char* spk_print_lut_catalog(spk_engine* engine) {
    if (!engine) return "{}";
    const std::string& catalog = engine->print_luts.catalog_json();
    return catalog.empty() ? "{}" : catalog.c_str();
}

spk_status spk_print_lut_table(spk_engine* engine, const char* print_stock,
                               const float** out_table, uint32_t* out_size) {
    if (!engine || !print_stock || !out_table || !out_size) {
        g_error = "engine, print_stock, out_table and out_size are all required";
        return SPK_ERR_INVALID_ARG;
    }
    g_error.clear();
    std::lock_guard<std::mutex> guard(engine->lock);
    std::string error;
    const PrintLut* lut = engine->print_luts.get(engine->blob, print_stock, error);
    if (!lut) { g_error = error; return SPK_ERR_USER; }
    *out_table = lut->table.data();
    *out_size = lut->size;
    return SPK_OK;
}

spk_status spk_output_transform(spk_engine* engine, const char* src_cs, const char* dst_cs,
                                const char* gamut_compress_json,
                                char** out_json, const float** out_cmax,
                                uint32_t* out_cmax_count) {
    if (!engine || !src_cs || !dst_cs || !out_json || !out_cmax || !out_cmax_count) {
        g_error = "engine, src_cs, dst_cs, out_json, out_cmax and out_cmax_count are all required";
        return SPK_ERR_INVALID_ARG;
    }
    g_error.clear();
    const std::string src(src_cs), dst(dst_cs);
    const Colour& colour = engine->colour;

    // Both ends must be spaces this build can actually render in. An unknown
    // name fails **here** and by name -- never by falling back, which is how a
    // picture ends up in a space nobody asked for. And it fails *before*
    // anything expensive: `colourspace` is a map lookup, while the C_max table
    // below is 46,080 bisections, so a typo costs nothing.
    const Colour::Colourspace* src_space = nullptr;
    const Colour::Colourspace* dst_space = nullptr;
    std::string error;
    if (!colour.colourspace(src, src_space, error)) { g_error = "source: " + error; return SPK_ERR_USER; }
    if (!colour.colourspace(dst, dst_space, error)) { g_error = "target: " + error; return SPK_ERR_USER; }
    // A transfer function the kernels can name. `cctf_mode_for` answers 4
    // ("identity") for anything it does not know, and an identity curve is
    // only *right* for the ACES spaces -- a space that is neither baked as a
    // CCTF nor one of them would come out silently un-encoded, so it is
    // refused rather than guessed at.
    if (!colour.known_cctf(src) || !colour.known_cctf(dst)) {
        const std::string& bad = colour.known_cctf(src) ? dst : src;
        g_error = "no transfer function baked for colour space '" + bad + "'";
        return SPK_ERR_USER;
    }
    // The whitepoint is what a chromatic adaptation is *between*. Every space
    // in today's blob carries one, so this does not fire on the shipped data;
    // it is here because the failure it would prevent is silent.
    // `Colourspace::whitepoint` defaults to (0, 0), so a space baked without
    // one does not fail at adaptation -- it divides by zero and returns a
    // matrix that renders a plausible, wrong picture.
    if (src_space->whitepoint[1] == 0.0 || dst_space->whitepoint[1] == 0.0) {
        const std::string& bad = src_space->whitepoint[1] == 0.0 ? src : dst;
        g_error = "no whitepoint baked for colour space '" + bad + "'";
        return SPK_ERR_USER;
    }

    // --- the gamut compression's own settings ------------------------------
    // `gamut_compress_json` is the caller's override and NULL means the spec
    // every session gets (`output_default()`: cam16ucs, lightness compression
    // on, the standard knee). No wire field can change it, so NULL is what a
    // session actually has; the override exists because the *app* decides when
    // to skip the step, and a caller that has already flipped it should not
    // have to come back for the tables.
    GamutCompressSpec og = GamutCompressSpec::output_default();
    if (gamut_compress_json && *gamut_compress_json) {
        Json spec = Json::object();
        if (!Json::parse(gamut_compress_json, spec, error)) {
            g_error = "gamut_compress: " + error;
            return SPK_ERR_INVALID_ARG;
        }
        if (spec.has("algorithm")) og.algorithm = spec.at("algorithm").as_string();
        if (spec.has("lightness_compression_active"))
            og.lightness_compression_active = spec.at("lightness_compression_active").as_bool();
        auto triple = [&](const char* key, double out[3]) {
            const Json& j = spec.at(key);
            if (!j.is_array() || j.items().size() != 3) return;
            for (size_t i = 0; i < 3; ++i) out[i] = j.items()[i].as_double();
        };
        triple("knee", og.knee);
        triple("lightness_compression", og.lightness_compression);
    }
    if (og.algorithm != "off" && og.algorithm != "cam16ucs") {
        g_error = "output gamut compression '" + og.algorithm + "' is not implemented "
                  "(only cam16ucs and off)";
        return SPK_ERR_USER;
    }

    // --- the linear matrix -------------------------------------------------
    // CAT02, the same transform the CAM16 setup and the scan's XYZ -> RGB use.
    // ProPhoto is D50 and every display and export space here is D65, so this
    // is where the picture's white actually moves.
    Mat3 matrix;
    if (!colour.matrix_RGB_to_RGB(src, dst, "CAT02", matrix, error)) { g_error = error; return SPK_ERR_USER; }
    // Plain row-major -- `out[i] = sum_j m[3i + j] * x[j]` -- and written down
    // as such because the app's kernel is the other side of a boundary the two
    // matrix conventions have already crossed wrongly once (AGENTS.md trap 20:
    // a transposed matrix here reads as a grading decision, not as a bug).
    double row[9];
    matrix.to_row_major(row);

    // --- CAM16-UCS into the destination ------------------------------------
    const Cam16Setup* cached = nullptr;
    if (!engine->setup_cache.cam16(colour, dst, cached, error)) { g_error = error; return SPK_ERR_USER; }
    double m2x[9], m2r[9];
    row_major(cached->m_to_xyz, m2x);   // `spk_cam16ucs_compress`'s convention
    row_major(cached->m_to_rgb, m2r);
    const double consts[22] = {
        cached->F_L, cached->N_bb, cached->N_cb, cached->n, cached->z, cached->A_w,
        cached->c, cached->N_c,
        cached->l_grid.front(), cached->l_grid.back(),
        cached->h_grid.front(), cached->h_grid[1] - cached->h_grid[0],
        og.knee[0], og.knee[1], og.knee[2],
        og.lightness_compression_active ? og.lightness_compression[0] : 0.0,
        og.lightness_compression_active ? og.lightness_compression[1] : 1.0,
        og.lightness_compression_active ? og.lightness_compression[2] : 1.0,
        cached->white_Jp, cached->D_rgb[0], cached->D_rgb[1], cached->D_rgb[2],
    };

    Json reply = Json::object();
    reply.set("source_color_space", Json(src));
    reply.set("target_color_space", Json(dst));
    reply.set("source_cctf_mode", Json(double(cctf_mode_for(src))));
    reply.set("target_cctf_mode", Json(double(cctf_mode_for(dst))));
    auto numbers = [](const double* v, size_t n) {
        Json a = Json::array();
        for (size_t i = 0; i < n; ++i) a.push(Json(v[i]));
        return a;
    };
    reply.set("matrix", numbers(row, 9));

    Json compress = Json::object();
    compress.set("algorithm", Json(og.algorithm));
    compress.set("m_to_xyz", numbers(m2x, 9));
    compress.set("m_to_rgb", numbers(m2r, 9));
    compress.set("k", numbers(consts, 22));
    compress.set("cmax_rows", Json(double(cached->l_grid.size())));
    compress.set("cmax_cols", Json(double(cached->h_grid.size())));
    // The lightness compression's gate, and it has to travel: when it is off,
    // `k[15..17]` are zeroed/neutralised above, but the kernel cannot infer
    // *that* from them -- a gate of 1 with those values is not an identity.
    compress.set("lightness_compression_active", Json(og.lightness_compression_active));
    reply.set("gamut_compress", std::move(compress));

    // --- the table, as float32 the caller can upload -----------------------
    // Engine-owned and kept for the engine's lifetime, exactly as
    // `spk_print_lut_table`'s table is: an `unordered_map` is node-based, so a
    // pointer to an existing value survives every later insert. The cache
    // holds doubles (the bisection needs them) and the kernel reads float32,
    // so the narrowing is done once, here, rather than per upload.
    std::lock_guard<std::mutex> guard(engine->lock);
    auto it = engine->cam16_cmax_f32.find(dst);
    if (it == engine->cam16_cmax_f32.end()) {
        std::vector<float> narrowed;
        narrowed.reserve(cached->c_max_table.size());
        for (double v : cached->c_max_table) narrowed.push_back(float(v));
        it = engine->cam16_cmax_f32.emplace(dst, std::move(narrowed)).first;
    }
    *out_cmax = it->second.data();
    *out_cmax_count = uint32_t(it->second.size());
    *out_json = dup_json(reply);
    return SPK_OK;
}

spk_status spk_preview_stock_lut(spk_session* session, const char* print_stock,
                                 const char* tier_name, spk_result* out, char** out_json) {
    if (!session || !out) { g_error = "session or result is null"; return SPK_ERR_INVALID_ARG; }
    const Tier* tier = find_tier(tier_name ? tier_name : "live");
    if (!tier) {
        g_error = std::string("unknown tier '") + tier_name + "'; expected live, preview or full";
        return SPK_ERR_INVALID_ARG;
    }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    std::memset(out, 0, sizeof *out);

    gpu::Gpu* gpu = session->engine->gpu;
    const auto started = std::chrono::steady_clock::now();
    const uint64_t awake_started = awake_ns();
    session->progress = Progress{};
    session->progress.progress_id = "p" + std::to_string(next_id());

    gpu->begin_frame();
    std::string error;
    Image negative, rgb;
    gpu::BufferRef table;
    const PrintLut* lut = prepare_lut(session, print_stock, *tier, negative, table, error);
    bool ok = lut != nullptr;

    // The apply itself is timed on its own, because that is the number the
    // path exists for and the negative in front of it may or may not have
    // been cached. 24 ms at 45 MP; a cold negative is seconds.
    double apply_ms = 0.0;
    if (ok) {
        const auto apply_started = std::chrono::steady_clock::now();
        rgb.h = negative.h; rgb.w = negative.w; rgb.c = 3;
        rgb.buf = gpu->alloc(rgb.bytes(), error);
        ok = static_cast<bool>(rgb.buf);
        if (ok) {
            const uint32_t meta[2] = {uint32_t(rgb.pixels()), lut->size};
            ok = gpu->dispatch("spk_lut3d_trilinear",
                               {gpu::Arg::buf(negative.buf), gpu::Arg::buf(table),
                                gpu::Arg::inline_bytes(lut->lo, 3),
                                gpu::Arg::inline_bytes(lut->inv_span, 3),
                                gpu::Arg::inline_bytes(meta, 2), gpu::Arg::buf(rgb.buf)},
                               rgb.pixels(), error) && gpu->flush(error);
        }
        apply_ms = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - apply_started).count();
    }
    if (ok) ok = materialise(session, rgb, out, error);
    gpu->end_frame();
    if (!ok) {
        g_error = error;
        return lut ? SPK_ERR_GPU : SPK_ERR_USER;
    }

    out->elapsed_ms = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count();
    note_timing(session, gpu, awake_started);
    // Reported as a reprint because that is what it is -- the negative was
    // reused and only the print side was replaced.
    out->reprint = 1;
    out->negative_was_cached = 1;
    std::snprintf(out->progress_id, sizeof out->progress_id, "%s",
                  session->progress.progress_id.c_str());
    session->progress.done = true;

    if (out_json) {
        Json reply = Json::object();
        reply.set("print_stock", Json(lut->stock));
        reply.set("tier", Json(std::string(tier->name)));
        reply.set("apply_ms", Json(apply_ms));
        reply.set("apply_backend", Json(std::string(kRenderCore)));
        reply.set("lut_source", Json(std::string("shipped")));
        reply.set("paired_film", Json(lut->paired_film));
        reply.set("declared_pairing", Json(lut->declared_pairing));
        Json warning = film_mismatch_warning(*lut, session->params.film_stock);
        if (!warning.is_null()) reply.set("warning", std::move(warning));
        *out_json = dup_json(reply);
    }
    return SPK_OK;
}

spk_status spk_export_di(spk_session* session, const char* print_stock, spk_result* out,
                         char** out_json) {
    if (!session || !out) { g_error = "session or result is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    std::memset(out, 0, sizeof *out);

    gpu::Gpu* gpu = session->engine->gpu;
    const auto started = std::chrono::steady_clock::now();
    const uint64_t awake_started = awake_ns();
    session->progress = Progress{};
    session->progress.progress_id = "p" + std::to_string(next_id());

    gpu->begin_frame();
    std::string error;
    Image negative, di;
    gpu::BufferRef table;
    // Full tier: the DI file is the deliverable, not a preview.
    const PrintLut* lut = prepare_lut(session, print_stock, kTiers[2], negative, table, error);
    bool ok = lut != nullptr;
    if (ok) {
        di.h = negative.h; di.w = negative.w; di.c = 3;
        di.buf = gpu->alloc(di.bytes(), error);
        ok = static_cast<bool>(di.buf);
    }
    if (ok) {
        const uint32_t n = uint32_t(di.elements());
        ok = gpu->dispatch("spk_di_normalise",
                           {gpu::Arg::buf(negative.buf), gpu::Arg::inline_bytes(lut->lo, 3),
                            gpu::Arg::inline_bytes(lut->inv_span, 3),
                            gpu::Arg::inline_bytes(&n, 1), gpu::Arg::buf(di.buf)},
                           di.elements(), error) && gpu->flush(error);
    }
    if (ok) ok = materialise(session, di, out, error);
    gpu->end_frame();
    if (!ok) {
        g_error = error;
        return lut ? SPK_ERR_GPU : SPK_ERR_USER;
    }

    out->elapsed_ms = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count();
    note_timing(session, gpu, awake_started);
    out->reprint = 1;
    out->negative_was_cached = 1;
    std::snprintf(out->progress_id, sizeof out->progress_id, "%s",
                  session->progress.progress_id.c_str());
    session->progress.done = true;

    if (out_json) {
        Json reply = Json::object();
        reply.set("print_stock", Json(lut->stock));
        reply.set("lut_size", Json(double(lut->size)));
        reply.set("paired_film", Json(lut->paired_film));
        reply.set("declared_pairing", Json(lut->declared_pairing));
        Json warning = film_mismatch_warning(*lut, session->params.film_stock);
        if (!warning.is_null()) reply.set("warning", std::move(warning));
        *out_json = dup_json(reply);
    }
    return SPK_OK;
}

spk_status spk_render_digital_intermediate(spk_session* session, spk_result* out, char** out_json) {
    if (!session || !out) { g_error = "session or result is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    std::memset(out, 0, sizeof *out);
    if (out_json) *out_json = nullptr;
    if (session->params.film.info.is_positive()) {
        g_error = "a slide film has no orange mask and no negative to reverse, so it has no "
                  "Digital Intermediate";
        return SPK_ERR_USER;
    }

    spk_engine* engine = session->engine;
    gpu::Gpu* gpu = engine->gpu;
    const auto started = std::chrono::steady_clock::now();
    const uint64_t awake_started = awake_ns();
    session->progress = Progress{};
    session->progress.progress_id = "p" + std::to_string(next_id());

    // The session's own negative at full tier (cached when warm), through a
    // pipeline of its own with the DI switched on -- so the export does not
    // care which paper the canvas shows, and the session's pipeline and its
    // cached prints are untouched.
    Params params = session->params;
    params.io.digital_intermediate = true;
    params.io.scan_film = false;
    gpu->begin_frame();
    std::string error;
    Image tier_source, negative, rgb;
    bool direct = false;
    Pipeline pipeline(gpu, &engine->colour, &engine->blob, &engine->setup_cache);
    bool ok = tier_image(session, kTiers[2], tier_source, error);
    if (ok) {
        const uint32_t edge = std::max(tier_source.h, tier_source.w);
        const uint32_t frame = std::max(session->source.h, session->source.w);
        session->pipeline->set_source_long_edge(edge, frame);
        ok = negative_for(session, kTiers[2], &session->progress, negative, error) &&
             pipeline.build(params, error);
        if (ok) {
            pipeline.set_source_long_edge(edge, frame);
            const spk_session::TierState& state = session->tiers[kTiers[2].name];
            ok = pipeline.set_overscan_frame(state.overscan_frame_w, state.overscan_frame_h, error);
        }
        // (A region session's negative is the region and its context; the nodes hand that back as it is.)
        if (ok && !session->region && pipeline.print_direct_wanted()) {
            bool declined = false;
            ok = print_directly(session, negative, out, declined, error, &pipeline);
            direct = !declined;
        }
        if (ok && !direct) {
            ok = (params.settings.striped ? pipeline.run_print_striped(negative, rgb, nullptr, error)
                                          : pipeline.run_print(negative, rgb, nullptr, error)) &&
                 gpu->flush(error);
        }
    }
    if (ok && !direct) ok = materialise(session, rgb, out, error);
    gpu->end_frame();
    if (!ok) { g_error = error; return SPK_ERR_GPU; }

    out->elapsed_ms = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count();
    note_timing(session, gpu, awake_started);
    out->reprint = 1;
    out->negative_was_cached = 1;
    std::snprintf(out->progress_id, sizeof out->progress_id, "%s",
                  session->progress.progress_id.c_str());
    session->progress.done = true;
    if (out_json) {
        Json reply = Json::object();
        reply.set("encoding", Json(std::string("cineon")));
        reply.set("primaries", Json(params.io.output_color_space));
        reply.set("printing_density_paper", Json(params.di_paper.info.stock));
        *out_json = dup_json(reply);
    }
    return SPK_OK;
}

// RFC-052 §6.4, API-SPEC §23. The planes, gains and stamp of the session's
// 场景 layers; the stamp the wire must then name is `scene_layers`.
//
// **What it drops is every tier's negative, and nothing else.** The decoded
// source and the lens's kept copy (`TierState::lensed`) are before the node and
// are not touched, nor is the meter, which must not see a layer (§6.2); so a
// stroke costs a film run, never a decode or a lens pass. The pre-grain disk
// checkpoint goes too: its key is the wire, and a host that handed a new plane
// under a stamp it had used before would otherwise restore the old picture.
spk_status spk_set_scene_layers(spk_session* session, const spk_scene_layer* layers, uint32_t count,
                                const float frame_to_source[9], const char* stamp, char** out_json) {
    if (out_json) *out_json = nullptr;
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    if (count > SceneLayerSet::kMaxLayers) {
        g_error = "spk_set_scene_layers: " + std::to_string(count) + " layers; at most " +
                  std::to_string(SceneLayerSet::kMaxLayers);
        return SPK_ERR_INVALID_ARG;
    }
    if (count > 0 && !layers) { g_error = "spk_set_scene_layers: layers is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    spk_engine* engine = session->engine;
    auto set = std::make_shared<SceneLayerSet>();
    set->stamp = stamp ? stamp : "";
    if (frame_to_source) {
        for (int k = 0; k < 9; ++k) {
            if (!std::isfinite(frame_to_source[k])) {
                g_error = "spk_set_scene_layers: frame_to_source[" + std::to_string(k) + "] is not finite";
                return SPK_ERR_INVALID_ARG;
            }
            set->frame_to_source[k] = double(frame_to_source[k]);
        }
    }
    for (uint32_t i = 0; i < count; ++i) {
        const spk_scene_layer& in = layers[i];
        const std::string name = "spk_set_scene_layers: layer " + std::to_string(i) + ": ";
        if (!in.plane) { g_error = name + "plane is null"; return SPK_ERR_INVALID_ARG; }
        // 16384: past any plane §4.4's L_c (4096) or a raised one would make.
        if (in.width == 0 || in.height == 0 || in.width > 16384 || in.height > 16384) {
            g_error = name + std::to_string(in.width) + " x " + std::to_string(in.height) +
                      " is not a plane (1 to 16384 a side)";
            return SPK_ERR_INVALID_ARG;
        }
        if (!(std::isfinite(in.coverage) && in.coverage >= 0.0f && in.coverage <= 1.0f)) {
            g_error = name + "coverage " + std::to_string(in.coverage) + " is outside [0, 1]";
            return SPK_ERR_INVALID_ARG;
        }
        SceneLayerSet::Layer layer;
        for (int c = 0; c < 3; ++c) {
            if (!std::isfinite(in.log_gain[c])) { g_error = name + "log_gain is not finite"; return SPK_ERR_INVALID_ARG; }
            layer.log_gain[c] = double(in.log_gain[c]);
        }
        std::string error;
        const size_t bytes = size_t(in.width) * size_t(in.height) * sizeof(uint16_t);
#ifdef __APPLE__
        layer.plane = engine->gpu->borrow(in.plane, bytes, error);
#else
        // Off Apple the plane is the host's memory, copied to the device (Vulkan has no borrowed buffers
        // here); padded to whole 32-bit words, which the kernel reads it as.
        {
            std::vector<uint16_t> copy(size_t(in.width) * in.height + 1, 0);
            std::memcpy(copy.data(), in.plane, bytes);
            layer.plane = engine->gpu->upload_persistent(copy.data(), ((bytes + 3) / 4) * 4, error);
        }
#endif
        if (!layer.plane) { g_error = name + error; return SPK_ERR_INVALID_ARG; }
        layer.width = in.width;
        layer.height = in.height;
        layer.coverage = double(in.coverage);
        set->colour = set->colour || (layer.coverage > 0.0 && (layer.log_gain[0] != layer.log_gain[1] ||
                                                               layer.log_gain[1] != layer.log_gain[2]));
        set->plane_bytes += bytes;
        set->layers.push_back(std::move(layer));
    }
    Mat3 cone;
    std::string error;
    if (!scene_layer_cone_matrix(engine->colour, session->params.io.input_color_space, cone, error)) {
        g_error = error;
        return SPK_ERR_INTERNAL;
    }

    // The old set's planes are given back here, by the session and by the
    // pipeline both: "retained until the next call".
    session->scene_layers = set;
    engine->setup_cache.release_exposed(session->session_id);
    session->pipeline->set_scene_layers(set);
    for (auto& kv : session->tiers)
        if (kv.second.has_negative) retire_negative(kv.second);
#ifdef __APPLE__
    session->checkpoint_after_grain_edit = false;
    session->observed_prefix_key.clear();
    DiskCheckpoint::shared().release(session->session_id);
#endif

    Json out = Json::object();
    out.set("stamp", Json(set->stamp));
    out.set("count", Json(double(count)));
    out.set("colour", Json(set->colour));
    out.set("plane_bytes", Json(double(set->plane_bytes)));
    out.set("working_space", Json(session->params.io.input_color_space));
    const auto row = [](const double m[9]) {
        Json a = Json::array();
        for (int k = 0; k < 9; ++k) a.push(Json(m[k]));
        return a;
    };
    double cm[9], ci[9];
    row_major(cone, cm);
    row_major(cone.inverse(), ci);
    out.set("rgb_to_cone", row(cm));
    out.set("cone_to_rgb", row(ci));
    out.set("frame_to_source", row(set->frame_to_source));
    if (out_json) *out_json = dup_json(out);
    return SPK_OK;
}

spk_status spk_set_params(spk_session* session, const char* params_delta_json, char** out_json) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    g_error.clear();
    Json delta;
    std::string parse_error;
    if (!params_delta_json || !Json::parse(params_delta_json, delta, parse_error)) {
        g_error = "params_delta: " + parse_error;
        return SPK_ERR_USER;
    }
    std::string message, param;
    if (!validate_delta(delta, message, param)) { g_error = message; return SPK_ERR_USER; }

    std::lock_guard<std::mutex> guard(session->lock);
    spk_engine* engine = session->engine;
    const bool shoot = delta_touches_shoot(delta);
#ifndef __APPLE__
    // Reject before applying the delta, so a failed request cannot leave the
    // session's params ahead of its still-valid, previously built pipeline.
    if (const char* unported = windows_unported_delta_error(delta)) {
        g_error = unported;
        return SPK_ERR_USER;
    }
#endif
    const bool stock_change = delta.has("film_stock") || delta.has("print_stock");
    const bool rebuild = stock_change || delta_needs_rebuild(delta);
    // The live tier is the one piece of cached state a print-layer field can
    // invalidate: `preview_long_edge` changes both the size of its image and
    // the resolution its cached negative was made at. Taken before the delta
    // for the same reason the shoot flag is -- afterwards there is nothing to
    // compare against.
    const uint32_t live_edge_before = tier_long_edge(session->params, kTiers[0]);

    if (stock_change) {
        engine->setup_cache.release_exposed(session->session_id);   // the same name may be a changed profile
        session->last_light.clear();
        // A stock change rebuilds the parameter tree, because it needs a
        // profile load and a fresh digest. `settings` is carried across
        // deliberately: every field in it is a decision the *caller* made at
        // open, none is derived from a profile, and rebuilding it from
        // defaults is what silently replaced the GPU core with numba for the
        // rest of a session on the Python side.
        const SettingsParams settings = session->params.settings;
        Json current = read_params(session->params);
        for (const auto& kv : delta.fields()) current.set(kv.first, kv.second);
        Params fresh;
        std::string error;
        if (!init_params(engine->resources_dir,
                         current.at("film_stock").as_string(),
                         current.at("print_stock").as_string(),
                         engine->neutral_filters, fresh, error)) {
            g_error = error;
            return SPK_ERR_USER;
        }
        fresh.settings = settings;
        Json carry = Json::object();
        for (const auto& kv : current.fields())
            if (kv.first != "film_stock" && kv.first != "print_stock") carry.set(kv.first, kv.second);
        apply_delta(fresh, carry);
        // After `carry`, for the reason given at the call site in `open_frame`:
        // `init_params` has just reset the tree to the new stock's defaults,
        // and the product's defaults are not in `carry` because they have no
        // schema row to be read back through.
        apply_product_defaults(fresh, session->product_defaults);
        if (!digest(fresh, engine->neutral_filters, error)) { g_error = error; return SPK_ERR_USER; }
        session->params = fresh;
    } else {
        apply_delta(session->params, delta);
        // The one field whose meaning is a preset rather than a number: no
        // digest runs on this path, so the preset is re-read here.
        if (delta.has("antihalation_removed")) apply_halation_preset(session->params);
    }

    if (rebuild) {
        std::string error;
        auto pipeline = std::make_unique<Pipeline>(engine->gpu, &engine->colour, &engine->blob,
                                                   &engine->setup_cache);
        if (!pipeline->build(session->params, error)) { g_error = error; return SPK_ERR_USER; }
        session->pipeline = std::move(pipeline);
    } else {
        // The live path: written straight onto the pipeline's own copy, which
        // re-derives the enlarger's cheap constants on the next print run.
        session->pipeline->apply_live_delta(delta);
    }

#ifdef __APPLE__
    bool only_grain = !delta.fields().empty();
    for (const auto& kv : delta.fields())
        if (kv.first != "grain_amount" && kv.first != "grain_active" && kv.first != "grain_sublayers_active"
                && kv.first != "grain_softness_um") only_grain = false;
    if (only_grain) {
        session->checkpoint_after_grain_edit = true;
    } else if (!delta.fields().empty()) {
        // A stock reload with the same ID must also invalidate: it may have
        // loaded a changed profile. No old checkpoint survives a non-grain edit.
        session->checkpoint_after_grain_edit = false;
        session->observed_prefix_key.clear();
        DiskCheckpoint::shared().release(session->session_id);
    }
#endif

    // `preview_long_edge` is print-layer, but it is not free: the live tier's
    // image and its negative were made at the old edge, and a tier map keyed
    // by name alone would hand them back as if they were the new size. Drop
    // the whole state -- the image is rebuilt on the next render, the negative
    // re-renders once, and `applied_ev` is reapplied with it.
    if (tier_long_edge(session->params, kTiers[0]) != live_edge_before) {
        session->tiers["live"] = spk_session::TierState{};
    }

    if (shoot || (stock_change && delta.has("film_stock"))) {
        for (auto& kv : session->tiers) {
            if (kv.second.has_negative) {
                // The pixels are stale; the plane is what the re-render writes into.
                retire_negative(kv.second);
            }
        }
    }

    Json out = Json::object();
    out.set("invalidated", Json(std::string(shoot ? "shoot" : "print")));
    out.set("params", read_params(session->params));
    if (out_json) *out_json = dup_json(out);
    return SPK_OK;
}

spk_status spk_get_params(spk_session* session, char** out_json) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    if (out_json) *out_json = dup_json(read_params(session->params));
    return SPK_OK;
}

namespace {

// RFC-023 §8.1: the medium, measured by rendering a neutral ramp through the
// real pipeline at the session's own film, paper, enlarger and Exp. Comp. --
// never by composing profile metadata, which §15.2 measured under-predicting
// by ~30 %. What is switched off is what is stochastic, spatial across the
// ramp, or not part of the straight print: grain, halation, glare, the
// RFC-024 mask, EDR, the crop, and Scene Latitude itself. Auto-exposure is
// off because the ramp is already on the metered axis.
//
// **Glare is off although it is part of the print, and that is a measured
// trade.** It is the print's veil, and on Portra 400 + Portra Endura it moves
// the shadow boundary by 0.23 stop (-4.63 -> -4.86 EV) when the ramp is
// averaged over 16 rows. On this probe's ramp it is a stochastic field whose
// minimum sample became the "black" and put the boundary at -9.45 EV: a
// descriptor that moves between calls is worse than one that is 0.23 stop
// conservative. Halation moves neither boundary at all.
constexpr uint32_t kRampSamples = 1024, kRampRows = 8;
constexpr double kRampLo = -12.0, kRampHi = 12.0;

Params medium_probe_params(const Params& session) {
    Params p = session;
    p.camera.auto_exposure = false;
    p.camera.scene_latitude.active = false;
    p.film_render.grain.active = false;
    p.film_render.grain.sublayers_active = false;
    p.film_render.halation.active = false;
    // The ramp is the medium, not a frame of film: no rebate, no date.
    p.film_render.overscan.active = false;
    p.film_render.date_imprint.active = false;
    // Nor a leak or the lens in front of it (API-SPEC §21): the medium is the film's.
    p.film_render.leak.kind = "off";
    p.film_render.leak.edge = 0.0;
    p.camera.diffusion_filter.active = false;
    p.camera.lens_aberrations.active = false;
    p.print_render.glare.active = false;
    p.print_render.contrast_mask.active = false;
    p.print_render.edr_enabled = false;
    p.io.geometry = GeometryParams{};
    p.io.input_cctf_decoding = false;
    p.io.output_cctf_encoding = false;
    p.settings.striped = false;
    // RFC-035 §5.3: the medium is the film and paper's own, not the person's
    // edit of the scene. The Decode curve is a choice drawn *against* this
    // window, so measuring the window through it moved the reference under the
    // point being dragged (measured 2026-10-25: a +1 stop lift moved both lines
    // a stop, -4.63/+2.40 -> -5.63/+1.40). And Film Exposure is taken out where
    // it is a pure shift: with the enlarger not re-timed for it (the product,
    // `print_exposure_compensation = false`) the window at c is the window at 0
    // moved by -c to the 1e-4 stop (-4.6277/+2.3976 -> -5.6277/+1.3976), so the
    // probe runs once per film and paper and the reply shifts it
    // (`spk_scene_latitude`). With the enlarger re-timed (the reference) c
    // changes the window's shape, not only its place (-4.63/+2.40 ->
    // -5.20/+2.37), so there the probe keeps c and the shift is 0.
    p.camera.scene_curve.clear();
    // RFC-052 §6.2: nor through the person's 场景 layers, which are a local
    // edit of the scene; the probe's pipeline holds none, so a stamp left on
    // would refuse it.
    p.camera.scene_layers.clear();
    if (!p.enlarger.print_exposure_compensation) p.camera.exposure_compensation_ev = 0.0;
    // A slide's HDR scan (API-SPEC §19.1) is an output choice made over the
    // film, not the film: the stretch puts the clear base at page white, the
    // headroom and its output scale make the HDR rendition. Measured
    // 2026-11-06 on Provia 100F scanned: left in, the stretch moved the
    // medium's highlight boundary +2.08 -> +2.15 EV and H 4 x1/4 to +3.94, so
    // turning Enable HDR on moved the slide's Scene Placement window and its
    // gain curve, and the HDR rendition re-probed on every switch. The seed
    // draws a grain the probe has off; it would only split the key.
    p.io.scan_hdr_headroom = 0.0;
    p.io.scan_hdr_stretch = false;
    p.io.scan_hdr_output_scale = 1.0;
    p.settings.film_seed = 0;
    return p;
}

bool probe_medium(spk_session* session, slm::Medium& out, std::string& error) {
    const Params probe = medium_probe_params(session->params);
    spk_engine* engine = session->engine;
    Mat3 to_xyz;
    if (!engine->colour.matrix_RGB_to_XYZ(probe.io.output_color_space, nullptr, "CAT02", to_xyz, error))
        return false;

    std::vector<float> ramp(size_t(kRampSamples) * kRampRows * 3);
    out.ev.resize(kRampSamples);
    for (uint32_t j = 0; j < kRampSamples; ++j) {
        out.ev[j] = kRampLo + (kRampHi - kRampLo) * double(j) / double(kRampSamples - 1);
        const float v = float(slm::kMidgray * std::pow(2.0, out.ev[j]));
        for (uint32_t i = 0; i < kRampRows; ++i)
            for (int c = 0; c < 3; ++c) ramp[(size_t(i) * kRampSamples + j) * 3 + size_t(c)] = v;
    }

    Pipeline pipeline(engine->gpu, &engine->colour, &engine->blob, &engine->setup_cache);
    if (!pipeline.build(probe, error)) return false;
    pipeline.set_source_long_edge(kRampSamples, kRampSamples);
    gpu::Gpu* gpu = engine->gpu;
    Image in, negative, rgb;
    in.h = kRampRows; in.w = kRampSamples; in.c = 3;
    in.buf = gpu->upload(ramp.data(), ramp.size() * sizeof(float), error);
    if (!in.buf || !pipeline.run_film(in, negative, nullptr, error) ||
        !pipeline.run_print(negative, rgb, nullptr, error) || !gpu->flush(error)) return false;
    std::vector<float> pixels(rgb.elements());
    if (!gpu->read(rgb.buf.get(), 0, pixels.data(), rgb.bytes(), error)) return false;
    const float* px = pixels.data();
    // RFC-028: a Digital Intermediate writes Cineon log codes, not light. The
    // medium is then the DI itself -- the film's toe and the encoding's own
    // 10-bit ends -- so the codes are decoded before the luminance is taken.
    const bool di = probe.io.digital_intermediate && !probe.io.scan_film &&
                    !probe.film.info.is_positive();
    auto light = [&](float v) -> double {
        if (!di) return double(v);
        // The codes' own log scale, without Cineon's black offset: with it
        // the film base decodes to exactly 0, and a medium whose black is 0
        // has no boundary to read. This is the DI's range as the 10 bits hold
        // it -- base (code 95) to the top code.
        return std::pow(10.0, (double(v) * kDiCineonMax - kDiCineonWhite) / kDiCineonPerDecade);
    };
    out.y.assign(kRampSamples, 0.0);
    for (uint32_t i = 0; i < rgb.h; ++i)
        for (uint32_t j = 0; j < rgb.w && j < kRampSamples; ++j) {
            const float* q = px + (size_t(i) * rgb.w + j) * rgb.c;
            out.y[j] += (to_xyz.m[1][0] * light(q[0]) + to_xyz.m[1][1] * light(q[1]) +
                         to_xyz.m[1][2] * light(q[2])) / double(rgb.h);
        }
    return slm::read_boundaries(out, error);
}

// The session's medium, probed once per `key` and kept on the session: keyed
// on every wire field the probe reads, after the probe's own overrides -- so a
// crop or a grain toggle does not re-probe, and a paper, filter or Exp. Comp.
// change does. The caller holds `session->lock` and a GPU frame. Shared by
// `spk_scene_latitude` and `spk_session_hdr_curve`, which therefore read one
// measurement of one medium, never two.
bool ensure_medium(spk_session* session, std::string& key, std::string& error) {
    key = read_params(medium_probe_params(session->params)).dump() +
          (session->product_defaults ? "|product" : "|reference") + "|" + spk_build_info();
    auto& cache = session->scene_latitude;
    if (cache.medium_key == key && cache.medium.valid) return true;
    const bool ok = probe_medium(session, cache.medium, error);
    cache.medium_key = ok ? key : std::string();
    return ok;
}

// The cached medium on the reply's one axis: stops about the metered
// mid-grey, **before** Film Exposure, as the scene statistic is. The probe ran
// at `probe_ev` (0, or c where the enlarger re-times; `medium_probe_params`),
// so on that axis the medium is the probe's moved by -(c - probe_ev). (An out
// parameter, not a return: this block has C linkage.)
void medium_on_scene_axis(const spk_session* session, slm::Medium& medium) {
    const double exposure_ev = session->params.camera.exposure_compensation_ev;
    const double probe_ev = medium_probe_params(session->params).camera.exposure_compensation_ev;
    medium = session->scene_latitude.medium;
    if (const double shift = probe_ev - exposure_ev; shift != 0.0) {
        for (double& e : medium.ev) e += shift;
        medium.shadow_ev += shift;
        medium.highlight_ev += shift;
    }
}

// The ramp as the reply carries it: every 8th of the probe's 1024 samples,
// 128 points. `spk_session_hdr_curve` reads exactly these samples, on the
// medium's own axis (before `medium_on_scene_axis`'s shift), so its curve is
// the one a client would compute from `medium.ramp_ev + medium_shift_ev` /
// `ramp_y` (the reference `A_H4` tables were made from this reply at Exp. Comp. 0,
// where the shift is 0; `medium_ramps.py`).
constexpr size_t kRampReplyStride = 8;
void reply_ramp(const slm::Medium& medium, std::vector<double>& ev, std::vector<double>& y) {
    ev.clear();
    y.clear();
    for (size_t i = 0; i < medium.ev.size(); i += kRampReplyStride) {
        ev.push_back(medium.ev[i]);
        y.push_back(medium.y[i]);
    }
}

Json side_json(const slm::Side& s) {
    Json j = Json::object();
    j.set("on", Json(s.on));
    j.set("pull_back", Json(s.pull_back));
    j.set("minimum_pull_back", Json(s.minimum));
    j.set("scene_extreme_ev", Json(s.extreme));
    j.set("medium_boundary_ev", Json(s.boundary));
    if (s.on) {
        j.set("knee", Json(s.knee));
        j.set("room", Json(s.room));
    }
    j.set("landing_ev", Json(s.landing));
    j.set("slope_at_extreme", Json(s.slope));
    return j;
}

}  // namespace

spk_status spk_contrast_mask_field(spk_session* session, const char* tier, const float** out_delta,
                                   uint32_t* out_grid_w, uint32_t* out_grid_h) {
    if (!session || !out_delta || !out_grid_w || !out_grid_h) {
        g_error = "session and outputs must not be null";
        return SPK_ERR_INVALID_ARG;
    }
    *out_delta = nullptr;
    *out_grid_w = *out_grid_h = 0;
    const std::string name = tier && *tier ? tier : "live";
    const Tier* t = nullptr;
    for (const Tier& k : kTiers) if (name == k.name) t = &k;
    if (!t) { g_error = "unknown tier '" + name + "'"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    // The field is analysed on the tier's cached negative, the same plane the
    // next reprint reads; it does not develop one.
    auto it = session->tiers.find(t->name);
    if (it == session->tiers.end() || !it->second.has_negative) {
        g_error = "tier '" + name + "' has no negative yet: render it first";
        return SPK_ERR_USER;
    }
    gpu::Gpu* gpu = session->engine->gpu;
    gpu->begin_frame();
    std::string error;
    uint32_t gw = 0, gh = 0;
    const bool ok = session->pipeline->contrast_mask_field(it->second.negative, session->mask_field,
                                                           gw, gh, error);
    gpu->end_frame();
    if (!ok) { g_error = error; return SPK_ERR_GPU; }
    *out_delta = session->mask_field.empty() ? nullptr : session->mask_field.data();
    *out_grid_w = gw;
    *out_grid_h = gh;
    return SPK_OK;
}

spk_status spk_overscan_geometry(spk_session* session, char** out_json) {
    if (!session || !out_json) { g_error = "session or out_json is null"; return SPK_ERR_INVALID_ARG; }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    Json reply;
    std::string parse_error;
    const std::string text = session->pipeline ? session->pipeline->overscan_geometry_json() : std::string("{\"valid\":false}");
    if (!Json::parse(text, reply, parse_error)) { g_error = "overscan geometry: " + parse_error; return SPK_ERR_INTERNAL; }
    *out_json = dup_json(reply);
    return SPK_OK;
}

spk_status spk_overscan_formats(char** out_json) {
    if (!out_json) { g_error = "out_json is null"; return SPK_ERR_INVALID_ARG; }
    g_error.clear();
    Json reply;
    std::string parse_error;
    if (!Json::parse(spk::Pipeline::overscan_formats_json(), reply, parse_error)) {
        g_error = "overscan formats: " + parse_error;
        return SPK_ERR_INTERNAL;
    }
    *out_json = dup_json(reply);
    return SPK_OK;
}

spk_status spk_scene_latitude(spk_session* session, const char* request_json, char** out_json) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    Json request = Json::object();
    if (request_json && *request_json) {
        std::string parse_error;
        if (!Json::parse(request_json, request, parse_error) || !request.is_object()) {
            g_error = "scene latitude request: " + (parse_error.empty() ? "not an object" : parse_error);
            return SPK_ERR_INVALID_ARG;
        }
    }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();

    // The curve's own settings come from the request when given, else from the
    // session -- so a Fit can be asked "what if m were 3" without committing it.
    SceneLatitudeParams base = session->params.camera.scene_latitude;
    if (request.at("rolloff").is_number()) base.rolloff = request.at("rolloff").as_double();
    if (request.at("max_lift").is_number()) base.max_lift = request.at("max_lift").as_double();
    if (request.at("norm").is_string()) base.norm = request.at("norm").as_string();
    if (!(base.rolloff >= 1.0 && base.rolloff <= 4.0) || !(base.max_lift >= 0.25 && base.max_lift <= 12.0) ||
        !is_known_scene_latitude_norm(base.norm)) {
        g_error = "scene latitude request: rolloff must be in [1, 4], max_lift in [0.25, 12], "
                  "norm one of power, y, max";
        return SPK_ERR_USER;
    }
    const double margin = request.at("margin").as_double(0.25);
    slm::Extremes at;
    const double sp = request.at("shadow_percentile").as_double(0.1);
    const double hp = request.at("highlight_percentile").as_double(99.9);
    if ((sp != 0.1 && sp != 1.0) || (hp != 99.9 && hp != 99.0)) {
        g_error = "scene latitude request: shadow_percentile is 0.1 or 1, highlight_percentile 99.9 or 99";
        return SPK_ERR_USER;
    }
    at.shadow_p1 = sp == 1.0;
    at.highlight_p99 = hp == 99.0;

    gpu::Gpu* gpu = session->engine->gpu;
    gpu->begin_frame();
    std::string error;
    bool ok = true;

    // The medium (`ensure_medium`: one probe per medium key).
    std::string medium_key;
    ok = ensure_medium(session, medium_key, error);
    auto& cache = session->scene_latitude;

    // The scene: the meter's frame, through the node's upstream nodes and the
    // session's one auto-exposure EV, on the requested norm.
    if (ok) ok = ensure_meter(session, error);
    if (ok) {
        const CameraParams& cam = session->params.camera;
        const double ev = cam.auto_exposure ? session->meter.evs.of(cam.auto_exposure_method) : 0.0;
        char ev_text[64];
        std::snprintf(ev_text, sizeof ev_text, "%.17g", ev);
        // One frame of a pair: the scene is measured inside `region` only
        // (x0, y0, x1, y1, normalised to the frame the engine was handed).
        double region[4] = {0, 0, 1, 1};
        bool has_region = false;
        if (request.at("region").is_array() && request.at("region").items().size() == 4) {
            has_region = true;
            for (size_t k = 0; k < 4; ++k) region[k] = request.at("region").items()[k].as_double(k < 2 ? 0.0 : 1.0);
        }
        char region_text[160];
        std::snprintf(region_text, sizeof region_text, "|%.6f,%.6f,%.6f,%.6f", region[0], region[1], region[2], region[3]);
        // RFC-051: the after-transform rows are read with the scene, so its key
        // carries what they read -- the placement as committed, the Decode
        // curve, and Film Exposure (the curve's table is read at E + c).
        const SceneLatitudeParams& sl = cam.scene_latitude;
        char transform_text[512];
        std::snprintf(transform_text, sizeof transform_text,
                      "|t%d,%.17g,%.17g,%.17g,%.17g,%.17g,%.17g,%.17g,%d,%.17g,%.17g,%.17g,%.17g,%.17g|",
                      int(sl.active), sl.highlight_knee, sl.highlight_room, sl.shadow_knee, sl.shadow_room,
                      sl.rolloff, sl.max_lift, sl.split, int(sl.b_active), sl.b_highlight_knee,
                      sl.b_highlight_room, sl.b_shadow_knee, sl.b_shadow_room, cam.exposure_compensation_ev);
        const std::string scene_key = meter_key(session->params) + base.norm + "|" + ev_text +
                                      (has_region ? region_text : "") + transform_text + sl.norm + "|" +
                                      cam.scene_curve;
        if (cache.scene_key != scene_key) {
            Image small;
            std::vector<double> E;
            std::array<std::vector<double>, 3> channels;
            Pipeline::SceneSample curved;
            ok = meter_frame(session, small, error);
            if (ok && base.norm == session->params.camera.scene_latitude.norm) {
                // Only the session's own pipeline is the render's transform: a
                // "what if" on another norm (below) would place on that norm, so
                // it carries no after-transform rows.
                ok = session->pipeline->scene_latitude_sample(small, ev, E, error, has_region ? region : nullptr,
                                                              &channels, &curved);
            } else if (ok) {
                // The sample reads the norm from its pipeline's params, so a
                // "what if" on another norm gets a pipeline of its own rather
                // than a rebuild of the session's.
                Params p = session->params;
                p.camera.scene_latitude.norm = base.norm;
                Pipeline sampler(gpu, &session->engine->colour, &session->engine->blob,
                                 &session->engine->setup_cache);
                ok = sampler.build(p, error) && sampler.scene_latitude_sample(small, ev, E, error, has_region ? region : nullptr, &channels);
            }
            if (ok) {
                cache.scene = slm::scene_stats(std::move(E));
                for (int c = 0; c < 3; ++c)
                    cache.scene.channel_histogram[size_t(c)] = slm::stop_histogram(channels[size_t(c)]);
                cache.curved_present = curved.present;
                cache.curved_histogram = curved.present ? slm::stop_histogram(curved.E) : std::vector<double>();
                for (int c = 0; c < 3; ++c)
                    cache.curved_channel_histogram[size_t(c)] =
                        curved.present ? slm::stop_histogram(curved.channels[size_t(c)]) : std::vector<double>();
                cache.scene_key = scene_key;
            }
        }
    }
    gpu->end_frame();
    if (!ok) { g_error = error; return SPK_ERR_GPU; }
    if (cache.scene.samples == 0) { g_error = "scene latitude: the frame has no positive pixels"; return SPK_ERR_USER; }

    // The reply keeps one axis, the node's: stops about the metered mid-grey,
    // **before** Film Exposure, as the scene statistic is (Scene Placement's
    // knees are solved on it, here and in the app; `medium_on_scene_axis`).
    // On the film's own axis -- the Decode curve's (RFC-035) -- every stop in
    // the reply is `exposure_ev` = c higher.
    const double exposure_ev = session->params.camera.exposure_compensation_ev;
    slm::Medium medium;
    medium_on_scene_axis(session, medium);
    const slm::SceneStats& scene = cache.scene;
    const slm::Suggestion suggestion = slm::suggest(medium, scene, margin, base, at);
    const double nh = request.at("highlight_pull_back").is_number()
        ? request.at("highlight_pull_back").as_double() : suggestion.highlight_pull_back;
    const double ns = request.at("shadow_pull_back").is_number()
        ? request.at("shadow_pull_back").as_double() : suggestion.shadow_pull_back;
    const slm::Fit f = slm::fit(medium, scene, nh, ns, base, at);

    Json m = Json::object();
    m.set("shadow_ev", Json(medium.shadow_ev));
    m.set("highlight_ev", Json(medium.highlight_ev));
    m.set("latitude_stops", Json(medium.highlight_ev - medium.shadow_ev));
    m.set("y_black", Json(medium.y_black));
    m.set("y_white", Json(medium.y_white));
    Json ramp_ev = Json::array(), ramp_y = Json::array();
    {
        std::vector<double> rev, ry;
        reply_ramp(medium, rev, ry);   // 128 points: enough to draw
        for (size_t i = 0; i < rev.size(); ++i) {
            ramp_ev.push(Json(rev[i]));
            ramp_y.push(Json(ry[i]));
        }
    }
    m.set("ramp_ev", std::move(ramp_ev));
    m.set("ramp_y", std::move(ramp_y));

    Json sc = Json::object();
    sc.set("norm", Json(base.norm));
    sc.set("samples", Json(double(scene.samples)));
    sc.set("p0_1", Json(scene.p01));
    sc.set("p1", Json(scene.p1));
    sc.set("p50", Json(scene.p50));
    sc.set("p99", Json(scene.p99));
    sc.set("p99_9", Json(scene.p999));
    Json hist = Json::object(), bins = Json::array();
    hist.set("lo_ev", Json(slm::SceneStats::kLo));
    hist.set("hi_ev", Json(slm::SceneStats::kHi));
    for (double v : scene.histogram) bins.push(Json(v));
    hist.set("fractions", std::move(bins));
    // RFC-035 §5.2: each channel's own stops about the same mid-grey, on the
    // same bins, before Scene Placement (there is no placed form of these).
    static const char* const kChannelKeys[3] = {"fractions_r", "fractions_g", "fractions_b"};
    for (int c = 0; c < 3; ++c) {
        Json row = Json::array();
        for (double v : scene.channel_histogram[size_t(c)]) row.push(Json(v));
        hist.set(kChannelKeys[c], std::move(row));
    }
    hist.set("exposure_ev", Json(exposure_ev));
    // RFC-051: the same frame after the scene transform the render applies
    // before the film -- the committed Scene Placement, then the Decode curve
    // -- through the render's own nodes, on the same bins and axis. Absent
    // when the session has neither.
    if (cache.curved_present) {
        Json row = Json::array();
        for (double v : cache.curved_histogram) row.push(Json(v));
        hist.set("curved_fractions", std::move(row));
        static const char* const kCurvedKeys[3] = {"curved_fractions_r", "curved_fractions_g", "curved_fractions_b"};
        for (int c = 0; c < 3; ++c) {
            Json r = Json::array();
            for (double v : cache.curved_channel_histogram[size_t(c)]) r.push(Json(v));
            hist.set(kCurvedKeys[c], std::move(r));
        }
    }
    // The same frame after the requested pull-backs (the UI's latitude graph),
    // on the same bins. Absent for a refused fit: there is no curve to show.
    if (f.valid()) {
        Json placed = Json::array();
        for (double v : slm::placed_histogram(scene, f.params)) placed.push(Json(v));
        hist.set("placed_fractions", std::move(placed));
    }
    sc.set("histogram", std::move(hist));

    Json sg = Json::object();
    sg.set("highlight_pull_back", Json(suggestion.highlight_pull_back));
    sg.set("shadow_pull_back", Json(suggestion.shadow_pull_back));
    sg.set("margin_used", Json(suggestion.margin_used));
    sg.set("valid", Json(suggestion.found));

    Json fj = Json::object();
    fj.set("valid", Json(f.valid()));
    Json issues = Json::array();
    for (const slm::FitIssue& is : f.issues) {
        Json e = Json::object();
        e.set("code", Json(is.code));
        e.set("side", Json(is.side));
        e.set("message", Json(is.message));
        issues.push(std::move(e));
    }
    fj.set("issues", std::move(issues));
    Json warnings = Json::array();
    for (const slm::FitIssue& is : f.warnings) {
        Json e = Json::object();
        e.set("code", Json(is.code));
        e.set("side", Json(is.side));
        e.set("message", Json(is.message));
        warnings.push(std::move(e));
    }
    fj.set("warnings", std::move(warnings));
    fj.set("highlight", side_json(f.highlight));
    fj.set("shadow", side_json(f.shadow));
    fj.set("core_stops", f.core ? Json(*f.core) : Json());
    // The delta to send with `spk_set_params` -- present only when valid, so
    // a client cannot commit a refused fit by accident.
    if (f.valid()) {
        Json delta = Json::object();
        const bool any = f.highlight.on || f.shadow.on;
        delta.set("scene_latitude_active", Json(any));
        delta.set("scene_latitude_norm", Json(f.params.norm));
        delta.set("scene_latitude_highlight_knee", Json(f.params.highlight_knee));
        delta.set("scene_latitude_highlight_room", Json(f.params.highlight_room));
        delta.set("scene_latitude_shadow_knee", Json(f.params.shadow_knee));
        delta.set("scene_latitude_shadow_room", Json(f.params.shadow_room));
        delta.set("scene_latitude_rolloff", Json(f.params.rolloff));
        delta.set("scene_latitude_max_lift", Json(f.params.max_lift));
        fj.set("params_delta", std::move(delta));
    }

    Json out = Json::object();
    out.set("medium", std::move(m));
    out.set("scene", std::move(sc));
    out.set("suggested", std::move(sg));
    out.set("fit", std::move(fj));
    if (out_json) *out_json = dup_json(out);
    return SPK_OK;
}

// PRD/HDR-PORT-PLAN-2026-11-06 D1/D2: Enable HDR's gain curve, the session's
// own. Family A (`core/hdr_curves.hpp`) on the medium `spk_scene_latitude`
// measures -- the same cached probe, the same 128 samples, on the medium's own
// axis (below) -- plus the grain-aware tables over it. Never renders a frame; the
// first call for a medium costs the probe (one 1024 x 8 ramp through the
// pipeline), every later one is the arithmetic or the cache.
spk_status spk_session_hdr_curve(spk_session* session, const char* request_json, char** out_json) {
    if (!session || !out_json) { g_error = "session and out_json must not be null"; return SPK_ERR_INVALID_ARG; }
    *out_json = nullptr;
    Json request = Json::object();
    if (request_json && *request_json) {
        std::string parse_error;
        if (!Json::parse(request_json, request, parse_error) || !request.is_object()) {
            g_error = "hdr curve request: " + (parse_error.empty() ? "not an object" : parse_error);
            return SPK_ERR_INVALID_ARG;
        }
    }
    // A closed set of keys: a misspelt `clip_ev` would otherwise be a plain
    // curve that looks like an eased one.
    for (const auto& kv : request.fields()) {
        if (kv.first != "headroom" && kv.first != "clip_ev" && kv.first != "include_ramp") {
            g_error = "hdr curve request: unknown key '" + kv.first + "' (headroom, clip_ev, include_ramp)";
            return SPK_ERR_USER;
        }
    }
    const Json& jh = request.at("headroom");
    const Json& jc = request.at("clip_ev");
    const Json& jr = request.at("include_ramp");
    if ((!jh.is_null() && !jh.is_number()) || (!jc.is_null() && !jc.is_number()) ||
        (!jr.is_null() && !jr.is_bool())) {
        g_error = "hdr curve request: headroom and clip_ev are numbers, include_ramp a bool";
        return SPK_ERR_USER;
    }
    const double headroom = jh.as_double(kHdrDefaultHeadroom);
    const bool has_clip = jc.is_number();
    const double clip_ev = jc.as_double(0.0);
    const bool include_ramp = jr.as_bool(false);
    if (!(headroom >= kHdrMinHeadroom && headroom <= kHdrMaxHeadroom)) {
        g_error = "hdr curve request: headroom must be in [1.0001, 16]";
        return SPK_ERR_USER;
    }
    if (has_clip && !(std::isfinite(clip_ev) && clip_ev >= -24.0 && clip_ev <= 24.0)) {
        g_error = "hdr curve request: clip_ev must be finite, in [-24, 24] stops";
        return SPK_ERR_USER;
    }

    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    const Params& p = session->params;
    // Where there is no picture for a gain to lift, refuse rather than hand back
    // a curve. (Apply Film Emulation off never reaches the engine: the app shows
    // Apple's own decode and opens no session for it.)
    if (p.io.digital_intermediate && !p.io.scan_film && !p.film.info.is_positive()) {
        g_error = "hdr curve: the session renders a Digital Intermediate (Cineon log codes, not a "
                  "picture), so there is no print for a gain to lift";
        return SPK_ERR_USER;
    }
    // The medium is probed with EDR off (`medium_probe_params`) and the EDR
    // stretch moves the picture's real knee and white, so a curve here would be
    // read at the wrong knee (PRD/hdr-port-maps desktop-engine-hdr §4). The
    // pipeline ignores EDR on a scan, so a scan is not refused for it.
    if (p.print_render.edr_enabled && !p.io.scan_film) {
        g_error = "hdr curve: extended_dynamic_range is on; the curve is measured on the print without "
                  "it, so it would not fit this picture (turn one of the two off)";
        return SPK_ERR_USER;
    }

    gpu::Gpu* gpu = session->engine->gpu;
    gpu->begin_frame();
    std::string error, medium_key;
    const bool probed = ensure_medium(session, medium_key, error);
    gpu->end_frame();
    if (!probed) { g_error = "hdr curve: " + error; return SPK_ERR_GPU; }

    char tail[192];
    std::snprintf(tail, sizeof tail, "|ev=%.17g|H=%.17g|clip=%s%.17g|ramp=%d",
                  p.camera.exposure_compensation_ev, headroom, has_clip ? "" : "none", has_clip ? clip_ev : 0.0,
                  include_ramp ? 1 : 0);
    const std::string key = medium_key + tail;
    if (const auto hit = session->hdr_curves.find(key); hit != session->hdr_curves.end()) {
        *out_json = static_cast<char*>(std::malloc(hit->second.size() + 1));
        if (!*out_json) { g_error = "hdr curve: out of memory"; return SPK_ERR_RESOURCE; }
        std::memcpy(*out_json, hit->second.c_str(), hit->second.size() + 1);
        return SPK_OK;
    }

    // Family A runs on **the medium's own axis** -- the probe's, mid-grey where
    // the probe exposed it -- never on the reply's. The gain is a function of
    // the SDR pixel's Y, and in the product (the enlarger not re-timed) Exp.
    // Comp. is a pure shift along the medium (`medium_probe_params`), so a
    // pixel of a given Y sits at one point of the medium at every c and must
    // get one gain. On the reply's axis the model read gamma0 and the knee at
    // the *scene's* mid-grey, wherever c put it on the medium (measured
    // 2026-11-06: the table moved 0.6-1.4 stop at c = +-1, +-2; at c = -6 the
    // knee landed in the paper's toe and lifted every tone 1.6 stop; past
    // +-4 the -6 ... +8 grid cut the shoulder off). Where the enlarger
    // re-times (the reference) the probe already ran at c and the two axes
    // are one. The request's `clip_ev` and the reply's EVs stay on the
    // reply's axis (`spk_scene_latitude`'s); `to_medium` maps between them.
    const double to_medium = p.camera.exposure_compensation_ev -
                             medium_probe_params(p).camera.exposure_compensation_ev;
    std::vector<double> ramp_ev, ramp_y;
    reply_ramp(session->scene_latitude.medium, ramp_ev, ramp_y);
    const double clip_on_medium = clip_ev + to_medium;
    HdrFamilyA a;
    if (!hdr_family_a(ramp_ev, ramp_y, headroom, has_clip ? &clip_on_medium : nullptr, a, error)) {
        g_error = error;
        return SPK_ERR_USER;
    }
    const HdrTables t = hdr_derive_tables(a.curve);

    auto array = [](const auto& v) {
        Json j = Json::array();
        for (const auto x : v) j.push(Json(double(x)));
        return j;
    };
    Json out = Json::object();
    out.set("version", Json(std::string(kHdrCurveVersion)));
    out.set("headroom", Json(headroom));
    Json domain = Json::array();
    domain.push(Json(a.curve.domain_log2_y[0]));
    domain.push(Json(a.curve.domain_log2_y[1]));
    out.set("domain_log2_y", std::move(domain));
    out.set("log2_gain", array(a.curve.log2_gain));
    out.set("ks", array(t.ks));
    out.set("rho", array(t.slope));
    out.set("top", Json(t.top));
    out.set("kappa", Json(kHdrKappa));
    out.set("rho_max", Json(kHdrRhoMax));
    out.set("detail_clamp", Json(kHdrDetailClamp));
    out.set("knee_ev", Json(a.knee_ev - to_medium));   // on the reply's axis, as `clip_ev`
    out.set("knee_log2_y", Json(a.knee_log2_y));
    out.set("delta", Json(a.delta));
    out.set("y_white", Json(a.y_white));
    out.set("gamma0", Json(a.gamma0));
    out.set("eased", Json(a.eased));
    out.set("clip_ev", has_clip ? Json(clip_ev) : Json());
    out.set("exposure_ev", Json(p.camera.exposure_compensation_ev));
    out.set("medium_shift_ev", Json(to_medium));
    out.set("scan", Json(p.io.scan_film));
    if (include_ramp) {
        Json r = Json::object();
        std::vector<double> ev_reply(a.ev);
        for (double& v : ev_reply) v -= to_medium;
        r.set("ev", array(ev_reply));
        r.set("log2_y", array(a.log2_y));
        r.set("log2_y_hdr", array(a.log2_y_hdr));
        out.set("ramp", std::move(r));
    }
    const std::string text = out.dump();
    if (session->hdr_curves.size() >= 8) session->hdr_curves.clear();
    session->hdr_curves.emplace(key, text);
    *out_json = static_cast<char*>(std::malloc(text.size() + 1));
    if (!*out_json) { g_error = "hdr curve: out of memory"; return SPK_ERR_RESOURCE; }
    std::memcpy(*out_json, text.c_str(), text.size() + 1);
    return SPK_OK;
}

spk_status spk_solve(spk_session* session, const char* target, char** out_json) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    const std::string want = target && *target ? target : "both";
    if (want != "exposure" && want != "filter_pack" && want != "both") {
        g_error = "unknown solve target '" + want + "'";
        return SPK_ERR_USER;
    }
    std::lock_guard<std::mutex> guard(session->lock);
    g_error.clear();
    Json solved = Json::object();
    // RFC-015 §3: the four intents' EVs, a *sibling* of `solved_params` rather
    // than a member of it. `solved_params` is decoded as a flat map of numbers
    // by the client, so an object in there would throw — and it would take the
    // develop's exposure solve down with it. Absent for `filter_pack`, which
    // does not meter.
    Json ev_by_method = Json::object();
    bool metered = false;

    if (want == "exposure" || want == "both") {
        // The session's one meter of the frame (RFC-015 P.1): the number
        // every tier's auto-exposure node applies, so the label, the canvas
        // and the export agree. `exposure_compensation_ev` is the session's
        // own method's; the four intents are what each would choose.
        gpu::Gpu* gpu = session->engine->gpu;
        gpu->begin_frame();
        std::string error;
        const bool ok = ensure_meter(session, error);
        gpu->end_frame();
        if (!ok) { g_error = error; return SPK_ERR_GPU; }
        const ExposureEvs& evs = session->meter.evs;
        solved.set("exposure_compensation_ev", Json(evs.of(session->params.camera.auto_exposure_method)));
        ev_by_method.set("balanced", Json(evs.balanced));
        ev_by_method.set("center", Json(evs.center));
        ev_by_method.set("protect_highlights", Json(evs.protect_highlights));
        ev_by_method.set("protect_shadows", Json(evs.protect_shadows));
        metered = true;
    }
    if (want == "filter_pack" || want == "both") {
        Params probe = session->params;
        probe.settings.neutral_print_filters_from_database = true;
        std::string error;
        if (!digest(probe, session->engine->neutral_filters, error)) {
            g_error = error;
            return SPK_ERR_INTERNAL;
        }
        solved.set("c_filter_neutral", Json(probe.enlarger.c_filter_neutral));
        solved.set("m_filter_neutral", Json(probe.enlarger.m_filter_neutral));
        solved.set("y_filter_neutral", Json(probe.enlarger.y_filter_neutral));
    }
    Json out = Json::object();
    out.set("solved_params", std::move(solved));
    if (metered) out.set("exposure_ev_by_method", std::move(ev_by_method));
    if (out_json) *out_json = dup_json(out);
    return SPK_OK;
}

void spk_cancel(spk_session* session, const char* progress_id) {
    if (!session) return;
    // Deliberately not under the session lock: the render holds that lock for
    // its whole duration, so taking it here would make cancellation wait for
    // the thing it is cancelling. `cancelled` is read between nodes.
    if (!progress_id || session->progress.progress_id == progress_id)
        session->progress.cancelled = true;
}

spk_status spk_progress(spk_session* session, const char* progress_id, char** out_json) {
    if (!session) { g_error = "session is null"; return SPK_ERR_INVALID_ARG; }
    const Progress& p = session->progress;
    if (progress_id && *progress_id && p.progress_id != progress_id) {
        g_error = std::string("unknown progress id '") + progress_id + "'";
        return SPK_ERR_USER;
    }
    Json times = Json::object();
    for (const auto& kv : p.node_ms) times.set(kv.first, Json(kv.second));
    Json out = Json::object();
    out.set("progress_id", Json(p.progress_id));
    out.set("stage", Json(p.stage));
    out.set("pct", Json(p.done ? 100.0
                               : (p.total_nodes ? 100.0 * double(p.fired) / double(p.total_nodes) : 0.0)));
    out.set("node_times", std::move(times));
    // RFC-015 P.1, additive: the EV the auto-exposure node applied to this
    // render's negative, null with the meter off.
    out.set("auto_exposure_ev", p.auto_exposure_ev ? Json(*p.auto_exposure_ev) : Json());
    // RFC-020 §3.2, additive: whether the system asked for memory back as this
    // render started. Reported and nothing else -- the mode that would act on
    // it (§4) does not exist yet.
    out.set("memory_pressure_critical", Json(p.memory_pressure_critical));
    // `scan_hdr` (2026-11-06), additive: present only
    // when the session's pipeline scans a slide's HDR rendition -- what it was
    // built with, for diagnostics and for the host's map: the headroom the
    // clear base is put at, the film's clear base today, the lift, the knees.
    if (session->pipeline && session->pipeline->scan_hdr().active) {
        const ScanHdrModel& m = session->pipeline->scan_hdr();
        Json h = Json::object();
        h.set("version", Json(std::string(ScanHdrModel::kVersion)));
        h.set("headroom", Json(m.headroom));
        h.set("stretch", Json(m.stretch));
        h.set("output_scale", Json(m.output_scale));
        h.set("y_white", Json(m.y_white));
        h.set("y_target", Json(m.y_target));
        h.set("y_reached", Json(m.y_reached));
        h.set("tint", Json(m.tint));
        Json knees = Json::array(), deltas = Json::array(), lifts = Json::array();
        for (int c = 0; c < 3; ++c) {
            lifts.push(Json(m.lift[c]));
            knees.push(Json(m.knee[c] / 0.30102999566398120));
            deltas.push(Json(m.delta[c] / 0.30102999566398120));
        }
        h.set("knee_stops", std::move(knees));
        h.set("delta_stops", std::move(deltas));
        h.set("lift_density", std::move(lifts));
        out.set("scan_hdr", std::move(h));
    }
    // The last film run's grain realisation (`grain_seed`; 0x5EED with grain
    // off), always present, additive.
    out.set("film_seed", Json(double(session->pipeline ? session->pipeline->film_seed() : 0u)));
    // Additive (2026-10-19): the render's time awake, and its GPU's figures
    // (`Gpu::FrameStats`). Zero before a render finishes, and from a backend
    // that does not measure.
    out.set("awake_ms", Json(p.awake_ms));
    out.set("gpu_ms", Json(p.gpu.gpu_ms));
    out.set("gpu_command_buffers", Json(double(p.gpu.command_buffers)));
    out.set("gpu_wait_ms_max", Json(p.gpu.wait_ms_max));
    out.set("gpu_queue_ms_max", Json(p.gpu.queue_ms_max));
    // RFC-020 §4, step 4: the plan the executor built and the passes it ran.
    // Only present when the striped path ran, so nothing an existing consumer
    // reads changes. **Not an answer to §10.4** -- that is about whether
    // progress *granularity* follows the strips; this is inspection.
    if (!p.strips.empty()) {
        Json segments = Json::array();
        for (const Progress::StripRun& run : p.strips) {
            Json spans = Json::array();
            for (const StripSpan& span : run.plan) {
                Json row = Json::object();
                row.set("y0", Json(double(span.y0)));
                row.set("rows", Json(double(span.rows)));
                spans.push(std::move(row));
            }
            Json entry = Json::object();
            entry.set("stage", Json(run.stage));
            entry.set("passes", Json(double(run.passes)));
            entry.set("runs", Json(double(run.runs)));
            entry.set("crossings", Json(double(run.crossings)));
            entry.set("plan", std::move(spans));
            Json ran = Json::array();
            for (const Progress::StripRun::StageRun& st : run.stages) {
                Json e = Json::object();
                e.set("name", Json(st.name));
                // Two facts, and the pair is the point: `class` is a property
                // of the code (the table's entry, the same on every run), and
                // `band_able` is what **this run** resolved to. A stage wrongly
                // marked in the table and a stage legitimately sent whole-frame
                // by its parameters look identical in the second and not in the
                // first, which is why the harness pins one and reads the other.
                e.set("class", Json(st.stage_class));
                e.set("band_able", Json(st.band_able));
                e.set("resolution", Json(st.resolution));
                e.set("halo", Json(double(st.halo)));
                if (!st.swept.empty() || st.launches) {
                    // A `Swept` stage's own account of what it swept: the rows
                    // its sweeps covered, in launch order, and how many
                    // launches they cost. Filled by the sweeps, not by the
                    // executor, so it is evidence rather than echo.
                    Json bands = Json::array();
                    for (const StripSpan& b : st.swept) {
                        Json one = Json::object();
                        one.set("y0", Json(double(b.y0)));
                        one.set("rows", Json(double(b.rows)));
                        bands.push(std::move(one));
                    }
                    e.set("swept", std::move(bands));
                    e.set("launches", Json(double(st.launches)));
                }
                ran.push(std::move(e));
            }
            entry.set("stages", std::move(ran));
            segments.push(std::move(entry));
        }
        out.set("strip_segments", std::move(segments));
    }
    out.set("done", Json(p.done));
    out.set("cancelled", Json(p.cancelled));
    if (out_json) *out_json = dup_json(out);
    return SPK_OK;
}

void spk_result_free(spk_result* result) {
    if (!result || !result->texture) return;
    // The engine kept no reference to hand back, so this is the caller's own
    // +1 going away -- and with it the buffer `rgba16` pointed into.
    gpu::Gpu::release_texture_static(result->texture);
    result->texture = nullptr;
    result->rgba16 = nullptr;
}

void spk_session_release(spk_session* session) {
    if (!session) return;
    spk_engine* engine = session->engine;
    {
        std::lock_guard<std::mutex> guard(engine->lock);
        for (size_t i = 0; i < engine->sessions.size(); ++i)
            if (engine->sessions[i] == session) {
                engine->sessions.erase(engine->sessions.begin() + long(i));
                break;
            }
    }
    // Every buffer the session held is a counted handle, so destroying it is
    // all the releasing there is.
    if (engine) engine->setup_cache.release_exposed(session->session_id);
    if (session->device_input && !session->region && session->progress.done && !session->progress.cancelled) {
        const auto full = session->tiers.find("full");
        if (full != session->tiers.end() && full->second.has_negative)
            engine->gpu->retire_device_frame(session->source.buf.get(), full->second.negative.buf.get());
    }
    delete session;
}

}  // extern "C"
