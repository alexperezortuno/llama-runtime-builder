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