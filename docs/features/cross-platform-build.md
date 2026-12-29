# Cross-platform Build Feature

## Purpose and Scope

Implements a lightweight, cross-platform Bash utility for building and storing versioned `llama.cpp` binaries on macOS and Linux, independent of LARM.

## Execution Flow

1. **Platform Detection**: OS, architecture, CPU count, compiler, GPU backend, CUDA availability
2. **Dependency Validation**: Mandatory tools, backend-specific deps, optional accelerators
3. **Version Resolution**: Provider-selected release tag, nightly HEAD, or explicit ref → exact commit SHA
4. **Source Management**: Clone/fetch/checkout detached HEAD in managed directory
5. **Build Configuration**: CMake with Ninja, Release build, backend-specific options
6. **Build Execution**: Compile with configurable jobs, verify binary produced
7. **Validation**: Binary smoke tests (`--version`, `--help`), SHA256
8. **Publication**: Atomic staging + move, metadata generation
9. **Cleanup**: Lock release, temp dir removal

## Verified Release Integrity and Concurrency Locking (LRB-001.FIX.5.B)

- **Lock ordering (DEF-009)**: For non-dry-run builds, the runtime lock is acquired before version resolution and any mutable source operation. Concurrent invocations targeting the same runtime serialize safely.
- **Release reuse verification (DEF-011)**: `verify_existing_release` and `verify_existing_build` validate metadata JSON, schema version `1`, `BUILD_VERIFIED` status, resolved commit, build fingerprint, stored binary SHA256 format, independently calculated binary SHA256, and binary `--version`/`--help` smoke tests before reuse. Any mismatch triggers rebuild or failure.
- **Portable SHA256**: `sha256_file` uses `sha256sum` when available and falls back to `shasum -a 256` on macOS.
- **Publication safety**: `stage_release` validates into a temporary directory, preserves an existing release as a backup for `--force`, and restores the backup if replacement publication fails.
- **Lock safety**: Lock directories are never auto-removed solely by age or dead PID. Ownership token checks prevent non-owners from releasing a lock.

## CLI Contract

```bash
llama-builder.sh [OPTIONS]

Version selectors (one required):
  --latest          Resolve release; default Git provider selects highest numeric bNNNN tag
  --nightly         Upstream default branch HEAD
  --ref <ref>       Tag, branch, or commit SHA

Backend:
  --backend <auto|metal|cuda|cpu>

Build options:
  --jobs <N>        Parallel jobs (default: CPU cores)
  --output <DIR>    Runtime root (default: $HOME/AI/runtime)
  --force           Rebuild even if verified exists
  --dry-run         Show planned actions only

Information:
  --help            This help
  --info            Platform info
  --check           Dependency validation only

Environment:
LLAMA_RUNTIME_HOME   Override runtime root
LLAMA_CUDA_ARCH      Override CUDA architecture (e.g., 86)
LLAMA_RELEASE_PROVIDER  git (default) or github; applies to --latest
GIT_TIMEOUT            Git network attempt deadline, default 60 seconds
GIT_RETRY              Maximum classified transient attempts, default 3
GIT_RETRY_DELAY        Fixed retry delay, default 1 second
CC                   C compiler executable override
  CXX                  C++ compiler executable override
  CUDAHOSTCXX          CUDA host compiler executable override
  CUDACXX              CUDA compiler executable override
```

## Environment Variables

| Variable | Default | Purpose |
|----------|---------|---------|
| `LLAMA_RUNTIME_HOME` | `$HOME/AI/runtime` | Runtime root directory |
| `LLAMA_CUDA_ARCH` | Auto-detected | CUDA architecture override (two-digit compute capability, e.g. `86`) |
| `CC` | `gcc` (Linux) / `clang` (macOS) | C compiler executable override |
| `CXX` | `g++` (Linux) / `clang++` (macOS) | C++ compiler executable override |
| `CUDAHOSTCXX` | `g++` (Linux) | CUDA host compiler executable override (CUDA backend only) |
| `CUDACXX` | `nvcc` (Linux) | CUDA compiler executable override (CUDA backend only) |

### Effective Toolchain Detection

The builder resolves each compiler from the standard CMake environment variable when set, otherwise from the platform default executable on `PATH`.

- Explicitly selected compiler executables are validated. A missing or non-executable path fails before any build starts. There is no silent fallback.
- Compiler paths and actual versions are detected from the selected executables.
- CUDA compiler overrides (`CUDAHOSTCXX`, `CUDACXX`) only affect CUDA backend identity. CPU and Metal build identities are independent of these variables.
- Optional CUDA values (version, compiler paths, host compiler paths) are initialized empty when CUDA is unavailable, including macOS ARM64. No synthetic CUDA version or path is invented.
- `ccache` is optional. When absent, CMake compiler launcher arguments are omitted and the build continues.
- Metal and CPU build configurations omit CUDA compiler arguments (`CMAKE_CUDA_COMPILER`, `CMAKE_CUDA_HOST_COMPILER`, `CMAKE_CUDA_ARCHITECTURES`). CPU configuration explicitly disables CUDA via `-DGGML_CUDA=OFF`.
- Dry-run reports **intended** compiler paths and versions. Full builds verify the **actual** compiler selection from `CMakeCache.txt` after CMake configuration and fail before compilation on mismatch.

### CMake Toolchain Verification (Backend-Aware)

The builder verifies that the compilers recorded in `CMakeCache.txt` and CMake-generated compiler identity files match the intended effective toolchain after CMake configuration:

- **Shared cache extraction helper** (`get_cmake_cache_property`): Extracts properties from `CMakeCache.txt` using `awk` (Bash 3.2+ compatible). Supports `STRING`, `FILEPATH`, and other cache types. Preserves values with spaces and embedded `=` signs. Returns empty for absent optional properties without failing.
- **All backends**: Effective C compiler (`CMAKE_C_COMPILER`) and C++ compiler (`CMAKE_CXX_COMPILER`) are always validated. Missing required properties or mismatches cause verification failure.
- **CUDA active compiler identity**: Real CMake caches do not persist `CMAKE_CUDA_COMPILER_VERSION`. For CUDA builds, the builder resolves the active CMake version and reads `${build_dir}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake` using `get_effective_cmake_version()`, `read_cmake_cuda_compiler_identity()`, and `load_cmake_cuda_compiler_identity()`. It validates compiler path, host compiler path, compiler ID (`NVIDIA`), compiler version, toolkit root, and optional toolkit version. Generated identity assignments are parsed as literal data; malformed, empty, unresolved, executable, duplicate-conflicting, stale, symlinked, missing, or ambiguous identity data fails closed.
- **CUDA cache cross-check**: `verify_cuda_cmake_identity()` validates CUDA compiler and host compiler cache properties when requested, checks the optional cache compiler version when present, and rejects any conflict between present cache values and generated identity. Cache `CMAKE_CUDA_COMPILER_VERSION` is optional, but generated compiler version is required.
- **Metal and CPU**: Do not require CUDA compiler properties or generated CUDA identity files. Absence of CUDA entries in `CMakeCache.txt` is expected and non-fatal.
- **Two verification paths with the same CUDA identity rules**:
  - `toolchain_matches_cmake_cache()`: Predicate used by existing-build reuse checks (`verify_existing_build`). Returns success/failure without diagnostics.
  - `verify_toolchain_match()`: Strict verification used after CMake configuration (`execute_build`). Emits explicit diagnostics identifying backend, cache or generated identity property, expected value, and actual/missing status. Fail-closed; never silently terminates.
- **Root cause fixed (DEF-010)**: Previously, unconditional extraction of CUDA compiler entries caused `grep` exit 1 + `pipefail` to terminate Metal and CPU builds before compilation. Backend gating now avoids CUDA property access for non-CUDA backends.
- **CUDA compiler identity correction (FIX.5.D.1.B.FIX.2)**: Verification no longer requires `CMAKE_CUDA_COMPILER_VERSION` in `CMakeCache.txt`. Both verification paths share the generated active CMake compiler identity check and therefore agree on the same configuration.

### Build Fingerprint

The build fingerprint includes the effective toolchain:

- C compiler executable path and detected version (`CC`)
- C++ compiler executable path and detected version (`CXX`)
- CUDA compiler executable path and version when backend is `cuda` (`CUDACXX`)
- CUDA host compiler executable path and version when backend is `cuda` (`CUDAHOSTCXX`)
- Resolved commit, platform/arch, backend, CMake arguments, and CMake version

Identical effective toolchains produce deterministic fingerprints. Different effective toolchains produce different fingerprints and build IDs.

## Relevant Functions

| Function | Purpose |
|----------|---------|
| `detect_platform` | Detect OS, arch, CPU, GPU, compiler |
| `resolve_effective_compiler` | Resolve and version-check a compiler override or default |
| `validate_dependencies` | Check mandatory/optional tools |
| `resolve_version` | Resolve version selector to commit |
| `manage_source` | Clone/fetch/checkout source |
| `configure_build` | Build CMake args with revision-aware options and explicit compilers |
| `compute_build_fingerprint` | Generate build identity including effective toolchain |
| `get_cmake_cache_property` | Extract a single property from CMakeCache.txt (Bash 3.2+ awk) |
| `get_effective_cmake_version` | Resolve active CMake version; reject missing or ambiguous output |
| `read_cmake_cuda_compiler_identity` | Safely parse literal CMake CUDA compiler identity assignments |
| `load_cmake_cuda_compiler_identity` | Load active `${build_dir}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake` |
| `verify_cuda_cmake_identity` | Shared CUDA identity verifier for cache and generated identity |
| `toolchain_matches_cmake_cache` | Predicate: CMake cache matches intended toolchain |
| `verify_toolchain_match` | Strict verification with diagnostics after CMake config |
| `execute_build` | Run CMake configure and build |
| `validate_existing_artifact` | Validate metadata, SHA256, and binary smoke tests before reuse |
| `validate_build` | Binary smoke tests + SHA256 |
| `stage_release` | Atomic publish with metadata, backup, and rollback |
| `sha256_file` | Portable SHA256 calculation (`sha256sum` / `shasum`) |
| `acquire_lock` | Portable concurrent build lock |
| `release_lock` | Release lock only when owned by this invocation |

## Platform-specific Build Configuration

### macOS (Metal)

```bash
-G "Ninja" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
-DLLAMA_BUILD_TOOLS=ON -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_COMMON=ON \
-DGGML_NATIVE=ON -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON
```

### Linux (CUDA)

```bash
-G "Ninja" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
-DLLAMA_BUILD_TOOLS=ON -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_COMMON=ON \
-DGGML_NATIVE=ON -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=86
```

### Linux (CPU)

```bash
-G "Ninja" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
-DLLAMA_BUILD_TOOLS=ON -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_COMMON=ON \
-DGGML_NATIVE=ON -DGGML_CUDA=OFF -DGGML_METAL=OFF
```

## Error Handling

- `set -euo pipefail` ensures fail-fast
- Trap cleanup on EXIT/INT/TERM/HUP
- Nonzero exit on all failures
- No silent fallbacks for invalid version selectors
- CUDA missing produces actionable error, not silent CPU fallback

## Artifact Structure

```
$LLAMA_RUNTIME_HOME/
├── source/llama.cpp/           # Git repo
├── builds/
│   └── <build_id>/            # Build artifacts
├── releases/
│   └── <build_id>/
│       ├── llama-server       # Executable
│       └── metadata.json      # Build metadata
├── logs/
└── state/locks/               # Portable lock dirs
```

## Metadata Schema (metadata.json)

```json
{
  "schema_version": 1,
  "requested_reference": "latest",
  "resolved_commit_sha": "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c",
  "upstream_release_tag": "v1.2.0",
  "operating_system": "linux",
  "architecture": "x86_64",
  "backend": "cuda",
  "compiler_version": "GCC 13.3.0",
  "cmake_version": "3.28.3",
  "build_arguments": ["-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release", ...],
  "build_configuration_fingerprint": "b1aefd9cb91dd76f",
  "binary_sha256": "sha256...",
  "binary_version_output": "llama-server v1.2.0...",
  "build_timestamp": "2026-12-17T23:33:12Z",
  "validation_status": "BUILD_VERIFIED"
}
```

## Known Limitations

- GNU timeout does not guarantee termination of descendants after its direct command exits early; the builder detects a surviving recorded process group, fails closed, and preserves the owned lock without terminating those descendants.
- Descendants that leave the supervised process group are outside the containment guarantee. Manual recovery requires verifying no process can mutate the protected runtime.
- No automatic production promotion
- No inference testing or benchmarks
- No cross-compilation
- No scheduled update checks
- No remote compilation
- CUDA architecture detection limited to known GPUs (RTX 30/40, A100, H100)

## Testing

```bash
# Syntax check
bash -n llama-builder.sh

# ShellCheck
shellcheck -S warning llama-builder.sh

# shfmt
shfmt -d llama-builder.sh

# Bats tests
bats tests/lrb.bats

# MkDocs
mkdocs build --strict
```

## Physical Validation Evidence

Historical operator-provided physical builds exist for Linux CUDA and macOS ARM64 Metal on upstream commit `3ea58b123c87a5a9f414fd9cd7476092655e6b8f`. Those builds predate the current corrected builder. Physical validation of the current builder remains `HUMAN_VALIDATION_PENDING`; FIX.5.V tracks Linux CUDA and macOS ARM64 Metal validation, artifact integrity, independent inference/SSE checks, reuse, corruption recovery, and platform-specific supervision.
