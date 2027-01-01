// gpu.hpp -- the GPU layer, behind an interface narrow enough to swap.
//
// This is the abstraction the MSL-only decision (RFC-014 §6 step 1) was taken
// *with*: the kernels stay MSL and are not cross-compiled, but nothing above
// this header names Metal. A Vulkan backend would implement `Gpu` and supply
// its own SPIR-V for the same kernel names; the pipeline, the node bodies and
// the C ABI would not change.
//
// It is deliberately not a general compute abstraction. Five verbs cover every
// dispatch in the engine, because the render graph is a chain of full-frame
// kernels over tightly packed float32:
//
//     alloc / upload      get memory, put constants in it
//     dispatch            run a named kernel over N threads
//     flush               commit the batch and wait
//     read                bring a buffer's contents back to the host
//     texture             hand the canvas the pixels without copying them
//
// Two properties of this design are load-bearing rather than incidental.
//
// **Dispatches batch.** `dispatch` encodes into an open command buffer and
// returns; nothing is submitted until `flush`. A 21-node render is therefore
// one submission, not 21 -- which is what makes the per-node cost the kernel
// and not the round trip. The pipeline calls `flush` only where it must: a
// host read, a reduction it needs the value of, or the end of a render.
//
// **Buffers are reference-counted, into a pool.** `alloc` hands back a
// `BufferRef`; when the last handle to it goes out of scope the buffer returns
// to the pool and the *next* `alloc` of a compatible size reuses it.
//
// The first version of this reclaimed only at the end of a frame, and that was
// wrong in a way that only showed at full resolution. A render's peak
// footprint became the sum of every intermediate rather than the two or three
// that are live at once: 24 MP held ~11 buffers of 288 MB, one command buffer
// referenced all 3.2 GB simultaneously, and the render took **6.4 s instead of
// 0.8** -- a number that looks exactly like a CPU fallback and is not one. The
// pool itself is still kept across renders, because the alternative is a page
// fault per buffer (RFC-011: a trivial pointwise node then costs 16 ms instead
// of 4 at 45 MP).
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

namespace spk::gpu {

// Opaque device memory. On Apple silicon this is shared storage, so
// `contents()` is a pointer into the same pages the GPU reads -- no staging,
// no copy.
struct Buffer;

class Gpu;

// A counted handle on a pooled buffer. Copy it and the buffer stays; drop the
// last one and it goes back to the pool, ready for the next node.
//
// This is what makes a linear node chain (`cur = next`) return each stage's
// memory as soon as the stage after it has run, without any node having to
// know which of its inputs is dead.
class BufferRef {
public:
    BufferRef() = default;
    BufferRef(Gpu* gpu, Buffer* buffer) : gpu_(gpu), buffer_(buffer) {}
    BufferRef(const BufferRef& other);
    BufferRef(BufferRef&& other) noexcept : gpu_(other.gpu_), buffer_(other.buffer_) {
        other.gpu_ = nullptr;
        other.buffer_ = nullptr;
    }
    BufferRef& operator=(const BufferRef& other);
    BufferRef& operator=(BufferRef&& other) noexcept;
    ~BufferRef();

    Buffer* get() const { return buffer_; }
    explicit operator bool() const { return buffer_ != nullptr; }
    void reset();

private:
    Gpu* gpu_ = nullptr;
    Buffer* buffer_ = nullptr;
};

// The pool's audit, for `engine/tests/pool_invariants.py` (RFC-020 §3).
//
// Counters rather than branches, and placed where a violation could actually
// arise rather than where it is vacuous by construction. `take_reusable_locked`
// selects on `refs == 0`, so re-checking that there would be checking the
// predicate; what *can* go wrong is upstream of it -- a buffer queued for
// reuse while a handle still exists, or made reusable while a command buffer
// that names it is still open. Those are the three that must stay zero.
struct PoolAudit {
    // Traffic. `reuses` are hand-outs served from the free set, `allocations`
    // are buffers made fresh; the two together are every buffer a node ever
    // got. `persistent_allocations` are the planes and tables that are never
    // served out of the node pool. Device sessions may separately pass a
    // retired file mapping to a new source or negative of the exact same size.
    uint64_t allocations = 0;
    uint64_t reuses = 0;
    uint64_t persistent_allocations = 0;
    // The size relationship on a reuse, for pinning the policy as it is
    // rather than as someone might prefer it. `reuse_taken` is the buffer
    // handed over and `reuse_requested` what was asked for; by design there is
    // no upper bound, so a small request can take a full-frame plane when that
    // is what the pool holds -- and `max_taken_for_request` names the request
    // that took the largest one, so the ratio is a fact about an actual
    // hand-out rather than a statistic.
    uint64_t reuse_bytes_requested = 0;
    uint64_t reuse_bytes_taken = 0;
    size_t reuse_max_taken = 0;
    size_t reuse_max_taken_for_request = 0;
    // Takes of a buffer of 64 MB or more for under a third of it: the Metal pool never makes one.
    size_t reuse_oversized = 0;
    // **These three must stay zero**, and each is a property argued in a
    // comment somewhere above. A comment cannot fail; these can.
    //   `pending_held`       a buffer queued for reuse while a handle exists
    //                        -- §3.4's defect two, which was established
    //                        unreachable by argument. This is how that
    //                        argument gets a runtime witness.
    //   `over_releases`      a release of a buffer nobody holds: the count
    //                        going below zero and being clamped back.
    //   `reclaim_while_encoding`  buffers made reusable while a command buffer
    //                        that may name them is open and unrun.
    //   `live_underflows`    a subtraction larger than `live_bytes_`, which is
    //                        the pool counter and the reference counts having
    //                        come apart. Clamped rather than wrapped, so the
    //                        anomaly lands here instead of in
    //                        `frame_high_water_bytes`, where it used to reach
    //                        the pressure handler as a trim target of eighteen
    //                        exabytes -- found 2026-09-20 by a two-session
    //                        sequence in `iir_peak.py`, and traced to
    //                        `release` subtracting a *persistent* buffer that
    //                        no `add` had ever counted.
    //
    //                        **It shipped in 1.0.2.** `unpublished-revision` (the report)
    //                        and `unpublished-revision` (the handler) are both ancestors of
    //                        `spektralab-v1.0.2`, so on those installs the
    //                        warn-level trim has been sized from a wrapped sum
    //                        since the first frame switch of a session. Critical
    //                        still trims, nothing crashes and nothing renders
    //                        differently; the feature just stops doing anything.
    //                        Nothing in the suite saw it in two days, because
    //                        every accounting probe opened one session per
    //                        engine -- the one dimension nobody varied.
    uint64_t pending_held = 0;
    uint64_t over_releases = 0;
    uint64_t reclaim_while_encoding = 0;
    uint64_t live_underflows = 0;
};

// What the engine holds, for `spk_memory_report` (RFC-020 §3.3).
//
// Bytes are the sizes a buffer was **made** at, not the sizes callers asked
// for: `alloc` reuses the smallest free buffer that fits, so those differ, and
// the one the process pays for is the former.
//
// The three pool numbers partition `total_bytes` and are the whole reason this
// is a `free`/`pending` split rather than one "free" number: a buffer whose
// last handle has dropped is not necessarily one the next `alloc` may take
// (see the comment in `release`), so "how much could be given back right now"
// and "how much is dead but still named by an unrun command buffer" are
// different questions with different answers.
struct PoolStats {
    size_t total_bytes = 0;      // every pooled buffer: live + free + pending
    size_t live_bytes = 0;       // refs > 0 -- a node, an Image, or `inflight_`
    size_t free_bytes = 0;       // refs == 0 and reusable: the next alloc may take it
    size_t pending_bytes = 0;    // refs == 0, waiting on a command buffer
    size_t buffers = 0;
    size_t live_buffers = 0;
    size_t free_buffers = 0;
    size_t pending_buffers = 0;
    // The peak `live_bytes` reached inside the current frame. RFC-020 §3.2's
    // `warn` trim keeps the pool at this size: enough for the frame that is
    // running, and no more.
    size_t frame_high_water_bytes = 0;
    // Allocations *outside* the pool: a session's source and its cached
    // negatives, the baked tables, a render's rgba16 result. Not additive
    // with the pool numbers above -- these are not pooled buffers.
    size_t persistent_bytes = 0;
    size_t persistent_buffers = 0;
    // The part of `persistent` whose pages live in a file rather than in the
    // process's ledger (RFC-020 §4.7): **a subset of `persistent_bytes`, not
    // more of it**, and the same relationship `source_bytes` has. A consumer
    // weighing the engine's footprint may want to weigh these differently --
    // measured, the same 1.22 GB plane costs 1.362 GB of `phys_footprint` as
    // an ordinary shared buffer here (the control) and 0.137 GB this way.
    size_t file_backed_bytes = 0;
    size_t file_backed_buffers = 0;
    // RFC-020 §3.2. Cumulative, so a 2 s timer sees an event it slept through;
    // `critical_pending` is the one-shot flag the next `spk_render` takes.
    uint64_t pressure_warn_events = 0;
    uint64_t pressure_critical_events = 0;
    bool pressure_critical_pending = false;
    // Whether a memory-pressure source is registered at all. False on a
    // platform or a process where the source could not be created, in which
    // case the counters above stay zero because nothing would set them.
    bool pressure_monitor = false;
    // RFC-020 §3.1's idle form: the threshold it runs at (0 = the timer is
    // not armed), and how many times it has actually given something back.
    // Counted on the bytes freed rather than on the tick, because after the
    // threshold the timer keeps ticking and a trim of an empty pool is not an
    // event -- without that, an idle hour reads as hundreds of trims.
    double idle_trim_seconds = 0.0;
    uint64_t idle_trims = 0;
    PoolAudit audit;
};

// One dispatch's arguments, in buffer-index order. A small constant may be
// passed inline (`bytes`) instead of allocated; the backend decides how.
struct Arg {
    Buffer* buffer = nullptr;
    const void* bytes = nullptr;
    size_t size = 0;

    static Arg buf(Buffer* b) { return Arg{b, nullptr, 0}; }
    static Arg buf(const BufferRef& b) { return Arg{b.get(), nullptr, 0}; }
    template <typename T>
    static Arg inline_bytes(const T* p, size_t count) { return Arg{nullptr, p, count * sizeof(T)}; }
};

class Gpu {
public:
    virtual ~Gpu() = default;

    // `device` is the caller's `MTLDevice` (an `id<MTLDevice>`) or null to
    // create one. The engine retains what it is given for its lifetime, and
    // renders into textures that device can draw -- RFC-014 §2.2's whole
    // point, and the deletion of a 364 MB round trip in each direction.
    static Gpu* create_metal(void* device, const std::string& metallib_path, std::string& error);
    // Headless Windows path. The shader directory contains per-kernel SPIR-V.
    static Gpu* create_vulkan(const std::string& shader_dir, std::string& error);

    virtual std::string device_name() const = 0;

    // The fast-math probe. Returns false, with a message, when the kernels in
    // the loaded library were compiled with fast math -- which drifts `exp`
    // and fma contraction by up to 1.1e-5, past the float32 bar, silently
    // (RFC-014 §5.1 trap 1). Checked at engine creation, not trusted.
    virtual bool check_math_mode(std::string& detail) = 0;

    // Frame arena. `alloc` and `upload` return memory that lives until
    // `end_frame`; `begin_frame` resets the arena and reuses what it can.
    virtual void begin_frame() = 0;
    virtual void end_frame() = 0;

    // Counted. The buffer returns to the pool when the last handle drops.
    virtual BufferRef alloc(size_t bytes, std::string& error) = 0;
    virtual BufferRef alloc_zeroed(size_t bytes, std::string& error) = 0;
    virtual BufferRef upload(const void* data, size_t bytes, std::string& error) = 0;

    // Used only by `BufferRef`.
    virtual void retain(Buffer* buffer) = 0;
    virtual void release(Buffer* buffer) = 0;
    // float64 host data narrowed to float32 on the way in -- every constant
    // the setup maths produces arrives this way, and doing the narrowing here
    // means no caller keeps a float32 shadow copy.
    virtual BufferRef upload_f32(const double* data, size_t count, std::string& error) = 0;
    virtual BufferRef upload_u32(const uint32_t* data, size_t count, std::string& error) = 0;

    // The baked constants, and the results that outlive a render. Same
    // counted handle, different reclamation: a pooled buffer goes back to the
    // pool at zero references and one of these is *destroyed*, because its
    // size (a 192x192x3 LUT, a 64x720 table, a tier's rgba16) is not one a
    // later node would want.
    //
    // One lifetime model rather than two. The first version had
    // `release_persistent` alongside the pool and it was the seam every
    // ownership bug landed on.
    virtual BufferRef alloc_persistent(size_t bytes, std::string& error) = 0;
    // The rows of a render's result: persistent, and its pages used again once the caller has let the
    // last one go. A result is a buffer of its own by contract (the frontend keeps the last frames'
    // textures), so every render allocated one, and a fresh 364 MB is 10 ms of page faults at 45 MP
    // before a pixel is right. The backend remembers the last few it made and takes one back when
    // nothing but itself holds it; `trim_pool` gives the idle ones up with the rest.
    virtual BufferRef alloc_result(size_t bytes, std::string& error) { return alloc_persistent(bytes, error); }
    virtual BufferRef upload_persistent(const void* data, size_t bytes, std::string& error) = 0;
    virtual BufferRef upload_persistent_f32(const double* data, size_t count, std::string& error) = 0;
    virtual BufferRef upload_persistent_u32(const uint32_t* data, size_t count, std::string& error) = 0;

    // A persistent allocation whose pages live in a **file** rather than in
    // the process's ledger (RFC-020 §4.7). Same lifetime as the pair below --
    // it is one of them, with different memory behind it -- and never pooled,
    // because a full-frame plane is not a size any node should be handed.
    //
    // The point is `phys_footprint`, the number jetsam reads. Measured at the
    // 102 MP plane size, the same 1.22 GB plane costs **1.362 GB** as an
    // ordinary shared buffer and **0.137 GB** this way -- ten times less --
    // while the pages are genuinely resident and the GPU reads them at the
    // same speed (rfc/probes/, and `files_are_light` in `metal_gpu.cpp` for
    // where the file goes and what happens to it).
    //
    // Falls back to an ordinary persistent allocation if the file cannot be
    // made, because this is an optimisation and an open that fails for it
    // would be the optimisation breaking the product. The fallback is visible
    // rather than silent: `pool_stats().file_backed_bytes` does not grow.
    virtual BufferRef alloc_file_backed(size_t bytes, std::string& error) = 0;
    virtual BufferRef upload_file_backed(const void* data, size_t bytes, std::string& error) = 0;

    // A caller's `id<MTLBuffer>`, wrapped without a copy. Retained while a
    // handle exists and released -- never pooled -- when the last one drops,
    // which is the persistent lifetime above with somebody else's memory in
    // it. Refused if the buffer belongs to another device or holds fewer
    // than `bytes`.
    //
    // For `spk_open_device`, and only for the length of that call: the
    // frame goes through `spk_take_rgb` into the engine's own buffer and the
    // borrow ends when the call returns. Nothing may keep that handle, because
    // the caller reuses or frees the memory the moment it gets control back.
    //
    // And for `spk_set_scene_layers` (RFC-052 §6.4), whose planes the session
    // *does* keep, until the next call or its release: that contract says the
    // host never writes into a plane it has handed over, which is what makes
    // holding the handle safe there and nowhere else.
    virtual BufferRef borrow(void* mtl_buffer, size_t bytes, std::string& error) = 0;

    virtual void* contents(Buffer* b) = 0;
    virtual size_t size_bytes(Buffer* b) const = 0;

    // Explicit transfers keep device-local backends from needing a host
    // mapping for every plane. Offsets and lengths are byte counts, aligned
    // to four bytes on every backend. A zero-length operation still needs
    // valid buffers, aligned offsets, and an in-range (possibly end) offset.
    // The common checks are public so backend overrides use one contract.
    bool validate_copy(Buffer* dst, size_t dst_offset, Buffer* src, size_t src_offset,
                       size_t bytes, std::string& error) const {
        if (!dst || !src) { error = "copy buffer is null"; return false; }
        if ((dst_offset | src_offset | bytes) % 4 != 0) {
            error = "copy offsets and size must be aligned to four bytes"; return false;
        }
        const size_t dst_size = size_bytes(dst), src_size = size_bytes(src);
        if (dst_offset > dst_size || bytes > dst_size - dst_offset ||
            src_offset > src_size || bytes > src_size - src_offset) {
            error = "copy range exceeds buffer size"; return false;
        }
        if (dst == src && dst_offset != src_offset && bytes != 0 &&
            dst_offset < src_offset + bytes && src_offset < dst_offset + bytes) {
            error = "copy ranges overlap in the same buffer"; return false;
        }
        return true;
    }

    bool validate_read(Buffer* src, size_t src_offset, void* host_dst,
                       size_t bytes, std::string& error) const {
        if (!src) { error = "read buffer is null"; return false; }
        if (!host_dst && bytes != 0) { error = "read destination is null"; return false; }
        if ((src_offset | bytes) % 4 != 0) {
            error = "read offset and size must be aligned to four bytes"; return false;
        }
        const size_t src_size = size_bytes(src);
        if (src_offset > src_size || bytes > src_size - src_offset) {
            error = "read range exceeds buffer size"; return false;
        }
        return true;
    }

    // On shared-memory Metal these remain the existing flush + host copy.
    // Discrete backends override them with device copies and staged readback.
    // Success means the transfer is complete; callers may immediately release
    // either buffer or use the host destination. Exact same-range copy is a
    // no-op, while partially overlapping ranges in one buffer are refused.
    virtual bool copy(Buffer* dst, size_t dst_offset, Buffer* src, size_t src_offset,
                      size_t bytes, std::string& error) {
        if (!validate_copy(dst, dst_offset, src, src_offset, bytes, error)) return false;
        if (bytes == 0 || (dst == src && dst_offset == src_offset)) return true;
        if (!flush(error)) return false;
        void* dst_data = contents(dst);
        const void* src_data = contents(src);
        if (!dst_data || !src_data) {
            error = "copy requires host mappings or a backend transfer implementation";
            return false;
        }
        std::memcpy(static_cast<unsigned char*>(dst_data) + dst_offset,
                    static_cast<const unsigned char*>(src_data) + src_offset, bytes);
        return true;
    }

    virtual bool read(Buffer* src, size_t src_offset, void* host_dst,
                      size_t bytes, std::string& error) {
        if (!validate_read(src, src_offset, host_dst, bytes, error)) return false;
        if (bytes == 0) return true;
        if (!flush(error)) return false;
        const void* src_data = contents(src);
        if (!src_data) {
            error = "read requires a host mapping or a backend transfer implementation";
            return false;
        }
        std::memcpy(host_dst, static_cast<const unsigned char*>(src_data) + src_offset, bytes);
        return true;
    }

    virtual bool dispatch(const char* kernel, const std::vector<Arg>& args,
                          size_t n_threads, std::string& error) = 0;
    // The compiled kernel can have a lower thread limit than the device.
    // Backends without tiled dispatch decline it in dispatch_groups below.
    virtual size_t max_group_threads(const char*, std::string&) { return size_t(-1); }

    // The same over a grid of whole threadgroups, for a kernel that works a tile in threadgroup
    // memory. A backend without it says so, and no caller off Metal asks.
    virtual bool dispatch_groups(const char* kernel, const std::vector<Arg>& args,
                                 size_t groups_x, size_t groups_y, size_t tile_w, size_t tile_h, std::string& error) {
        (void)args; (void)groups_x; (void)groups_y; (void)tile_w; (void)tile_h;
        error = std::string(kernel) + ": this backend has no tile dispatch";
        return false;
    }
    virtual bool flush(std::string& error) = 0;

    // A texture over `b`'s memory, RGBA16Unorm, `width` x `height`, rows
    // `row_stride_px` pixels apart. Zero copy, and returned **+1: the caller
    // owns it**.
    //
    // It is not arena-owned, and that is deliberate rather than an oversight
    // corrected: a render's result outlives the render, because the frontend
    // caches it. A Metal texture over a buffer retains that buffer, so
    // handing over the only reference is also what keeps the pixels alive
    // exactly as long as someone is looking at them.
    virtual void* texture(Buffer* b, uint32_t width, uint32_t height,
                          uint32_t row_stride_px, std::string& error) = 0;
    virtual void release_texture(void* texture) = 0;
    // `spk_result_free` gets a result, not an engine, and a texture handed out
    // +1 must be releasable without one.
    static void release_texture_static(void* texture);
    // The row alignment `texture` requires, in pixels of RGBA16.
    virtual uint32_t texture_row_alignment_px() const = 0;
    // The largest 2D texture side this device will make. 16384 on Apple
    // silicon today, but it is the device's answer rather than a constant:
    // the app draws the print and the original on `MTLTexture`s, so a frame
    // wider than this renders and then cannot be shown.
    virtual uint32_t max_texture_dimension_2d() const = 0;

    // --- RFC-020: what the engine holds, and giving it back ---------------

    // The pool's holdings, and the persistent allocations made outside it.
    //
    // Cheap by construction, because a UI timer reads it: one pass over a
    // couple of dozen handles under `pool_lock_`, summing sizes that were
    // fixed when each buffer was made. No Metal object is walked, retained or
    // asked anything, and nothing here can fail.
    virtual PoolStats pool_stats() const = 0;

    // Give memory back. Frees every pooled buffer with `refs == 0` -- in
    // descending size order, until the pool's total is at or below
    // `keep_bytes` (`0` means all of them) -- and removes it from the pool,
    // releasing the Metal buffer with it.
    //
    // **Never** a buffer with `refs > 0`: a live handle is a node mid-render
    // or a buffer `dispatch` is holding for a just-encoded kernel. The two
    // callers are a frame switch (RFC-020 §3.1, `keep_bytes == 0`) and the
    // memory-pressure handler (§3.2: the frame's live high-water for `warn`,
    // everything for `critical`).
    //
    // Unlike `alloc`, this is not on any render path and takes no encoder:
    // `pool_lock_` is taken here, so a caller holding it must not call this.
    //
    // Returns the bytes actually freed, so a caller can tell a trim that gave
    // something back from one that found an empty pool -- which is what the
    // idle timer's counter means, and what stops a tick that does nothing
    // from reading as an event.
    virtual size_t trim_pool(size_t keep_bytes) = 0;

    // Whether a **critical** memory-pressure event has arrived since the last
    // call, clearing the flag. One-shot on purpose (RFC-020 §3.2): the next
    // `spk_render` reads it, so `spk_progress` can say the render ran under
    // pressure, and every later render is not told about an event that
    // predates it. Warnings are not taken, only counted -- they are the same
    // kind of event at a lower level, and a counter answers the question a
    // report asks of them.
    virtual bool take_critical_pressure() = 0;

    // What the GPU did for the calling thread's frame, for the log: the
    // command buffers it waited on, their time on the GPU, the longest wait
    // and the longest delay before the GPU started one. A 1.3.3 batch had a
    // 7 s render take 1,010 s with nothing logged in between, and no way to
    // tell a GPU that ran slowly from one that did not run (2026-10-19).
    //
    // Per thread, because `begin_frame` is: two renders on two threads must
    // not add into each other's figures. Reset by `begin_frame`.
    struct FrameStats {
        uint32_t command_buffers = 0;
        double gpu_ms = 0;        // sum of GPUEndTime - GPUStartTime
        double wait_ms_max = 0;   // longest wait for one command buffer
        double queue_ms_max = 0;  // longest commit -> GPUStartTime
    };
    // A backend that does not measure reports zeros.
    virtual FrameStats frame_stats() const { return {}; }

    // A batch of full-size device frames can reuse storage, never contents.
    // An offer at session teardown is only a hint. The handles must actually
    // go away before the next frame can use either mapping.
    virtual void retire_device_frame(Buffer*, Buffer*) {}
    virtual bool can_reuse_frame_storage(size_t) { return false; }

    // Finish the input copy synchronously. Metal can run host setup on the
    // calling thread between commit and wait. Setup may allocate persistent
    // constants, but must never encode work or depend on the image being copied.
    virtual bool flush_upload(std::string& error, const std::function<void()>& prepare) {
        if (!flush(error)) return false;
        prepare();
        return true;
    }
};

// --- BufferRef, once Gpu is complete ---------------------------------------

inline BufferRef::BufferRef(const BufferRef& other) : gpu_(other.gpu_), buffer_(other.buffer_) {
    if (gpu_ && buffer_) gpu_->retain(buffer_);
}

inline BufferRef& BufferRef::operator=(const BufferRef& other) {
    if (this == &other) return *this;
    if (other.gpu_ && other.buffer_) other.gpu_->retain(other.buffer_);
    reset();
    gpu_ = other.gpu_;
    buffer_ = other.buffer_;
    return *this;
}

inline BufferRef& BufferRef::operator=(BufferRef&& other) noexcept {
    if (this == &other) return *this;
    reset();
    gpu_ = other.gpu_;
    buffer_ = other.buffer_;
    other.gpu_ = nullptr;
    other.buffer_ = nullptr;
    return *this;
}

inline BufferRef::~BufferRef() { reset(); }

inline void BufferRef::reset() {
    if (gpu_ && buffer_) gpu_->release(buffer_);
    gpu_ = nullptr;
    buffer_ = nullptr;
}

}  // namespace spk::gpu
