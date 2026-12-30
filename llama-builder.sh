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
readonly DEFAULT_RUNTIME_HOME="${HOME}/AI/runtime"
DEFAULT_JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
readonly DEFAULT_JOBS
# Allow override for testing; default 300s
LOCK_TIMEOUT="${LLAMA_LOCK_TIMEOUT:-300}"
readonly BUILD_SCHEMA_VERSION="1"

# Network and timeout defaults
GIT_TIMEOUT="${GIT_TIMEOUT:-60}"
GIT_RETRY="${GIT_RETRY:-3}"
HTTP_CONNECT_TIMEOUT="${HTTP_CONNECT_TIMEOUT:-10}"
HTTP_MAX_TIME="${HTTP_MAX_TIME:-30}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
readonly NETWORK_KILL_AFTER=5

# Release provider defaults (FIX.5.C amendment)
readonly DEFAULT_RELEASE_PROVIDER="git"
readonly GITHUB_LATEST_RELEASE_URL="https://api.github.com/repos/ggml-org/llama.cpp/releases/latest"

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
SELECTOR_TYPE=""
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
EFFECTIVE_CC_PATH=""
EFFECTIVE_CC_VERSION=""
EFFECTIVE_CXX_PATH=""
EFFECTIVE_CXX_VERSION=""
EFFECTIVE_CUDACXX_PATH=""
EFFECTIVE_CUDACXX_VERSION=""
EFFECTIVE_CUDAHOSTCXX_PATH=""
EFFECTIVE_CUDAHOSTCXX_VERSION=""
GIT_REMOTE_ERROR=""
SOURCE_REPO_PREPARED=false
RELEASE_PROVIDER=""
RELEASE_PROVIDER_CLI=""
GNU_TIMEOUT_BIN=""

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
		echo "[${timestamp}] [${level}] ${msg}" | tee -a "${LOG_FILE}" >&2
	else
		echo "[${timestamp}] [${level}] ${msg}" >&2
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
# Network configuration validation (DEF-017)
# ============================================================================
# Validate bounded network settings before any network operation or runtime
# mutation. Accepts decimal integers only. Never evaluates raw input as a Bash
# arithmetic expression, so malformed, oversized, or expression-like values
# cannot execute or overflow.
validate_network_config() {
	local spec var_name default_value min max value norm n
	for spec in \
		"GIT_TIMEOUT 60 1 3600" \
		"GIT_RETRY 3 1 10" \
		"GIT_RETRY_DELAY 1 0 60" \
		"HTTP_CONNECT_TIMEOUT 10 1 300" \
		"HTTP_MAX_TIME 30 1 3600"; do
		read -r var_name default_value min max <<<"${spec}"
		value="${!var_name:-}"
		if [[ -z "${value}" ]]; then value="${default_value}"; fi

		if [[ ! "${value}" =~ ^[0-9]+$ ]]; then
			error "Invalid ${var_name}='${value}': must be a decimal integer between ${min} and ${max}."
			return 1
		fi

		# Strip leading zeros so values are never interpreted as octal.
		norm="${value#"${value%%[!0]*}"}"
		if [[ -z "${norm}" ]]; then norm=0; fi

		# Reject oversized input before any arithmetic (max has at most 4 digits).
		if [[ ${#norm} -gt ${#max} ]]; then
			error "Invalid ${var_name}='${value}': out of range (${min}-${max})."
			return 1
		fi

		n=$((10#${norm}))
		if [[ ${n} -lt ${min} || ${n} -gt ${max} ]]; then
			error "Invalid ${var_name}='${value}': out of range (${min}-${max})."
			return 1
		fi
		printf -v "${var_name}" '%s' "${norm}"
	done
	return 0
}

# ============================================================================
# Bounded network execution helpers (DEF-005, FIX-07)
# ============================================================================
# Find GNU timeout with process-group signaling and kill-after support.
find_gnu_timeout() {
	local candidate path
	for candidate in timeout gtimeout; do
		path=$(type -P "${candidate}" 2>/dev/null) || continue
		[[ -n "${path}" ]] || continue
		"${path}" --version 2>/dev/null | grep -q 'GNU coreutils' || continue
		"${path}" --help 2>&1 | grep -q -- '--kill-after' || continue
		if "${path}" --verbose --signal=TERM --kill-after=1s 1s sh -c ':' >/dev/null 2>&1; then
			GNU_TIMEOUT_BIN="${path}"
			return 0
		fi
	done
	error "Safe Git network execution requires GNU timeout with --kill-after support (timeout or gtimeout)."
	return 1
}

process_group_state() {
	local message rc
	message=$(LC_ALL=C kill -0 -- "-$1" 2>&1) || rc=$?
	if [[ ${rc:-0} -eq 0 ]]; then
		return 0
	fi
	case "${message}" in
	*"No such process"*) return 1 ;;
	*) return 2 ;;
	esac
}

# Bound command and same-process-group descendant lifetime using GNU timeout.
run_with_timeout() {
	local timeout_sec="$1"
	shift
	local timeout_bin timeout_pid rc=0 group_state group_id caller_group
	local command_err timeout_err group_file operation_dir
	local operation_marker="${GIT_OPERATION_MARKER:-}"
	local unconfirmed_marker="${GIT_UNCONFIRMED_MARKER:-}"

	if ! find_gnu_timeout; then
		return 125
	fi
	timeout_bin="${GNU_TIMEOUT_BIN}"
	operation_dir=$(mktemp -d) || return 125
	command_err="${operation_dir}/command.stderr"
	timeout_err="${operation_dir}/timeout.stderr"
	group_file="${operation_dir}/process-group"
	caller_group=$(ps -o pgid= -p "$$" 2>/dev/null) || {
		rm -rf "${operation_dir}"
		return 125
	}
	caller_group="${caller_group//[[:space:]]/}"
	if [[ -z "${caller_group}" || ! "${caller_group}" =~ ^[0-9]+$ ]]; then
		rm -rf "${operation_dir}"
		return 125
	fi

	if [[ -n "${operation_marker}" ]] && ! : >"${operation_marker}"; then
		error "Could not mark active Git operation; refusing to start network command."
		rm -rf "${operation_dir}"
		return 125
	fi
	# shellcheck disable=SC2016
	GIT_COMMAND_STDERR_FILE="${command_err}" \
		GIT_PROCESS_GROUP_FILE="${group_file}" \
		GIT_CALLER_GROUP="${caller_group}" \
		LC_ALL=C "${timeout_bin}" \
		--verbose --signal=TERM --kill-after="${NETWORK_KILL_AFTER}s" "${timeout_sec}s" \
		bash -c '
			group=$(ps -o pgid= -p "$$")
			group="${group//[[:space:]]/}"
			case "$group" in *[!0-9]*|"") exit 125 ;; esac
			[ "$group" != "$GIT_CALLER_GROUP" ] || exit 125
			printf "%s\n" "$group" >"$GIT_PROCESS_GROUP_FILE" || exit 125
			exec "$@" 2>"$GIT_COMMAND_STDERR_FILE"
		' bash "$@" 2>"${timeout_err}" &
	timeout_pid=$!
	wait "${timeout_pid}" || rc=$?

	cat "${command_err}" >&2
	cat "${timeout_err}" >&2
	if grep -q 'sending signal TERM to command\|sending signal KILL to command' "${timeout_err}" &&
		[[ -n "${GIT_TIMEOUT_MARKER:-}" ]]; then
		: >"${GIT_TIMEOUT_MARKER}"
	fi
	group_id=$(cat "${group_file}" 2>/dev/null || true)
	if [[ -z "${group_id}" || ! "${group_id}" =~ ^[0-9]+$ ]]; then
		group_state=2
	else
		process_group_state "${group_id}" || group_state=$?
	fi
	if [[ ${group_state:-0} -ne 1 ]]; then
		[[ -n "${unconfirmed_marker}" ]] && : >"${unconfirmed_marker}"
		error "Could not confirm termination of Git process group; preserving runtime lock. Inspect Git processes before manual lock recovery."
		rm -rf "${operation_dir}"
		return 125
	fi
	if [[ -n "${operation_marker}" ]]; then
		rm -f "${operation_marker}"
	fi
	rm -rf "${operation_dir}"
	return "${rc}"
}

# Classify only after supervision and process-group cleanup are confirmed.
classify_git_network_outcome() {
	local rc="$1"
	local timed_out="$2"
	local err_text="$3"
	if [[ "${timed_out}" == "true" && ${rc} -eq 124 ]]; then
		printf '%s\n' "confirmed-timeout"
		return 0
	fi
	if [[ "${timed_out}" == "true" && ${rc} -eq 137 ]]; then
		printf '%s\n' "forced-termination"
		return 0
	fi
	case "${rc}" in
	0) printf '%s\n' "success" ;;
	124 | 137) printf '%s\n' "ambiguous-termination" ;;
	125) printf '%s\n' "supervisor-failure" ;;
	126 | 127) printf '%s\n' "command-execution-failure" ;;
	1 | 128) if is_transient_network_error "${err_text}" false; then
		printf '%s\n' "transient-git-failure"
	else
		printf '%s\n' "permanent-git-failure"
	fi ;;
	*)
		if [[ ${rc} -ge 129 && ${rc} -le 192 ]]; then
			printf '%s\n' "unknown-termination"
		else
			printf '%s\n' "permanent-git-failure"
		fi
		;;
	esac
}

is_transient_network_error() {
	local err_text="$1"
	local timed_out="${2:-false}"
	if [[ "${timed_out}" == "true" ]]; then
		return 0
	fi
	if printf '%s\n' "${err_text}" | grep -qiE 'could not resolve host|temporary failure in name resolution|connection refused|connection reset|connection timed out|network is unreachable|no route to host|early eof|remote end hung up unexpectedly|failed to connect|operation timed out|http 50[234]|502 bad gateway|503 service|504 gateway'; then
		return 0
	fi
	return 1
}

# Run a git network operation with timeout and limited transient retries.
# Stdout is preserved verbatim for machine-readable callers.
run_git_network() {
	local desc="$1"
	shift
	validate_network_config || return 125
	local max_attempts="${GIT_RETRY:-3}"
	local timeout_sec="${GIT_TIMEOUT:-60}"
	local retry_delay="${GIT_RETRY_DELAY:-1}"
	local attempt=1 outcome

	while [[ ${attempt} -le ${max_attempts} ]]; do
		local out_file err_file timeout_marker unconfirmed_marker operation_marker rc=0 err_text timed_out=false
		out_file=$(mktemp)
		err_file=$(mktemp)
		timeout_marker=$(mktemp)
		if [[ "${LOCK_ACQUIRED:-false}" == "true" && -n "${LOCK_FILE:-}" ]]; then
			unconfirmed_marker="${LOCK_FILE}/.network-termination-unconfirmed"
			operation_marker="${LOCK_FILE}/.network-operation-active"
		else
			unconfirmed_marker=$(mktemp)
			operation_marker=""
			rm -f "${unconfirmed_marker}"
		fi
		rm -f "${timeout_marker}"
		GIT_TERMINAL_PROMPT=0 \
			GIT_ASKPASS=true \
			SSH_ASKPASS=true \
			GIT_TIMEOUT_MARKER="${timeout_marker}" \
			GIT_UNCONFIRMED_MARKER="${unconfirmed_marker}" \
			GIT_OPERATION_MARKER="${operation_marker}" \
			run_with_timeout "${timeout_sec}" git "$@" >"${out_file}" 2>"${err_file}" || rc=$?
		[[ -e "${timeout_marker}" ]] && timed_out=true
		if [[ -e "${unconfirmed_marker}" ]]; then
			cat "${out_file}"
			cat "${err_file}" >&2
			rm -f "${out_file}" "${err_file}" "${timeout_marker}"
			if [[ "${LOCK_ACQUIRED:-false}" != "true" ]]; then rm -f "${unconfirmed_marker}"; fi
			return 125
		fi

		err_text=$(cat "${err_file}" 2>/dev/null || true)
		outcome=$(classify_git_network_outcome "${rc}" "${timed_out}" "${err_text}")
		if [[ "${outcome}" == "success" ]]; then
			cat "${out_file}"
			if [[ -s "${err_file}" ]]; then cat "${err_file}" >&2; fi
			rm -f "${out_file}" "${err_file}" "${timeout_marker}"
			if [[ "${LOCK_ACQUIRED:-false}" != "true" ]]; then rm -f "${unconfirmed_marker}"; fi
			return 0
		fi

		if { [[ "${outcome}" == "confirmed-timeout" || "${outcome}" == "transient-git-failure" ]]; } &&
			[[ ${attempt} -lt ${max_attempts} ]]; then
			warn "Transient network failure during ${desc} (attempt ${attempt}/${max_attempts}): ${err_text:-exit ${rc}}. Retrying in ${retry_delay}s."
			rm -f "${out_file}" "${err_file}" "${timeout_marker}"
			if [[ "${LOCK_ACQUIRED:-false}" != "true" ]]; then rm -f "${unconfirmed_marker}"; fi
			if [[ ${retry_delay} -gt 0 ]]; then sleep "${retry_delay}"; fi
			attempt=$((attempt + 1))
			continue
		fi
		cat "${out_file}"
		if [[ -n "${err_text}" ]]; then printf '%s\n' "${err_text}" >&2; fi
		rm -f "${out_file}" "${err_file}" "${timeout_marker}"
		if [[ "${LOCK_ACQUIRED:-false}" != "true" ]]; then rm -f "${unconfirmed_marker}"; fi
		return ${rc}
	done
	return 1
}

# Run a bounded git network operation with output logged to stderr and LOG_FILE.
run_network_git_logged() {
	local desc="$1"
	shift
	local out_file err_file rc=0
	out_file=$(mktemp)
	err_file=$(mktemp)
	run_git_network "${desc}" "$@" >"${out_file}" 2>"${err_file}" || rc=$?
	if [[ -n "${LOG_FILE:-}" && -f "${LOG_FILE}" ]]; then
		{
			cat "${out_file}"
			cat "${err_file}"
		} | tee -a "${LOG_FILE}" >&2 || true
	else
		cat "${out_file}" >&2 || true
		cat "${err_file}" >&2 || true
	fi
	rm -f "${out_file}" "${err_file}"
	return ${rc}
}

# Validate stdout of git ls-remote: each non-empty line must have exactly 2 fields
# (40-hex SHA and ref name starting with refs/ or HEAD), with no contradictory duplicate refs.
validate_remote_ls_response() {
	local out="$1"
	[[ -z "${out}" ]] && return 0
	printf '%s\n' "${out}" | awk '
		NF == 0 { next }
		NF != 2 { exit 3 }
		length($1) != 40 || $1 !~ /^[0-9a-f]+$/ { exit 3 }
		$2 !~ /^(HEAD|refs\/.+)$/ { exit 3 }
		{
			if (($2 in seen) && seen[$2] != $1) {
				exit 3
			}
			seen[$2] = $1
		}
	'
	return $?
}

# Query remote refs with bounded execution. Sets REMOTE_LS_OUT and, on
# transport failure, GIT_REMOTE_ERROR. Returns 0 on success, 1 on not found (empty),
# 2 on transport failure, 3 on invalid/malformed response.
remote_ls_remote() {
	local pattern_list=""
	local git_args=("ls-remote" "${UPSTREAM_REPO}")
	local pattern
	for pattern in "$@"; do
		if [[ -n "${pattern}" ]]; then
			git_args+=("${pattern}")
			pattern_list="${pattern_list:+${pattern_list} }${pattern}"
		fi
	done
	local pattern_desc="${pattern_list:-<all refs>}"

	REMOTE_LS_OUT=""
	GIT_REMOTE_ERROR=""
	local err_file out rc=0
	err_file=$(mktemp)

	if out=$(run_git_network "git ls-remote ${pattern_desc}" "${git_args[@]}" 2>"${err_file}"); then
		if [[ -s "${err_file}" ]]; then cat "${err_file}" >&2; fi
		if [[ -z "${out}" || -z "${out//[[:space:]]/}" ]]; then
			rm -f "${err_file}"
			return 1
		fi
		if ! validate_remote_ls_response "${out}"; then
			rm -f "${err_file}"
			GIT_REMOTE_ERROR="Malformed response from git ls-remote for pattern '${pattern_desc}'."
			if [[ -n "${GIT_ERROR_FILE:-}" ]]; then
				printf '%s\n' "${GIT_REMOTE_ERROR}" >>"${GIT_ERROR_FILE}"
			fi
			return 3
		fi
		REMOTE_LS_OUT="${out}"
		rm -f "${err_file}"
		return 0
	else
		rc=$?
		GIT_REMOTE_ERROR=$(cat "${err_file}" 2>/dev/null || true)
		rm -f "${err_file}"
		if [[ -z "${GIT_REMOTE_ERROR}" ]]; then
			GIT_REMOTE_ERROR="git ls-remote failed for pattern '${pattern_desc}' (exit ${rc})"
		fi
		if [[ -n "${GIT_ERROR_FILE:-}" ]]; then
			printf '%s\n' "${GIT_REMOTE_ERROR}" >>"${GIT_ERROR_FILE}"
		fi
		return 2
	fi
}

# Verify that the exact requested SHA exists locally as a commit object.
# Returns 0 verified exact commit, 1 missing/unverifiable, 2 non-commit object.
verify_local_commit_exact() {
	local sha="$1"
	local resolved type
	resolved=$(git -C "${SOURCE_DIR}" rev-parse --verify "${sha}^{commit}" 2>/dev/null || true)
	if [[ "${resolved}" != "${sha}" ]]; then
		if [[ -d "${SOURCE_DIR}/.git" ]]; then
			type=$(git -C "${SOURCE_DIR}" cat-file -t "${sha}" 2>/dev/null || true)
			if [[ -n "${type}" && "${type}" != "commit" ]]; then
				return 2
			fi
		fi
		return 1
	fi
	if [[ -d "${SOURCE_DIR}/.git" ]]; then
		type=$(git -C "${SOURCE_DIR}" cat-file -t "${sha}" 2>/dev/null || true)
		if [[ -n "${type}" && "${type}" != "commit" ]]; then
			return 2
		fi
	fi
	return 0
}

# Inspect read-only remote advertised refs for an exact commit SHA.
# Returns 0 if advertised as a commit-like object, 2 if the SHA is only an
# unpeeled annotated tag object, 3 on transport failure, 1 if absent.
remote_sha_advertised() {
	local sha="$1"
	remote_ls_remote "" || return 3
	local classification
	classification=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk -v target="${sha}" '
		NF >= 2 {
			n++
			shas[n] = $1
			refs[n] = $2
		}
		END {
			for (i = 1; i <= n; i++) {
				if (refs[i] ~ /\^\{\}$/) {
					base = refs[i]
					sub(/\^\{\}$/, "", base)
					has_peeled[base] = 1
					peeled_sha[base] = shas[i]
				}
			}
			advertised = 0
			tag_object = 0
			for (i = 1; i <= n; i++) {
				if (shas[i] != target) continue
				if (refs[i] ~ /\^\{\}$/) {
					advertised = 1
				} else if (refs[i] ~ /^refs\/tags\//) {
					if (has_peeled[refs[i]] && peeled_sha[refs[i]] != target) {
						tag_object = 1
					} else {
						advertised = 1
					}
				} else {
					advertised = 1
				}
			}
			if (advertised) print "advertised"
			else if (tag_object) print "tag_object"
		}
	')
	case "${classification}" in
	advertised) return 0 ;;
	tag_object) return 2 ;;
	*) return 1 ;;
	esac
}

# ============================================================================
# Effective toolchain detection
# ============================================================================
resolve_effective_compiler() {
	local var_name="$1"
	local default_cmd="$2"
	local resolved_path=""
	local resolved_version=""
	local explicit_value="${!var_name:-}"

	if [[ -n "${explicit_value}" ]]; then
		if [[ "${explicit_value}" == */* ]]; then
			resolved_path="${explicit_value}"
		else
			resolved_path=$(command -v "${explicit_value}" 2>/dev/null || echo "")
			if [[ -z "${resolved_path}" ]]; then
				die "Explicitly selected ${var_name}='${explicit_value}' not found in PATH."
			fi
		fi
		if [[ ! -x "${resolved_path}" ]]; then
			die "Explicitly selected ${var_name}='${explicit_value}' is not an executable file."
		fi
		info "Using explicit ${var_name}: ${resolved_path}"
	else
		if ! have_cmd "${default_cmd}"; then
			die "Default compiler '${default_cmd}' not found in PATH."
		fi
		resolved_path=$(command -v "${default_cmd}")
		info "Using default ${var_name}: ${resolved_path}"
	fi

	case "${resolved_path}" in
	*nvcc*)
		local nvcc_line
		nvcc_line=$("${resolved_path}" --version 2>/dev/null | grep "release" | head -1 || echo "")
		resolved_version=$(echo "${nvcc_line}" | sed -n 's/.* V\([0-9.]*\).*/\1/p')
		if [[ -z "${resolved_version}" ]]; then
			resolved_version=$(echo "${nvcc_line}" | sed -n 's/.*release \([0-9.]*\).*/\1/p')
		fi
		;;
	*)
		resolved_version=$("${resolved_path}" -dumpfullversion 2>/dev/null || "${resolved_path}" --version 2>/dev/null | head -1 | sed -nE 's/.*version ([0-9]+\.[0-9.]+).*/\1/p' || echo "")
		;;
	esac
	if [[ -z "${resolved_version}" ]]; then
		resolved_version="unknown"
	fi

	echo "${resolved_path}|${resolved_version}"
}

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

		# Effective compiler detection for macOS (Metal backend uses clang)
		local cc_result cxx_result
		cc_result=$(resolve_effective_compiler "CC" "clang")
		EFFECTIVE_CC_PATH="${cc_result%%|*}"
		EFFECTIVE_CC_VERSION="${cc_result##*|}"
		cxx_result=$(resolve_effective_compiler "CXX" "clang++")
		EFFECTIVE_CXX_PATH="${cxx_result%%|*}"
		EFFECTIVE_CXX_VERSION="${cxx_result##*|}"
		compiler="Apple Clang ${EFFECTIVE_CC_VERSION}"

		metal_available=true
		cuda_available=false
		nvidia_gpu=false
		cuda_version=""
		default_be="metal"
		;;
	Linux)
		PLATFORM_OS="linux"
		PLATFORM_ARCH="${arch}"
		if [[ "${arch}" != "x86_64" ]]; then
			die "Unsupported Linux architecture: ${arch}. Only x86_64 is supported."
		fi

		# Effective compiler detection for Linux
		local cc_result cxx_result cuda_result cuda_host_result
		cc_result=$(resolve_effective_compiler "CC" "gcc")
		EFFECTIVE_CC_PATH="${cc_result%%|*}"
		EFFECTIVE_CC_VERSION="${cc_result##*|}"
		cxx_result=$(resolve_effective_compiler "CXX" "g++")
		EFFECTIVE_CXX_PATH="${cxx_result%%|*}"
		EFFECTIVE_CXX_VERSION="${cxx_result##*|}"
		compiler="GCC ${EFFECTIVE_CC_VERSION}"

		metal_available=false

		if have_cmd nvidia-smi && nvidia-smi -L >/dev/null 2>&1; then
			nvidia_gpu=true
			if have_cmd nvcc; then
				cuda_available=true
				cuda_version=$(nvcc --version 2>/dev/null | grep "release" | sed 's/.*release \([0-9.]*\).*/\1/' || echo "unknown")
				default_be="cuda"

				# CUDA compiler detection
				cuda_result=$(resolve_effective_compiler "CUDACXX" "nvcc")
				EFFECTIVE_CUDACXX_PATH="${cuda_result%%|*}"
				EFFECTIVE_CUDACXX_VERSION="${cuda_result##*|}"
				cuda_host_result=$(resolve_effective_compiler "CUDAHOSTCXX" "g++")
				EFFECTIVE_CUDAHOSTCXX_PATH="${cuda_host_result%%|*}"
				EFFECTIVE_CUDAHOSTCXX_VERSION="${cuda_host_result##*|}"
			else
				cuda_available=false
				cuda_version=""
				default_be="cuda_missing"
				EFFECTIVE_CUDACXX_PATH=""
				EFFECTIVE_CUDACXX_VERSION=""
				EFFECTIVE_CUDAHOSTCXX_PATH=""
				EFFECTIVE_CUDAHOSTCXX_VERSION=""
			fi
		else
			nvidia_gpu=false
			cuda_available=false
			cuda_version=""
			default_be="cpu"
			EFFECTIVE_CUDACXX_PATH=""
			EFFECTIVE_CUDACXX_VERSION=""
			EFFECTIVE_CUDAHOSTCXX_PATH=""
			EFFECTIVE_CUDAHOSTCXX_VERSION=""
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
	info "Effective CC: ${EFFECTIVE_CC_PATH} (${EFFECTIVE_CC_VERSION})"
	info "Effective CXX: ${EFFECTIVE_CXX_PATH} (${EFFECTIVE_CXX_VERSION})"
	if [[ "${PLATFORM_CUDA_AVAILABLE}" == "true" ]]; then
		info "CUDA version: ${PLATFORM_CUDA_VERSION}"
		info "Effective CUDACXX: ${EFFECTIVE_CUDACXX_PATH} (${EFFECTIVE_CUDACXX_VERSION})"
		info "Effective CUDAHOSTCXX: ${EFFECTIVE_CUDAHOSTCXX_PATH} (${EFFECTIVE_CUDAHOSTCXX_VERSION})"
	fi
	if [[ "${PLATFORM_NVIDIA_GPU}" == "true" ]]; then info "NVIDIA GPU: detected"; fi
	if [[ "${PLATFORM_METAL_AVAILABLE}" == "true" ]]; then info "Metal: available"; fi
	info "Default backend: ${DEFAULT_BACKEND}"
}

# ============================================================================
# Dependency validation
# ============================================================================
# Verify curl only when the effective provider and selector require the
# GitHub Releases API. Returns 1 with actionable diagnostics when missing.
require_curl_for_github_latest() {
	local provider="${RELEASE_PROVIDER:-${LLAMA_RELEASE_PROVIDER:-${DEFAULT_RELEASE_PROVIDER}}}"
	if [[ "${provider}" != "github" || "${SELECTOR_TYPE:-}" != "latest" ]]; then
		return 0
	fi
	if have_cmd curl; then
		return 0
	fi
	error "Release provider 'github' requires curl for --latest. Use --release-provider git (or LLAMA_RELEASE_PROVIDER=git) to resolve latest from Git tags without curl."
	return 1
}

validate_dependencies() {
	local missing_mandatory=()
	local missing_optional=()

	for cmd in git cmake ninja jq; do
		if ! have_cmd "${cmd}"; then
			missing_mandatory+=("${cmd}")
		fi
	done

	if ! require_curl_for_github_latest; then
		missing_mandatory+=("curl")
	fi

	# Compiler checks
	if [[ "${PLATFORM_OS}" == "macos" ]]; then
		if [[ -z "${EFFECTIVE_CC_PATH:-}" ]]; then missing_mandatory+=("clang (via CC)"); fi
	elif [[ "${PLATFORM_OS}" == "linux" ]]; then
		if [[ -z "${EFFECTIVE_CC_PATH:-}" ]]; then missing_mandatory+=("gcc (via CC)"); fi
		if [[ -z "${EFFECTIVE_CXX_PATH:-}" ]]; then missing_mandatory+=("g++ (via CXX)"); fi
	fi

	if ! have_cmd sha256sum && ! have_cmd shasum; then
		missing_mandatory+=("sha256sum (or shasum)")
	fi

	case "${SELECTED_BACKEND}" in
	cuda)
		if [[ -z "${EFFECTIVE_CUDACXX_PATH:-}" ]]; then
			missing_mandatory+=("nvcc (via CUDACXX)")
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
		warn "Optional dependencies not found (operation will continue without them):"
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
		curl)
			[[ "${os}" == "macos" ]] && info "  curl: brew install curl"
			[[ "${os}" == "linux" ]] && info "  curl: sudo apt install curl"
			;;
		"sha256sum (or shasum)")
			[[ "${os}" == "macos" ]] && info "  sha256sum: brew install coreutils"
			[[ "${os}" == "linux" ]] && info "  sha256sum: sudo apt install coreutils"
			;;
		"nvcc (CUDA Toolkit)")
			[[ "${os}" == "linux" ]] && info "  CUDA Toolkit: https://developer.nvidia.com/cuda-downloads"
			;;
		jq)
			[[ "${os}" == "macos" ]] && info "  jq: brew install jq"
			[[ "${os}" == "linux" ]] && info "  jq: sudo apt install jq"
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

	if [[ -n "${RESOLVED_TAG:-}" && "${RESOLVED_TAG}" != "TAG_PENDING" ]]; then
		info "Release tag: ${RESOLVED_TAG}"
	fi
	if [[ "${RESOLVED_COMMIT:-}" == "COMMIT_SHA_PENDING" ]]; then
		info "Resolved commit: <unresolved: requires network>"
	else
		info "Resolved commit: ${RESOLVED_COMMIT:-unknown}"
	fi
}

# Resolve the latest release using the selected provider. Applies only to --latest.
resolve_latest_release() {
	local provider="${RELEASE_PROVIDER:-${LLAMA_RELEASE_PROVIDER:-${DEFAULT_RELEASE_PROVIDER}}}"
	case "${provider}" in
	git) resolve_latest_release_git ;;
	github) resolve_latest_release_github ;;
	*)
		error "Invalid release provider: '${provider}'. Must be git or github."
		return 1
		;;
	esac
}

# Default provider: highest numeric bNNNN tag advertised by upstream Git refs.
# Read-only and bounded; requires no REST API, token, or curl. Git tags do not
# expose GitHub draft or prerelease metadata, so this is the highest numeric
# tag, not necessarily the latest official GitHub release.
resolve_latest_release_git() {
	info "Resolving latest release from git tags (provider: git)..."
	local status=0
	remote_ls_remote "refs/tags/b*" || status=$?
	case "${status}" in
	0) ;;
	1)
		error "No b-prefixed release tags found in upstream repository."
		return 1
		;;
	2)
		error "Failed to list upstream tags: ${GIT_REMOTE_ERROR}"
		return 1
		;;
	3)
		error "Failed to list upstream tags: malformed response (${GIT_REMOTE_ERROR:-invalid response})."
		return 1
		;;
	*)
		error "Failed to list upstream tags: unknown status ${status}."
		return 1
		;;
	esac

	local tag
	tag=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk '
		$2 ~ /^refs\/tags\/b[0-9]+$/ {
			suffix = substr($2, 12)
			number = suffix + 0
			if (number > max) {
				max = number
				best = suffix
			}
		}
		END { if (best != "") print "b" best }
	')
	if [[ -z "${tag}" ]]; then
		error "No b-prefixed release tags found in upstream repository."
		return 1
	fi

	RESOLVED_TAG="${tag}"
	local commit tag_status=0
	commit=$(latest_release_has_sha "${RESOLVED_TAG}") || tag_status=$?
	case "${tag_status}" in
	0)
		RESOLVED_COMMIT="${commit}"
		;;
	1)
		error "Failed to resolve tag ${RESOLVED_TAG} to commit SHA: tag not found."
		return 1
		;;
	2)
		error "Failed to resolve tag ${RESOLVED_TAG}: ${GIT_REMOTE_ERROR}"
		return 1
		;;
	3)
		error "Failed to resolve tag ${RESOLVED_TAG}: malformed response (${GIT_REMOTE_ERROR:-invalid response})."
		return 1
		;;
	*)
		error "Failed to resolve tag ${RESOLVED_TAG} to commit SHA."
		return 1
		;;
	esac
	if [[ -z "${RESOLVED_COMMIT}" ]]; then
		error "Failed to resolve tag ${RESOLVED_TAG} to commit SHA."
		return 1
	fi

	SELECTED_VERSION="latest (${RESOLVED_TAG})"
	return 0
}

# Optional provider: GitHub releases/latest REST API. Requires curl. Never
# silently falls back to the Git provider when explicitly selected.
resolve_latest_release_github() {
	info "Resolving latest release from GitHub API (provider: github)..."
	if ! have_cmd curl; then
		error "Release provider 'github' requires curl. Install curl or use the default provider: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	local body_file http_status rc=0 api_message tag draft prerelease
	local curl_args
	body_file=$(mktemp)
	curl_args=(-sS -o "${body_file}" -w '%{http_code}'
		-H "Accept: application/vnd.github+json"
		--connect-timeout "${HTTP_CONNECT_TIMEOUT:-10}"
		--max-time "${HTTP_MAX_TIME:-30}")
	if [[ -n "${GITHUB_TOKEN:-}" ]]; then
		curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
	fi

	http_status=$(curl "${curl_args[@]}" "${GITHUB_LATEST_RELEASE_URL}" 2>/dev/null) || rc=$?
	if [[ ${rc} -ne 0 ]]; then
		rm -f "${body_file}"
		error "Failed to fetch latest release from GitHub API (transport error, exit ${rc}). Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	if [[ "${http_status}" == "403" || "${http_status}" == "429" ]]; then
		api_message=$(jq -r '.message // empty' "${body_file}" 2>/dev/null || true)
		rm -f "${body_file}"
		error "GitHub API rate limit or access restriction (HTTP ${http_status})${api_message:+: ${api_message}}. Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	if [[ "${http_status}" != "200" ]]; then
		rm -f "${body_file}"
		error "GitHub API returned HTTP ${http_status} for releases/latest. Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	if ! jq -e 'type == "object"' "${body_file}" >/dev/null 2>&1; then
		rm -f "${body_file}"
		error "Malformed JSON response from GitHub API: expected a release object. Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	if ! jq -e 'has("tag_name") and has("draft") and has("prerelease")' "${body_file}" >/dev/null 2>&1; then
		rm -f "${body_file}"
		error "GitHub API release object is missing required fields (tag_name, draft, prerelease). Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	if ! jq -e '((.tag_name | type) == "string") and ((.draft | type) == "boolean") and ((.prerelease | type) == "boolean")' "${body_file}" >/dev/null 2>&1; then
		rm -f "${body_file}"
		error "GitHub API release object has invalid field types (tag_name string, draft boolean, prerelease boolean). Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	tag=$(jq -r '.tag_name' "${body_file}" 2>/dev/null || true)
	draft=$(jq -r '.draft' "${body_file}" 2>/dev/null || true)
	prerelease=$(jq -r '.prerelease' "${body_file}" 2>/dev/null || true)
	rm -f "${body_file}"

	if [[ "${draft}" == "true" || "${prerelease}" == "true" ]]; then
		error "GitHub latest release '${tag}' is a draft or prerelease; refusing. Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi
	if [[ ! "${tag}" =~ ^b[0-9]+$ ]]; then
		error "GitHub API returned an invalid release tag_name '${tag}'. Expected a bNNNN tag. Use the Git provider instead: --release-provider git (or LLAMA_RELEASE_PROVIDER=git)."
		return 1
	fi

	RESOLVED_TAG="${tag}"
	RESOLVED_COMMIT=$(latest_release_has_sha "${RESOLVED_TAG}" || true)
	if [[ -z "${RESOLVED_COMMIT}" ]]; then
		error "Failed to resolve tag ${RESOLVED_TAG} to commit SHA."
		return 1
	fi

	SELECTED_VERSION="latest (${RESOLVED_TAG})"
	return 0
}

# Shared tag-to-commit resolution (lightweight and annotated tags).
latest_release_has_sha() {
	resolve_tag_ref "$1"
}

resolve_nightly() {
	info "Resolving nightly (default branch HEAD)..."
	local status=0
	remote_ls_remote "HEAD" || status=$?
	case "${status}" in
	0) ;;
	1)
		error "Failed to resolve default branch HEAD: no matching HEAD reference."
		return 1
		;;
	2)
		error "Failed to resolve default branch HEAD: ${GIT_REMOTE_ERROR}"
		return 2
		;;
	3)
		error "Failed to resolve default branch HEAD: malformed response (${GIT_REMOTE_ERROR:-invalid response})."
		return 3
		;;
	*)
		error "Failed to resolve default branch HEAD: unknown status ${status}."
		return 1
		;;
	esac

	local commit
	commit=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk '$2 == "HEAD" { print $1; exit }')
	if [[ -z "${commit}" ]]; then
		error "Failed to resolve default branch HEAD (no matching HEAD reference)."
		return 1
	fi
	RESOLVED_COMMIT="${commit}"
	RESOLVED_TAG=""
	SELECTED_VERSION="nightly"
	return 0
}

# Validate a tag or branch name supplied after a qualified ref prefix.
validate_ref_name() {
	local name="$1"
	[[ -n "${name}" ]] || return 1
	case "${name}" in
	"@" | *[[:space:]]* | *..* | *'~'* | *'^'* | *':'* | *'?'* | *'*'* | *'['* | *\\* | *'@{'*)
		return 1
		;;
	esac
	if [[ "${name}" == /* || "${name}" == */ || "${name}" == *//* || "${name}" == .* || "${name}" == */.* || "${name}" == *.lock || "${name}" == *. ]]; then
		return 1
	fi
	return 0
}

resolve_ref() {
	local ref="$1"
	local stripped="${ref}"
	local qualified_tag=false qualified_branch=false
	case "${ref}" in
	refs/tags/*)
		qualified_tag=true
		stripped="${ref#refs/tags/}"
		if ! validate_ref_name "${stripped}"; then
			error "Malformed qualified reference '${ref}'."
			return 1
		fi
		;;
	refs/heads/*)
		qualified_branch=true
		stripped="${ref#refs/heads/}"
		if ! validate_ref_name "${stripped}"; then
			error "Malformed qualified reference '${ref}'."
			return 1
		fi
		;;
	esac

	info "Resolving explicit reference: ${ref}"
	GIT_REMOTE_ERROR=""

	# Exact 40-character commit SHA: verify exact object identity directly.
	if [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]; then
		local exact_commit
		if resolve_commit_sha "${ref}" >/dev/null; then
			exact_commit="${COMMIT_RESOLUTION_RESULT}"
			RESOLVED_COMMIT="${exact_commit}"
			RESOLVED_TAG=""
			SELECTED_VERSION="ref (${ref})"
			return 0
		fi
		return 1
	fi

	# Capture network failures across subshells (GIT_ERROR_FILE).
	local err_file tag_commit="" branch_commit=""
	local tag_rc=0 branch_rc=0
	err_file=$(mktemp)

	if [[ "${qualified_branch}" == "true" ]]; then
		branch_commit=$(GIT_ERROR_FILE="${err_file}" resolve_branch_ref "${stripped}") || branch_rc=$?
	elif [[ "${qualified_tag}" == "true" ]]; then
		tag_commit=$(GIT_ERROR_FILE="${err_file}" resolve_tag_ref "${stripped}") || tag_rc=$?
	else
		tag_commit=$(GIT_ERROR_FILE="${err_file}" resolve_tag_ref "${stripped}") || tag_rc=$?
		branch_commit=$(GIT_ERROR_FILE="${err_file}" resolve_branch_ref "${stripped}") || branch_rc=$?
	fi

	if [[ -s "${err_file}" ]]; then
		GIT_REMOTE_ERROR=$(cat "${err_file}")
	fi
	rm -f "${err_file}"

	# TRANSPORT_ERROR (2) or INVALID_RESPONSE (3) in either namespace query fails the resolution.
	if [[ ${tag_rc} -ge 2 || ${branch_rc} -ge 2 ]]; then
		error "Remote repository unavailable or network failure while resolving '${ref}': ${GIT_REMOTE_ERROR:-unknown network error}"
		return 1
	fi

	if [[ -n "${tag_commit}" && -n "${branch_commit}" ]]; then
		error "Ambiguous reference '${ref}': exists as both a branch and a tag. Use an explicit ref (refs/heads/${ref} or refs/tags/${ref}) or a commit SHA."
		return 1
	fi

	if [[ -n "${tag_commit}" ]]; then
		RESOLVED_COMMIT="${tag_commit}"
		RESOLVED_TAG="${stripped}"
		SELECTED_VERSION="ref (${ref})"
		return 0
	fi

	if [[ -n "${branch_commit}" ]]; then
		RESOLVED_COMMIT="${branch_commit}"
		RESOLVED_TAG=""
		SELECTED_VERSION="ref (${ref})"
		return 0
	fi

	# Try as commit SHA (full or abbreviated)
	if [[ "${ref}" =~ ^[0-9a-f]{7,40}$ ]]; then
		local commit
		COMMIT_RESOLUTION_RESULT=""
		if resolve_commit_sha "${ref}" >/dev/null; then
			commit="${COMMIT_RESOLUTION_RESULT}"
			RESOLVED_COMMIT="${commit}"
			RESOLVED_TAG="" # Explicit SHA has no associated release tag unless resolved via one
			SELECTED_VERSION="ref (${ref})"
			return 0
		fi
	fi

	error "Failed to resolve reference: ${ref}. Check that the tag, branch, or commit exists."
	return 1
}

# Resolve tag reference (lightweight or annotated) using remote_ls_remote
resolve_tag_ref() {
	local tag="$1"
	local status=0
	remote_ls_remote "refs/tags/${tag}" "refs/tags/${tag}^{}" || status=$?
	case "${status}" in
	0) ;;
	1) return 1 ;;
	2) return 2 ;;
	3) return 3 ;;
	*) return 3 ;;
	esac

	local base_ref="refs/tags/${tag}"
	local peeled_ref="refs/tags/${tag}^{}"

	local base_sha peeled_sha
	base_sha=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk -v r="${base_ref}" '$2 == r { print $1; exit }')
	peeled_sha=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk -v r="${peeled_ref}" '$2 == r { print $1; exit }')

	# If peeled reference exists but base reference does not, reject malformed response
	if [[ -n "${peeled_sha}" && -z "${base_sha}" ]]; then
		GIT_REMOTE_ERROR="Malformed response: peeled reference '${peeled_ref}' without base reference '${base_ref}'."
		return 3
	fi

	# If no references match, not found
	if [[ -z "${base_sha}" && -z "${peeled_sha}" ]]; then
		return 1
	fi

	# If a peeled reference exists, return its SHA (annotated tag resolved to peeled commit)
	if [[ -n "${peeled_sha}" ]]; then
		info "Resolved annotated tag ${tag} to commit ${peeled_sha}"
		echo "${peeled_sha}"
		return 0
	fi

	# Lightweight tag: return the base SHA
	info "Resolved lightweight tag ${tag} to commit ${base_sha}"
	echo "${base_sha}"
	return 0
}

# Resolve branch reference using remote_ls_remote
resolve_branch_ref() {
	local branch="$1"
	local status=0
	remote_ls_remote "refs/heads/${branch}" || status=$?
	case "${status}" in
	0) ;;
	1) return 1 ;;
	2) return 2 ;;
	3) return 3 ;;
	*) return 3 ;;
	esac

	local ref="refs/heads/${branch}"
	local sha
	sha=$(printf '%s\n' "${REMOTE_LS_OUT}" | awk -v r="${ref}" '$2 == r { print $1; exit }')
	if [[ -z "${sha}" ]]; then
		return 1
	fi
	info "Resolved branch ${branch} to commit ${sha}"
	echo "${sha}"
	return 0
}

# Resolve commit SHA (full or abbreviated) using native Git operations
resolve_commit_sha() {
	local sha="$1"
	local resolved=""
	COMMIT_RESOLUTION_RESULT=""

	# Full SHA (40 hex chars) - verify it's a commit object
	if [[ "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
		verify_commit_object "${sha}" >/dev/null || return 1
		resolved="${COMMIT_RESOLUTION_RESULT}"
		if [[ -n "${resolved}" ]]; then
			COMMIT_RESOLUTION_RESULT="${resolved}"
			info "Verified full commit SHA ${sha}"
			echo "${resolved}"
			return 0
		fi
		return 1
	fi

	# Abbreviated SHA (7-39 hex chars) - requires local repository
	if [[ "${sha}" =~ ^[0-9a-f]{7,39}$ ]]; then
		if [[ -z "${SOURCE_DIR:-}" ]]; then
			error "Cannot verify commit '${sha}': no local source repository configured (empty response for commit lookup)."
			return 1
		fi

		if [[ "${DRY_RUN}" == "true" ]]; then
			# Dry-run: only attempt local resolution if source repo exists
			if [[ -d "${SOURCE_DIR}/.git" ]]; then
				resolved=$(resolve_abbrev_local "${sha}" || true)
				if [[ -n "${resolved}" ]]; then
					COMMIT_RESOLUTION_RESULT="${resolved}"
					info "Resolved abbreviated SHA ${sha} to ${resolved} (local)"
					echo "${resolved}"
					return 0
				fi
			fi
			warn "Cannot resolve abbreviated SHA ${sha} in dry-run: requires local repository objects. Run without --dry-run to fetch, or provide the full 40-character commit SHA."
			return 1
		fi

		# Real build: ensure source repo is prepared, then resolve
		if ! prepare_source_repo; then
			error "Failed to prepare source repository for commit resolution"
			return 1
		fi

		resolved=$(resolve_abbrev_local "${sha}" || true)
		if [[ -n "${resolved}" ]]; then
			COMMIT_RESOLUTION_RESULT="${resolved}"
			info "Resolved abbreviated SHA ${sha} to ${resolved}"
			echo "${resolved}"
			return 0
		fi

		error "Ambiguous or unknown abbreviated SHA: ${sha}. Provide more characters or the full commit SHA."
		return 1
	fi

	error "Malformed commit SHA '${sha}': expected 7-40 lowercase hexadecimal characters."
	return 1
}

# Verify a full 40-char SHA is a commit object
verify_commit_object() {
	local sha="$1"
	local local_rc=0
	COMMIT_RESOLUTION_RESULT=""

	if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
		error "Malformed commit SHA '${sha}': expected exactly 40 lowercase hexadecimal characters."
		return 1
	fi

	# First try local repository if available
	if [[ -d "${SOURCE_DIR}/.git" ]]; then
		verify_local_commit_exact "${sha}" || local_rc=$?
		if [[ ${local_rc} -eq 0 ]]; then
			COMMIT_RESOLUTION_RESULT="${sha}"
			echo "${sha}"
			return 0
		fi
		if [[ ${local_rc} -eq 2 ]]; then
			error "Requested object ${sha} exists locally but is not a commit."
			return 1
		fi
	fi

	if [[ "${DRY_RUN}" == "true" ]]; then
		# Dry-run: report remote advertisement separately from local verification.
		local advertised_rc=0
		remote_sha_advertised "${sha}" || advertised_rc=$?
		case "${advertised_rc}" in
		0)
			info "Commit ${sha} is advertised by remote refs but not locally verified (advertisement is not object verification; dry-run performs no fetch)."
			;;
		1)
			info "Commit ${sha} is not locally verified and not advertised by remote refs (dry-run performs no fetch)."
			;;
		2)
			error "Object ${sha} is an annotated tag object, not a commit SHA. Resolve the tag or use the peeled commit SHA."
			;;
		*)
			error "Commit ${sha} is not locally verified and remote advertisement could not be checked: ${GIT_REMOTE_ERROR:-remote query failed}."
			;;
		esac
		return 1
	fi

	if ! prepare_source_repo; then
		return 1
	fi
	local_rc=0
	verify_local_commit_exact "${sha}" || local_rc=$?
	if [[ ${local_rc} -eq 0 ]]; then
		COMMIT_RESOLUTION_RESULT="${sha}"
		echo "${sha}"
		return 0
	fi
	if [[ ${local_rc} -eq 2 ]]; then
		error "Requested object ${sha} exists locally but is not a commit."
		return 1
	fi

	# Attempt bounded exact-SHA fetch; refusal must not substitute another commit.
	if ! fetch_commit_object "${sha}"; then
		error "Failed to fetch exact commit ${sha}: the remote server refused the exact-SHA fetch or the commit is unavailable. No substitute commit was selected. Provide an accessible commit SHA, tag, or branch."
		return 1
	fi

	local_rc=0
	verify_local_commit_exact "${sha}" || local_rc=$?
	if [[ ${local_rc} -eq 0 ]]; then
		COMMIT_RESOLUTION_RESULT="${sha}"
		echo "${sha}"
		return 0
	fi
	if [[ ${local_rc} -eq 2 ]]; then
		error "Fetched object ${sha} is not a commit."
		return 1
	fi
	error "Fetched object identity mismatch: requested exact commit ${sha} was not verified locally after fetch."
	return 1
}

# Resolve abbreviated SHA against local Git objects
resolve_abbrev_local() {
	local abbrev="$1"
	local resolved=""

	# Use git rev-parse with --verify to ensure it's unambiguous and a commit
	resolved=$(git -C "${SOURCE_DIR}" rev-parse --verify "${abbrev}^{commit}" 2>/dev/null || true)
	if [[ -n "${resolved}" && "${resolved}" =~ ^[0-9a-f]{40}$ ]]; then
		echo "${resolved}"
		return 0
	fi
	return 1
}

# True when the source repository is shallow
is_shallow_repo() {
	[[ -d "${SOURCE_DIR}/.git" ]] || return 1
	[[ "$(git -C "${SOURCE_DIR}" rev-parse --is-shallow-repository 2>/dev/null || echo false)" == "true" ]]
}

# Fetch a single commit object (bounded network operation)
fetch_commit_object() {
	local sha="$1"
	info "Fetching specific commit object ${sha}..."
	if run_network_git_logged "fetch commit ${sha}" -C "${SOURCE_DIR}" fetch --no-tags origin "${sha}"; then
		return 0
	fi
	return 1
}

# Verify an existing repository origin is the official upstream
verify_source_origin() {
	local remote_url
	remote_url=$(git -C "${SOURCE_DIR}" remote get-url origin 2>/dev/null || echo "")
	if [[ ! "${remote_url}" =~ ggml-org/llama\.cpp ]]; then
		error "Source directory ${SOURCE_DIR} exists but is not the official llama.cpp repository (origin: ${remote_url})."
		return 1
	fi
	return 0
}

# Reject unsafe source directory states without deleting anything.
validate_source_directory() {
	if [[ -e "${SOURCE_DIR}" && ! -d "${SOURCE_DIR}" ]]; then
		error "Source path ${SOURCE_DIR} exists but is not a directory. Refusing to overwrite."
		return 1
	fi
	if [[ -d "${SOURCE_DIR}" && ! -d "${SOURCE_DIR}/.git" ]]; then
		if [[ -n "$(ls -A "${SOURCE_DIR}" 2>/dev/null)" ]]; then
			error "Source directory ${SOURCE_DIR} exists but is not a Git repository and is not empty. Refusing to delete or overwrite it. Move it aside manually and retry."
			return 1
		fi
	fi
	return 0
}

# Prepare source repository (clone or fetch) for real builds
prepare_source_repo() {
	if [[ "${DRY_RUN}" == "true" ]]; then
		return 0
	fi
	if [[ "${SOURCE_REPO_PREPARED}" == "true" ]]; then
		return 0
	fi

	if ! validate_source_directory; then
		return 1
	fi

	if [[ ! -d "${SOURCE_DIR}/.git" ]]; then
		info "Cloning llama.cpp repository for commit resolution..."
		mkdir -p "$(dirname "${SOURCE_DIR}")"
		if ! run_network_git_logged "clone ${UPSTREAM_REPO}" clone "${UPSTREAM_REPO}" "${SOURCE_DIR}"; then
			error "Failed to clone repository from ${UPSTREAM_REPO}."
			return 1
		fi
	else
		# Verify remote origin before any fetch.
		if ! verify_source_origin; then
			return 1
		fi
		info "Fetching updates for commit resolution..."
		if ! run_network_git_logged "fetch origin" -C "${SOURCE_DIR}" fetch origin --tags --prune; then
			error "Failed to fetch repository updates from origin."
			return 1
		fi
	fi

	SOURCE_REPO_PREPARED=true
	return 0
}

# Run a command, appending output to the log and keeping stdout clean.
run_logged() {
	if [[ -n "${LOG_FILE:-}" && -f "${LOG_FILE}" ]]; then
		"$@" 2>&1 | tee -a "${LOG_FILE}" >&2
	else
		"$@" >&2
	fi
}

# ============================================================================
# Source management
# ============================================================================
manage_source() {
	info "Managing source repository at ${SOURCE_DIR}"

	# Validate source directory state (never delete non-empty invalid dirs)
	if ! validate_source_directory; then
		return 1
	fi

	if [[ ! -d "${SOURCE_DIR}/.git" ]]; then
		info "Cloning llama.cpp repository..."
		if [[ "${DRY_RUN}" == "true" ]]; then
			info "[DRY-RUN] Would clone: git clone ${UPSTREAM_REPO} ${SOURCE_DIR}"
			return
		fi
		mkdir -p "$(dirname "${SOURCE_DIR}")"
		if ! run_network_git_logged "clone ${UPSTREAM_REPO}" clone "${UPSTREAM_REPO}" "${SOURCE_DIR}"; then
			die "Failed to clone repository from ${UPSTREAM_REPO}."
		fi
	else
		# Verify remote origin matches upstream
		if ! verify_source_origin; then
			die "Source directory ${SOURCE_DIR} exists but is not the official llama.cpp repository."
		fi
		info "Repository exists, fetching updates..."
		if [[ "${DRY_RUN}" == "true" ]]; then
			info "[DRY-RUN] Would fetch: git -C ${SOURCE_DIR} fetch origin --tags --prune"
			return
		fi
		# Skip fetch if already prepared during commit resolution.
		if [[ "${SOURCE_REPO_PREPARED}" != "true" ]]; then
			if ! run_network_git_logged "fetch origin" -C "${SOURCE_DIR}" fetch origin --tags --prune; then
				die "Failed to fetch repository updates from origin."
			fi
			SOURCE_REPO_PREPARED=true
		fi
	fi

	# Ensure requested commit is available (may need fetch in shallow repos).
	if [[ "${DRY_RUN}" == "false" ]]; then
		if ! git -C "${SOURCE_DIR}" rev-parse --verify "${RESOLVED_COMMIT}^{commit}" >/dev/null 2>&1; then
			# Try bounded single-commit fetch.
			if ! fetch_commit_object "${RESOLVED_COMMIT}"; then
				if is_shallow_repo; then
					die "Requested commit ${RESOLVED_COMMIT} is not available in the shallow source repository. Insufficient shallow history. Run: git -C ${SOURCE_DIR} fetch --unshallow origin"
				else
					die "Requested commit ${RESOLVED_COMMIT} is not available locally and could not be fetched."
				fi
			fi
		fi

		if [[ -n "$(git -C "${SOURCE_DIR}" status --porcelain 2>/dev/null)" ]]; then
			die "Local modifications or untracked files detected in source repository at ${SOURCE_DIR}. Unexpected changes are rejected. Commit, stash, or clean changes manually."
		fi

		if ! run_logged git -C "${SOURCE_DIR}" checkout --detach "${RESOLVED_COMMIT}"; then
			die "Failed to checkout commit ${RESOLVED_COMMIT}."
		fi
	fi
}

# ============================================================================
# Build configuration
# ============================================================================
option_defined() {
	# Match option() only at start of line (optional leading whitespace).
	# Commented lines like "# option(...)" do not match because '#' is not whitespace.
	grep -qE "^[[:space:]]*option[[:space:]]*\([[:space:]]*$1([[:space:]]|$)" \
		"${SOURCE_DIR}/CMakeLists.txt" "${SOURCE_DIR}/ggml/CMakeLists.txt" 2>/dev/null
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

	# Set effective compiler paths for CMake
	if [[ -n "${EFFECTIVE_CC_PATH:-}" ]]; then
		cmake_args+=(-DCMAKE_C_COMPILER="${EFFECTIVE_CC_PATH}")
		info "Setting CMAKE_C_COMPILER to: ${EFFECTIVE_CC_PATH}"
	fi
	if [[ -n "${EFFECTIVE_CXX_PATH:-}" ]]; then
		cmake_args+=(-DCMAKE_CXX_COMPILER="${EFFECTIVE_CXX_PATH}")
		info "Setting CMAKE_CXX_COMPILER to: ${EFFECTIVE_CXX_PATH}"
	fi
	if [[ "${SELECTED_BACKEND}" == "cuda" ]]; then
		if [[ -n "${EFFECTIVE_CUDACXX_PATH:-}" ]]; then
			cmake_args+=(-DCMAKE_CUDA_COMPILER="${EFFECTIVE_CUDACXX_PATH}")
			info "Setting CMAKE_CUDA_COMPILER to: ${EFFECTIVE_CUDACXX_PATH}"
		fi
		if [[ -n "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" ]]; then
			cmake_args+=(-DCMAKE_CUDA_HOST_COMPILER="${EFFECTIVE_CUDAHOSTCXX_PATH}")
			info "Setting CMAKE_CUDA_HOST_COMPILER to: ${EFFECTIVE_CUDAHOSTCXX_PATH}"
		fi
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
		if [[ ! "${cuda_arch}" =~ ^[0-9]{2}$ ]]; then
			die "Invalid CUDA architecture detected or provided: '${cuda_arch}'. Must be two-digit compute capability."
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
	# Explicit override takes precedence
	if [[ -n "${LLAMA_CUDA_ARCH:-}" ]]; then
		local arch="${LLAMA_CUDA_ARCH}"
		if [[ "${arch}" =~ ^[0-9]{2}$ ]] && [[ ${arch} -ge 50 && ${arch} -le 99 ]]; then
			info "Using explicit CUDA architecture from LLAMA_CUDA_ARCH: ${arch}"
			echo "${arch}"
			return 0
		else
			die "Invalid LLAMA_CUDA_ARCH value: ${arch}. Must be two-digit compute capability (e.g., 86)."
		fi
	fi

	# Try to query actual GPU compute capability
	if have_cmd nvidia-smi; then
		local cc
		# nvidia-smi --query-gpu=compute_cap --format=csv,noheader returns e.g. "8.6"
		cc=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1 | tr -d '.')
		if [[ -n "${cc}" && "${cc}" =~ ^[0-9]{2}$ ]]; then
			info "Detected GPU compute capability: ${cc}"
			echo "${cc}"
			return 0
		fi

		# Fallback: try nvidia-smi --query-gpu=name and map known names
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

	# Unknown GPU - require explicit override
	die "Unknown NVIDIA GPU. Automatic CUDA architecture detection failed. Set LLAMA_CUDA_ARCH explicitly (e.g., export LLAMA_CUDA_ARCH=86) or ensure nvidia-smi reports compute capability."
}

compute_build_fingerprint() {
	if [[ "${RESOLVED_COMMIT:-}" == "COMMIT_SHA_PENDING" ]]; then
		BUILD_FINGERPRINT=""
		BUILD_ID=""
		info "Build fingerprint: <unresolved: version resolution failed>"
		return 0
	fi

	local fingerprint_data=""
	fingerprint_data+="${RESOLVED_COMMIT}|"
	fingerprint_data+="${PLATFORM_OS}|"
	fingerprint_data+="${PLATFORM_ARCH}|"
	fingerprint_data+="${SELECTED_BACKEND}|"
	fingerprint_data+="${BUILD_CMAKE_ARGS[*]}|"

	# Include effective toolchain in fingerprint
	local toolchain_data=""
	toolchain_data+="CC=${EFFECTIVE_CC_PATH:-}${EFFECTIVE_CC_VERSION:+:${EFFECTIVE_CC_VERSION}}|"
	toolchain_data+="CXX=${EFFECTIVE_CXX_PATH:-}${EFFECTIVE_CXX_VERSION:+:${EFFECTIVE_CXX_VERSION}}|"
	if [[ "${SELECTED_BACKEND}" == "cuda" ]]; then
		toolchain_data+="CUDACXX=${EFFECTIVE_CUDACXX_PATH:-}${EFFECTIVE_CUDACXX_VERSION:+:${EFFECTIVE_CUDACXX_VERSION}}|"
		toolchain_data+="CUDAHOSTCXX=${EFFECTIVE_CUDAHOSTCXX_PATH:-}${EFFECTIVE_CUDAHOSTCXX_VERSION:+:${EFFECTIVE_CUDAHOSTCXX_VERSION}}|"
	fi
	fingerprint_data+="${toolchain_data}"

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
# CMake cache property extraction helper
# ============================================================================
# Extract a single property value from CMakeCache.txt.
# Returns empty string if property is absent (not an error).
# Preserves file access failures and malformed lines as errors.
get_cmake_cache_property() {
	local cache_file="$1"
	local property_name="$2"

	[[ -f "${cache_file}" ]] || {
		error "CMake cache not found at ${cache_file}"
		return 1
	}

	# Use awk to match exact property name and extract value after first '='
	# Handles STRING, FILEPATH, and other cache entry types.
	# Preserves spaces and embedded equals signs in the value.
	awk -F'=' -v prop="${property_name}" '
		$1 == prop || index($1, prop ":") == 1 {
			# Reconstruct value from all fields after the first
			for (i = 2; i <= NF; i++) {
				if (i > 2) printf "=";
				printf "%s", $i;
			}
			print "";
			found = 1;
			exit;
		}
		END {
			if (!found) exit 0;
		}
	' "${cache_file}"
}

# ============================================================================
# Build execution
# ============================================================================
toolchain_matches_cmake_cache() {
	local build_dir="$1"
	local cache_file="${build_dir}/CMakeCache.txt"

	[[ -f "${cache_file}" ]] || return 1

	# Extract CMake-detected compilers (always required)
	local cache_cc cache_cxx
	cache_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_C_COMPILER") || return 1
	cache_cxx=$(get_cmake_cache_property "${cache_file}" "CMAKE_CXX_COMPILER") || return 1

	if [[ -n "${EFFECTIVE_CC_PATH:-}" && "${cache_cc}" != "${EFFECTIVE_CC_PATH}" ]]; then
		return 1
	fi

	if [[ -n "${EFFECTIVE_CXX_PATH:-}" && "${cache_cxx}" != "${EFFECTIVE_CXX_PATH}" ]]; then
		return 1
	fi

	# CUDA-specific validation only for CUDA backend
	if [[ "${SELECTED_BACKEND}" == "cuda" ]]; then
		local cache_cuda_cc cache_cuda_host_cc
		cache_cuda_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_CUDA_COMPILER") || return 1
		cache_cuda_host_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_CUDA_HOST_COMPILER") || return 1

		if [[ -n "${EFFECTIVE_CUDACXX_PATH:-}" && "${cache_cuda_cc}" != "${EFFECTIVE_CUDACXX_PATH}" ]]; then
			return 1
		fi
		if [[ -n "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" && "${cache_cuda_host_cc}" != "${EFFECTIVE_CUDAHOSTCXX_PATH}" ]]; then
			return 1
		fi

		# CUDA backend requires CUDA compiler properties to be present
		[[ -n "${cache_cuda_cc}" ]] || return 1
		# CUDA host compiler is required when explicitly requested
		if [[ -n "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" ]]; then
			[[ -n "${cache_cuda_host_cc}" ]] || return 1
		fi
	fi

	return 0
}

verify_toolchain_match() {
	local build_dir="$1"
	local cache_file="${build_dir}/CMakeCache.txt"

	if [[ ! -f "${cache_file}" ]]; then
		die "CMake cache not found at ${cache_file}. Configuration may have failed."
	fi

	# Extract CMake-detected compilers (always required)
	local cache_cc cache_cxx
	cache_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_C_COMPILER") || die "Failed to read CMAKE_C_COMPILER from CMake cache"
	cache_cxx=$(get_cmake_cache_property "${cache_file}" "CMAKE_CXX_COMPILER") || die "Failed to read CMAKE_CXX_COMPILER from CMake cache"

	local mismatch=false

	if [[ -n "${EFFECTIVE_CC_PATH:-}" && "${cache_cc}" != "${EFFECTIVE_CC_PATH}" ]]; then
		error "CMake C compiler mismatch (backend=${SELECTED_BACKEND}): expected ${EFFECTIVE_CC_PATH}, got ${cache_cc:-<missing>}"
		mismatch=true
	fi

	if [[ -n "${EFFECTIVE_CXX_PATH:-}" && "${cache_cxx}" != "${EFFECTIVE_CXX_PATH}" ]]; then
		error "CMake C++ compiler mismatch (backend=${SELECTED_BACKEND}): expected ${EFFECTIVE_CXX_PATH}, got ${cache_cxx:-<missing>}"
		mismatch=true
	fi

	# Reject missing required C/C++ compiler properties
	if [[ -n "${EFFECTIVE_CC_PATH:-}" && -z "${cache_cc}" ]]; then
		error "CMake C compiler property missing from cache (backend=${SELECTED_BACKEND}): expected ${EFFECTIVE_CC_PATH}"
		mismatch=true
	fi
	if [[ -n "${EFFECTIVE_CXX_PATH:-}" && -z "${cache_cxx}" ]]; then
		error "CMake C++ compiler property missing from cache (backend=${SELECTED_BACKEND}): expected ${EFFECTIVE_CXX_PATH}"
		mismatch=true
	fi

	# CUDA-specific validation only for CUDA backend
	if [[ "${SELECTED_BACKEND}" == "cuda" ]]; then
		local cache_cuda_cc cache_cuda_host_cc
		cache_cuda_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_CUDA_COMPILER") || die "Failed to read CMAKE_CUDA_COMPILER from CMake cache"
		cache_cuda_host_cc=$(get_cmake_cache_property "${cache_file}" "CMAKE_CUDA_HOST_COMPILER") || die "Failed to read CMAKE_CUDA_HOST_COMPILER from CMake cache"

		if [[ -n "${EFFECTIVE_CUDACXX_PATH:-}" && "${cache_cuda_cc}" != "${EFFECTIVE_CUDACXX_PATH}" ]]; then
			error "CMake CUDA compiler mismatch: expected ${EFFECTIVE_CUDACXX_PATH}, got ${cache_cuda_cc:-<missing>}"
			mismatch=true
		fi
		if [[ -n "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" && "${cache_cuda_host_cc}" != "${EFFECTIVE_CUDAHOSTCXX_PATH}" ]]; then
			error "CMake CUDA host compiler mismatch: expected ${EFFECTIVE_CUDAHOSTCXX_PATH}, got ${cache_cuda_host_cc:-<missing>}"
			mismatch=true
		fi

		# Reject missing required CUDA compiler properties
		if [[ -n "${EFFECTIVE_CUDACXX_PATH:-}" && -z "${cache_cuda_cc}" ]]; then
			error "CMake CUDA compiler property missing from cache: expected ${EFFECTIVE_CUDACXX_PATH}"
			mismatch=true
		fi
		if [[ -n "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" && -z "${cache_cuda_host_cc}" ]]; then
			error "CMake CUDA host compiler property missing from cache: expected ${EFFECTIVE_CUDAHOSTCXX_PATH}"
			mismatch=true
		fi
	fi

	if [[ "${mismatch}" == "true" ]]; then
		die "CMake configured with different toolchain than requested. Aborting build."
	fi

	info "CMake toolchain verification passed (backend=${SELECTED_BACKEND})"
	return 0
}

# ============================================================================
# Build execution
# ============================================================================
validate_existing_artifact() {
	local artifact_kind="$1"
	local artifact_dir="$2"
	local binary="$3"
	local metadata_file="$4"

	if [[ ! -e "${binary}" ]]; then
		error "Missing executable for ${artifact_kind} at ${binary} (artifact: ${artifact_dir})"
		return 1
	fi
	if [[ ! -f "${binary}" ]]; then
		error "Executable path is not a regular file for ${artifact_kind}: ${binary}"
		return 1
	fi
	if [[ ! -x "${binary}" ]]; then
		error "Invalid executable permissions for ${artifact_kind}: ${binary}"
		return 1
	fi
	if [[ ! -e "${metadata_file}" ]]; then
		error "Missing metadata for ${artifact_kind} at ${metadata_file}"
		return 1
	fi
	if [[ ! -f "${metadata_file}" ]]; then
		error "Metadata path is not a regular file for ${artifact_kind}: ${metadata_file}"
		return 1
	fi
	if ! jq -e . "${metadata_file}" >/dev/null 2>&1; then
		error "Invalid JSON metadata for ${artifact_kind} at ${metadata_file}"
		return 1
	fi

	local stored_schema
	stored_schema=$(jq -r '.schema_version // ""' "${metadata_file}" 2>/dev/null || true)
	if [[ -z "${stored_schema}" ]]; then
		error "Missing schema_version in metadata for ${artifact_kind} at ${metadata_file}"
		return 1
	fi
	if [[ "${stored_schema}" != "${BUILD_SCHEMA_VERSION}" ]]; then
		error "Unsupported metadata schema_version '${stored_schema}' for ${artifact_kind} at ${metadata_file}; expected ${BUILD_SCHEMA_VERSION}"
		return 1
	fi

	local stored_status
	stored_status=$(jq -r '.validation_status // ""' "${metadata_file}" 2>/dev/null || true)
	if [[ "${stored_status}" != "BUILD_VERIFIED" ]]; then
		error "Unexpected validation_status '${stored_status:-<missing>}' for ${artifact_kind} at ${metadata_file}; expected BUILD_VERIFIED"
		return 1
	fi

	local stored_commit
	stored_commit=$(jq -r '.resolved_commit_sha // ""' "${metadata_file}" 2>/dev/null || true)
	if [[ "${stored_commit}" != "${RESOLVED_COMMIT:-}" ]]; then
		error "Resolved commit mismatch in ${metadata_file}: expected '${RESOLVED_COMMIT:-}', got '${stored_commit}'"
		return 1
	fi

	local stored_fingerprint
	stored_fingerprint=$(jq -r '.build_configuration_fingerprint // ""' "${metadata_file}" 2>/dev/null || true)
	if [[ "${stored_fingerprint}" != "${BUILD_FINGERPRINT}" ]]; then
		error "Build fingerprint mismatch in ${metadata_file}: expected '${BUILD_FINGERPRINT}', got '${stored_fingerprint}'"
		return 1
	fi

	local stored_sha256
	stored_sha256=$(jq -r '.binary_sha256 // ""' "${metadata_file}" 2>/dev/null || true)
	if [[ -z "${stored_sha256}" ]]; then
		error "Missing binary_sha256 in metadata at ${metadata_file}"
		return 1
	fi
	if [[ ! "${stored_sha256}" =~ ^[0-9a-fA-F]{64}$ ]]; then
		error "Malformed stored binary_sha256 in metadata at ${metadata_file}: ${stored_sha256}"
		return 1
	fi

	local actual_sha256
	if ! actual_sha256=$(sha256_file "${binary}" 2>/dev/null); then
		error "Failed to calculate SHA256 for ${binary}"
		return 1
	fi
	if [[ -z "${actual_sha256}" ]]; then
		error "Failed to calculate SHA256 for ${binary} (empty result)"
		return 1
	fi
	if [[ "${actual_sha256}" != "${stored_sha256}" ]]; then
		error "Binary SHA256 mismatch for ${binary}: expected ${stored_sha256}, actual ${actual_sha256}"
		return 1
	fi

	# Execute only after integrity checks pass.
	if ! "${binary}" --version >/dev/null 2>&1; then
		error "Binary ${binary} --version failed"
		return 1
	fi
	if ! "${binary}" --help >/dev/null 2>&1; then
		error "Binary ${binary} --help failed"
		return 1
	fi

	return 0
}

verify_existing_release() {
	local release_dir="$1"
	local metadata_file="${release_dir}/metadata.json"
	local binary="${release_dir}/llama-server"

	if [[ ! -d "${release_dir}" ]]; then
		return 1
	fi

	validate_existing_artifact "release" "${release_dir}" "${binary}" "${metadata_file}"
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

	verify_toolchain_match "${build_dir}"

	info "Building with ${SELECTED_JOBS} jobs..."
	cmake --build "${build_dir}" --config Release -- -j"${SELECTED_JOBS}" 2>&1 | tee -a "${LOG_FILE}"

	# Immediate binary validation (FIX-04)
	local binary="${build_dir}/bin/llama-server"
	if [[ ! -f "${binary}" ]]; then
		binary="${build_dir}/llama-server"
	fi

	if [[ ! -f "${binary}" ]]; then
		die "Build failed: llama-server executable not found in expected output locations in ${build_dir}"
	fi

	if [[ ! -x "${binary}" ]]; then
		die "Build failed: llama-server produced but not executable: ${binary}"
	fi

	stage_release "${build_dir}"
}

verify_existing_build() {
	local build_dir="$1"
	local metadata_file="${build_dir}/metadata.json"
	local binary="${build_dir}/bin/llama-server"

	if [[ ! -d "${build_dir}" ]]; then
		return 1
	fi

	# Do not reuse a configured build directory from a different toolchain.
	if [[ -f "${build_dir}/CMakeCache.txt" ]] && ! toolchain_matches_cmake_cache "${build_dir}"; then
		return 1
	fi

	# Prefer bin/llama-server but support root fallback as stage_release does.
	if [[ ! -f "${binary}" && -f "${build_dir}/llama-server" ]]; then
		binary="${build_dir}/llama-server"
	fi

	validate_existing_artifact "build" "${build_dir}" "${binary}" "${metadata_file}"
}

# ============================================================================
# Validation
# ============================================================================
validate_build() {
	local target_dir="$1"
	local binary="${target_dir}/llama-server"
	[[ ! -f "${binary}" ]] && binary="${target_dir}/bin/llama-server"

	info "Validating build..."

	if [[ ! -f "${binary}" ]]; then
		error "Binary not found in ${target_dir}"
		return 1
	fi

	if [[ ! -x "${binary}" ]]; then
		error "Binary not executable: ${binary}"
		return 1
	fi

	if ! BINARY_VERSION_OUTPUT=$("${binary}" --version 2>&1); then
		error "llama-server --version failed"
		return 1
	fi
	info "Version output: ${BINARY_VERSION_OUTPUT}"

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
# Global state for publication safety
STAGE_TEMP_DIR=""
RELEASE_BACKUP_DIR=""

stage_release() {
	local build_dir="$1"
	local release_dir="${RELEASES_DIR}/${BUILD_ID}"
	STAGE_TEMP_DIR="${RELEASES_DIR}/.tmp-release-${BUILD_ID}-$$"

	info "Staging release to ${release_dir}"

	if [[ "${DRY_RUN}" == "true" ]]; then
		info "[DRY-RUN] Would stage release to ${release_dir}"
		return
	fi

	rm -rf "${STAGE_TEMP_DIR}"
	mkdir -p "${STAGE_TEMP_DIR}"

	local binary_src="${build_dir}/bin/llama-server"
	if [[ ! -f "${binary_src}" ]]; then
		binary_src="${build_dir}/llama-server"
	fi

	cp "${binary_src}" "${STAGE_TEMP_DIR}/"

	# Validate before publishing
	if ! validate_build "${STAGE_TEMP_DIR}"; then
		error "Validation failed. Release not published."
		rm -rf "${STAGE_TEMP_DIR}"
		STAGE_TEMP_DIR=""
		return 1
	fi

	generate_metadata "${STAGE_TEMP_DIR}/metadata.json"

	# Safe publication (FIX-06)
	if [[ -d "${release_dir}" ]]; then
		if [[ "${FORCE_BUILD}" == "false" ]]; then
			error "Release directory already exists: ${release_dir}. Use --force to overwrite."
			rm -rf "${STAGE_TEMP_DIR}"
			STAGE_TEMP_DIR=""
			return 1
		fi

		# Preserve existing release by moving aside
		RELEASE_BACKUP_DIR="${RELEASES_DIR}/.backup-release-${BUILD_ID}-$$"
		rm -rf "${RELEASE_BACKUP_DIR}"
		info "Preserving existing release at ${RELEASE_BACKUP_DIR}"
		if ! mv "${release_dir}" "${RELEASE_BACKUP_DIR}" 2>/dev/null; then
			error "Failed to preserve existing release. Aborting publication."
			rm -rf "${STAGE_TEMP_DIR}"
			STAGE_TEMP_DIR=""
			return 1
		fi

		# Replacement is not atomic across macOS/Linux for non-empty directories;
		# handle failure by restoring backup.
		if ! mv "${STAGE_TEMP_DIR}" "${release_dir}" 2>/dev/null; then
			error "Publication failed; restoring previous release."
			mv "${RELEASE_BACKUP_DIR}" "${release_dir}" 2>/dev/null || warn "Manual restore required: mv ${RELEASE_BACKUP_DIR} ${release_dir}"
			rm -rf "${STAGE_TEMP_DIR}"
			STAGE_TEMP_DIR=""
			return 1
		fi

		# Success; cleanup backup and temp
		rm -rf "${RELEASE_BACKUP_DIR}"
		RELEASE_BACKUP_DIR=""
		STAGE_TEMP_DIR=""
	else
		if ! mv "${STAGE_TEMP_DIR}" "${release_dir}" 2>/dev/null; then
			error "Publication failed."
			rm -rf "${STAGE_TEMP_DIR}"
			STAGE_TEMP_DIR=""
			return 1
		fi
		STAGE_TEMP_DIR=""
	fi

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
		--arg cc_path "${EFFECTIVE_CC_PATH:-}" \
		--arg cc_version "${EFFECTIVE_CC_VERSION:-}" \
		--arg cxx_path "${EFFECTIVE_CXX_PATH:-}" \
		--arg cxx_version "${EFFECTIVE_CXX_VERSION:-}" \
		--arg cuda_compiler_path "${EFFECTIVE_CUDACXX_PATH:-}" \
		--arg cuda_compiler_version "${EFFECTIVE_CUDACXX_VERSION:-}" \
		--arg cuda_host_compiler_path "${EFFECTIVE_CUDAHOSTCXX_PATH:-}" \
		--arg cuda_host_compiler_version "${EFFECTIVE_CUDAHOSTCXX_VERSION:-}" \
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
			cc_path: $cc_path,
			cc_version: $cc_version,
			cxx_path: $cxx_path,
			cxx_version: $cxx_version,
			cuda_compiler_path: $cuda_compiler_path,
			cuda_compiler_version: $cuda_compiler_version,
			cuda_host_compiler_path: $cuda_host_compiler_path,
			cuda_host_compiler_version: $cuda_host_compiler_version,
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
# ============================================================================
# Locking mechanism (FIX-02)
# ============================================================================
LOCK_TOKEN=""
LOCK_ACQUIRED=false

acquire_lock() {
	local lock_dir="${STATE_DIR}/locks"
	mkdir -p "${lock_dir}"
	LOCK_FILE="${lock_dir}/build.lock"

	local host
	host=$(uname -n 2>/dev/null || hostname 2>/dev/null || echo "unknown")
	LOCK_TOKEN="$$-$(date +%s)-${RANDOM}"

	local start_time
	start_time=$(date +%s)

	while true; do
		if mkdir "${LOCK_FILE}" 2>/dev/null; then
			local tmp_owner="${LOCK_FILE}/.owner-$$"
			printf 'pid=%s\nhost=%s\ntoken=%s\nacquired=%s\n' \
				"$$" "${host}" "${LOCK_TOKEN}" "$(date +%s)" >"${tmp_owner}" 2>/dev/null || {
				rm -rf "${LOCK_FILE}"
				die "Failed to record lock ownership metadata."
			}
			if ! mv "${tmp_owner}" "${LOCK_FILE}/owner" 2>/dev/null; then
				rm -rf "${LOCK_FILE}"
				die "Failed to finalize lock ownership metadata."
			fi
			LOCK_ACQUIRED=true
			info "Lock acquired: ${LOCK_FILE} (owner PID $$)"
			return 0
		fi

		# Inspect existing lock (never remove solely due to age or dead parent PID)
		if [[ -f "${LOCK_FILE}/owner" ]]; then
			local owner_pid owner_host owner_token
			owner_pid=$(sed -n 's/^pid=//p' "${LOCK_FILE}/owner" 2>/dev/null | head -1)
			owner_host=$(sed -n 's/^host=//p' "${LOCK_FILE}/owner" 2>/dev/null | head -1)
			owner_token=$(sed -n 's/^token=//p' "${LOCK_FILE}/owner" 2>/dev/null | head -1)
			# Check for missing or malformed metadata
			if [[ -z "${owner_pid}" || -z "${owner_host}" || -z "${owner_token}" ]]; then
				warn "Lock ownership metadata missing or malformed. Manual removal required if abandoned: rm -rf ${LOCK_FILE}"
			elif [[ "${owner_host}" == "${host}" && -n "${owner_pid}" ]]; then
				if kill -0 "${owner_pid}" 2>/dev/null; then
					info "Lock held by live process PID ${owner_pid}. Waiting..."
				else
					warn "Lock owner PID ${owner_pid} is not running. Active locks never expire solely due to age or dead parent PID. Manual removal required if abandoned: rm -rf ${LOCK_FILE}"
				fi
			else
				warn "Lock owned by host '${owner_host:-unknown}', PID '${owner_pid:-unknown}'. Manual removal required if abandoned: rm -rf ${LOCK_FILE}"
			fi
		else
			warn "Lock ownership metadata missing or malformed. Manual removal required if abandoned: rm -rf ${LOCK_FILE}"
		fi

		local elapsed=$(($(date +%s) - start_time))
		if [[ ${elapsed} -ge ${LOCK_TIMEOUT} ]]; then
			die "Could not acquire lock after ${LOCK_TIMEOUT}s. Another build is in progress. If abandoned, remove manually: rm -rf ${LOCK_FILE}"
		fi

		sleep 1
	done
}

release_lock() {
	if [[ "${LOCK_ACQUIRED:-false}" != "true" ]]; then
		return 0
	fi
	if [[ -n "${LOCK_FILE:-}" && -d "${LOCK_FILE}" ]]; then
		local stored_token=""
		if [[ -f "${LOCK_FILE}/owner" ]]; then
			stored_token=$(sed -n 's/^token=//p' "${LOCK_FILE}/owner" 2>/dev/null | head -1)
		fi
		if [[ "${stored_token}" == "${LOCK_TOKEN}" && -n "${LOCK_TOKEN}" ]]; then
			if [[ -e "${LOCK_FILE}/.network-operation-active" ||
				-e "${LOCK_FILE}/.network-termination-unconfirmed" ]]; then
				warn "Network operation termination is uncertain; preserving runtime lock at ${LOCK_FILE}. Inspect Git processes before manual recovery."
				return 1
			fi
			rm -rf "${LOCK_FILE}"
			LOCK_ACQUIRED=false
			info "Lock released"
		else
			warn "Lock at ${LOCK_FILE} is not owned by this invocation; leaving in place."
		fi
	fi
}

cleanup() {
	local exit_code=$?
	trap - EXIT INT TERM HUP
	release_lock || true
	if [[ -n "${RELEASE_BACKUP_DIR:-}" && -d "${RELEASE_BACKUP_DIR}" && -n "${RELEASES_DIR:-}" && -n "${BUILD_ID:-}" ]]; then
		# If publication failed and backup exists, attempt restore
		local target_dir="${RELEASES_DIR}/${BUILD_ID}"
		if [[ ! -d "${target_dir}" ]]; then
			mv "${RELEASE_BACKUP_DIR}" "${target_dir}" 2>/dev/null || true
		fi
		# Clear backup dir to prevent double-restore
		RELEASE_BACKUP_DIR=""
	fi
	if [[ -n "${STAGE_TEMP_DIR:-}" && -d "${STAGE_TEMP_DIR}" ]]; then
		rm -rf "${STAGE_TEMP_DIR}" 2>/dev/null || true
	fi
	exit ${exit_code}
}

handle_signal() {
	local signal="$1"
	local exit_code
	case "${signal}" in
	INT) exit_code=130 ;;
	TERM) exit_code=143 ;;
	HUP) exit_code=129 ;;
	*) exit_code=1 ;;
	esac
	trap - INT TERM HUP
	if [[ -n "${LOCK_FILE:-}" && -e "${LOCK_FILE}/.network-operation-active" ]]; then
		: >"${LOCK_FILE}/.network-termination-unconfirmed"
		warn "Interrupted during Git network operation; preserving runtime lock at ${LOCK_FILE}. Inspect Git processes before manual recovery."
	fi
	exit "${exit_code}"
}

trap cleanup EXIT
trap 'handle_signal INT' INT
trap 'handle_signal TERM' TERM
trap 'handle_signal HUP' HUP

# ============================================================================
# Dry run summary
# ============================================================================
dry_run_summary() {
	local display_commit="${RESOLVED_COMMIT:-<requires network>}"
	local display_tag="${RESOLVED_TAG:-<requires network>}"
	if [[ "${display_commit}" == "COMMIT_SHA_PENDING" ]]; then
		display_commit="<unresolved: requires network>"
	fi
	if [[ "${display_tag}" == "TAG_PENDING" ]]; then
		display_tag="<unresolved: requires network>"
	fi

	info "=== DRY RUN SUMMARY ==="
	info "Platform: ${PLATFORM_OS}/${PLATFORM_ARCH}"
	info "Backend: ${SELECTED_BACKEND}"
	info "Version selector: ${SELECTED_REF}"
	info "Resolved commit: ${display_commit}"
	info "Resolved tag: ${display_tag}"
	info "Jobs: ${SELECTED_JOBS}"
	info "Runtime home: ${RUNTIME_HOME}"
	info "Source dir: ${SOURCE_DIR}"
	info "Builds dir: ${BUILDS_DIR}"
	info "Releases dir: ${RELEASES_DIR}"
	info "Logs dir: ${LOGS_DIR}"
	info "State dir: ${STATE_DIR}"
	info "Intended CC: ${EFFECTIVE_CC_PATH:-} (${EFFECTIVE_CC_VERSION:-})"
	info "Intended CXX: ${EFFECTIVE_CXX_PATH:-} (${EFFECTIVE_CXX_VERSION:-})"
	if [[ "${SELECTED_BACKEND}" == "cuda" ]]; then
		info "Intended CUDACXX: ${EFFECTIVE_CUDACXX_PATH:-} (${EFFECTIVE_CUDACXX_VERSION:-})"
		info "Intended CUDAHOSTCXX: ${EFFECTIVE_CUDAHOSTCXX_PATH:-} (${EFFECTIVE_CUDAHOSTCXX_VERSION:-})"
	fi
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
			SELECTOR_TYPE="latest"
			version_selector_count=$((version_selector_count + 1))
			shift
			;;
		--nightly)
			[[ ${version_selector_count} -gt 0 ]] && die "Conflicting version selectors. Use only one of --latest, --nightly, --ref."
			SELECTED_REF="nightly"
			SELECTOR_TYPE="nightly"
			version_selector_count=$((version_selector_count + 1))
			shift
			;;
		--ref)
			[[ ${version_selector_count} -gt 0 ]] && die "Conflicting version selectors. Use only one of --latest, --nightly, --ref."
			[[ $# -lt 2 ]] && die "--ref requires a tag or commit argument"
			SELECTED_REF="$2"
			SELECTOR_TYPE="ref"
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
		--release-provider)
			[[ $# -lt 2 ]] && die "--release-provider requires an argument (git|github)"
			RELEASE_PROVIDER_CLI="$2"
			shift 2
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

	RELEASE_PROVIDER="${RELEASE_PROVIDER_CLI:-${LLAMA_RELEASE_PROVIDER:-${DEFAULT_RELEASE_PROVIDER}}}"
	case "${RELEASE_PROVIDER}" in
	git | github) ;;
	*)
		die "Invalid release provider: '${RELEASE_PROVIDER}'. Must be git or github."
		;;
	esac
}

show_help() {
	cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Cross-platform llama.cpp builder

USAGE:
    ${SCRIPT_NAME} [OPTIONS]

VERSION SELECTORS (exactly one required for build):
    --latest                    Build latest release (default provider: git tags)
    --release-provider <git|github>
                                Release provider for --latest (default: git)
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
    LLAMA_RELEASE_PROVIDER      Release provider for --latest: git (default) or github
    GIT_TIMEOUT                 Git network command timeout in seconds (default: 60)
    GIT_RETRY                   Maximum transient network attempts (default: 3)
    GIT_RETRY_DELAY             Fixed retry delay in seconds (default: 1)

EXAMPLES:
    ${SCRIPT_NAME} --latest --backend auto
    ${SCRIPT_NAME} --nightly --backend cuda --jobs 8
    ${SCRIPT_NAME} --ref b1234 --backend cpu --output ~/custom/runtime
    ${SCRIPT_NAME} --check
    ${SCRIPT_NAME} --dry-run --latest --backend metal

NOTES:
    - CLI arguments take precedence over environment variables
    - Does not modify existing LARM binaries
    - Requires: git, cmake, ninja, jq, sha256sum (or shasum)
    - Git network operations require GNU timeout or gtimeout with --kill-after
    - Requires curl only for --latest with --release-provider github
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

	# Validate network configuration before any network operation or mutation.
	if ! validate_network_config; then
		exit 1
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

	# Handle --check early, before requiring version selector
	if [[ "${CHECK_ONLY}" == "true" ]]; then
		if validate_dependencies; then
			if [[ "${DRY_RUN}" == "false" ]]; then
				mkdir -p "${SOURCE_DIR}" "${BUILDS_DIR}" "${RELEASES_DIR}" "${LOGS_DIR}" "${STATE_DIR}"
				LOG_FILE="${LOGS_DIR}/llama-builder-$(date -u +%Y%m%d-%H%M%S).log"
				touch "${LOG_FILE}"
			fi
			exit 0
		else
			exit 1
		fi
	fi

	if [[ -z "${SELECTED_REF}" ]]; then
		die "No version selector provided. Use --latest, --nightly, or --ref <tag|commit>"
	fi

	# Dry run — exit before any persistent work
	if [[ "${DRY_RUN}" == "true" ]]; then
		info "=== ${SCRIPT_NAME} v${SCRIPT_VERSION} started ==="
		if ! require_curl_for_github_latest; then
			exit 1
		fi
		resolve_version "${SELECTOR_TYPE}" "${SELECTED_REF}"
		info "Selected backend: ${SELECTED_BACKEND}"
		configure_build
		compute_build_fingerprint
		dry_run_summary
		exit 0
	fi

	# Real build execution:
	# 3. Validate required dependencies.
	validate_dependencies

	# 4. Initialize the runtime directories required for logging and locking.
	mkdir -p "${SOURCE_DIR}" "${BUILDS_DIR}" "${RELEASES_DIR}" "${LOGS_DIR}" "${STATE_DIR}"
	LOG_FILE="${LOGS_DIR}/llama-builder-$(date -u +%Y%m%d-%H%M%S).log"
	touch "${LOG_FILE}"

	info "=== ${SCRIPT_NAME} v${SCRIPT_VERSION} started ==="
	info "Runtime home: ${RUNTIME_HOME}"
	if [[ -n "${LOG_FILE:-}" ]]; then info "Log file: ${LOG_FILE}"; fi

	# 5. Acquire the runtime build lock.
	acquire_lock

	# 6. Resolve the requested version.
	resolve_version "${SELECTOR_TYPE}" "${SELECTED_REF}"
	info "Selected backend: ${SELECTED_BACKEND}"

	# 7. Prepare or update the managed source repository.
	manage_source

	# 8. Configure and execute the build.
	configure_build

	# 9. Validate and publish the release.
	compute_build_fingerprint
	execute_build

	info "=== Build completed successfully ==="
	info "Release location: ${RELEASES_DIR}/${BUILD_ID}"
	info "Binary: ${RELEASES_DIR}/${BUILD_ID}/llama-server"
	info "Metadata: ${RELEASES_DIR}/${BUILD_ID}/metadata.json"
	info "SHA256: ${BINARY_SHA256:-unknown}"
	info "Log: ${LOG_FILE}"
	exit 0
}

# Only run main when executed directly (not when sourced by tests)
if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
	main "$@"
fi
