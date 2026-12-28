# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased] - 2026-12-28

- Reconciled current documentation with R1.5.FIX.1 acceptance and pending R1.6 operator review.
- Documented GNU timeout supervision boundaries, lock recovery requirements, release-provider semantics, and exact reference verification.
- Reconciled defect identifiers and acceptance evidence without changing production or test files.

## [0.1.0-fix.5.B] - 2024-12-20

- Implement cryptographic binary integrity verification for release reuse (DEF-011). Builder now verifies `llama-server` SHA256 against stored metadata and re-validates via `--version`/`--help` before reuse.
- Fix race condition in source preparation (DEF-009) by acquiring global builder lock before any mutable repository operations (clone/fetch/checkout).
- Enhance publication safety with safe backups and atomic directory replacement (via `.backup-release-*` and `.tmp-release-*` staging).
- Support portable SHA256 calculation across Linux (`sha256sum`) and macOS (`shasum -a 256`).
- Add 32 focused regression tests covering concurrent locking, metadata schema versioning, SHA256 integrity variants, commit/fingerprint mismatch, validation status, and atomic publication.
- All 121 Bats tests pass; shellcheck, shfmt, bash -n validation pass.

## [0.1.0-fix.4] - 2026-12-18

- Fix backend-aware CMake toolchain verification (DEF-010) that caused post-CMake execution failure on Metal and CPU builds when CUDA compiler entries were absent from CMakeCache.txt.
- Implement shared CMake cache property extraction helper (`get_cmake_cache_property`) compatible with Bash 3.2+, supporting STRING/FILEPATH types, preserving spaces/equals in values, returning empty for optional properties.
- Update `toolchain_matches_cmake_cache()` and `verify_toolchain_match()` to only extract CUDA-specific compiler properties (`CMAKE_CUDA_COMPILER`, `CMAKE_CUDA_HOST_COMPILER`) for CUDA backend; Metal and CPU builds no longer require CUDA entries.
- Add actionable diagnostics identifying backend, cache property, expected value, and actual/missing status for missing required properties and compiler mismatches.
- Add 19 Bats regression tests covering Metal/CPU without CUDA properties, CUDA with full toolchain, missing required properties, mismatches, STRING/FILEPATH types, values with spaces/equals, both verification functions consistency, mocked Metal/CPU builds reaching compilation, failed verification preventing publication, and lock cleanup on verification failure.
- All 89 Bats tests pass; shellcheck, shfmt, bash -n validation pass.

## [0.1.0-fix.3] - 2026-12-18

- Fix cross-platform regression (LRB-001.FIX.3) that caused unbound variable `cuda_version` error on macOS ARM64 and other non-CUDA platforms.
- Ensure all optional toolchain variables (`cuda_version`, `EFFECTIVE_CUDACXX_*`, `EFFECTIVE_CUDAHOSTCXX_*`) are initialized empty/absent when CUDA is unavailable.
- Prevent inclusion of irrelevant CUDA compiler arguments (`CMAKE_CUDA_COMPILER`, `CMAKE_CUDA_HOST_COMPILER`, `CMAKE_CUDA_ARCHITECTURES`) in Metal and CPU build configurations.
- Verify that missing optional `ccache` remains non-blocking for toolchain detection and build execution.
- Add comprehensive Bats regression tests covering macOS ARM64 Metal, Linux CPU, and explicit CUDA toolchain overrides.

## [0.1.0-fix.2] - 2026-12-18

- Effective toolchain detection supporting standard CMake environment variables (`CC`, `CXX`, `CUDAHOSTCXX`, `CUDACXX`) (LRB-001.FIX.2).
- Strict validation and version detection for explicit compiler executables.
- Build fingerprint correctness including effective C, C++, CUDA, and CUDA host compilers.
- CMake configuration verification to ensure configured toolchain matches intended overrides before building.
- Metadata schema expansion to record effective compiler paths and versions.
- Targeted Bats regression tests covering toolchain overrides, error conditions, and build identity determinism.

## [0.1.0-fix.1] - 2026-12-17

- Send diagnostic logging to stderr while preserving log file append behavior (LRB-001.FIX.1).
- Reserve stdout for machine-readable function return values.
- Validate detected CUDA architecture as a two-digit compute capability identifier.
- Prevent unresolved dry-run placeholders from appearing as verified commit SHAs or build fingerprints.
- Add Bats regression tests for command substitution output contamination, CMake argument integrity, version resolution output, and GitHub API HTTP 403 dry-run reporting.

## [0.1.0] - 2026-12-17

- Initial implementation of `llama-builder.sh` (LRB-001).
- Cross-platform support for macOS ARM64 (Metal) and Linux x86_64 (CUDA/CPU).
- Version selection (`--latest`, `--nightly`, `--ref`).
- Build verification and atomic release staging.
- Metadata generation and binary smoke testing.
