#include "automata.hpp"
#include "env.hpp"
#include "gpu/middle_table.hpp"
#include "gpu/pfac.hpp"
#include "pattern.hpp"
#include "shared.hpp"
#include <gtest/gtest.h>
#include <memory>
#include <string_view>

namespace test {
// PFAC on the GPU: the whole compressed column goes up once, then every pattern is one kernel launch
// over all strings. Each result is compared with the sequential walk on Calin's automaton (with fallbacks).
class PfacGpuMiddlePatternMatchTest : public ::testing::Test {
protected:
    static std::unique_ptr<gpu::DeviceColumn> column;

    static void SetUpTestSuite() {
        size_t n = out->getNumElements();
        const uint8_t *buffer = out->getBuffer();
        std::vector<uint64_t> offsets(n + 1);
        for (size_t idx = 0; idx < n; ++idx) {
            offsets[idx] = out->get(idx).data() - buffer; // getIndexes() can be unaligned, get() handles that
        }
        offsets[n] = out->getTotalLength();
        column = std::make_unique<gpu::DeviceColumn>(std::span<const uint8_t>(buffer, out->getTotalLength()), offsets);
    }

    static void TearDownTestSuite() { column.reset(); }

    static void compare(const std::basic_string<uint8_t> &pattern) {
        StringPattern sp{pattern};
        std::array<automata::State, 8> refScratch{};
        std::array<automata::State, 8> pfacScratch{};
        automata::MultipleStartsFiniteAutomaton refAut = sp.createMiddleAutomaton(encoder, precomputedEnds, &errorState, refScratch, false);
        automata::MultipleStartsFiniteAutomaton pfacAut = sp.createMiddleAutomaton(encoder, precomputedEnds, &errorState, pfacScratch, true);
        automata::parsing::AutomatonTable table = gpu::buildMiddleTable(pfacAut, endStates);

        gpu::PfacTable pfacTable = gpu::makePfacTable(table);
        for (gpu::Variant variant: {gpu::Variant::Global, gpu::Variant::Registers, gpu::Variant::RegistersMasked}) {
            for (gpu::EscapeTiming timing: {gpu::EscapeTiming::OnAccept, gpu::EscapeTiming::First}) {
                std::vector<uint8_t> got = gpu::pfacMatch(*column, pfacTable, variant, gpu::LaunchConfig{0, 256, timing});
                ASSERT_EQ(got.size(), out->getNumElements());
                for (size_t idx = 0; idx < got.size(); ++idx) {
                    std::span<const uint8_t> compressed = out->get(idx);
                    bool expected = sequentialMatch(refAut, compressed);
                    ASSERT_EQ(expected, got[idx] != 0) << fmt::format("pattern {} disagrees on string {} (encoded as {}) at index {}: sequential={}, gpu pfac ({}, escape {}) = {}",
                                                                      byteSpanToString(pattern), byteSpanToString(in->get(idx)), byteSpanToByteList(compressed), idx,
                                                                      expected, gpu::variantName(variant), timing == gpu::EscapeTiming::First ? "first" : "on accept", got[idx] != 0);
                }
            }
        }
    }
};

std::unique_ptr<gpu::DeviceColumn> PfacGpuMiddlePatternMatchTest::column;

TEST_F(PfacGpuMiddlePatternMatchTest, TestSymbolsAsPatterns) {
    for (size_t i = 0; i < encoder.nSymbols(); ++i) {
        const libfsst::Symbol &symbol = encoder.symbols()[i];
        if (symbol.val.num == 0) {
            continue;
        }
        compare(std::basic_string<uint8_t>(symbol.val.str, symbol.val.str + symbol.length()));
    }
}

// Builds a column that is the test data repeated `repeats` times, so the kernel runs long enough to time.
// Every repetition is the same, so its results repeat with period numStrings().
static std::unique_ptr<gpu::DeviceColumn> repeatedColumn(size_t repeats) {
    std::vector<uint8_t> data;
    std::vector<uint64_t> offsets{0};
    for (size_t r = 0; r < repeats; ++r) {
        for (size_t idx = 0; idx < out->getNumElements(); ++idx) {
            std::span<const uint8_t> compressed = out->get(idx);
            data.insert(data.end(), compressed.begin(), compressed.end());
            offsets.push_back(data.size());
        }
    }
    return std::make_unique<gpu::DeviceColumn>(std::span<const uint8_t>(data), offsets);
}

// Kernel time only (CUDA events), on a column of about 100 MB. Sweeps the launch size for both variants.
TEST_F(PfacGpuMiddlePatternMatchTest, TimeVariants) {
    constexpr size_t kRepeats = 512;
    std::unique_ptr<gpu::DeviceColumn> big = repeatedColumn(kRepeats);
    unsigned sms = gpu::smCount();
    std::vector<unsigned> blockCounts;
    for (unsigned perSm: {1u, 2u, 4u, 8u, 16u}) {
        blockCounts.push_back(perSm * sms);
    }
    blockCounts.push_back(0); // one thread per byte
    for (std::string_view text: {"the", "and", "ing"}) {
        StringPattern sp{std::basic_string<uint8_t>(reinterpret_cast<const uint8_t *>(text.data()), text.size())};
        std::array<automata::State, 8> scratch{};
        automata::MultipleStartsFiniteAutomaton pfacAut = sp.createMiddleAutomaton(encoder, precomputedEnds, &errorState, scratch, true);
        gpu::PfacTable pfacTable = gpu::makePfacTable(gpu::buildMiddleTable(pfacAut, endStates));

        // the large column must give the small column's result in every repetition
        std::vector<uint8_t> small = gpu::pfacMatch(*column, pfacTable, gpu::Variant::Global);
        std::vector<uint8_t> large = gpu::pfacMatch(*big, pfacTable, gpu::Variant::Registers);
        ASSERT_EQ(large.size(), small.size() * kRepeats);
        for (size_t i = 0; i < large.size(); ++i) {
            ASSERT_EQ(large[i], small[i % small.size()]) << "pattern " << text << " at string " << i;
        }

        for (gpu::EscapeTiming timing: {gpu::EscapeTiming::OnAccept, gpu::EscapeTiming::First}) {
            for (const gpu::SweepPoint &point: gpu::pfacSweep(*big, pfacTable, blockCounts, 20, 256, timing)) {
                fmt::print("TIMING pattern {} variant {} escape {} blocks {} threads {}: {:.4f} ms ({} bytes, {} strings, {} SMs)\n", text,
                           gpu::variantName(point.variant), timing == gpu::EscapeTiming::First ? "first" : "on-accept", point.blocks,
                           point.threadsPerBlock, point.meanMs, big->totalLength(), big->numStrings(), sms);
            }
        }
    }
}

// One launch per variant at 8 blocks per SM, for profiling with Nsight Compute (see paper_notes_md).
TEST_F(PfacGpuMiddlePatternMatchTest, ProfileOnce) {
    StringPattern sp{std::basic_string<uint8_t>{'t', 'h', 'e'}};
    std::array<automata::State, 8> scratch{};
    automata::MultipleStartsFiniteAutomaton pfacAut = sp.createMiddleAutomaton(encoder, precomputedEnds, &errorState, scratch, true);
    gpu::PfacTable pfacTable = gpu::makePfacTable(gpu::buildMiddleTable(pfacAut, endStates));
    std::unique_ptr<gpu::DeviceColumn> big = repeatedColumn(512);
    unsigned blocks = 8 * gpu::smCount();
    for (gpu::Variant variant: {gpu::Variant::Global, gpu::Variant::Registers, gpu::Variant::RegistersMasked}) {
        gpu::LaunchConfig config{blocks, 256};
        gpu::pfacMatch(*big, pfacTable, variant, config);
    }
}

TEST_F(PfacGpuMiddlePatternMatchTest, TestFuzzing) {
    RNG rng{420};
    for (size_t t = 0; t < 500; ++t) {
        std::vector<uint8_t> patternVector = rng.generate_pattern(1, 6, chars);
        compare(std::basic_string<uint8_t>(patternVector.data(), patternVector.size()));
    }
}
} // namespace test
