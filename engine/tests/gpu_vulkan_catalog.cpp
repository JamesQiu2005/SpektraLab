// Exercise the desktop's actual stock IDs, including the resource overlay and
// filter database, through the same C API as the host.
#include "spektrafilm/spk_engine.h"
#include "json.hpp"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <iterator>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

using spk::Json;

static Json read_json(const std::string& path) {
    std::ifstream file(path);
    Json data;
    std::string error;
    if (!file || !Json::parse(std::string(std::istreambuf_iterator<char>(file), {}), data, error))
        throw std::runtime_error(path + ": " + error);
    return data;
}

// At 4 mm across 512 pixels the maximum softness exceeds the native blur.
// A flat patch isolates the grain deviation from scene detail.
static void check_softness(spk_engine* engine, bool layered) {
    constexpr unsigned width = 512, height = 128;
    std::vector<float> pixels(width * height * 3, .18f);
    spk_image image{pixels.data(), width, height, 3};
    Json params = Json::object();
    params.set("film_stock", Json(std::string(layered ? "kodak_portra_400" : "ilford_delta_100")));
    params.set("print_stock", Json(std::string(layered ? "kodak_portra_endura" : "ilford_multigrade_iv_rc")));
    params.set("film_format_mm", Json(4.0));
    params.set("grain_active", Json(true));
    params.set("grain_sublayers_active", Json(layered));
    params.set("glare_active", Json(false));
    std::unique_ptr<spk_session, decltype(&spk_session_release)> session(
        spk_open(engine, &image, params.dump().c_str(), nullptr), spk_session_release);
    if (!session) throw std::runtime_error(spk_last_error(engine));
    auto roughness = [&]() {
        spk_result result{};
        if (spk_reprint(session.get(), "full", &result) != SPK_OK || !result.rgba16 ||
            result.negative_was_cached || result.width != width || result.height != height) {
            spk_result_free(&result);
            throw std::runtime_error("grain softness needs a fresh render");
        }
        double total = 0;
        for (unsigned y = 10; y < height - 10; ++y)
            for (unsigned x = 10; x < width - 10; ++x) {
                auto i = (y * width + x) * 4 + 1;
                total += std::abs(int(result.rgba16[i]) - int(result.rgba16[i + 4]));
            }
        spk_result_free(&result);
        return total;
    };
    const double before = roughness();
    if (spk_set_params(session.get(), R"({"grain_softness_um":16})", nullptr) != SPK_OK)
        throw std::runtime_error(spk_last_error(engine));
    const double after = roughness();
    std::printf("layered=%d, adjacent grain differences %.0f -> %.0f\n", layered, before, after);
    if (!(after > 0 && after < .8 * before)) throw std::runtime_error("grain did not soften");
}

int main(int argc, char** argv) {
    try {
        if (argc != 3) throw std::runtime_error("usage: spk_vulkan_catalog resources catalog");
        const std::string root = argv[1];
        const Json catalog = read_json(argv[2]);
        const Json colour = read_json(root + "/product-colour-filters.json");
        const Json silver = read_json(root + "/product-neutral-print-filters.json");
        std::unique_ptr<spk_engine, decltype(&spk_engine_destroy)> engine(
            spk_engine_create(argv[1], nullptr), spk_engine_destroy);
        if (!engine) throw std::runtime_error(spk_last_error(nullptr));
        constexpr unsigned width = 160, height = 80;
        std::vector<float> pixels(width * height * 3);
        for (unsigned i = 0; i < width * height; ++i)
            std::fill_n(&pixels[i * 3], 3, .02f + (i % width) * .005f);
        spk_image image{pixels.data(), width, height, 3};
        check_softness(engine.get(), false);
        check_softness(engine.get(), true);
        int count = 0, packs = 0;
        for (const auto& stock : catalog.at("stocks").items()) {
            if (stock.at("stage").as_string() != "filming") continue;
            const auto id = stock.at("id").as_string();
            const bool bw = stock.at("monochrome").as_bool();
            const bool slide = stock.at("type").as_string() == "positive";
            const std::string paper = slide ? "kodak_portra_endura" : stock.at("targetPrint").as_string();
            Json params = Json::object();
            params.set("film_stock", Json(id));
            params.set("print_stock", Json(paper));
            params.set("scan_film", Json(slide));
            params.set("grain_active", Json(false));
            params.set("grain_sublayers_active", Json(!bw));
            params.set("glare_active", Json(false));
            params.set("halation_active", Json(false));
            std::unique_ptr<spk_session, decltype(&spk_session_release)> session(
                spk_open(engine.get(), &image, params.dump().c_str(), nullptr), spk_session_release);
            if (!session) throw std::runtime_error(id + ": " + spk_last_error(engine.get()));
            const auto& row = (bw ? silver : colour).at(paper).at("TH-KG3").at(id);
            if (row.is_array()) {
                char* reply = nullptr;
                if (spk_get_params(session.get(), &reply) != SPK_OK || !reply) throw std::runtime_error(id);
                Json fields;
                std::string error;
                const bool parsed = Json::parse(reply, fields, error);
                spk_string_free(reply);
                if (!parsed) throw std::runtime_error(error);
                unsigned c = 0;
                for (const auto* key : {"c_filter_neutral", "m_filter_neutral", "y_filter_neutral"})
                    if (std::abs(fields.at(key).as_double(-1) - row.items().at(c++).as_double()) > 1e-6)
                        throw std::runtime_error(id + ": missing filter " + key);
                ++packs;
            }
            spk_result result{};
            const auto status = spk_reprint(session.get(), "full", &result);
            bool contrast = false;
            if (status == SPK_OK && result.rgba16 && result.width == width && result.height == height)
                for (unsigned i = 1; i < width; ++i) contrast |= result.rgba16[4*i] != result.rgba16[0];
            spk_result_free(&result);
            if (!contrast) throw std::runtime_error(id + ": no ramp output " + spk_last_error(engine.get()));
            ++count;
        }
        std::printf("%d films rendered, %d product filter packs checked\n", count, packs);
        return count == 121 && packs == 94 ? 0 : 1;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
