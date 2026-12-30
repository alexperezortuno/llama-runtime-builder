# llama-runtime-builder

A lightweight, cross-platform utility for building and managing versioned `llama.cpp` binaries on macOS (ARM64) and Linux (x86_64).

## Features

- **Cross-platform**: Supports macOS (Metal/Accelerate) and Linux (CUDA/CPU).
- **Automatic Backend Selection**: Detects GPU capabilities and selects the optimal backend.
- **Version Resolution**: Supports building from latest releases, nightly HEAD, or specific tags/commits.
- **Build Identity**: Identifies builds by commit SHA, platform, backend, and configuration fingerprint.
- **Artifact Isolation**: Builds and releases are stored in versioned directories under a managed runtime home.
- **Safety**: Atomic release publication, portable locking to prevent concurrent builds, and binary smoke tests.
- **Dependency Validation**: Checks for mandatory tools and provides installation hints.
- **Metadata**: Generates `metadata.json` for every release with comprehensive build info.

## Requirements

- Bash 3.2+
- Git, GNU Coreutils `timeout` (`gtimeout` on macOS), CMake, Ninja, JQ
- `curl` only when `--latest` uses effective provider `github`; default provider is `git`
- **macOS**: Xcode Command Line Tools (for Metal)
- **Linux**: GCC/G++, NVIDIA GPU + CUDA Toolkit (optional, for CUDA)

## Quick Start

```bash
# Check dependencies
./llama-builder.sh --check

# Build the highest numeric b-tag with auto-detected backend
./llama-builder.sh --latest --backend auto

# Build a specific tag with 8 jobs
./llama-builder.sh --ref b4123 --jobs 8
```

## How install skills using [APM](https://github.com/microsoft/apm)

```bash
apm install DietrichGebert/ponytail --skill ponytail
```

## Documentation

Full documentation is available in the `docs/` directory and can be built using MkDocs:

```bash
mkdocs build --strict
```

## Testing

Automated tests use `Bats-core`:

```bash
bats tests/lrb.bats
```

Current acceptance status: R1.5.FIX.1 is operator-accepted. R1.6 awaits operator acceptance; LRB-001 remains in progress.

## License

MIT
