# Installation

## Prerequisites

Bash 3.2+ compatible shell, Git, GNU Coreutils `timeout` or `gtimeout` with `--kill-after` support, CMake, Ninja, and JQ. `curl` is required only when the effective selector is `--latest` and the effective provider is `github`.

### macOS

```bash
xcode-select --install  # Installs Command Line Tools with clang
brew install coreutils cmake ninja jq
```

macOS provides `gtimeout` through GNU Coreutils. Git network operations fail closed when compatible GNU timeout supervision is unavailable. The fixed escalation grace is five seconds; no public `GIT_KILL_AFTER` setting exists.

### Linux (Pop!_OS / Ubuntu / Debian)

```bash
sudo apt update
sudo apt install -y git cmake ninja-build jq gcc g++
```

Most GNU/Linux distributions include GNU Coreutils `timeout`; verify it provides GNU behavior and supports `--kill-after`. GNU Coreutils is the required runtime supervisor for Git network operations.

### Optional

- **curl**: `brew install curl` (macOS) / `sudo apt install curl` (Linux); required only for the effective GitHub `--latest` selector
- **ccache**: `brew install ccache` (macOS) / `sudo apt install ccache` (Linux)
- **OpenBLAS** (for BLAS acceleration): platform-specific packages

## Quick Install

```bash
# Clone this repository
git clone https://github.com/your-repo/llama-runtime-builder.git

# Navigate and make executable
cd llama-runtime-builder
chmod +x llama-builder.sh

# Verify
./llama-builder.sh --check
```
