# Installation

## Prerequisites

Bash 3.2+ compatible shell, Git, CMake, Ninja, Curl, JQ.

### macOS

```bash
xcode-select --install  # Installs Command Line Tools with clang
brew install cmake ninja jq curl
```

### Linux (Pop!_OS / Ubuntu / Debian)

```bash
sudo apt update
sudo apt install -y git cmake ninja-build curl jq gcc g++
```

### Optional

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