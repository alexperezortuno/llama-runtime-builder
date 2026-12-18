# Usage Guide

## CLI Reference

### Version Selectors (exactly one required)

| Option | Description |
|--------|-------------|
| `--latest` | Build latest non-draft, non-prerelease GitHub release |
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