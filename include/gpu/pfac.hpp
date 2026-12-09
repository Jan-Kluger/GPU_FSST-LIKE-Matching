#ifndef FSST_LIKE_MATCHING_PFAC_HPP
#define FSST_LIKE_MATCHING_PFAC_HPP

// Kept free of CUDA, LLVM and automata headers so that pfac.cu only parses what it needs.

#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

namespace gpu {
// A flattened middle automaton as the kernel sees it. Built on the host by makePfacTable (middle_table.hpp).
struct PfacTable {
    // [S0 bitmap, 32 bytes][row 0][row 1]...; each row has 256 entries of (1 << shift) bytes
    std::vector<uint8_t> table;
    // levels[s] = fewest bytes state s still needs to reach an accept, for every s < error
    std::vector<uint32_t> levels;
    uint32_t error;       // states >= error stop the walk
    uint32_t firstAccept; // states >= firstAccept are accepts
    uint8_t shift;        // entry width is 1 << shift bytes
};

// Where the kernel reads the S0 bitmap from. Both give the same result; they differ only in speed.
enum class Variant {
    Global,    // read the bitmap from global memory for every byte (through L1/L2)
    Registers,       // copy the bitmap into eight registers once; pick the word with a switch (branches)
    RegistersMasked, // same registers; pick the word with masks (no branches)
};

// Launch shape. blocks == 0 means one thread per byte (capped at 65536 blocks), which is what the first kernel did.
// Otherwise the grid has exactly `blocks` blocks of `threadsPerBlock` threads; the grid-stride loop covers the rest.
// When the escape check runs. OnAccept: only threads that reach an accept state read the byte before their start.
// First: every thread that passes the S0 test reads it before walking, and rejects early if it is 255.
enum class EscapeTiming {
    OnAccept,
    First,
};

struct LaunchConfig {
    unsigned blocks = 0;
    unsigned threadsPerBlock = 256;
    EscapeTiming escape = EscapeTiming::OnAccept;
};

// A column of compressed strings that stays on the GPU across many pattern launches.
class DeviceColumn {
public:
    // offsets has n + 1 entries: string i is data[offsets[i], offsets[i + 1])
    DeviceColumn(std::span<const uint8_t> data, std::span<const uint64_t> offsets);
    ~DeviceColumn();
    DeviceColumn(const DeviceColumn &) = delete;
    DeviceColumn &operator=(const DeviceColumn &) = delete;

    size_t numStrings() const { return n; }
    size_t totalLength() const { return totalLen; }

private:
    friend std::vector<uint8_t> pfacMatch(const DeviceColumn &, const PfacTable &, Variant, LaunchConfig, float *);
    uint8_t *dData = nullptr;
    uint64_t *dOffsets = nullptr;
    uint32_t *dResult = nullptr;
    size_t n;
    size_t totalLen;
};

// PFAC, table driven: one thread per byte position, each walks the failureless automaton from S0
// until it dies, accepts, or would cross the end of its string.
// Returns one entry per string, 1 if the string contains a match.
const char *variantName(Variant variant);

// If kernelMs is not null, it receives the kernel's run time in milliseconds (CUDA events, excludes uploads).
std::vector<uint8_t> pfacMatch(const DeviceColumn &column, const PfacTable &table, Variant variant = Variant::Global, LaunchConfig config = {},
                               float *kernelMs = nullptr);

// Number of multiprocessors on the current device. Block counts are usually chosen as multiples of this.
unsigned smCount();

struct SweepPoint {
    Variant variant;
    unsigned blocks;     // as passed in LaunchConfig; 0 is one thread per byte
    unsigned threadsPerBlock;
    double meanMs;       // kernel time, mean over the timed runs after one warm-up
    EscapeTiming escape;
};

// Times every (variant, block count) pair. Each point gets one warm-up run and `runs` timed runs.
std::vector<SweepPoint> pfacSweep(const DeviceColumn &column, const PfacTable &table, std::span<const unsigned> blockCounts, unsigned runs,
                                  unsigned threadsPerBlock = 256, EscapeTiming escape = EscapeTiming::OnAccept);
} // namespace gpu

#endif // FSST_LIKE_MATCHING_PFAC_HPP
