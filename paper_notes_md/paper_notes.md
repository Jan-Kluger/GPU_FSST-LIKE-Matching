# Paper notes: GPU PFAC construction, sweep and profiling

Working notes for the thesis. Status of each section is marked at the end of the heading.

## 1. Construction

Pipeline from a LIKE pattern to a GPU result:

1. `StringPattern` → `createMiddleAutomaton(..., failureless = true)`. Builds the failureless automaton: a mismatch goes to the error state instead of falling back. Calin's default (`failureless = false`) keeps the fallback transitions and is unchanged.
2. `gpu::buildMiddleTable` flattens the automaton into an `AutomatonTable`. S0 gets index 0, the error state and the accept states come last, so `state >= error` stops a walk and `state >= firstAccept` means accept.
3. `gpu::makePfacTable` copies the table bytes and the `levels` into plain vectors (`PfacTable`). The layout is an S0 bitmap (32 bytes) followed by one row of 256 entries per real state, each entry `1 << shift` bytes wide. Error and accept states have no rows.
4. `gpu::pfacMatch` uploads the table and levels, launches the kernel over the column, and reads back one flag per string.

The compressed column (`DeviceColumn`) is uploaded once and reused across patterns.

### Kernel

One start position is one independent walk, so start positions are the unit of parallelism. A thread:

1. Checks whether S0 has an edge on its byte. If not, it moves on. This is what almost all positions do.
2. Finds its string by binary search over the offsets.
3. Walks the table until error, accept, or until `pos + levels[state]` would pass the end of its string. The level bound also keeps a match from crossing into the next string.
4. On accept, rejects the match if the byte before the start is 255, because then the start byte is the literal half of an escape pair (the lemma in `mds/plan.md`).
5. Sets `result[string] = 1` with a plain store. Every writer writes the same value and the buffer starts at 0, so the result is correct. It is formally a data race, so `atomicOr(&result[string], 1u)` would be cleaner. Not changed yet.

Two S0 variants share the same walk:

- **Global:** the bitmap is read from global memory for every position.
- **Registers:** each thread copies the 256-bit bitmap into eight 32-bit registers once. A runtime index can't select a register, so the word is picked with a switch on the top three bits. No local memory is used (compiled with `REG:26–28, LOCAL:0`).

Both variants are checked against the sequential walk on the reference automaton (with fallbacks), for symbols as patterns and 500 fuzzed patterns.

### Codegen comparison (for later)

With codegen the automaton is fixed per pattern, so the S0 check becomes a compare chain on the byte and the states become code. No automaton reads at all, only the input bytes. The register variant is then a workaround for the table version and is not needed for codegen. Trade-off to measure: codegen compile time (NVRTC) against the run-time saving (RQ3).

Status: implemented for both variants. Correctness verified on the GTX 1080 (sm_61).

## 2. Launch-size sweep

Question: how many threads should be launched, and does the answer depend on the S0 source?

Setup to do:

- A timing column larger than the 213 KB test data, for example the dataset repeated to about 100 MB. The small input is dominated by launch overhead (about 12 µs per run), so it can't show a difference.
- `pfacMatch` takes a block count. Sweep from one block per SM upward, through to the one-thread-per-byte case, for both variants.
- Timing with CUDA events, kernel only, warm-up, mean of repeated runs. Upload and readback excluded.
- Same sweep on the GTX 1080 (20 SMs) now, and on the RTX 5080 (84 SMs) later. Report throughput in bytes per second so the two cards are comparable.

Expected: the register variant only pays off when each thread handles many positions, so its curve should improve as threads get more work. The global variant should flatten once there are enough threads to hide memory latency.

Status: not started. The current timing (12–17 µs, one block per 256 bytes) only shows launch overhead.

## 3. Profiling

Question: is lockstep waiting inside a warp the bottleneck?

In a warp (32 threads) every lane runs the same instruction. The walk loop is data-dependent: most positions die immediately, but a lane that walks several bytes holds back the other lanes in its warp. The static grid-stride loop doesn't remove this, since it only changes which positions a thread takes, not how long they take.

Profile with Nsight Compute on the 1080 at the best launch size from the sweep:

- Warp execution efficiency and active threads per warp (divergence).
- Stall reasons, especially long-scoreboard (memory) and branch-resolving stalls.
- Memory throughput and coalescing for `data[start]` and the bitmap reads.
- Achieved occupancy against the theoretical limit.

Decision it informs: if divergence dominates, build the dynamic work queue from Lin's paper (a thread that dies takes the next start position with `atomicAdd` on a shared counter). If memory dominates, look at the bitmap and table placement instead.

Status: not started.

## 4. Open questions

- Should `%a%b%` patterns (position-ordered subpatterns, from `mds/gpu_features.md`) use the same kernel with a second pass, or a separate one? Not implemented.
- Is the one-thread-per-byte launch in the first kernel a fair baseline, or is it already the wrong choice for the sweep?
- Whether to measure the table upload separately, since it runs on every `pfacMatch` call and will be excluded from the kernel timing.
- Result write: plain store (current) versus `atomicOr`. Changing it should not change the timings much; check that it doesn't.

## 5. Files

- `include/gpu/pfac.hpp`, `src/gpu/pfac.cu`: `PfacTable`, `DeviceColumn`, `pfacMatch`, `Variant`, both kernels.
- `include/gpu/middle_table.hpp`, `src/gpu/middle_table.cpp`: `buildMiddleTable`, `makePfacTable`.
- `test/PfacGpuMiddlePatternMatchingTest.cpp`: correctness for both variants, timing test (prints `TIMING` lines).
- `include/pattern.hpp`: `failureless` default changed to `false`.

## 6. Results so far (GTX 1080, sm_61, CUDA 12.9.1, clang 21 as CUDA compiler)

### 6a. Small column (213,663 bytes, 54,937 strings), one pattern shown, mean of 20 kernel runs

Pattern `the`. The other two patterns (`and`, `ing`) agree within about 0.1%.

| Blocks (256 threads each) | Global | Registers |
|---|---|---|
| 20 (1 per SM) | 0.0216 ms | 0.0385 ms |
| 40 | 0.0159 ms | 0.0249 ms |
| 80 | 0.0129 ms | 0.0180 ms |
| 160 | 0.0087 ms | 0.0149 ms |
| 320 | 0.0091 ms | 0.0144 ms |
| 0 (one thread per byte) | 0.0100 ms | 0.0151 ms |

Too small to measure throughput: the kernel runs for tens of microseconds, and launch overhead dominates.

### 6b. Large column (109,395,456 bytes, 28,127,744 strings), 512 repeats of 6a's column

| Blocks (256 threads each) | Global | Registers |
|---|---|---|
| 20 | 9.51 ms | 17.31 ms |
| 40 | 5.35 ms | 9.12 ms |
| 80 | 3.35 ms | 5.12 ms |
| 160 | 2.51 ms | 3.50 ms |
| 320 | 2.48 ms | 3.53 ms |
| 0 (capped, see note) | 2.03 ms | 3.63 ms |

Throughput at the best point: global about 54 GB/s (2.03 ms), registers about 31 GB/s (3.50 ms).

Notes on these numbers:

- Row "0" is not one thread per byte at this size. The launch is capped at 65,536 blocks, so it runs about 16.8M threads, each covering about 6.5 bytes. Relabel it, or remove the cap, before using it in the paper.
- Correctness of the large run: its results equal the small column's results in every repetition (checked in the timing test).
- Each sweep point is one warm-up plus 20 timed runs, timed with CUDA events around the kernel only. Table upload and result readback are excluded.

### 6c. Interpretation so far

- Global bitmap reads are faster than registers at every launch size on this card.
- Registers plateau at about 160 blocks (8 per SM), so the per-thread setup cost is not what limits them.
- Open question: why the register kernel is slower per byte. Candidate cause: the `switch` on the top three bits may compile to branches, which split the warp. Being checked in the SASS (section 6d).

## 7. How to reproduce

On the GPU VM (`ssh atkemper`), from the project root in the VM copy of the repo:

```bash
. ~/.profile                       # CUDA_HOME, PATH, LD_LIBRARY_PATH
cd ~/GPU_FSST-LIKE-Matching/build
cmake .. -DCMAKE_CUDA_COMPILER=clang++ -DCUDAToolkit_ROOT=$CUDA_HOME   # first time only
make -j$(nproc) tester
cd test
./tester --gtest_filter="PfacGpu*.TestSymbolsAsPatterns:PfacGpu*.TestFuzzing"   # correctness, both variants
./tester --gtest_filter="PfacGpu*TimeVariants"                             # sweep, prints TIMING lines
compute-sanitizer --tool memcheck ./tester --gtest_filter="PfacGpu*.TestSymbolsAsPatterns"
```

Environment: GTX 1080 (sm_61, 20 SMs), driver 580.178.04, CUDA 12.9.1 in `~/opt/cuda-12.9`, clang 21.1.8 as the CUDA compiler (nvcc doesn't work with the VM's GCC 15), LLVM 16 in `~/opt/llvm-16`. The CUDA architecture defaults to `native`.

Correctness status at the time of these numbers: both GPU tests pass for both variants, the timing test passes its equality check, and compute-sanitizer memcheck reports 0 errors on the symbol test.

Code state: the uncommitted changes in `src/gpu/pfac.cu`, `include/gpu/pfac.hpp`, `include/gpu/middle_table.hpp`, `src/gpu/middle_table.cpp`, `test/PfacGpuMiddlePatternMatchingTest.cpp`, `CMakeLists.txt`, `test/CMakeLists.txt`, plus `include/pattern.hpp` (failureless default).

## 6d. SASS review of the register kernel

Pending: the register kernel's SASS is to be dumped and checked for branches (BRA, BSSY, BSYNC), select instructions (SEL, PRMT), and local memory use (LDL, STL). Results go here.

### 6d result (SASS, sm_61, clang 21 build of `tester`)

Dumped with `cuobjdump -sass tester` on the VM. Counts are per kernel instantiation for `uint32_t` with shift 2 (the largest table entries, used for the bigger automata):

| Kernel | Instructions | Branches (BRA) | SEL/PRMT/SHF | Local mem (LDL/STL) | Global loads (LDG) |
|---|---|---|---|---|---|
| Global bitmap | 132 | 6 | not counted | 0 | 9 |
| Register bitmap | 282 | 18 | 11 | 0 | 25 |

The register kernel's 18 branches:

- **Six branches at the top of the kernel** (`BRA 0x200`, one per switch case). The `switch (first >> 5)` compiled to a branch chain, not to select instructions. The lanes of a warp pick different cases, since each lane has a different byte, so the warp runs each case in turn. This is the divergence the register variant pays for on every byte, not only on accepts.
- **The remaining branches** are the bitmap test, the walk loop and the accept check, which the global kernel has too.

Local memory is zero in both kernels, so the eight registers aren't spilled.

Consequence: the register variant's per-byte cost includes a warp-divergent switch, and that explains why it's slower even with the setup cost amortized. A branch-free select (for example a chain of `sel` instructions, or a shuffle-based lookup) might remove the divergence. That's a candidate to test, not a result yet.

## 6e. Branch-free register variant (masked select)

Change: the register kernel's switch on the top three bits is replaced by a mask. Each register is ANDed with an all-ones or all-zeros mask derived from `(sel == i)`, and the eight results are ORed. No branches, same registers. The switch version is kept as `Variant::Registers`, and the new one is `Variant::RegistersMasked`.

SASS (`uint32_t`, shift 2, same method as 6d):

| Kernel | Instructions | Branches (BRA) | Local mem (LDL/STL) | Global loads (LDG) |
|---|---|---|---|---|
| Global bitmap | 132 | 6 | 0 | 9 |
| Registers, switch | 282 | 18 | 0 | 25 |
| Registers, masked | 150 | 6 | 0 | — |

The masked kernel has the same branch count as the global kernel: the six left are the bitmap test, the walk loop and the accept check.

Correctness: symbols-as-patterns and 500 fuzzed patterns pass for all three variants.

Timing, large column (109,395,456 bytes, 28,127,744 strings), pattern `the`, mean of 20 runs, kernel only:

| Blocks (256 threads each) | Global | Registers, switch | Registers, masked |
|---|---|---|---|
| 20 | 9.51 ms | 17.31 ms | 8.57 ms |
| 40 | 5.35 ms | 9.12 ms | 4.69 ms |
| 80 | 3.35 ms | 5.12 ms | 2.87 ms |
| 160 | 2.51 ms | 3.50 ms | 2.40 ms |
| 320 | 2.48 ms | 3.53 ms | 2.42 ms |
| 0 (capped, see 6b) | 2.03 ms | 3.63 ms | 1.76 ms |

Best point: masked registers at 1.76 ms (about 62 GB/s), against global at 2.03 ms (about 54 GB/s), so about 14% faster. At 160 blocks the gap is smaller, about 4%.

Interpretation: removing the switch's branches was the fix for the register variant. Its earlier slowdown was warp divergence from the switch, not the register bitmap itself. The masked version is faster than the global read at every launch size from 40 blocks up, and it's the only register version that beats global.

Caveats before this goes in the paper:

- One pattern (`the`) is shown. The other two patterns were in the same run; re-check that they agree before quoting.
- The "0" row is capped at 65,536 blocks (see 6b), so the best number comes from the capped launch.
- Variance was not measured across separate runs; only the 20-run mean is reported.
- The divergence explanation is from SASS (branch count), not from a profiler's warp-efficiency metric. Profiling would confirm it.

Reproduction: as in section 7, the sweep now covers three variants, and the correctness tests check all three.

## 6f. Kernel split and profiling attempt

Code: the register kernel is now two kernels, `pfacRegisterSwitchKernel<T, Shift>` and `pfacRegisterMaskedKernel<T, Shift>`, instead of one kernel with a `bool Masked` flag. The shared tail (string lookup, walk, accept, escape check) is the `__device__` helper `finishStart`, used by all three kernels. Correctness tests pass after the split.

Profiling: Nsight Compute 2025.2.1.0 is installed in `~/opt/nsight-compute/ncu` on the VM (from NVIDIA's redistributable, sha256-checked). Running it fails with `ERR_NVGPUCTRPERM`: GPU performance counters are restricted to administrators on this machine, and we don't have root. Nothing was profiled, so the warp-efficiency and stall numbers are still open.

Ways forward:
- Ask the admin (Calin or the chair) to allow counters for our user, by setting the driver option `NVreg_RestrictProfilingToAdminUsers=0` and reloading the driver, or by running `ncu` for us.
- Without counters: `nsys` (timeline and kernel times, no counters needed) is a partial substitute. It doesn't report warp efficiency or stall reasons.

Profiling command, ready to run once counters are available. The test `PfacGpu*ProfileOnce` runs each variant once at 8 blocks per SM:

```bash
cd ~/GPU_FSST-LIKE-Matching/build/test
~/opt/nsight-compute/ncu --set detailed -k regex:pfac -c 3 -f -o ~/prof/pfac_160 ./tester --gtest_filter="PfacGpu*ProfileOnce"
```

## 6g. Escape-check timing: on accept vs first

Two strategies for the 255-byte check (the byte before a start position):

- **On accept:** a thread reads the byte before its start only when its walk reaches an accept state.
- **First:** every thread that passes the S0 test reads the byte before its start first, and rejects early on 255.

Both give identical results. Correctness: the symbols-as-patterns and 500 fuzzed-pattern tests pass for all three kernel variants, under both strategies, against the sequential reference.

Implementation: `gpu::EscapeTiming` in `pfac.hpp`, a field of `LaunchConfig`. The three kernels take a `bool First` template flag. `First` adds an early check before the S0 test, and the on-accept check runs only when `First` is off.

Timing, same 109,395,456-byte column, pattern `the`, mean of 20 runs, kernel only (`TimeVariants` test):

| Blocks | Global, on accept | Global, first | Switch, on accept | Switch, first | Masked, on accept | Masked, first |
|---|---|---|---|---|---|---|
| 20 | 9.50 | 11.09 | 17.31 | 19.23 | 8.58 | 10.60 |
| 40 | 5.35 | 6.03 | 9.12 | 10.31 | 4.69 | 5.56 |
| 80 | 3.35 | 3.68 | 5.12 | 6.10 | 2.87 | 3.59 |
| 160 | 2.51 | 2.85 | 3.50 | 4.01 | 2.40 | 2.68 |
| 320 | 2.48 | 2.70 | 3.53 | 3.99 | 2.42 | 2.58 |
| 0 (capped) | 2.03 | 2.53 | 3.63 | 4.32 | 1.75 | 2.50 |

All times in ms.

Reading:
- On accept is faster for every kernel at every launch size.
- Best points: masked on accept 1.75 ms, masked first 2.50 ms (about 43% slower), global on accept 2.03 ms, global first 2.53 ms (about 25% slower).
- The cost of First is an extra read per surviving position. Most positions die at the S0 test, so the extra read happens for many positions that would otherwise have been cheap, and it's the difference we see.
- Masked on accept stays the fastest combination.

Caveat as elsewhere: one pattern, 20-run means, the capped 0-row, and the GTX 1080 only. The other two patterns and the RTX 5080 are still to run.
