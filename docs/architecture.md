# Architecture

## Overview

`llama-builder.sh` is a single-executable Bash utility designed with a linear execution flow: platform detection, dependency validation, version resolution, source management, CMake build, validation, staging, and atomic publication.

## Execution Flow

1. Parse CLI arguments and environment variables
2. Detect platform (OS, architecture, CPU count, compiler, GPU)
3. Resolve backend selection (auto/explicit)
4. Validate dependencies (mandatory vs optional)
5. Acquire global build lock for non-dry-run execution
6. Resolve version to exact Git commit SHA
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

- Git network commands require GNU Coreutils `timeout` or `gtimeout` with GNU behavior and `--kill-after` support; otherwise they fail closed
- GNU `timeout` owns SIGTERM and fixed five-second SIGKILL escalation; no public `GIT_KILL_AFTER` setting exists
- The builder records the command process group before execution and queries it after the wrapper exits; it never signals that group afterward
- Missing group identity or a still-recorded group stops retries and preserves the owned runtime lock; early direct-command exit can leave descendants active
- Descendants that leave the supervised process group are outside the containment guarantee; process-group checks are not universal process-tree containment
- `.network-operation-active` marks an active mutable Git operation; `.network-termination-unconfirmed` records uncertain termination
- Runtime lock `owner` metadata records PID, host, ownership token, and acquisition time; the token protects release ownership, while PID/host values do not prove that recovery is safe
- Manual lock recovery requires operator verification that no remaining process can mutate the protected runtime; a dead owner PID alone is insufficient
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
- Dry-run may display unresolved placeholders when reference resolution fails; placeholders are not verified commit identities

## Dependencies

Mandatory: `git`, GNU Coreutils `timeout`/`gtimeout` for network operations, `cmake`, `ninja`, `jq`, `sha256sum` (or `shasum`), platform compiler (`clang` or `gcc`/`g++`).

Optional: `ccache`, `nvidia-smi`/`nvcc` (for CUDA detection), `curl` (required only for the effective GitHub `--latest` selector; default provider is `git`).

Each Git network attempt has a configured deadline, but that deadline does not guarantee termination of every descendant or bound the entire build. See [Usage](usage.md#environment-variables) and [Troubleshooting](troubleshooting.md#gnu-timeout-unavailable-or-process-termination-uncertain) for the supervision and recovery contract.
