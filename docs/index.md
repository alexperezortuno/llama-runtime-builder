# llama-runtime-builder

Cross-platform utility for building versioned `llama.cpp` binaries.

## Purpose

A lightweight, cross-platform Bash utility that builds and manages versioned `llama.cpp` binaries on macOS and Linux. It remains independent of LARM (Local AI Runtime Manager).

## Features

- Automatic backend selection (Metal/Accelerate, CUDA, or CPU)
- Versioned builds from latest, nightly, or specific tags
- Build identity with fingerprinting
- Atomic release publication
- Binary smoke testing
- Metadata generation
- Concurrent build prevention

Git network operations require GNU Coreutils `timeout` or `gtimeout` with kill-after support. Git `--latest` selects the highest numeric `bNNNN` tag by default; GitHub's official latest-release endpoint is optional.

R1.5.FIX.1 is operator-accepted. R1.6 awaits operator acceptance. LRB-001 remains in progress; LRB-002 remains blocked.

## Usage Summary

### Build latest release:
```bash
./llama-builder.sh --latest --backend auto
```

### Build specific tag:
```bash
./llama-builder.sh --ref b4123 --backend cpu --jobs 8
```

### Check dependencies:
```bash
./llama-builder.sh --check
```

## Documentation

Full documentation available in `docs/` directory.
