# Usage Guide

## CLI Reference

### Version Selectors (exactly one required)

| Option | Description |
|--------|-------------|
| `--latest` | Resolve release using selected provider; default Git provider chooses highest numeric `bNNNN` tag |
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
| `GIT_RETRY` | Maximum attempts for classified transient network failures; default `3`, range `1`–`10` |
| `GIT_RETRY_DELAY` | Fixed delay between retries; default `1`, range `0`–`60` |
| `HTTP_CONNECT_TIMEOUT` | GitHub API connection timeout; default `10`, range `1`–`300` |
| `HTTP_MAX_TIME` | GitHub API request timeout; default `30`, range `1`–`3600` |

Network numeric settings are validated as decimal integers and normalized before arithmetic. Git operations require GNU Coreutils `timeout` or `gtimeout` with GNU behavior and `--kill-after` support. Missing compatible supervision causes Git network operations to fail closed. GNU `timeout` owns SIGTERM and fixed five-second SIGKILL escalation. No public `GIT_KILL_AFTER` setting exists.

`GIT_TIMEOUT` bounds each supervised direct Git command attempt, not every descendant or the whole build. GNU `timeout` may return after its direct command exits while a same-group descendant remains. The builder detects a recorded group that remains, returns status 125, blocks retries, and preserves an owned lock; it does not terminate those remaining descendants. Descendants that leave the process group are outside the containment guarantee. Process-group checks are not universal process-tree containment.

Retry decisions distinguish confirmed timeout, transient Git failure, permanent Git failure, supervisor failure, and ambiguous termination. Only confirmed timeout and recognized transient Git failures can retry, after cleanup is confirmed. `GIT_RETRY_DELAY` stays fixed.

An owned lock remains while `.network-operation-active` or `.network-termination-unconfirmed` exists. Manual recovery requires checking remaining Git and descendant processes and verifying that none can mutate the protected runtime. A dead owner PID alone does not make lock removal safe. Never delete a lock unconditionally.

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

The selected release tag identifies an upstream reference only. It does not establish that a local runtime was built, validated, stable, or physically tested.

## Reference Resolution

- `--ref refs/tags/<name>` and `--ref refs/heads/<name>` query only the named namespace.
- An unqualified name queries both tag and branch namespaces. If both exist, resolution fails as ambiguous. A transport or malformed-response failure in either query fails resolution, even if the other namespace returns a match.
- Annotated tags resolve to the peeled commit. Lightweight tags resolve to their base SHA. A peeled result without its base reference is rejected.
- A full 40-character SHA must be verified locally as that exact commit. A real build may attempt a bounded exact-SHA fetch even when no remote ref advertises it; the fetched object must then match exactly. The remote may refuse unadvertised objects.
- An abbreviated SHA must be 7–39 lowercase hexadecimal characters and resolve uniquely to a local commit. A real build prepares the source repository first. Dry-run uses existing local objects only.
- Dry-run does not fetch commit objects. Remote advertisement is reported separately and is not local commit verification.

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
