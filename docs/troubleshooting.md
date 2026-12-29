# Troubleshooting

## Common Issues

### CUDA Toolkit not found

**Error**: `CUDA Toolkit not available. Install CUDA Toolkit or use --backend cpu`

**Solution**: Install CUDA Toolkit from NVIDIA or use CPU backend:
```bash
./llama-builder.sh --latest --backend cpu
```

### Post-CMake execution failure on Metal/CPU builds (`grep` exit 1 / `pipefail`)

**Error**: `+ grep '^CMAKE_CUDA_COMPILER:' CMakeCache.txt ... + exit 1`

**Cause**: (DEF-010 / LRB-001.FIX.4) Toolchain verification unconditionally extracted CUDA compiler entries from `CMakeCache.txt`. Metal and CPU CMake configurations do not contain these entries, causing `grep` to exit 1 and `pipefail` under `set -eo pipefail` to terminate the builder before compilation begins.

**Solution**: Update to 0.1.0-fix.4 or later. Toolchain verification is now backend-aware and only extracts CUDA compiler properties for CUDA builds. Metal and CPU verifications succeed without CUDA entries in `CMakeCache.txt`.

### macOS Metal dry-run fails with `cuda_version: unbound variable`

**Error**: `./llama-builder.sh: line 259: cuda_version: unbound variable`

**Cause**: LRB-001.FIX.2 regression in `detect_platform()`: the Darwin branch did not initialize the local `cuda_version` variable before it was used by `PLATFORM_CUDA_VERSION="${cuda_version}"` under `set -u`. Fixed in LRB-001.FIX.3 by initializing `cuda_version=""` on the macOS branch.

**Solution**: Update to 0.1.0-fix.3 or later. CUDA-specific values remain empty on Metal/CPU paths. Validate syntax with `bash -n llama-builder.sh`.

### Missing dependencies

**Error**: Lists missing `git`, `cmake`, `ninja`, `jq`, compiler, or Linux GNU Binutils `readelf`. `curl` is listed only when effective selector is `--latest` and effective provider is `github`.

**Solution**: Install missing packages:
```bash
# Linux
sudo apt install git cmake ninja-build jq gcc g++
sudo apt install binutils  # Linux ELF inspection

# macOS
xcode-select --install
brew install cmake ninja jq
```
`curl` is optional; install it only when `--latest` uses the GitHub provider, selected by CLI or `LLAMA_RELEASE_PROVIDER`. Missing `curl` fails without silent provider fallback; use `--release-provider git` to stay on the Git provider.

### jq missing for version resolution

**Error**: `jq is required for resolving latest release via GitHub API`

**Solution**: Install jq:
```bash
sudo apt install jq  # or brew install jq
```

### Build verification failed

**Error**: `Build failed: llama-server not found or not executable`

**Causes**:
- CMake configuration failed
- Missing backend dependencies
- Out of disk space

**Solution**: Check log file in `$LLAMA_RUNTIME_HOME/logs/llama-builder-*.log`

### Existing build reused unexpectedly

**Behavior**: Build skipped with "Existing verified build found"

**Solution**: Use `--force` to rebuild:
```bash
./llama-builder.sh --latest --force
```

### Lock timeout

**Error**: `Could not acquire lock after 300s`

**Cause**: Another invocation holds the lock, or a previous operation left recovery markers.

**Solution**: Inspect the exact lock's `owner` metadata, active-operation marker, uncertainty marker, and remaining processes. The metadata records PID, host, token, and acquisition time; only the token establishes ownership for release. PID and host do not prove recovery is safe. Remove a lock only after verifying that no process can mutate the protected runtime. Never delete a lock unconditionally.

### Release reuse rejected due to integrity verification

**Error**: `Binary SHA256 mismatch ...` or `Invalid JSON metadata ...` or `Unsupported metadata schema_version ...`

**Cause**: LRB-001.FIX.5.B verifies existing releases before reuse. A modified, truncated, or mismatched binary, malformed metadata, unsupported schema version, commit/fingerprint mismatch, or non-`BUILD_VERIFIED` validation status is rejected.

**Solution**: Rebuild with `--force` if the existing release should be replaced:
```bash
./llama-builder.sh --latest --force
```
Corrupted executables are never executed during verification.

### GNU Binutils readelf missing or unsupported

**Error**: `GNU Binutils readelf is required for Linux ELF validation.` or `Missing mandatory dependencies` lists `GNU Binutils readelf`.

**Solution**: Install GNU Binutils on Debian, Ubuntu, or Pop!_OS:
```bash
sudo apt install binutils
```

The builder runs `LC_ALL=C readelf --wide --dynamic` before executing or publishing Linux artifacts. This inspection is static; it does not execute the inspected binary. It rejects empty, relative, build, temporary, stub, ambiguous, or unverified CUDA path entries. macOS does not require `readelf`.

SHA256 proves a file matches recorded bytes. It does not prove its dynamic loader search path is safe. Inspect ELF paths before `--version` or `--help` smoke tests, because those tests execute the binary. Apply the same inspection before reusing a release, because a hash-matching old artifact can still contain an unsafe search path.

Do not use `ldd` as a substitute. The gate must inspect stored ELF path tags without asking the dynamic loader to resolve or execute the target.

DEF-003 remains pending physical CUDA validation. Do not treat synthetic fixtures as proof of physical CUDA compatibility.

### CUDA toolkit discovery or identity mismatch

**Cause**: The effective `CUDACXX`, CUDA headers, CMake toolkit discovery, imported runtime libraries, or final CMake cache identify different toolkits.

**Solution**: Select `CUDACXX` from the intended toolkit's `bin` directory. Ensure matching toolkit headers and shared runtime libraries are installed. The builder fails closed on identity mismatches and driver-stub libraries.

Discovery uses a temporary minimal CMake project. It does not configure or download the upstream source. Dry-run skips discovery and reports CUDA paths as unresolved.

### CUDA compiler identity file missing or inconsistent

**Errors**:
- `Missing required CMake CUDA compiler identity value: CMAKE_CUDA_COMPILER_VERSION`
- `CMake CUDA compiler identity file not found at ...`
- `Active CMake CUDA compiler identity file not found at ...; stale compiler identity files are not selected.`
- `CMake generated CUDA compiler mismatch: expected ..., got ...`
- `CMake CUDA compiler version cache contradicts generated identity: cache=..., generated=...`

**Cause**: LRB-001.FIX.5.D.1.B.FIX.2 verifies the active CUDA compiler identity from `${build_dir}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake`. Real CMake caches do not persist `CMAKE_CUDA_COMPILER_VERSION`. A missing, stale, malformed, ambiguous, or contradictory generated identity file means the configured build does not match the selected CUDA compiler, host compiler, compiler version, or toolkit root.

**Solution**: Use a matching CMake and CUDA compiler toolchain, remove stale build directories if the CMake version changed, and rebuild with `--force` when the existing build directory has inconsistent compiler identity. Do not create or edit `CMakeCUDACompiler.cmake` manually. Verify with:
```bash
cmake --version
nvcc --version
```

The builder never selects an identity file by recursive first match. It requires the exact active path for the effective CMake version and rejects conflicting cache or generated values. CPU and Metal builds do not require CUDA identity files. Physical llama.cpp CUDA compatibility remains `HUMAN_VALIDATION_PENDING`; do not treat synthetic fixtures as proof.

### Invalid or missing compiler override

**Error**: `Explicitly selected CC='/usr/bin/nonexistent' is not an executable file.`

**Cause**: The compiler path supplied via `CC`, `CXX`, `CUDAHOSTCXX`, or `CUDACXX` does not exist or is not executable.

**Solution**: Provide a valid path to an installed compiler executable:
```bash
CC=/usr/bin/gcc-12 ./llama-builder.sh --latest --backend cuda
```

### CMake compiler mismatch

**Error**: `CMake C compiler mismatch: expected ..., got ...` or `CMake configured with different toolchain than requested. Aborting build.`

**Cause**: The compiled CMake cache configured with a different compiler than the effective toolchain detected by the builder.

**Solution**: Ensure environment variables match across invocations or run with `--force` to regenerate the build directory with the correct toolchain.

**Error**: `NVIDIA GPU detected but CUDA Toolkit (nvcc) is missing`

**Solution**: Install CUDA Toolkit from https://developer.nvidia.com/cuda-downloads or specify CPU backend.

### GitHub API rate limit or transport failure

**Error**: `GitHub API rate limit or access restriction (HTTP 403)` or `Failed to fetch latest release from GitHub API (transport error, ...)`

**Cause**: The optional `github` release provider uses the GitHub REST API and is subject to rate limits and network failures. An explicitly selected provider never falls back silently to `git`.

**Solution**: Wait and retry, or use the default Git provider:
```bash
./llama-builder.sh --latest --release-provider git
# or
LLAMA_RELEASE_PROVIDER=git ./llama-builder.sh --latest
```
A GitHub token is not required. If `GITHUB_TOKEN` is set, it is sent only to the GitHub API and is never logged.

### Git tag resolution failure

**Error**: `Failed to list upstream tags: ...` or `No b-prefixed release tags found in upstream repository.`

**Cause**: The default `git` provider could not inspect remote tags, or no valid `bNNNN` tag exists.

**Solution**: Verify network access to the upstream repository or use a compatible Git mirror. Bounded timeouts and retries apply (`GIT_TIMEOUT`, `GIT_RETRY`). The `git` provider does not require `curl` or authentication for public repositories.

### GNU timeout unavailable or process termination uncertain

**Error**: `Safe Git network execution requires GNU timeout with --kill-after support (timeout or gtimeout).`

**Cause**: Git network operations require GNU Coreutils `timeout` or `gtimeout`, GNU behavior, and `--kill-after` support. The builder fails closed when this supervisor is unavailable.

**Solution**: On Linux, verify GNU `timeout` is on `PATH`. On macOS, install GNU Coreutils and verify `gtimeout` is on `PATH`. Set `GIT_TIMEOUT` to tune each direct Git attempt. GNU timeout owns SIGTERM and fixed five-second SIGKILL escalation. No public `GIT_KILL_AFTER` setting exists.

If the builder reports interruption or uncertain process-group termination, it preserves the runtime lock and stops retries. `.network-operation-active` marks a mutable operation; `.network-termination-unconfirmed` records uncertain termination. Inspect `ps -axo pid,ppid,pgid,stat,command` and verify no remaining process can mutate the protected runtime before removing the exact lock manually. A dead owner PID alone is insufficient. Never remove a lock unconditionally.

GNU timeout may return after its direct command exits while a same-group descendant remains. The builder detects a recorded process group that remains, reports status 125, blocks retries, and preserves the owned lock. It does not automatically terminate that descendant. Descendants that leave the supervised process group, including with `setsid`, are outside the containment guarantee. Process-group checks are not universal process-tree containment.

An owned lock is retained while either recovery marker exists. Confirm no process can mutate the protected runtime before manual recovery. Do not remove the lock based only on owner PID state.

### Source directory not official repository

**Error**: `Source directory ... is not the official llama.cpp repository`

**Cause**: Existing directory from another source

**Solution**: Remove or rename the existing directory and re-run.

## Debugging

### Enable verbose CMake output

```bash
CMAKE_VERBOSE=1 ./llama-builder.sh --latest
```

### Inspect build log

```bash
tail -f $HOME/AI/runtime/logs/llama-builder-*.log
```

### Check metadata

```bash
cat $HOME/AI/runtime/releases/*/metadata.json | jq .
```

### Dry-run for inspection

```bash
./llama-builder.sh --dry-run --latest --backend cuda
```
