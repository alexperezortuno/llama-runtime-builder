# Troubleshooting

## Common Issues

### CUDA Toolkit not found

**Error**: `CUDA Toolkit not available. Install CUDA Toolkit or use --backend cpu`

**Solution**: Install CUDA Toolkit from NVIDIA or use CPU backend:
```bash
./llama-builder.sh --latest --backend cpu
```

### Missing dependencies

**Error**: Lists missing `git`, `cmake`, `ninja`, `curl`, `jq`, or compiler

**Solution**: Install missing packages:
```bash
# Linux
sudo apt install git cmake ninja-build curl jq gcc g++

# macOS
xcode-select --install
brew install cmake ninja curl jq
```

### jq missing for version resolution

**Error**: `jq is required for resolving latest release via GitHub API`

**Solution**: Install jq:
```bash
sudo apt install jq  # or brew install jq
```

### Build verification failed

**Error**: `Build failed: llama-server not found or not executable`

**Causes**:
- CMake configuration failed
- Missing backend dependencies
- Out of disk space

**Solution**: Check log file in `$LLAMA_RUNTIME_HOME/logs/llama-builder-*.log`

### Existing build reused unexpectedly

**Behavior**: Build skipped with "Existing verified build found"

**Solution**: Use `--force` to rebuild:
```bash
./llama-builder.sh --latest --force
```

### Lock timeout

**Error**: `Could not acquire lock after 300s`

**Cause**: Previous build crashed or still running

**Solution**: Check for stale lock in `$LLAMA_RUNTIME_HOME/state/locks/` and remove manually if no build is running.

### NVIDIA GPU detected but nvcc missing

**Error**: `NVIDIA GPU detected but CUDA Toolkit (nvcc) is missing`

**Solution**: Install CUDA Toolkit from https://developer.nvidia.com/cuda-downloads or specify CPU backend.

### GitHub API rate limit

**Error**: `Failed to fetch releases from GitHub API`

**Solution**: Wait and retry, or use `--ref` with a specific tag.

### Source directory not official repository

**Error**: `Source directory ... is not the official llama.cpp repository`

**Cause**: Existing directory from another source

**Solution**: Remove or rename the existing directory and re-run.

## Debugging

### Enable verbose CMake output

```bash
CMAKE_VERBOSE=1 ./llama-builder.sh --latest
```

### Inspect build log

```bash
tail -f $HOME/AI/runtime/logs/llama-builder-*.log
```

### Check metadata

```bash
cat $HOME/AI/runtime/releases/*/metadata.json | jq .
```

### Dry-run for inspection

```bash
./llama-builder.sh --dry-run --latest --backend cuda
```