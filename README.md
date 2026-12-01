# FSST LIKE Matching

This repository contains the implementation of **FSST-LIKE-Matching**, a high-performance string matching engine published at **DaMoN 2026**.
This work is built upon the FSST compression algorithm; the link to the official repository is [https://github.com/cwida/fsst](https://github.com/cwida/fsst).
## Overview

The algorithms in the repository provide efficient pattern matching (specifically `LIKE` patterns) over FSST-compressed data. By avoiding decompression, we achieve high throughput for analytical workloads.

## Repository Structure

The project is organized into several key directories:

*   `include/`: Header files defining the core automata, codegen interfaces, and string search utilities.
*   `src/`: Implementation of the pattern matching engine, including LLVM and C++ code generation.
*   `benchmark/`: Performance measurement suite for datasets including IMDB, StackOverflow, and TPC-H.
*   `test/`: Unit and integration tests for various matching scenarios (start, middle, end, and full pattern matching).
*   `fa-drawing/`: A visualization tool (web-based) to draw and inspect the finite automata used in the matching process.

## Key Features

*   **Automata-based Matching**: Uses specialized finite automata for `LIKE` pattern evaluation.
*   **Codegen Backend**: Supports both LLVM-based JIT compilation and C++ source generation for matching kernels.
*   **FSST Integration**: Direct matching on compressed data without full decompression.
*   **Multithreaded Benchmarking**: Tools to measure throughput across multiple CPU cores.

## Getting Started

### Prerequisites

*   CMake (3.5+)
*   LLVM 16 (for the LLVM codegen backend; required for all executables)
*   C++20 compatible compiler (clang recommended)
*   git (CMake fetches fmt, fsst, googletest and nlohmann/json at configure time)

> **Note:** This fork has Vectorscan / Hyperscan removed. The Vectorscan matcher, its decode tests and the `VectorScan` benchmark option are commented out, and CMake no longer looks for `libhs`. Tests and benchmarks are always built.

### Build Instructions

```bash
mkdir build && cd build
cmake .. -DLLVM_DIR=/path/to/llvm-16/lib/cmake/llvm
make -j$(nproc)
```

If LLVM 16 is installed at `/usr/lib/llvm-16` (Ubuntu's `llvm-16-dev`), `-DLLVM_DIR` can be omitted.

On macOS, use Homebrew's `llvm@16` (`-DLLVM_DIR=/opt/homebrew/opt/llvm@16/lib/cmake/llvm`) and build only `tester` and `server`. The benchmarks use `MAP_POPULATE` and only compile on Linux.

### Running Tests

The tests open their data with relative paths (`../../data/...`), so run them from `build/test`:

```bash
cd build/test
./tester
./tester --gtest_filter='DpacMiddle*'   # run a subset
```

### Building on a Server without sudo

Everything can be installed into the home directory. Example setup: no system cmake, make or git, and a GCC 15 libstdc++.

1. **Tools:** download the CMake and Ninja release binaries into `~/opt`. GNU make can be built from source with its `./build.sh` bootstrap script, then copy the `make` binary into `~/opt/bin`. Add both to `PATH` in `~/.profile`.
2. **LLVM 16:** build it from the `llvmorg-16.0.6` release tarball. Only the `llvm` subproject is needed. Use `NVPTX` as an additional target for GPU codegen:
   ```bash
   cmake -S llvm-project-16.0.6.src/llvm -B llvm-build -G Ninja \
     -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
     -DCMAKE_CXX_FLAGS="-include cstdint" \
     -DCMAKE_INSTALL_PREFIX=$HOME/opt/llvm-16 -DLLVM_TARGETS_TO_BUILD="X86;NVPTX" \
     -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
     -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_LIBXML2=OFF
   ninja -C llvm-build install
   ```
   `-include cstdint` is needed because LLVM 16's headers don't include `<cstdint>` themselves. Newer libstdc++ versions (GCC 13+) no longer include it implicitly.
3. **Dependencies without git:** copy the sources from an existing `build/_deps/*-src` and point CMake at them:
   ```bash
   cmake .. -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
     -DCMAKE_CXX_FLAGS="-include cstdint" \
     -DLLVM_DIR=$HOME/opt/llvm-16/lib/cmake/llvm \
     -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
     -DFETCHCONTENT_SOURCE_DIR_FMT=$HOME/deps/fmt-src \
     -DFETCHCONTENT_SOURCE_DIR_FSST_EXTERNAL=$HOME/deps/fsst_external-src \
     -DFETCHCONTENT_SOURCE_DIR_GOOGLETEST=$HOME/deps/googletest-src \
     -DFETCHCONTENT_SOURCE_DIR_JSON=$HOME/deps/json-src
   make -j$(nproc) server tester measure_singlethreaded measure_multithreaded measure_decoding
   ```

Building only these explicit targets skips `fsst12` from the fsst dependency. `fsst12` fails to compile with recent checkouts of the fsst `master` branch.

### Drawing Automata or Compressing Files

To use the browser client, run the following command:

```bash
cd fa-drawing
./run_server.sh
```

After starting the server, open up `index.html` in a browser. You must provide three values in order to generate the automaton correctly:

* **Pattern**: The `LIKE` pattern to generate the automaton for.
* **Symbol Table Path**: The path to the binary of the symbol tables relative to the main folder of the repository; example symbol tables are provided in `data/`.
* **Automaton Type**: One of four possible values:
    * **start**: For prefixes (the `%` wildcard is implicit at the end).
    * **middle**: For substrings (the `%` wildcard is implicit at both ends).
    * **end**: For suffixes (the `%` wildcard is implicit at the start).
    * **full**: May contain multiple `LIKE` subpatterns and multiple `%` wildcards.
* **Compress File Path**: If you want to generate a symbol table for a custom dataset, enter the path relative to the main folder of the repository. The format of the file is: one string entry per line.

### Running Benchmarks
Once the datasets have been installed, you can run the benchmark scripts with the following commands (Linux only):
```bash
cd benchmark
./run_benchmarks.sh
```

[//]: # (## Citation)

[//]: # ()
[//]: # (If you use this work in your research, please cite our DaMoN 2026 paper:)

[//]: # ()
[//]: # (```bibtex)

[//]: # (@inproceedings{fsst-like-damon2026,)

[//]: # (  title={FSST-LIKE-Matching: High-Performance String Matching over Compressed Data},)

[//]: # (  booktitle={Proceedings of the 22nd International Workshop on Data Management on New Hardware &#40;DaMoN '26&#41;},)

[//]: # (  year={2026},)

[//]: # (  url={https://doi.org/10.1145/3789237.3809128})

[//]: # (})

[//]: # (```)

[//]: # ()
[//]: # (---)
