// The app supplies its own MTLDevice. The engine must release the reference it
// retains, while preserving the caller's reference, on every teardown.
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>
#include <spektralab/spk_engine.h>
#include <algorithm>
#include <cstring>
#include <cstdio>
#include <string>
#include <vector>
#include "gpu/gpu.hpp"
#include "core/json.hpp"

// The app opens a new device session on each batch export. Exercise two distinct
// photographs of opposite orientation and keep the first texture across the
// second export. A matching allocation is never a matching photograph.
static bool frame_switch(MTL::Device* device, const char* resources, bool require_reuse, bool require_trim) {
    constexpr uint32_t w = 3072, h = 2048;
    constexpr size_t bytes = size_t(w) * h * 3 * sizeof(float);
    auto input = NS::TransferPtr(device->newBuffer(size_t(w) * h * 4 * sizeof(float), MTL::ResourceStorageModeShared));
    if (!input) return false;
    auto* engine = spk_engine_create(resources, device);
    if (!engine) return false;
    auto memory = [&] {
        spk::Json value;
        std::string error;
        if (!spk::Json::parse(spk_memory_report(engine), value, error)) std::fprintf(stderr, "%s\n", error.c_str());
        return value;
    };
    double before_close = 0;
    auto render = [&](bool rotated, spk_result& out) {
        auto* p = static_cast<float*>(input->contents());
        const size_t count = input->length() / sizeof(float);
        std::fill_n(p, count, rotated ? 0.65f : 0.04f);
        spk_device_image frame{input.get(), rotated ? h : w, rotated ? w : h, rotated ? 4u : 3u};
        auto* session = spk_open_device(engine, &frame,
            R"({"auto_exposure":false,"grain_seed":17,"glare_active":false,"product_defaults":true})", nullptr);
        if (!session) return false;
        std::fill_n(p, count, 0.0f); // the caller gets its buffer back after open
        const auto rc = spk_render(session, "full", &out);
        before_close = memory().at("pool").at("free_bytes").as_double();
        spk_session_release(session);
        return rc == SPK_OK && out.texture && out.rgba16 && out.width == frame.width &&
               out.height == frame.height && !out.negative_was_cached;
    };
    auto pixels = [](const spk_result& out) {
        std::vector<uint16_t> result;
        result.reserve(size_t(out.width) * out.height * 4);
        for (uint32_t y = 0; y < out.height; ++y) {
            auto* row = out.rgba16 + 4 * size_t(y) * out.row_stride_px;
            result.insert(result.end(), row, row + 4 * out.width);
        }
        return result;
    };
    spk_result a{}, b{}, reference{};
    bool ok = render(false, a);
    auto original = ok ? pixels(a) : std::vector<uint16_t>{};
    const auto closed = memory();
    const auto retired = closed.at("pool").at("free_bytes").as_double() - before_close;
    ok = ok && render(true, b);
    const auto again = memory();
    auto allocations = [](const spk::Json& report) {
        return report.at("pool").at("audit").at("allocations").as_double();
    };
    const bool reused = retired == 2 * bytes && allocations(again) - allocations(closed) < allocations(closed);
    const auto held = again.at("pool").at("total_bytes").as_double();
    const auto freed = spk_trim_pool(engine, 0);
    ok = ok && closed.at("persistent").at("source_bytes").as_double() == 0 &&
         closed.at("persistent").at("cached_negative_bytes").as_double() == 0 &&
         again.at("pool").at("live_bytes").as_double() == 0 && held == double(freed) &&
         memory().at("pool").at("total_bytes").as_double() == 0 &&
         render(true, reference) && original == pixels(a) && original != pixels(b) && pixels(b) == pixels(reference);
    // Reopening a smaller frame must trim the large render between the open
    // and the first render. The retained textures are still the caller's.
    spk_device_image small{input.get(), 128, 192, 3};
    auto* next = spk_open_device(engine, &small, nullptr, nullptr);
    ok = ok && next && memory().at("pool").at("total_bytes").as_double() == 0 && original == pixels(a);
    spk_session_release(next);
    // Reject during table preparation, while the device is copying the input.
    // Even on this path the call must finish the copy and return the borrow.
    spk_device_image full{input.get(), w, h, 4};
    const auto refs = input->retainCount();
    auto* invalid = spk_open_device(engine, &full,
        R"({"scene_latitude_active":true,"scene_latitude_highlight_room":1,"scene_latitude_shadow_room":1,)"
        R"("scene_latitude_highlight_knee":0,"scene_latitude_shadow_knee":1})", nullptr);
    ok = ok && !invalid && std::strstr(spk_last_error(engine), "shadow knee") &&
         input->retainCount() == refs && memory().at("persistent").at("source_bytes").as_double() == 0;
    spk_session_release(invalid);
    std::printf("device batch: issued %.0f/%.0f scratch allocations, %.0f retired bytes, %zu idle bytes trimmed, pixels %s, reuse %s\n",
                allocations(closed), allocations(again) - allocations(closed), retired, freed,
                ok ? "unchanged" : "FAILED", reused ? "yes" : "no");
    if (!ok) std::fprintf(stderr, "%s\n", spk_last_error(engine));
    for (auto* result : {&a, &b, &reference}) spk_result_free(result);
    spk_engine_destroy(engine);
    return ok && (!require_reuse || reused) && (!require_trim || retired == 0);
}

int main(int argc, char** argv) {
    const bool require_reuse = argc == 3 && std::strcmp(argv[2], "--require-reuse") == 0;
    const bool require_trim = argc == 3 && std::strcmp(argv[2], "--require-trim") == 0;
    if (argc != 2 && !require_reuse && !require_trim) return 2;
    auto pool = NS::TransferPtr(NS::AutoreleasePool::alloc()->init());
    auto device = NS::TransferPtr(MTL::CreateSystemDefaultDevice());
    if (!device) return 2;
    if (!frame_switch(device.get(), argv[1], require_reuse, require_trim)) return 1;
    auto cycle = [&]() {
        auto inner = NS::TransferPtr(NS::AutoreleasePool::alloc()->init());
        spk_engine* engine = spk_engine_create(argv[1], device.get());
        if (!engine) { std::fprintf(stderr, "%s\n", spk_last_error(nullptr)); return false; }
        spk_engine_destroy(engine);
        return true;
    };
    for (int i = 0; i < 4; ++i) if (!cycle()) return 2;
    const auto before = device->retainCount();
    for (int i = 0; i < 32; ++i) if (!cycle()) return 2;
    const auto after = device->retainCount();
    std::printf("borrowed device: before=%lu after=%lu delta=%ld over 32 engines\n",
                before, after, long(after) - long(before));
    std::string error;
    auto* gpu = spk::gpu::Gpu::create_metal(device.get(), std::string(argv[1]) + "/spektralab.metallib", error);
    if (!gpu) return 2;
    auto external = NS::TransferPtr(device->newBuffer(4096, MTL::ResourceStorageModeShared));
    const auto external_refs = external->retainCount();
    // The Catalyst app lends its decoded planes instead of uploading copies.
    // Those bytes belong to the host and must never enter or leave our ledger.
    auto owned = gpu->alloc_persistent(1024, error);
    const auto ledger_before = gpu->pool_stats();
    bool borrowed_ok = true;
    for (int i = 0; i < 32; ++i) {
        {
            auto borrowed = gpu->borrow(external.get(), 4096, error);
            if (!borrowed) return 2;
            auto retained = borrowed;
            borrowed_ok = borrowed_ok && gpu->pool_stats().persistent_bytes == ledger_before.persistent_bytes;
        }
        const auto ledger = gpu->pool_stats();
        borrowed_ok = borrowed_ok && ledger.persistent_bytes == ledger_before.persistent_bytes &&
                      ledger.persistent_buffers == ledger_before.persistent_buffers &&
                      ledger.live_bytes == ledger_before.live_bytes && external->retainCount() == external_refs;
    }
    owned = {};
    borrowed_ok = borrowed_ok && gpu->pool_stats().persistent_bytes == 0 && gpu->pool_stats().persistent_buffers == 0;
    std::printf("borrowed buffer: ledger and caller retain count %s over 32 borrows\n", borrowed_ok ? "unchanged" : "FAILED");
    std::vector<float> large(2048, 1.0f);
    // An uploaded >4 KiB inline argument, followed by an invalid one, must be
    // safely released even when the caller tears down without flushing.
    bool accepted = gpu->dispatch("spk_affine3", {spk::gpu::Arg::inline_bytes(large.data(), large.size()), {}}, 1, error);
    delete gpu;
    std::printf("unsubmitted rejected dispatch: %s\n", error.c_str());
    return before == after && borrowed_ok && !accepted && error.find("argument 1 is empty") != std::string::npos ? 0 : 1;
}
