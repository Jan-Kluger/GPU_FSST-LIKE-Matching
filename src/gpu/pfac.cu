#include "gpu/pfac.hpp"
#include <cuda_runtime.h>
#include <stdexcept>
#include <string>

namespace {
void check(cudaError_t err, const char *what) {
    if (err != cudaSuccess) {
        throw std::runtime_error(std::string("CUDA error in ") + what + ": " + cudaGetErrorString(err));
    }
}
#define CUDA_CHECK(call) check((call), #call)

constexpr uint8_t kEscape = 255;            // FSST_ESC
constexpr size_t kTransitionArraySize = 32; // S0 bitmap in front of row 0
constexpr int kThreadsPerBlock = 256;
constexpr size_t kMaxBlocks = 1 << 16;      // the grid-stride loop covers the rest

// Walk the table from S0 over the bytes of one string, starting at start.
// Returns the state reached; state >= firstAccept means accept.
template <typename T, int Shift>
__device__ __forceinline__ uint32_t walk(const uint8_t *__restrict__ data, uint64_t start, uint64_t end, const uint8_t *__restrict__ table,
                                         const uint32_t *__restrict__ levels, uint32_t error) {
    uint32_t state = 0;
    uint64_t pos = start;
    while (state < error && pos + levels[state] <= end) {
        const T *row = reinterpret_cast<const T *>(table + (static_cast<uint64_t>(state) << (8 + Shift)) + kTransitionArraySize);
        state = row[data[pos++]];
    }
    return state;
}

// last string whose offset is <= pos; skips empty strings since those share the next offset
__device__ __forceinline__ uint64_t stringOf(const uint64_t *__restrict__ offsets, uint64_t n, uint64_t pos) {
    uint64_t lo = 0;
    uint64_t hi = n;
    while (hi - lo > 1) {
        const uint64_t mid = (lo + hi) / 2;
        if (offsets[mid] <= pos) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}

// Shared tail of every kernel, once the S0 test has passed: find the string, walk it, and set its flag on accept.
template <typename T, int Shift>
__device__ __forceinline__ void finishStart(const uint8_t *__restrict__ data, const uint64_t *__restrict__ offsets, uint64_t n, uint64_t start,
                                            const uint8_t *__restrict__ table, const uint32_t *__restrict__ levels, uint32_t error,
                                            uint32_t firstAccept, uint32_t *__restrict__ result, bool checkOnAccept) {
    const uint64_t lo = stringOf(offsets, n, start);
    const uint64_t begin = offsets[lo];
    const uint32_t state = walk<T, Shift>(data, start, offsets[lo + 1], table, levels, error);
    if (state >= firstAccept && (!checkOnAccept || start == begin || data[start - 1] != kEscape)) {
        result[lo] = 1;
    }
}

// Grid-stride over every byte of the column. A thread:
//   1. tests whether S0 has an edge on its byte, and stops if not (what almost all threads do)
//   2. finds its string by binary search over offsets
//   3. walks the table until error/accept or until pos + level would pass the end of the string
//   4. on accept, rejects if the byte before its start is an escape marker (then the start byte is a literal)
// result[s] is only ever set to 1, so concurrent writers to the same string are harmless.
//
// Variant Global: the S0 bitmap is read from global memory for every byte.
template <typename T, int Shift, bool First>
__global__ void pfacGlobalKernel(const uint8_t *__restrict__ data, const uint64_t *__restrict__ offsets, uint64_t n, uint64_t totalLen,
                                 const uint8_t *__restrict__ table, const uint32_t *__restrict__ levels, uint32_t error, uint32_t firstAccept,
                                 uint32_t *__restrict__ result) {
    const uint64_t stride = static_cast<uint64_t>(gridDim.x) * blockDim.x;
    for (uint64_t start = static_cast<uint64_t>(blockIdx.x) * blockDim.x + threadIdx.x; start < totalLen; start += stride) {
        if constexpr (First) {
            if (start > 0 && data[start - 1] == kEscape) {
                continue; // escaped literal: this start is not a symbol code
            }
        }
        const uint8_t first = data[start];
        if (!((table[first >> 3] >> (first & 7)) & 1u)) {
            continue;
        }
        finishStart<T, Shift>(data, offsets, n, start, table, levels, error, firstAccept, result, !First);
    }
}

// Variant Registers (switch): each thread copies the 256-bit S0 bitmap into eight registers once. Registers can't be
// indexed at run time, so the word is picked with a switch on the top three bits. The switch compiles to branches,
// which split a warp whose lanes hold different bytes.
template <typename T, int Shift, bool First>
__global__ void pfacRegisterSwitchKernel(const uint8_t *__restrict__ data, const uint64_t *__restrict__ offsets, uint64_t n, uint64_t totalLen,
                                         const uint8_t *__restrict__ table, const uint32_t *__restrict__ levels, uint32_t error,
                                         uint32_t firstAccept, uint32_t *__restrict__ result) {
    // table is cudaMalloc'd, so the bitmap is 4-byte aligned; reads are plain 32-bit loads
    const uint32_t *bm = reinterpret_cast<const uint32_t *>(table);
    const uint32_t r0 = bm[0], r1 = bm[1], r2 = bm[2], r3 = bm[3];
    const uint32_t r4 = bm[4], r5 = bm[5], r6 = bm[6], r7 = bm[7];

    const uint64_t stride = static_cast<uint64_t>(gridDim.x) * blockDim.x;
    for (uint64_t start = static_cast<uint64_t>(blockIdx.x) * blockDim.x + threadIdx.x; start < totalLen; start += stride) {
        if constexpr (First) {
            if (start > 0 && data[start - 1] == kEscape) {
                continue; // escaped literal: this start is not a symbol code
            }
        }
        const uint8_t first = data[start];
        uint32_t word;
        switch (first >> 5) {
        case 0: word = r0; break;
        case 1: word = r1; break;
        case 2: word = r2; break;
        case 3: word = r3; break;
        case 4: word = r4; break;
        case 5: word = r5; break;
        case 6: word = r6; break;
        default: word = r7; break;
        }
        if (!((word >> (first & 31)) & 1u)) {
            continue;
        }
        finishStart<T, Shift>(data, offsets, n, start, table, levels, error, firstAccept, result, !First);
    }
}

// Variant RegistersMasked: same registers, but the word is picked with masks, so there are no branches.
// Each register is ANDed with an all-ones or all-zeros mask derived from (sel == i), and the results are ORed.
template <typename T, int Shift, bool First>
__global__ void pfacRegisterMaskedKernel(const uint8_t *__restrict__ data, const uint64_t *__restrict__ offsets, uint64_t n, uint64_t totalLen,
                                         const uint8_t *__restrict__ table, const uint32_t *__restrict__ levels, uint32_t error,
                                         uint32_t firstAccept, uint32_t *__restrict__ result) {
    const uint32_t *bm = reinterpret_cast<const uint32_t *>(table);
    const uint32_t r0 = bm[0], r1 = bm[1], r2 = bm[2], r3 = bm[3];
    const uint32_t r4 = bm[4], r5 = bm[5], r6 = bm[6], r7 = bm[7];

    const uint64_t stride = static_cast<uint64_t>(gridDim.x) * blockDim.x;
    for (uint64_t start = static_cast<uint64_t>(blockIdx.x) * blockDim.x + threadIdx.x; start < totalLen; start += stride) {
        if constexpr (First) {
            if (start > 0 && data[start - 1] == kEscape) {
                continue; // escaped literal: this start is not a symbol code
            }
        }
        const uint8_t first = data[start];
        const uint32_t sel = first >> 5;
        const uint32_t word = (r0 & (0u - (sel == 0))) | (r1 & (0u - (sel == 1))) | (r2 & (0u - (sel == 2))) | (r3 & (0u - (sel == 3))) |
                              (r4 & (0u - (sel == 4))) | (r5 & (0u - (sel == 5))) | (r6 & (0u - (sel == 6))) | (r7 & (0u - (sel == 7)));
        if (!((word >> (first & 31)) & 1u)) {
            continue;
        }
        finishStart<T, Shift>(data, offsets, n, start, table, levels, error, firstAccept, result, !First);
    }
}

template <typename Kernel>
void launchKernel(Kernel kernel, unsigned blocks, unsigned threads, const uint8_t *data, const uint64_t *offsets, size_t n, size_t totalLen,
                  const uint8_t *table, const uint32_t *levels, const gpu::PfacTable &t, uint32_t *result, float *kernelMs) {
    cudaEvent_t begin{}, end{};
    if (kernelMs) {
        CUDA_CHECK(cudaEventCreate(&begin));
        CUDA_CHECK(cudaEventCreate(&end));
        CUDA_CHECK(cudaEventRecord(begin));
    }
    kernel<<<blocks, threads>>>(data, offsets, n, totalLen, table, levels, t.error, t.firstAccept, result);
    CUDA_CHECK(cudaGetLastError());
    if (kernelMs) {
        CUDA_CHECK(cudaEventRecord(end));
        CUDA_CHECK(cudaEventSynchronize(end));
        CUDA_CHECK(cudaEventElapsedTime(kernelMs, begin, end));
        CUDA_CHECK(cudaEventDestroy(begin));
        CUDA_CHECK(cudaEventDestroy(end));
    }
}

// Picks the kernel for one escape-check mode. Each case is a separate instantiation: the escape code is compiled in or out.
template <bool EscapeFirst, typename T, int Shift>
void launchVariant(gpu::Variant variant, unsigned blocks, unsigned threads, const uint8_t *data, const uint64_t *offsets, size_t n, size_t totalLen,
                   const uint8_t *table, const uint32_t *levels, const gpu::PfacTable &t, uint32_t *result, float *kernelMs) {
    switch (variant) {
    case gpu::Variant::Registers:
        launchKernel(pfacRegisterSwitchKernel<T, Shift, EscapeFirst>, blocks, threads, data, offsets, n, totalLen, table, levels, t, result, kernelMs);
        break;
    case gpu::Variant::RegistersMasked:
        launchKernel(pfacRegisterMaskedKernel<T, Shift, EscapeFirst>, blocks, threads, data, offsets, n, totalLen, table, levels, t, result, kernelMs);
        break;
    case gpu::Variant::Global:
        launchKernel(pfacGlobalKernel<T, Shift, EscapeFirst>, blocks, threads, data, offsets, n, totalLen, table, levels, t, result, kernelMs);
        break;
    }
}

template <typename T, int Shift>
void launch(gpu::Variant variant, const uint8_t *data, const uint64_t *offsets, size_t n, size_t totalLen, const uint8_t *table,
            const uint32_t *levels, const gpu::PfacTable &t, uint32_t *result, gpu::LaunchConfig config, float *kernelMs) {
    unsigned threads = config.threadsPerBlock;
    unsigned blocks = config.blocks;
    if (blocks == 0) {
        size_t perByte = (totalLen + threads - 1) / threads;
        blocks = static_cast<unsigned>(perByte == 0 ? 1 : (perByte > kMaxBlocks ? kMaxBlocks : perByte));
    }
    if (config.escape == gpu::EscapeTiming::First) {
        launchVariant<true, T, Shift>(variant, blocks, threads, data, offsets, n, totalLen, table, levels, t, result, kernelMs);
    } else {
        launchVariant<false, T, Shift>(variant, blocks, threads, data, offsets, n, totalLen, table, levels, t, result, kernelMs);
    }
}

template <typename T> struct DeviceBuffer {
    T *ptr = nullptr;
    explicit DeviceBuffer(size_t count) { CUDA_CHECK(cudaMalloc(&ptr, count * sizeof(T))); }
    ~DeviceBuffer() { cudaFree(ptr); }
    DeviceBuffer(const DeviceBuffer &) = delete;
    DeviceBuffer &operator=(const DeviceBuffer &) = delete;
};
} // namespace

gpu::DeviceColumn::DeviceColumn(std::span<const uint8_t> data, std::span<const uint64_t> offsets) : n(offsets.size() - 1), totalLen(data.size()) {
    if (offsets.empty() || offsets.back() != data.size()) {
        throw std::invalid_argument("DeviceColumn: offsets must have n + 1 entries and end at data.size()");
    }
    try {
        CUDA_CHECK(cudaMalloc(&dData, totalLen == 0 ? 1 : totalLen));
        CUDA_CHECK(cudaMalloc(&dOffsets, offsets.size_bytes()));
        CUDA_CHECK(cudaMalloc(&dResult, (n == 0 ? 1 : n) * sizeof(uint32_t)));
        CUDA_CHECK(cudaMemcpy(dData, data.data(), totalLen, cudaMemcpyHostToDevice));
        CUDA_CHECK(cudaMemcpy(dOffsets, offsets.data(), offsets.size_bytes(), cudaMemcpyHostToDevice));
    } catch (...) {
        cudaFree(dData);
        cudaFree(dOffsets);
        cudaFree(dResult);
        throw;
    }
}

gpu::DeviceColumn::~DeviceColumn() {
    cudaFree(dData);
    cudaFree(dOffsets);
    cudaFree(dResult);
}

const char *gpu::variantName(Variant variant) {
    switch (variant) {
    case Variant::Global: return "global";
    case Variant::Registers: return "registers-switch";
    case Variant::RegistersMasked: return "registers-masked";
    }
    return "unknown";
}

std::vector<uint8_t> gpu::pfacMatch(const DeviceColumn &column, const PfacTable &t, Variant variant, LaunchConfig config, float *kernelMs) {
    if (t.levels.size() != t.error) {
        throw std::invalid_argument("pfacMatch: need one level per non-accept state");
    }
    DeviceBuffer<uint8_t> table(t.table.size());
    DeviceBuffer<uint32_t> levels(t.levels.empty() ? 1 : t.levels.size());
    CUDA_CHECK(cudaMemcpy(table.ptr, t.table.data(), t.table.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(levels.ptr, t.levels.data(), t.levels.size() * sizeof(uint32_t), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemset(column.dResult, 0, column.n * sizeof(uint32_t)));

    switch (t.shift) {
    case 0:
        launch<uint8_t, 0>(variant, column.dData, column.dOffsets, column.n, column.totalLen, table.ptr, levels.ptr, t, column.dResult, config, kernelMs);
        break;
    case 1:
        launch<uint16_t, 1>(variant, column.dData, column.dOffsets, column.n, column.totalLen, table.ptr, levels.ptr, t, column.dResult, config, kernelMs);
        break;
    case 2:
        launch<uint32_t, 2>(variant, column.dData, column.dOffsets, column.n, column.totalLen, table.ptr, levels.ptr, t, column.dResult, config, kernelMs);
        break;
    default:
        throw std::invalid_argument("pfacMatch: more than 2^32 states");
    }
    CUDA_CHECK(cudaDeviceSynchronize());

    std::vector<uint32_t> raw(column.n);
    CUDA_CHECK(cudaMemcpy(raw.data(), column.dResult, column.n * sizeof(uint32_t), cudaMemcpyDeviceToHost));
    return std::vector<uint8_t>(raw.begin(), raw.end());
}

unsigned gpu::smCount() {
    int device = 0;
    int count = 0;
    CUDA_CHECK(cudaGetDevice(&device));
    CUDA_CHECK(cudaDeviceGetAttribute(&count, cudaDevAttrMultiProcessorCount, device));
    return static_cast<unsigned>(count);
}

std::vector<gpu::SweepPoint> gpu::pfacSweep(const DeviceColumn &column, const PfacTable &t, std::span<const unsigned> blockCounts, unsigned runs,
                                            unsigned threadsPerBlock, EscapeTiming escape) {
    std::vector<SweepPoint> points;
    for (Variant variant: {Variant::Global, Variant::Registers, Variant::RegistersMasked}) {
        for (unsigned blocks: blockCounts) {
            LaunchConfig config{blocks, threadsPerBlock, escape};
            pfacMatch(column, t, variant, config); // warm-up
            double total = 0;
            for (unsigned r = 0; r < runs; ++r) {
                float ms = 0;
                pfacMatch(column, t, variant, config, &ms);
                total += ms;
            }
            points.push_back({variant, blocks, threadsPerBlock, runs == 0 ? 0.0 : total / runs, escape});
        }
    }
    return points;
}
