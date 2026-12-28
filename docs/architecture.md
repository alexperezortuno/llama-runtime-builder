# Architecture

## Overview

`llama-builder.sh` is a single-executable Bash utility designed with a linear execution flow: platform detection, dependency validation, version resolution, source management, CMake build, validation, staging, and atomic publication.

## Execution Flow

1. Parse CLI arguments and environment variables
2. Detect platform (OS, architecture, CPU count, compiler, GPU)
3. Resolve backend selection (auto/explicit)
4. Validate dependencies (mandatory vs optional)
5. Resolve version to exact Git commit SHA
6. Acquire global build lock
7. Manage source repository (clone/fetch/checkout detached HEAD)
8. Configure CMake with backend-specific options verified against upstream revision
9. Compute build identity fingerprint
10. Execute build with Ninja
11. Validate binary via `--version` and `--help` smoke tests
12. Stage artifacts in temporary directory on destination filesystem
13. Publish release atomically via `mv`
14. Generate `metadata.json`

## Build Identity

Build ID format: `<commit_first_8>-<os>-<arch>-<backend>-<fingerprint>`

Fingerprint includes:
- Resolved commit SHA
- Operating system
- Architecture
- Backend
- CMake arguments
- Compiler version
- CMake version

## Key Functions and Locations

| Function | Line | Description |
|----------|------|-------------|
| `detect_platform` | ~87 | Detect OS, architecture, CPU, GPU, compiler |
| `validate_dependencies` | ~165 | Check mandatory and optional tools |
| `resolve_version` | ~271 | Dispatch to version selectors |
| `manage_source` | ~405 | Clone/fetch/checkout source repo |
| `configure_build` | ~462 | Build CMake arguments |
| `compute_build_fingerprint` | ~575 | Generate build identity |
| `execute_build` | ~600 | Run CMake configure and build |
| `validate_build` | ~685 | Binary smoke tests and SHA256 |
| `stage_release` | ~720 | Stage and publish release atomically |
| `generate_metadata` | ~765 | Write metadata.json |
| `acquire_lock` | ~790 | Portable lock with stale detection |

## Security Considerations

- Git network commands use GNU timeout process-group supervision with SIGTERM/SIGKILL escalation and fail closed without compatible timeout support
- An unconfirmed process-group termination preserves the runtime lock
- Never installs dependencies automatically
- Never uses sudo
- Validates source repository ownership before operations
- Preserves user modifications via git stash
- Prevents concurrent builds via lock directory
- Uses temporary staging + atomic `mv` for releases
- Never touches `$HOME/AI/runtime/bin/llama-server` or production LARM files

## Error Handling Strategy

- `set -euo pipefail` for fail-fast behavior
- Trap cleanup on EXIT/INT/TERM/HUP
- Nonzero exit codes for all failures
- Descriptive error messages with platform-specific hints
- No silent version fallbacks - invalid refs fail clearly
- Dry-run tolerates network failures with placeholder info

## Dependencies

Mandatory: `git`, `cmake`, `ninja`, `jq`, `sha256sum` (or `shasum`), platform compiler (`clang` or `gcc`/`g++`).

Optional: `ccache`, `nvidia-smi`/`nvcc` (for CUDA detection), `curl` (required only for `--latest` with `--release-provider github`; default provider is `git`).

Git network operations require GNU Coreutils `timeout` (`gtimeout` on macOS) with `--kill-after` support.
