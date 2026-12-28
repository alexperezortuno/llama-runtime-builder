# Usage Guide

## CLI Reference

### Version Selectors (exactly one required)

| Option | Description |
|--------|-------------|
| `--latest` | Build latest release (default provider: git tags) |
| `--release-provider <git\|github>` | Release provider for `--latest` (default: `git`) |
| `--nightly` | Build upstream default branch HEAD |
| `--ref <ref>` | Build specific tag, branch, or commit SHA |

### Backend Selection

| Option | Description |
|--------|-------------|
| `--backend auto` | Auto-detect based on platform (default) |
| `--backend metal` | Metal backend (macOS only) |
| `--backend cuda` | CUDA backend (Linux only) |
| `--backend cpu` | CPU-only build |

### Build Options

| Option | Default | Description |
|--------|---------|-------------|
| `--jobs <N>` | Auto-detected | Compilation parallelism |
| `--output <DIR>` | `$HOME/AI/runtime` | Runtime root directory |
| `--force` | - | Force rebuild even if verified exists |
| `--dry-run` | - | Show planned actions without executing |

### Information Options

| Option | Description |
|--------|-------------|
| `--help` | Show CLI help |
| `--info` | Platform and dependency info |
| `--check` | Validate dependencies only |

## Environment Variables

| Variable | Description |
|----------|-------------|
| `LLAMA_RUNTIME_HOME` | Override default runtime directory |
| `LLAMA_CUDA_ARCH` | Override detected CUDA architecture (e.g., 86) |
| `LLAMA_RELEASE_PROVIDER` | Release provider for `--latest`: `git` (default) or `github` |
| `GIT_TIMEOUT` | Maximum seconds for each Git network command; default `60`, range `1`–`3600` |
| `GIT_KILL_AFTER` | Seconds between SIGTERM and SIGKILL escalation; default `5`, range `1`–`60` |
| `GIT_RETRY` | Maximum attempts for classified transient network failures; default `3`, range `1`–`10` |
| `GIT_RETRY_DELAY` | Initial retry delay in seconds; doubles after each retry; default `1`, range `0`–`60` |

Git network commands require GNU `timeout` with `--kill-after` support. Linux uses `timeout`; macOS uses `gtimeout` from GNU Coreutils. The builder does not use a Bash watchdog fallback. Timeout supervision signals the command process group and verifies that group exits; it cannot detect descendants that deliberately leave that process group.

## Release Providers (`--latest` only)

`--latest` resolves a release through one of two providers. Provider selection does not affect `--nightly` or `--ref`.

| Provider | Default | Dependency | Semantics |
|----------|---------|------------|-----------|
| `git` | yes | `git` only | Highest numeric `bNNNN` tag advertised by the upstream Git remote. Read-only, bounded, mirror-compatible. No REST API, token, or `curl` required. |
| `github` | no | `curl` | GitHub REST API `releases/latest`. Validates HTTP and JSON, rejects draft/prerelease metadata, then resolves the tag to its commit through the same tag pipeline. |

Precedence:

1. `--release-provider <git|github>`
2. `LLAMA_RELEASE_PROVIDER=<git|github>`
3. Default: `git`

Git tags do not expose GitHub draft or prerelease metadata. The highest numeric Git tag is not guaranteed to be the latest official GitHub release. Select `--release-provider github` when official release semantics are required.

`curl` is optional for the builder. It becomes mandatory only for `--latest` with the `github` provider (whether selected by CLI or `LLAMA_RELEASE_PROVIDER`). If `curl` is missing in that configuration, the builder fails with a nonzero exit code and suggests `--release-provider git`; it never silently falls back. GitHub REST API access is opt-in.

An explicitly selected `github` provider never falls back silently to `git`. If it fails, the builder reports an actionable diagnostic that names `--release-provider git` and `LLAMA_RELEASE_PROVIDER=git`.

## Examples

```bash
# Build latest CPU-only on Linux
./llama-builder.sh --latest --backend cpu

# Build latest with auto backend
./llama-builder.sh --latest --backend auto

# Nightly build with CUDA (Linux)
./llama-builder.sh --nightly --backend cuda --jobs 8

# Build specific commit
./llama-builder.sh --ref 1a2b3c4d --backend cpu --output /custom/path

# Dry run for inspection
./llama-builder.sh --dry-run --latest --backend metal

# Force rebuild
./llama-builder.sh --latest --force

# Dependency check only
./llama-builder.sh --check
```

## Output Structure

```
$LLAMA_RUNTIME_HOME/
├── source/llama.cpp/        # Git repository
├── builds/                   # Build directories (by build ID)
│   └── d05926e6-linux-x86_64-cpu-*
├── releases/                 # Published releases
│   └── d05926e6-linux-x86_64-cpu-*/
│       ├── llama-server
│       └── metadata.json
├── logs/                     # Build logs
└── state/                    # Lock files
```
