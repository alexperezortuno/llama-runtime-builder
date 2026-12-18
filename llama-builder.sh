#!/usr/bin/env bash
# llama-builder.sh — Cross-platform llama.cpp builder
# Version: 0.1.0
# License: MIT

set -euo pipefail

# ============================================================================
# Constants and defaults
# ============================================================================
readonly SCRIPT_NAME="llama-builder.sh"
readonly SCRIPT_VERSION="0.1.0"
readonly UPSTREAM_REPO="https://github.com/ggml-org/llama.cpp.git"
readonly UPSTREAM_API="https://api.github.com/repos/ggml-org/llama.cpp"
readonly DEFAULT_RUNTIME_HOME="${HOME}/AI/runtime"
DEFAULT_JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
readonly DEFAULT_JOBS
readonly LOCK_TIMEOUT=300
readonly BUILD_SCHEMA_VERSION="1"

# ============================================================================
# Global state
# ============================================================================
RUNTIME_HOME=""
SOURCE_DIR=""
BUILDS_DIR=""
RELEASES_DIR=""
LOGS_DIR=""
STATE_DIR=""
LOCK_FILE=""
LOG_FILE=""
BUILD_ID=""
SELECTED_VERSION=""
SELECTED_BACKEND=""
SELECTED_REF=""
SELECTED_JOBS=""
FORCE_BUILD=false
DRY_RUN=false
SHOW_HELP=false
SHOW_INFO=false
CHECK_ONLY=false
RESOLVED_COMMIT=""
RESOLVED_TAG=""
BUILD_FINGERPRINT=""
BINARY_SHA256=""
VALIDATION_STATUS="BUILD_FAILED"
BINARY_VERSION_OUTPUT=""
BUILD_CMAKE_ARGS=()
REQUESTED_REFERENCE=""

# ============================================================================
# Utility functions
# ============================================================================
log() {
	local level="$1"
	shift
	local msg="$*"
	local timestamp
	timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
	if [[ -n "${LOG_FILE:-}" && -f "${LOG_FILE}" ]]; then
		echo "[${timestamp}] [${level}] ${msg}" | tee -a "${LOG_FILE}"
	else
		echo "[${timestamp}] [${level}] ${msg}"
	fi
}

info() { log "INFO" "$@"; }
warn() { log "WARN" "$@"; }
error() { log "ERROR" "$@"; }
die() {
	error "$@"
	exit 1
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

sha256_file() {
	local file="$1"
	if have_cmd sha256sum; then
		sha256sum "${file}" | cut -d' ' -f1
	elif have_cmd shasum; then
		shasum -a 256 "${file}" | cut -d' ' -f1
	else
		die "Neither sha256sum nor shasum found."
	fi
}

# ============================================================================
# Version resolution helpers
# ============================================================================
latest_release_has_sha() {
	local tag="$1"
	git ls-remote "${UPSTREAM_REPO}" "refs/tags/${tag}" 2>/dev/null | awk '{print $1}'
}

# ============================================================================
# Platform detection
# ============================================================================
detect_platform() {
	local os arch cpu_count compiler cuda_available cuda_version nvidia_gpu metal_available default_be

	os=$(uname -s)
	arch=$(uname -m)
	cpu_count=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo "4")

	case "${os}" in
	Darwin)
		PLATFORM_OS="macos"
		PLATFORM_ARCH="${arch}"
		if [[ "${arch}" != "arm64" ]]; then
			die "Unsupported macOS architecture: ${arch}. Only ARM64 (Apple Silicon) is supported."
		fi
		compiler="Apple Clang $(clang --version 2>/dev/null | head -1 | sed -E 's/.*version ([0-9.]+).*/\1/' || echo unknown)"
		metal_available=true
		cuda_available=false
		nvidia_gpu=false
		default_be="metal"
		;;
	Linux)
		PLATFORM_OS="linux"
		PLATFORM_ARCH="${arch}"
		if [[ "${arch}" != "x86_64" ]]; then
			die "Unsupported Linux architecture: ${arch}. Only x86_64 is supported."
		fi
		compiler="GCC $(gcc -dumpfullversion 2>/dev/null || gcc --version 2>/dev/null | head -1 | awk '{print $3}' || echo unknown)"
		metal_available=false

		if have_cmd nvidia-smi && nvidia-smi -L >/dev/null 2>&1; then
			nvidia_gpu=true
			if have_cmd nvcc; then
				cuda_available=true
				cuda_version=$(nvcc --version 2>/dev/null | grep "release" | sed 's/.*release \([0-9.]*\).*/\1/' || echo "unknown")
				default_be="cuda"
			else
				cuda_available=false
				cuda_version=""
				default_be="cuda_missing"
			fi
		else
			nvidia_gpu=false
			cuda_available=false
			cuda_version=""
			default_be="cpu"
		fi
		;;
	*)
		die "Unsupported operating system: ${os}"
		;;
	esac

	PLATFORM_CPU_COUNT="${cpu_count}"
	PLATFORM_COMPILER="${compiler}"
	PLATFORM_CUDA_AVAILABLE="${cuda_available}"
	PLATFORM_CUDA_VERSION="${cuda_version}"
	PLATFORM_NVIDIA_GPU="${nvidia_gpu}"
	PLATFORM_METAL_AVAILABLE="${metal_available}"
	DEFAULT_BACKEND="${default_be}"

	info "Platform: ${PLATFORM_OS}/${PLATFORM_ARCH}"
	info "CPU cores: ${PLATFORM_CPU_COUNT}"
	info "Compiler: ${PLATFORM_COMPILER}"
	info "Default backend: ${DEFAULT_BACKEND}"
	if [[ "${PLATFORM_CUDA_AVAILABLE}" == "true" ]]; then info "CUDA version: ${PLATFORM_CUDA_VERSION}"; fi
	if [[ "${PLATFORM_NVIDIA_GPU}" == "true" ]]; then info "NVIDIA GPU: detected"; fi
	if [[ "${PLATFORM_METAL_AVAILABLE}" == "true" ]]; then info "Metal: available"; fi
}

# ============================================================================
# Dependency validation
# ============================================================================
validate_dependencies() {
	local missing_mandatory=()
	local missing_optional=()

	for cmd in git cmake ninja curl jq; do
		if ! have_cmd "${cmd}"; then
			missing_mandatory+=("${cmd}")
		fi
	done

	# Compiler checks
	if [[ "${PLATFORM_OS}" == "macos" ]]; then
		if ! have_cmd clang; then missing_mandatory+=("clang"); fi
	elif [[ "${PLATFORM_OS}" == "linux" ]]; then
		if ! have_cmd gcc; then missing_mandatory+=("gcc"); fi
		if ! have_cmd g++; then missing_mandatory+=("g++"); fi
	fi

	if ! have_cmd sha256sum && ! have_cmd shasum; then
		missing_mandatory+=("sha256sum (or shasum)")
	fi

	case "${SELECTED_BACKEND}" in
	cuda)
		if ! have_cmd nvcc; then
			missing_mandatory+=("nvcc (CUDA Toolkit)")
		fi
		;;
	metal)
		if ! xcode-select -p >/dev/null 2>&1; then
			missing_mandatory+=("Xcode Command Line Tools")
		fi
		;;
	cpu) ;;
	esac

	if ! have_cmd ccache; then
		missing_optional+=("ccache")
	fi

	if [[ ${#missing_mandatory[@]} -gt 0 ]]; then
		error "Missing mandatory dependencies:"
		for dep in "${missing_mandatory[@]}"; do
			error "  - ${dep}"
		done
		provide_install_hints "${missing_mandatory[@]}"
		return 1
	fi

	if [[ ${#missing_optional[@]} -gt 0 ]]; then
		warn "Optional accelerators not found (build will work but may be slower):"
		for dep in "${missing_optional[@]}"; do
			warn "  - ${dep}"
		done
	fi

	info "Dependency validation passed (backend: ${SELECTED_BACKEND})"
	return 0
}

provide_install_hints() {
	local deps=("$@")
	local os="${PLATFORM_OS}"

	info "Installation hints for ${os}:"
	for dep in "${deps[@]}"; do
		case "${dep}" in
		git)
			[[ "${os}" == "macos" ]] && info "  git: xcode-select --install OR brew install git"
			[[ "${os}" == "linux" ]] && info "  git: sudo apt install git"
			;;
		cmake)
			[[ "${os}" == "macos" ]] && info "  cmake: brew install cmake"
			[[ "${os}" == "linux" ]] && info "  cmake: sudo apt install cmake"
			;;
		ninja)
			[[ "${os}" == "macos" ]] && info "  ninja: brew install ninja"
			[[ "${os}" == "linux" ]] && info "  ninja: sudo apt install ninja-build"
			;;
		"sha256sum (or shasum)")
			[[ "${os}" == "macos" ]] && info "  sha256sum: brew install coreutils"
			[[ "${os}" == "linux" ]] && info "  sha256sum: sudo apt install coreutils"
			;;
		"nvcc (CUDA Toolkit)")
			[[ "${os}" == "linux" ]] && info "  CUDA Toolkit: https://developer.nvidia.com/cuda-downloads"
			;;
		curl | jq)
			[[ "${os}" == "macos" ]] && info "  ${dep}: brew install ${dep}"
			[[ "${os}" == "linux" ]] && info "  ${dep}: sudo apt install ${dep}"
			;;
		gcc | g++)
			[[ "${os}" == "linux" ]] && info "  ${dep}: sudo apt install build-essential"
			;;
		clang)
			[[ "${os}" == "macos" ]] && info "  clang: xcode-select --install"
			;;
		esac
	done
}

# ============================================================================
# Version resolution — stores REQUESTED_REFERENCE and RESOLVED_COMMIT/RESOLVED_TAG
# ============================================================================
resolve_version() {
	local sel_type="$1"
	local sel_val="$2"

	REQUESTED_REFERENCE="${sel_val}"

	# In dry-run, if network resolution fails, we continue with placeholders
	case "${sel_type}" in
	latest)
		REQUESTED_REFERENCE="latest"
		if ! resolve_latest_release; then
			if [[ "${DRY_RUN}" == "true" ]]; then
				warn "Could not resolve latest release (network issue). Using placeholder."
				RESOLVED_COMMIT="COMMIT_SHA_PENDING"
				RESOLVED_TAG="TAG_PENDING"
			else
				die "Failed to resolve latest release."
			fi
		fi
		;;
	nightly)
		REQUESTED_REFERENCE="nightly"
		if ! resolve_nightly; then
			if [[ "${DRY_RUN}" == "true" ]]; then
				warn "Could not resolve nightly HEAD. Using placeholder."
				RESOLVED_COMMIT="COMMIT_SHA_PENDING"
			else
				die "Failed to resolve nightly HEAD."
			fi
		fi
		;;
	ref)
		if ! resolve_ref "${sel_val}"; then
			if [[ "${DRY_RUN}" == "true" ]]; then
				warn "Could not resolve reference ${sel_val}. Using placeholder."
				RESOLVED_COMMIT="COMMIT_SHA_PENDING"
				RESOLVED_TAG="${sel_val}"
			else
				die "Failed to resolve reference: ${sel_val}"
			fi
		fi
		;;
	*)
		die "Unknown version selector: ${sel_type}"
		;;
	esac

	if [[ -n "${RESOLVED_TAG:-}" ]]; then info "Release tag: ${RESOLVED_TAG}"; fi
	info "Resolved commit: ${RESOLVED_COMMIT:-unknown}"
}

resolve_latest_release() {
	local response
	local url="${UPSTREAM_API}/releases?per_page=100"

	info "Fetching latest release from GitHub API..."
	if ! have_cmd jq; then
		error "jq is required for resolving latest release via GitHub API. Please install jq."
		return 1
	fi

	if ! response=$(curl -sfL -H "Accept: application/vnd.github.v3+json" "${url}" 2>/dev/null); then
		error "Failed to fetch releases from GitHub API. Check network connectivity."
		return 1
	fi

	local release_data
	release_data=$(echo "${response}" | jq -r '
        map(select(.draft == false and .prerelease == false))
        | sort_by(.published_at)
        | reverse
        | .[0]
        | "\(.tag_name)\t\(.target_commitish)"
    ' 2>/dev/null)

	if [[ -z "${release_data}" || "${release_data}" == "null" ]]; then
		error "No suitable release found (no non-draft, non-prerelease releases)."
		return 1
	fi

	RESOLVED_TAG=$(echo "${release_data}" | cut -f1)
	local target_commitish
	target_commitish=$(echo "${release_data}" | cut -f2)

	# Resolve tag to exact commit SHA
	RESOLVED_COMMIT=$(latest_release_has_sha "${RESOLVED_TAG}")
	if [[ -z "${RESOLVED_COMMIT}" ]]; then
		# Fallback to target_commitish if it's a valid commit SHA
		if [[ "${target_commitish}" =~ ^[0-9a-f]{40}$ ]]; then
			RESOLVED_COMMIT="${target_commitish}"
		else
			error "Failed to resolve tag ${RESOLVED_TAG} to commit SHA."
			return 1
		fi
	fi

	SELECTED_VERSION="latest (${RESOLVED_TAG})"
	return 0
}

resolve_nightly() {
	info "Resolving nightly (default branch HEAD)..."
	local commit
	commit=$(git ls-remote "${UPSTREAM_REPO}" HEAD 2>/dev/null | awk '{print $1}')
	if [[ -z "${commit}" ]]; then
		error "Failed to resolve default branch HEAD."
		return 1
	fi
	RESOLVED_COMMIT="${commit}"
	RESOLVED_TAG=""
	SELECTED_VERSION="nightly"
	return 0
}

resolve_ref() {
	local ref="$1"
	info "Resolving explicit reference: ${ref}"

	local commit=""
	# Try as tag first
	commit=$(git ls-remote "${UPSTREAM_REPO}" "refs/tags/${ref}" 2>/dev/null | awk '{print $1}')
	if [[ -z "${commit}" ]]; then
		# Try as branch
		commit=$(git ls-remote "${UPSTREAM_REPO}" "refs/heads/${ref}" 2>/dev/null | awk '{print $1}')
	fi
	if [[ -z "${commit}" && "${ref}" =~ ^[0-9a-f]{7,40}$ ]]; then
		# Resolve/verify commit SHA via GitHub API
		if have_cmd curl && have_cmd jq; then
			commit=$(curl -sfL -H "Accept: application/vnd.github.v3+json" \
				"${UPSTREAM_API}/commits/${ref}" 2>/dev/null | jq -r '.sha // empty' 2>/dev/null)
		fi
	fi

	if [[ -z "${commit}" ]]; then
		error "Failed to resolve reference: ${ref}. Check that the tag, branch, or commit exists."
		return 1
	fi

	RESOLVED_COMMIT="${commit}"
	RESOLVED_TAG="${ref}"
	SELECTED_VERSION="ref (${ref})"
	return 0
}

# ============================================================================
# Source management
# ============================================================================
manage_source() {
	info "Managing source repository at ${SOURCE_DIR}"

	if [[ ! -d "${SOURCE_DIR}/.git" ]]; then
		info "Cloning llama.cpp repository..."
		if [[ "${DRY_RUN}" == "true" ]]; then
			info "[DRY-RUN] Would clone: git clone ${UPSTREAM_REPO} ${SOURCE_DIR}"
			return
		fi
		rm -rf "${SOURCE_DIR}"
		mkdir -p "$(dirname "${SOURCE_DIR}")"
		git clone "${UPSTREAM_REPO}" "${SOURCE_DIR}" 2>&1 | tee -a "${LOG_FILE}"
	else
		# Verify remote origin matches upstream
		local remote_url
		remote_url=$(git -C "${SOURCE_DIR}" remote get-url origin 2>/dev/null || echo "")
		if [[ ! "${remote_url}" =~ ggml-org/llama.cpp ]]; then
			die "Source directory ${SOURCE_DIR} exists but is not the official llama.cpp repository (origin: ${remote_url})."
		fi
		info "Repository exists, fetching updates..."
		if [[ "${DRY_RUN}" == "true" ]]; then
			info "[DRY-RUN] Would fetch: git -C ${SOURCE_DIR} fetch origin --tags --prune"
			return
		fi
		git -C "${SOURCE_DIR}" fetch origin --tags --prune 2>&1 | tee -a "${LOG_FILE}"
	fi

	info "Checking out commit ${RESOLVED_COMMIT}..."
	if [[ "${DRY_RUN}" == "true" ]]; then
		info "[DRY-RUN] Would checkout: git -C ${SOURCE_DIR} checkout --detach ${RESOLVED_COMMIT}"
		return
	fi

	if ! git -C "${SOURCE_DIR}" diff --quiet 2>/dev/null || ! git -C "${SOURCE_DIR}" diff --cached --quiet 2>/dev/null; then
		warn "Local modifications detected in source repository. Stashing..."
		git -C "${SOURCE_DIR}" stash push -m "llama-builder auto-stash $(date -u +%Y%m%d-%H%M%S)" 2>&1 | tee -a "${LOG_FILE}"
	fi

	git -C "${SOURCE_DIR}" checkout --detach "${RESOLVED_COMMIT}" 2>&1 | tee -a "${LOG_FILE}"
}

# ============================================================================
# Build configuration
# ============================================================================
option_defined() {
	grep -qE "(^|[^A-Za-z0-9_])option\([[:space:]]*$1([[:space:]]|$)" "${SOURCE_DIR}/CMakeLists.txt" "${SOURCE_DIR}/ggml/CMakeLists.txt" 2>/dev/null
}

resolve_cmake_option() {
	local new="$1"
	local old="$2"
	if option_defined "${new}"; then
		echo "${new}"
	elif option_defined "${old}"; then
		echo "${old}"
	else
		echo ""
	fi
}

configure_build() {
	local cmake_args=()
	local cuda_arch=""
	local metal_opt="GGML_METAL"
	local cuda_opt="GGML_CUDA"
	local native_opt="GGML_NATIVE"
	local metal_embed_opt="GGML_METAL_EMBED_LIBRARY"

	if [[ "${DRY_RUN}" == "false" && -d "${SOURCE_DIR}" ]]; then
		metal_opt=$(resolve_cmake_option "GGML_METAL" "LLAMA_METAL")
		cuda_opt=$(resolve_cmake_option "GGML_CUDA" "LLAMA_CUDA")
		native_opt=$(resolve_cmake_option "GGML_NATIVE" "LLAMA_NATIVE")
		metal_embed_opt=$(resolve_cmake_option "GGML_METAL_EMBED_LIBRARY" "LLAMA_METAL_EMBED_LIBRARY")
		info "Resolved CMake options: metal=${metal_opt:-MISSING}, cuda=${cuda_opt:-MISSING}, native=${native_opt:-MISSING}"
	else
		info "Source not inspected (dry-run or missing); using current upstream option names."
	fi

	cmake_args+=(
		-G "Ninja"
		-DCMAKE_BUILD_TYPE=Release
		-DBUILD_SHARED_LIBS=OFF
		-DLLAMA_BUILD_TOOLS=ON
		-DLLAMA_BUILD_SERVER=ON
		-DLLAMA_BUILD_COMMON=ON
	)

	if [[ -n "${native_opt}" ]]; then
		cmake_args+=("-D${native_opt}=ON")
	fi

	if have_cmd ccache; then
		cmake_args+=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
		info "ccache enabled"
	fi

	case "${SELECTED_BACKEND}" in
	metal)
		if [[ -z "${metal_opt}" ]]; then die "Revision does not support Metal build options."; fi
		cmake_args+=("-D${metal_opt}=ON")
		if [[ -n "${metal_embed_opt}" ]]; then
			cmake_args+=("-D${metal_embed_opt}=ON")
		fi
		info "Backend: Metal (with embedded library if supported)"
		;;
	cuda)
		if [[ -z "${cuda_opt}" ]]; then die "Revision does not support CUDA build options."; fi
		if [[ -n "${LLAMA_CUDA_ARCH:-}" ]]; then
			cuda_arch="${LLAMA_CUDA_ARCH}"
			info "Using explicit CUDA architecture from LLAMA_CUDA_ARCH: ${cuda_arch}"
		else
			cuda_arch=$(detect_cuda_arch)
			info "Detected CUDA architecture: ${cuda_arch}"
		fi
		cmake_args+=(
			"-D${cuda_opt}=ON"
			-DCMAKE_CUDA_ARCHITECTURES="${cuda_arch}"
		)
		info "Backend: CUDA (arch: ${cuda_arch})"
		;;
	cpu)
		if [[ -n "${cuda_opt}" ]]; then cmake_args+=("-D${cuda_opt}=OFF"); fi
		if [[ -n "${metal_opt}" ]]; then cmake_args+=("-D${metal_opt}=OFF"); fi
		info "Backend: CPU-only"
		;;
	*)
		die "Unknown backend: ${SELECTED_BACKEND}"
		;;
	esac

	BUILD_CMAKE_ARGS=("${cmake_args[@]}")
	info "CMake arguments: ${BUILD_CMAKE_ARGS[*]}"
}

detect_cuda_arch() {
	if have_cmd nvidia-smi; then
		local gpu_name
		gpu_name=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
		case "${gpu_name}" in
		*"RTX 30"*)
			echo "86"
			return
			;;
		*"RTX 40"*)
			echo "89"
			return
			;;
		*"A100"*)
			echo "80"
			return
			;;
		*"H100"*)
			echo "90"
			return
			;;
		esac
	fi
	echo "86"
}

compute_build_fingerprint() {
	local fingerprint_data=""
	fingerprint_data+="${RESOLVED_COMMIT}|"
	fingerprint_data+="${PLATFORM_OS}|"
	fingerprint_data+="${PLATFORM_ARCH}|"
	fingerprint_data+="${SELECTED_BACKEND}|"
	fingerprint_data+="${BUILD_CMAKE_ARGS[*]}|"
	fingerprint_data+="${PLATFORM_COMPILER}|"
	local cmake_version
	cmake_version=$(cmake --version 2>/dev/null | head -1 | awk '{print $3}' || echo "unknown")
	fingerprint_data+="${cmake_version}"

	BUILD_FINGERPRINT=$(echo -n "${fingerprint_data}" | sha256sum 2>/dev/null | cut -d' ' -f1 || echo -n "${fingerprint_data}" | shasum -a 256 | cut -d' ' -f1)
	BUILD_FINGERPRINT="${BUILD_FINGERPRINT:0:16}"
	BUILD_ID="${RESOLVED_COMMIT:0:8}-${PLATFORM_OS}-${PLATFORM_ARCH}-${SELECTED_BACKEND}-${BUILD_FINGERPRINT}"
	info "Build ID: ${BUILD_ID}"
	info "Build fingerprint: ${BUILD_FINGERPRINT}"
}

# ============================================================================
# Build execution
# ============================================================================
verify_existing_release() {
	local release_dir="$1"
	local metadata_file="${release_dir}/metadata.json"
	local binary="${release_dir}/llama-server"

	[[ -f "${metadata_file}" && -x "${binary}" ]] || return 1
	local stored_fingerprint
	stored_fingerprint=$(jq -r '.build_configuration_fingerprint // ""' "${metadata_file}" 2>/dev/null)
	[[ "${stored_fingerprint}" == "${BUILD_FINGERPRINT}" ]] || return 1
	local stored_status
	stored_status=$(jq -r '.validation_status // ""' "${metadata_file}" 2>/dev/null)
	[[ "${stored_status}" == "BUILD_VERIFIED" ]] || return 1
	return 0
}

execute_build() {
	local build_dir="${BUILDS_DIR}/${BUILD_ID}"
	local release_dir="${RELEASES_DIR}/${BUILD_ID}"

	# Check for existing verified release first
	if [[ "${FORCE_BUILD}" == "false" ]] && verify_existing_release "${release_dir}"; then
		info "Existing verified release found: ${release_dir}. Skipping build. Use --force to rebuild."
		VALIDATION_STATUS="BUILD_VERIFIED"
		BINARY_SHA256=$(jq -r '.binary_sha256 // ""' "${release_dir}/metadata.json" 2>/dev/null || echo "")
		BINARY_VERSION_OUTPUT=$(jq -r '.binary_version_output // ""' "${release_dir}/metadata.json" 2>/dev/null || echo "")
		info "Reused release SHA256: ${BINARY_SHA256}"
		return 0
	fi

	if [[ -d "${build_dir}" && "${FORCE_BUILD}" == "false" ]]; then
		if verify_existing_build "${build_dir}"; then
			info "Existing verified build found. Skipping compilation. Use --force to rebuild."
			stage_release "${build_dir}"
			return 0
		else
			warn "Existing build directory found but verification failed. Rebuilding..."
			rm -rf "${build_dir}"
		fi
	elif [[ "${FORCE_BUILD}" == "true" ]]; then
		warn "Force rebuild requested. Removing existing build directory."
		rm -rf "${build_dir}"
	fi

	mkdir -p "${build_dir}"

	if [[ "${DRY_RUN}" == "true" ]]; then
		info "[DRY-RUN] Would configure: cmake -B ${build_dir} ${BUILD_CMAKE_ARGS[*]} ${SOURCE_DIR}"
		info "[DRY-RUN] Would build: cmake --build ${build_dir} --config Release -- -j${SELECTED_JOBS}"
		return
	fi

	info "Configuring with CMake..."
	cmake -B "${build_dir}" "${BUILD_CMAKE_ARGS[@]}" "${SOURCE_DIR}" 2>&1 | tee -a "${LOG_FILE}"

	info "Building with ${SELECTED_JOBS} jobs..."
	cmake --build "${build_dir}" --config Release -- -j"${SELECTED_JOBS}" 2>&1 | tee -a "${LOG_FILE}"

	# llama-server output path per upstream CMakeLists.txt: CMAKE_RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin
	local binary="${build_dir}/bin/llama-server"
	if [[ ! -x "${binary}" ]]; then
		binary="${build_dir}/llama-server"
	fi

	if [[ ! -x "${binary}" ]]; then
		die "Build failed: llama-server not found or not executable in ${build_dir}/bin/ or ${build_dir}"
	fi

	stage_release "${build_dir}"
}

verify_existing_build() {
	local build_dir="$1"
	local metadata_file="${build_dir}/metadata.json"
	local binary="${build_dir}/bin/llama-server"

	if [[ -n "${RESOLVED_COMMIT:-}" && -f "${metadata_file}" && -x "${binary}" ]]; then
		local stored_fingerprint
		stored_fingerprint=$(jq -r '.build_configuration_fingerprint // ""' "${metadata_file}" 2>/dev/null)
		if [[ "${stored_fingerprint}" != "${BUILD_FINGERPRINT}" ]]; then
			return 1
		fi
		local stored_status
		stored_status=$(jq -r '.validation_status // ""' "${metadata_file}" 2>/dev/null)
		if [[ "${stored_status}" != "BUILD_VERIFIED" ]]; then
			return 1
		fi
	fi

	if [[ ! -x "${binary}" ]]; then
		return 1
	fi

	return 0
}

# ============================================================================
# Validation
# ============================================================================
validate_build() {
	local target_dir="$1"
	local binary="${target_dir}/llama-server"
	[[ ! -x "${binary}" ]] && binary="${target_dir}/bin/llama-server"

	info "Validating build..."

	if [[ ! -x "${binary}" ]]; then
		error "Binary not executable: ${binary}"
		return 1
	fi

	if ! BINARY_VERSION_OUTPUT=$("${binary}" --version 2>&1); then
		error "llama-server --version failed"
		return 1
	fi
	info "Version output: ${BINARY_VERSION_OUTPUT}"
	BINARY_VERSION_OUTPUT="${BINARY_VERSION_OUTPUT}"

	if ! "${binary}" --help >/dev/null 2>&1; then
		error "llama-server --help failed"
		return 1
	fi

	BINARY_SHA256=$(sha256_file "${binary}")
	info "Binary SHA256: ${BINARY_SHA256}"

	VALIDATION_STATUS="BUILD_VERIFIED"
	return 0
}

# ============================================================================
# Release staging and publication
# ============================================================================
stage_release() {
	local build_dir="$1"
	local release_dir="${RELEASES_DIR}/${BUILD_ID}"
	local temp_dir="${RELEASES_DIR}/.tmp-${BUILD_ID}-$$"

	info "Staging release to ${release_dir}"

	if [[ "${DRY_RUN}" == "true" ]]; then
		info "[DRY-RUN] Would stage release to ${release_dir}"
		return
	fi

	mkdir -p "${temp_dir}"

	local binary_src="${build_dir}/bin/llama-server"
	if [[ ! -f "${binary_src}" ]]; then
		binary_src="${build_dir}/llama-server"
	fi

	cp "${binary_src}" "${temp_dir}/"

	# Validate before publishing
	if ! validate_build "${temp_dir}"; then
		error "Validation failed. Release not published."
		rm -rf "${temp_dir}"
		return 1
	fi

	generate_metadata "${temp_dir}/metadata.json"

	if [[ -d "${release_dir}" && "${FORCE_BUILD}" == "false" ]]; then
		error "Release directory already exists: ${release_dir}. Use --force to overwrite."
		rm -rf "${temp_dir}"
		return 1
	fi

	rm -rf "${release_dir}"
	mv "${temp_dir}" "${release_dir}"

	info "Release published to: ${release_dir}"
}

generate_metadata() {
	local metadata_file="$1"
	local timestamp
	timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
	local cmake_version
	cmake_version=$(cmake --version 2>/dev/null | head -1 | awk '{print $3}' || echo "unknown")

	local build_args_json
	build_args_json=$(printf '%s\n' "${BUILD_CMAKE_ARGS[@]}" | jq -R . | jq -s .)

	jq -n \
		--argjson schema_version "${BUILD_SCHEMA_VERSION}" \
		--arg requested_reference "${REQUESTED_REFERENCE:-${SELECTED_REF:-${SELECTED_VERSION}}}" \
		--arg resolved_commit_sha "${RESOLVED_COMMIT}" \
		--arg upstream_release_tag "${RESOLVED_TAG}" \
		--arg operating_system "${PLATFORM_OS}" \
		--arg architecture "${PLATFORM_ARCH}" \
		--arg backend "${SELECTED_BACKEND}" \
		--arg compiler_version "${PLATFORM_COMPILER}" \
		--arg cmake_version "${cmake_version}" \
		--argjson build_arguments "${build_args_json}" \
		--arg build_configuration_fingerprint "${BUILD_FINGERPRINT}" \
		--arg binary_sha256 "${BINARY_SHA256}" \
		--arg binary_version_output "$(echo "${BINARY_VERSION_OUTPUT}" | head -1)" \
		--arg build_timestamp "${timestamp}" \
		--arg validation_status "${VALIDATION_STATUS}" \
		'{
			schema_version: $schema_version,
			requested_reference: $requested_reference,
			resolved_commit_sha: $resolved_commit_sha,
			upstream_release_tag: $upstream_release_tag,
			operating_system: $operating_system,
			architecture: $architecture,
			backend: $backend,
			compiler_version: $compiler_version,
			cmake_version: $cmake_version,
			build_arguments: $build_arguments,
			build_configuration_fingerprint: $build_configuration_fingerprint,
			binary_sha256: $binary_sha256,
			binary_version_output: $binary_version_output,
			build_timestamp: $build_timestamp,
			validation_status: $validation_status
		}' >"${metadata_file}"
}

# ============================================================================
# Locking mechanism
# ============================================================================
acquire_lock() {
	local lock_dir="${STATE_DIR}/locks"
	mkdir -p "${lock_dir}"
	LOCK_FILE="${lock_dir}/build.lock"

	local start_time
	start_time=$(date +%s)

	while true; do
		if mkdir "${LOCK_FILE}" 2>/dev/null; then
			echo "$$" >"${LOCK_FILE}/pid"
			echo "$(date -u +%s)" >"${LOCK_FILE}/acquired"
			info "Lock acquired: ${LOCK_FILE}"
			return 0
		fi

		if [[ -f "${LOCK_FILE}/pid" ]]; then
			local lock_pid
			lock_pid=$(cat "${LOCK_FILE}/pid" 2>/dev/null || echo "")
			local lock_time
			lock_time=$(cat "${LOCK_FILE}/acquired" 2>/dev/null || echo "0")
			local current_time
			current_time=$(date +%s)

			if [[ -n "${lock_pid}" ]] && ! kill -0 "${lock_pid}" 2>/dev/null; then
				warn "Stale lock detected (PID ${lock_pid} not running). Removing."
				rm -rf "${LOCK_FILE}"
				continue
			fi

			if [[ $((current_time - lock_time)) -gt ${LOCK_TIMEOUT} ]]; then
				warn "Lock timeout exceeded (${LOCK_TIMEOUT}s). Removing stale lock."
				rm -rf "${LOCK_FILE}"
				continue
			fi
		fi

		local elapsed=$(($(date +%s) - start_time))
		if [[ ${elapsed} -gt ${LOCK_TIMEOUT} ]]; then
			die "Could not acquire lock after ${LOCK_TIMEOUT}s. Another build may be in progress."
		fi

		sleep 1
	done
}

release_lock() {
	if [[ -n "${LOCK_FILE:-}" && -d "${LOCK_FILE}" ]]; then
		rm -rf "${LOCK_FILE}"
		info "Lock released"
	fi
}

cleanup() {
	local exit_code=$?
	release_lock
	if [[ -n "${RELEASES_DIR:-}" && -n "${BUILD_ID:-}" ]]; then
		find "${RELEASES_DIR}" -maxdepth 1 -name ".tmp-${BUILD_ID}-*" -type d -exec rm -rf {} + 2>/dev/null || true
	fi
	exit ${exit_code}
}

trap cleanup EXIT INT TERM HUP

# ============================================================================
# Dry run summary
# ============================================================================
dry_run_summary() {
	info "=== DRY RUN SUMMARY ==="
	info "Platform: ${PLATFORM_OS}/${PLATFORM_ARCH}"
	info "Backend: ${SELECTED_BACKEND}"
	info "Version selector: ${SELECTED_REF}"
	info "Resolved commit: ${RESOLVED_COMMIT:-<requires network>}"
	info "Resolved tag: ${RESOLVED_TAG:-<requires network>}"
	info "Jobs: ${SELECTED_JOBS}"
	info "Runtime home: ${RUNTIME_HOME}"
	info "Source dir: ${SOURCE_DIR}"
	info "Builds dir: ${BUILDS_DIR}"
	info "Releases dir: ${RELEASES_DIR}"
	info "Logs dir: ${LOGS_DIR}"
	info "State dir: ${STATE_DIR}"
	info "Build ID: ${BUILD_ID:-<requires version resolution>}"
	info "Force: ${FORCE_BUILD}"
	info "CMake args: ${BUILD_CMAKE_ARGS[*]:-<requires version resolution>}"
	info "=== END DRY RUN ==="
}

# ============================================================================
# CLI parsing
# ============================================================================
parse_args() {
	local version_selector_count=0

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--help)
			SHOW_HELP=true
			shift
			;;
		--info)
			SHOW_INFO=true
			shift
			;;
		--check)
			CHECK_ONLY=true
			shift
			;;
		--latest)
			[[ ${version_selector_count} -gt 0 ]] && die "Conflicting version selectors. Use only one of --latest, --nightly, --ref."
			SELECTED_REF="latest"
			version_selector_count=$((version_selector_count + 1))
			shift
			;;
		--nightly)
			[[ ${version_selector_count} -gt 0 ]] && die "Conflicting version selectors. Use only one of --latest, --nightly, --ref."
			SELECTED_REF="nightly"
			version_selector_count=$((version_selector_count + 1))
			shift
			;;
		--ref)
			[[ ${version_selector_count} -gt 0 ]] && die "Conflicting version selectors. Use only one of --latest, --nightly, --ref."
			[[ $# -lt 2 ]] && die "--ref requires a tag or commit argument"
			SELECTED_REF="$2"
			version_selector_count=$((version_selector_count + 1))
			shift 2
			;;
		--backend)
			[[ $# -lt 2 ]] && die "--backend requires an argument (auto|metal|cuda|cpu)"
			SELECTED_BACKEND="$2"
			shift 2
			;;
		--jobs)
			[[ $# -lt 2 ]] && die "--jobs requires a number"
			SELECTED_JOBS="$2"
			shift 2
			;;
		--output)
			[[ $# -lt 2 ]] && die "--output requires a directory"
			RUNTIME_HOME="$2"
			shift 2
			;;
		--dry-run)
			DRY_RUN=true
			shift
			;;
		--force)
			FORCE_BUILD=true
			shift
			;;
		*)
			die "Unknown argument: $1. Use --help for usage."
			;;
		esac
	done

	case "${SELECTED_BACKEND:-auto}" in
	auto | metal | cuda | cpu) ;;
	*)
		die "Invalid backend: ${SELECTED_BACKEND}. Must be auto|metal|cuda|cpu"
		;;
	esac

	SELECTED_BACKEND="${SELECTED_BACKEND:-auto}"
	SELECTED_JOBS="${SELECTED_JOBS:-${DEFAULT_JOBS}}"
	RUNTIME_HOME="${RUNTIME_HOME:-${LLAMA_RUNTIME_HOME:-${DEFAULT_RUNTIME_HOME}}}"

	[[ "${SELECTED_JOBS}" =~ ^[0-9]+$ ]] || die "--jobs must be a positive integer"
	[[ "${SELECTED_JOBS}" -gt 0 ]] || die "--jobs must be > 0"
}

show_help() {
	cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Cross-platform llama.cpp builder

USAGE:
    ${SCRIPT_NAME} [OPTIONS]

VERSION SELECTORS (exactly one required for build):
    --latest                    Build latest non-draft, non-prerelease GitHub release
    --nightly                   Build upstream default branch HEAD
    --ref <tag-or-commit>       Build specific tag or commit SHA

BACKEND SELECTION:
    --backend <auto|metal|cuda|cpu>
                                Backend to build with (default: auto-detect)

BUILD OPTIONS:
    --jobs <N>                  Number of parallel compilation jobs (default: ${DEFAULT_JOBS})
    --output <DIR>              Runtime root directory (default: ${DEFAULT_RUNTIME_HOME})
    --force                     Force rebuild even if verified build exists
    --dry-run                   Show planned actions without executing

INFORMATION:
    --help                      Show this help
    --info                      Show platform and dependency information
    --check                     Validate dependencies only (exit 0 if OK)

ENVIRONMENT VARIABLES:
    LLAMA_RUNTIME_HOME          Override default runtime directory
    LLAMA_CUDA_ARCH             Override detected CUDA architecture (e.g., 86)

EXAMPLES:
    ${SCRIPT_NAME} --latest --backend auto
    ${SCRIPT_NAME} --nightly --backend cuda --jobs 8
    ${SCRIPT_NAME} --ref b1234 --backend cpu --output ~/custom/runtime
    ${SCRIPT_NAME} --check
    ${SCRIPT_NAME} --dry-run --latest --backend metal

NOTES:
    - CLI arguments take precedence over environment variables
    - Does not modify existing LARM binaries
    - Requires: git, cmake, ninja, curl, jq, sha256sum (or shasum)
    - CUDA builds require NVIDIA GPU and CUDA Toolkit (nvcc)
    - Metal builds require Xcode Command Line Tools on macOS

EOF
}

show_info() {
	detect_platform
	if [[ "${SELECTED_BACKEND}" == "auto" ]]; then
		if [[ "${DEFAULT_BACKEND}" == "cuda_missing" ]]; then
			die "NVIDIA GPU detected but CUDA Toolkit (nvcc) is missing. Install CUDA Toolkit or specify --backend cpu."
		fi
		SELECTED_BACKEND="${DEFAULT_BACKEND}"
	elif [[ "${SELECTED_BACKEND}" == "cuda" && "${DEFAULT_BACKEND}" == "cuda_missing" ]]; then
		if ! have_cmd nvcc; then
			die "CUDA backend requested but nvcc (CUDA Toolkit) is missing."
		fi
	fi

	# Validate backend compatibility
	case "${SELECTED_BACKEND}" in
	metal)
		[[ "${PLATFORM_OS}" != "macos" ]] && die "Metal backend only supported on macOS"
		[[ "${PLATFORM_METAL_AVAILABLE}" != "true" ]] && die "Metal not available on this system"
		;;
	cuda)
		[[ "${PLATFORM_OS}" != "linux" ]] && die "CUDA backend only supported on Linux"
		[[ "${PLATFORM_CUDA_AVAILABLE}" != "true" ]] && die "CUDA Toolkit not available. Install CUDA Toolkit or use --backend cpu"
		;;
	cpu) ;;
	esac

	info "Runtime home: ${RUNTIME_HOME}"
	info "Default jobs: ${DEFAULT_JOBS}"
	validate_dependencies || true
}

# ============================================================================
# Main
# ============================================================================
main() {
	parse_args "$@"

	# For --help or --info, skip creating persistent runtime files
	if [[ "${SHOW_HELP}" == "true" ]]; then
		show_help
		exit 0
	fi

	if [[ "${SHOW_INFO}" == "true" ]]; then
		show_info
		exit 0
	fi

	detect_platform

	# Resolve backend auto-detection
	if [[ "${SELECTED_BACKEND}" == "auto" ]]; then
		if [[ "${DEFAULT_BACKEND}" == "cuda_missing" ]]; then
			die "NVIDIA GPU detected but CUDA Toolkit (nvcc) is missing. Install CUDA Toolkit or specify --backend cpu."
		fi
		SELECTED_BACKEND="${DEFAULT_BACKEND}"
	elif [[ "${SELECTED_BACKEND}" == "cuda" && "${DEFAULT_BACKEND}" == "cuda_missing" ]]; then
		if ! have_cmd nvcc; then
			die "CUDA backend requested but nvcc (CUDA Toolkit) is missing."
		fi
	fi

	# Validate backend compatibility
	case "${SELECTED_BACKEND}" in
	metal)
		if [[ "${PLATFORM_OS}" != "macos" ]]; then die "Metal backend only supported on macOS"; fi
		if [[ "${PLATFORM_METAL_AVAILABLE}" != "true" ]]; then die "Metal not available on this system"; fi
		;;
	cuda)
		if [[ "${PLATFORM_OS}" != "linux" ]]; then die "CUDA backend only supported on Linux"; fi
		if [[ "${PLATFORM_CUDA_AVAILABLE}" != "true" ]]; then die "CUDA Toolkit not available. Install CUDA Toolkit or use --backend cpu"; fi
		;;
	cpu) ;;
	esac

	# Setup runtime directories (skip in dry-run to avoid creating persistent files)
	SOURCE_DIR="${RUNTIME_HOME}/source/llama.cpp"
	BUILDS_DIR="${RUNTIME_HOME}/builds"
	RELEASES_DIR="${RUNTIME_HOME}/releases"
	LOGS_DIR="${RUNTIME_HOME}/logs"
	STATE_DIR="${RUNTIME_HOME}/state"

	if [[ "${DRY_RUN}" == "false" ]]; then
		mkdir -p "${SOURCE_DIR}" "${BUILDS_DIR}" "${RELEASES_DIR}" "${LOGS_DIR}" "${STATE_DIR}"
		LOG_FILE="${LOGS_DIR}/llama-builder-$(date -u +%Y%m%d-%H%M%S).log"
		touch "${LOG_FILE}"
	fi

	info "=== ${SCRIPT_NAME} v${SCRIPT_VERSION} started ==="
	info "Runtime home: ${RUNTIME_HOME}"
	if [[ -n "${LOG_FILE:-}" ]]; then info "Log file: ${LOG_FILE}"; fi

	if [[ "${CHECK_ONLY}" == "true" ]]; then
		if validate_dependencies; then
			exit 0
		else
			exit 1
		fi
	fi

	if [[ -z "${SELECTED_REF}" ]]; then
		die "No version selector provided. Use --latest, --nightly, or --ref <tag|commit>"
	fi

	# Resolve version selector type
	local sel_type="ref"
	if [[ "${SELECTED_REF}" == "latest" ]]; then
		sel_type="latest"
	elif [[ "${SELECTED_REF}" == "nightly" ]]; then
		sel_type="nightly"
	fi

	resolve_version "${sel_type}" "${SELECTED_REF}"
	info "Selected backend: ${SELECTED_BACKEND}"

	# Dry run — exit before any persistent work
	if [[ "${DRY_RUN}" == "true" ]]; then
		configure_build
		compute_build_fingerprint
		dry_run_summary
		exit 0
	fi

	# Validate dependencies before touching source
	validate_dependencies

	# Acquire global build lock
	acquire_lock

	# Manage source
	manage_source

	# Configure build after source checkout so options can be verified for revision
	configure_build

	# Compute build fingerprint
	compute_build_fingerprint

	# Execute build
	execute_build

	info "=== Build completed successfully ==="
	info "Release location: ${RELEASES_DIR}/${BUILD_ID}"
	info "Binary: ${RELEASES_DIR}/${BUILD_ID}/llama-server"
	info "Metadata: ${RELEASES_DIR}/${BUILD_ID}/metadata.json"
	info "SHA256: ${BINARY_SHA256:-unknown}"
	info "Log: ${LOG_FILE}"
	exit 0
}

main "$@"
