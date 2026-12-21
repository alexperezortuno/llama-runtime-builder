#!/usr/bin/env bats

# ============================================================================
# LRB-001 and LRB-001.FIX automated regression suite
# ============================================================================

setup() {
    export LRB_SCRIPT="${BATS_TEST_DIRNAME}/../llama-builder.sh"
    export TEST_RUNTIME_HOME="/tmp/lrb-test-$$"
    mkdir -p "${TEST_RUNTIME_HOME}"
}

teardown() {
    if [[ -n "${FIX5B_BG_PIDS:-}" ]]; then
        for pid in ${FIX5B_BG_PIDS}; do
            kill "${pid}" 2>/dev/null || true
        done
    fi
    rm -rf "${TEST_RUNTIME_HOME}"
}

# Portable SHA256 helper for fixtures and assertions (Linux sha256sum / macOS shasum).
sha256_file() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${file}" | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${file}" | cut -d' ' -f1
    else
        echo "ERROR: Neither sha256sum nor shasum found." >&2
        return 1
    fi
}

# Create mocked CLI tools used by full-script dry-run tests.
make_cli_mock_bin() {
    local mock_bin="$1"
    mkdir -p "${mock_bin}"

    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    case "$3" in
        *nonexistent*) exit 0 ;;
        *) echo "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c $3"; exit 0 ;;
    esac
fi
exit 0
EOF
    chmod +x "${mock_bin}/git"

    cat > "${mock_bin}/curl" <<'EOF'
#!/bin/sh
out=""
fmt=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) fmt="$2"; shift 2 ;;
        --connect-timeout|--max-time|-H) shift 2 ;;
        -s) shift ;;
        *) shift ;;
    esac
done
if [ -n "$out" ]; then
    printf '%s' '[{"tag_name":"b100","target_commitish":"d05926e610eaa78888e7ef07e34e8c2d3faa8a6c","draft":false,"prerelease":false,"published_at":"2026-01-01T00:00:00Z"}]' > "$out"
fi
if [ -n "$fmt" ]; then printf '200'; fi
exit 0
EOF
    chmod +x "${mock_bin}/curl"
}

# Git release-provider mock: bounded tag listing plus tag/peeled resolution.
make_git_provider_mock_bin() {
    local mock_bin="$1"
    mkdir -p "${mock_bin}"

    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    case "${3:-}" in
        "refs/tags/b100^{}")
            echo "4444444444444444444444444444444444444444 refs/tags/b100^{}"
            exit 0
            ;;
        "refs/tags/b100")
            echo "2222222222222222222222222222222222222222 refs/tags/b100"
            exit 0
            ;;
        "refs/tags/b*")
            echo "1111111111111111111111111111111111111111 refs/tags/b99"
            echo "2222222222222222222222222222222222222222 refs/tags/b100"
            echo "3333333333333333333333333333333333333333 refs/tags/master"
            exit 0
            ;;
    esac
fi
exit 0
EOF
    chmod +x "${mock_bin}/git"
}

# ============================================================================
# Basic CLI tests
# ============================================================================

@test "CLI: help output succeeds" {
    run bash "${LRB_SCRIPT}" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "USAGE:" ]]
}

@test "CLI: missing version selector fails" {
    run bash "${LRB_SCRIPT}" --backend cpu --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "ERROR" ]]
}

@test "CLI: mutually exclusive version selectors fail" {
    run bash "${LRB_SCRIPT}" --latest --nightly --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "ERROR" ]]
}

@test "CLI: dry run latest cpu succeeds" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_cli_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --jobs 2 --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "DRY RUN SUMMARY" ]]
    [[ "$output" =~ "cpu" ]]
}

@test "CLI: dry run invalid ref logs error and continues with placeholder" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_cli_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --ref nonexistent-ref-123 --backend cpu --jobs 2 --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Failed to resolve reference" ]]
    [[ "$output" =~ "DRY RUN SUMMARY" ]]
}

@test "CLI: check dependencies succeeds" {
    run bash "${LRB_SCRIPT}" --check --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

# ============================================================================
# Lock safety tests (FIX-02)
# ============================================================================

@test "lock: active lock younger than timeout is respected" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    {
        printf 'pid=%s\n' "$$"
        printf 'host=%s\n' "$(uname -n)"
        printf 'token=live-token\n'
        printf 'acquired=%s\n' "$(date +%s)"
    } > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Could not acquire lock after 1s" ]]
    [[ "$output" =~ "live process" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "lock: active lock older than 300 seconds is never removed by age" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    {
        printf 'pid=%s\n' "$$"
        printf 'host=%s\n' "$(uname -n)"
        printf 'token=old-live-token\n'
        printf 'acquired=0\n'
    } > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Could not acquire lock after 1s" ]]
    [[ "$output" =~ "live process" ]]
    [ -d "${lock_dir}/build.lock" ]
    [ -f "${lock_dir}/build.lock/owner" ]
}

@test "lock: lock contention fails after timeout" {
    local ready_file="${TEST_RUNTIME_HOME}/lock_ready"
    bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock; touch "$TEST_RUNTIME_HOME/lock_ready"; sleep 2; release_lock' &
    local holder_pid=$!

    local i=0
    while [ $i -lt 50 ] && [ ! -f "${ready_file}" ]; do
        sleep 0.1
        i=$((i + 1))
    done
    [ -f "${ready_file}" ]

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Could not acquire lock after 1s" ]]

    wait "${holder_pid}" 2>/dev/null || true
    [ ! -d "${TEST_RUNTIME_HOME}/state/locks/build.lock" ]
}

@test "lock: dead or stale lock owner is not auto-removed" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    sleep 0.1 &
    local dead_pid=$!
    wait "${dead_pid}" 2>/dev/null || true
    {
        printf 'pid=%s\n' "${dead_pid}"
        printf 'host=%s\n' "$(uname -n)"
        printf 'token=dead-token\n'
        printf 'acquired=%s\n' "$(date +%s)"
    } > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "not running" ]]
    [[ "$output" =~ "Manual removal required" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "lock: missing ownership metadata handled conservatively" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "missing or malformed" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "lock: malformed ownership metadata handled conservatively" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    printf 'not-a-valid-owner-file\n' > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "missing or malformed" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "lock: cleanup by owning invocation releases lock" {
    run bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock; [ -d "$LOCK_FILE" ]; [ -f "$LOCK_FILE/owner" ]; release_lock; [ ! -d "$LOCK_FILE" ]'
    [ "$status" -eq 0 ]
    [ ! -d "${TEST_RUNTIME_HOME}/state/locks/build.lock" ]
}

@test "lock: cleanup by different invocation is refused" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    printf 'pid=1234\nhost=other\ntoken=other-token\nacquired=1\n' > "${lock_dir}/build.lock/owner"

    run bash -c 'source "$LRB_SCRIPT"; LOCK_FILE="$TEST_RUNTIME_HOME/state/locks/build.lock"; LOCK_TOKEN="my-token"; LOCK_ACQUIRED=true; release_lock; [ -d "$LOCK_FILE" ]'
    [ "$status" -eq 0 ]
    [[ "$output" =~ "not owned by this invocation" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "lock: interrupted build cleanup removes own temp and keeps other temp artifacts" {
    run bash -c '
        source "$LRB_SCRIPT"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        BUILD_ID="interrupt-test"
        mkdir -p "$RELEASES_DIR"
        acquire_lock
        STAGE_TEMP_DIR="$RELEASES_DIR/.tmp-release-${BUILD_ID}-$$"
        mkdir -p "$STAGE_TEMP_DIR"
        touch "$STAGE_TEMP_DIR/partial"
        printf "%s" "$STAGE_TEMP_DIR" > "$TEST_RUNTIME_HOME/own_temp_path"
        mkdir -p "$RELEASES_DIR/.tmp-release-other-99999"
        touch "$RELEASES_DIR/.tmp-release-other-99999/other"
        kill -TERM $$
        sleep 5
    '
    local own_temp
    own_temp=$(cat "${TEST_RUNTIME_HOME}/own_temp_path")
    [ ! -d "${own_temp}" ]
    [ ! -d "${TEST_RUNTIME_HOME}/state/locks/build.lock" ]
    [ -d "${TEST_RUNTIME_HOME}/releases/.tmp-release-other-99999" ]
    [ -f "${TEST_RUNTIME_HOME}/releases/.tmp-release-other-99999/other" ]
}

# ============================================================================
# Network handling tests (FIX-01)
# ============================================================================

@test "network: successful git tag resolution resolves latest release" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                local pattern="${4:-$3}"
                case "$pattern" in
                    *"refs/tags/b100")
                        echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"
                        return 0
                        ;;
                    refs/tags/b100^{})
                        echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/b100^{}"
                        return 0
                        ;;
                    refs/tags/b*)
                        echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"
                        echo "cccccccccccccccccccccccccccccccccccccccc refs/tags/b99"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b100" ]
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
        [ "$SELECTED_VERSION" = "latest (b100)" ]
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving latest release from git tags" ]]
}

@test "network: connection timeout produces actionable error" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                echo "Connection timed out" >&2
                return 1
            fi
            return 0
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to list upstream tags" ]]
    [[ "$output" =~ "Connection timed out" ]]
}

@test "network: transfer timeout produces actionable error" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                echo "Operation timed out after 30000 milliseconds" >&2
                return 1
            fi
            return 0
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Operation timed out" ]]
}

@test "network: git failure produces actionable error" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                echo "Connection refused" >&2
                return 1
            fi
            return 0
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to list upstream tags" ]]
    [[ "$output" =~ "Connection refused" ]]
}

@test "network: non-release tags are ignored" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                local pattern="${4:-$3}"
                case "$pattern" in
                    refs/tags/b*)
                        echo "dddddddddddddddddddddddddddddddddddddddd refs/tags/master"
                        echo "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee refs/tags/not-a-release"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "No b-prefixed release tags found" ]]
}

@test "network: empty tag response produces actionable error" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then return 0; fi
            return 0
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "No b-prefixed release tags found" ]]
}

@test "network: empty commit API response fails resolution clearly" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then return 0; fi
            return 0
        }
        resolve_ref deadbeef
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "empty response for commit" ]]
    [[ "$output" =~ "Failed to resolve reference" ]]
}

@test "network: lightweight tag resolves to tag object SHA" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                local pattern="${4:-$3}"
                case "$pattern" in
                    refs/tags/b200)
                        echo "ffffffffffffffffffffffffffffffffffffffff refs/tags/b200"
                        return 0
                        ;;
                    refs/tags/b*)
                        echo "ffffffffffffffffffffffffffffffffffffffff refs/tags/b200"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b200" ]
        [ "$RESOLVED_COMMIT" = "ffffffffffffffffffffffffffffffffffffffff" ]
    '
    [ "$status" -eq 0 ]
}

# ============================================================================
# FIX.5.C release provider amendment tests
# ============================================================================

@test "fix5c-a01: default release provider is git" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        parse_args --latest --backend cpu
        printf "%s" "$RELEASE_PROVIDER"
    '
    [ "$status" -eq 0 ]
    [ "$output" = "git" ]
}

@test "fix5c-a02: default latest resolution makes no REST API requests" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        curl() { touch "$TEST_RUNTIME_HOME/curl_called"; return 1; }
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b100^{}) return 0 ;;
                    refs/tags/b100) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                    refs/tags/b*) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                esac
            fi
            return 0
        }
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/curl_called" ]
}

@test "fix5c-a03: git provider works without curl" {
    run bash -c '
        source "$LRB_SCRIPT"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b*) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                    refs/tags/b100) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                    refs/tags/b100^{}) return 0 ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a04: git provider selects highest numeric bNNNN tag" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b100^{}) return 0 ;;
                    refs/tags/b100) echo "4444444444444444444444444444444444444444 refs/tags/b100"; return 0 ;;
                    refs/tags/b*)
                        echo "1111111111111111111111111111111111111111 refs/tags/b9"
                        echo "2222222222222222222222222222222222222222 refs/tags/b10"
                        echo "3333333333333333333333333333333333333333 refs/tags/b99"
                        echo "4444444444444444444444444444444444444444 refs/tags/b100"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
        [ "$RESOLVED_COMMIT" = "4444444444444444444444444444444444444444" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a05: git provider ignores unrelated and malformed tags" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b100^{}) return 0 ;;
                    refs/tags/b100) echo "5555555555555555555555555555555555555555 refs/tags/b100"; return 0 ;;
                    refs/tags/b*)
                        echo "1111111111111111111111111111111111111111 refs/tags/master"
                        echo "2222222222222222222222222222222222222222 refs/tags/not-a-release"
                        echo "3333333333333333333333333333333333333333 refs/tags/b"
                        echo "4444444444444444444444444444444444444444 refs/tags/b12x"
                        echo "5555555555555555555555555555555555555555 refs/tags/b100"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a06: git provider orders numeric suffixes numerically" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b10^{}) return 0 ;;
                    refs/tags/b10) echo "2222222222222222222222222222222222222222 refs/tags/b10"; return 0 ;;
                    refs/tags/b*)
                        echo "1111111111111111111111111111111111111111 refs/tags/b9"
                        echo "2222222222222222222222222222222222222222 refs/tags/b10"
                        return 0
                        ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b10" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a07a: git provider resolves annotated tags to peeled commit" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b100^{}) echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/b100^{}"; return 0 ;;
                    refs/tags/b100) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                    refs/tags/b*) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a07b: git provider resolves lightweight tags to tag commit" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b200^{}) return 0 ;;
                    refs/tags/b200) echo "cccccccccccccccccccccccccccccccccccccccc refs/tags/b200"; return 0 ;;
                    refs/tags/b*) echo "cccccccccccccccccccccccccccccccccccccccc refs/tags/b200"; return 0 ;;
                esac
            fi
            return 0
        }
        resolve_latest_release_git
        [ "$RESOLVED_COMMIT" = "cccccccccccccccccccccccccccccccccccccccc" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a08: explicit github provider uses releases/latest endpoint" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() {
            local out="" url=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    -o) out="$2"; shift 2 ;;
                    -w|--connect-timeout|--max-time|-H) shift 2 ;;
                    *) url="$1"; shift ;;
                esac
            done
            printf "%s" "$url" > "$TEST_RUNTIME_HOME/curl_url"
            printf "%s" "{\"tag_name\":\"b100\",\"draft\":false,\"prerelease\":false}" > "$out"
            printf "200"
        }
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    refs/tags/b100) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100"; return 0 ;;
                    refs/tags/b100^{}) echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/b100^{}"; return 0 ;;
                esac
            fi
            return 0
        }
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b100" ]
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/curl_url")" = "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest" ]
}

@test "fix5c-a09: github provider rejects draft or prerelease metadata" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() {
            local out=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    -o) out="$2"; shift 2 ;;
                    -w|--connect-timeout|--max-time|-H) shift 2 ;;
                    *) shift ;;
                esac
            done
            printf "%s" "{\"tag_name\":\"b100\",\"draft\":true,\"prerelease\":false}" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "draft or prerelease" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-a09b: github provider rejects invalid tag_name metadata" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() {
            local out=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    -o) out="$2"; shift 2 ;;
                    -w|--connect-timeout|--max-time|-H) shift 2 ;;
                    *) shift ;;
                esac
            done
            printf "%s" "{\"tag_name\":\"not-a-release\",\"draft\":false,\"prerelease\":false}" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "invalid release tag_name" ]]
}

@test "fix5c-a10: github API rate-limit failure is actionable" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() {
            local out=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    -o) out="$2"; shift 2 ;;
                    -w|--connect-timeout|--max-time|-H) shift 2 ;;
                    *) shift ;;
                esac
            done
            printf "%s" "{\"message\":\"API rate limit exceeded\"}" > "$out"
            printf "403"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "rate limit" ]]
    [[ "$output" =~ "HTTP 403" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-a11: explicit github provider failure does not fall back to git" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() { return 1; }
        git() { touch "$TEST_RUNTIME_HOME/git_called"; return 0; }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [ ! -e "${TEST_RUNTIME_HOME}/git_called" ]
    [[ "$output" =~ "GitHub API" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-a12: environment variable selects release provider" {
    run bash -c '
        source "$LRB_SCRIPT"
        export LLAMA_RELEASE_PROVIDER=github
        unset RELEASE_PROVIDER
        parse_args --latest --backend cpu
        printf "%s" "$RELEASE_PROVIDER"
    '
    [ "$status" -eq 0 ]
    [ "$output" = "github" ]
}

@test "fix5c-a13: CLI flag overrides release provider environment variable" {
    run bash -c '
        source "$LRB_SCRIPT"
        export LLAMA_RELEASE_PROVIDER=github
        unset RELEASE_PROVIDER
        parse_args --latest --release-provider git --backend cpu
        printf "%s" "$RELEASE_PROVIDER"
    '
    [ "$status" -eq 0 ]
    [ "$output" = "git" ]
}

@test "fix5c-a14: invalid release provider values are rejected" {
    run bash -c '
        source "$LRB_SCRIPT"
        parse_args --latest --release-provider svn --backend cpu
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Invalid release provider" ]]
}

@test "fix5c-a14b: invalid release provider environment value is rejected" {
    run bash -c '
        source "$LRB_SCRIPT"
        export LLAMA_RELEASE_PROVIDER=svn
        unset RELEASE_PROVIDER
        parse_args --latest --backend cpu
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Invalid release provider" ]]
}

@test "fix5c-a15: nightly and ref resolution ignore release provider" {
    run bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() { touch "$TEST_RUNTIME_HOME/curl_called"; return 1; }
        git() {
            if [ "$1" = "ls-remote" ]; then
                case "${3:-}" in
                    HEAD) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HEAD"; return 0 ;;
                    refs/tags/b100) echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/b100"; return 0 ;;
                    refs/tags/b100^{}) return 0 ;;
                    refs/heads/b100) return 0 ;;
                esac
            fi
            return 0
        }
        resolve_nightly
        [ "$RESOLVED_COMMIT" = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
        resolve_ref b100
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
    '
    [ "$status" -eq 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/curl_called" ]
}

@test "fix5c-a16: provider does not change fingerprint for identical commit and configuration" {
    run bash -c '
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cpu
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        EFFECTIVE_CC_PATH=/usr/bin/cc
        EFFECTIVE_CC_VERSION=13.0.0
        EFFECTIVE_CXX_PATH=/usr/bin/c++
        EFFECTIVE_CXX_VERSION=13.0.0
        RELEASE_PROVIDER=git
        compute_build_fingerprint >/dev/null 2>&1
        first="$BUILD_FINGERPRINT"
        RELEASE_PROVIDER=github
        compute_build_fingerprint >/dev/null 2>&1
        second="$BUILD_FINGERPRINT"
        [ -n "$first" ]
        [ "$first" = "$second" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a17: dry-run with git provider remains non-mutating" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_git_provider_mock_bin "${mock_bin}"
    local before after
    before=$(find "${TEST_RUNTIME_HOME}" -maxdepth 2 | sort)
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest --release-provider git --backend cpu --jobs 2 --output "${TEST_RUNTIME_HOME}/runtime"
    [ "$status" -eq 0 ]
    after=$(find "${TEST_RUNTIME_HOME}" -maxdepth 2 | sort)
    [ "$before" = "$after" ]
}

@test "fix5c-a18: git provider works with isolated compatible git mirror" {
    local work="${TEST_RUNTIME_HOME}/work"
    local mirror="${TEST_RUNTIME_HOME}/mirror.git"
    git init -q "${work}"
    git -C "${work}" config user.email test@example.com
    git -C "${work}" config user.name Test
    printf "one\n" > "${work}/file.txt"
    git -C "${work}" add file.txt
    git -C "${work}" commit -qm one
    git -C "${work}" tag b99
    printf "two\n" > "${work}/file.txt"
    git -C "${work}" commit -qam two
    git -C "${work}" tag -a b100 -m b100
    git init -q --bare "${mirror}"
    git -C "${work}" push -q "${mirror}" HEAD:refs/heads/master --tags
    local expected
    expected=$(git -C "${work}" rev-parse "b100^{commit}")
    run bash -c '
        source "$LRB_SCRIPT"
        fixture="$1"
        git() {
            if [ "$1" = "ls-remote" ]; then
                shift
                command git ls-remote "$fixture" "$@"
            else
                command git "$@"
            fi
        }
        GIT_RETRY=1
        GIT_TIMEOUT=10
        resolve_latest_release_git 2>/dev/null
        printf "%s|%s" "$RESOLVED_TAG" "$RESOLVED_COMMIT"
    ' _ "${mirror}"
    [ "$status" -eq 0 ]
    [ "$output" = "b100|${expected}" ]
}

# ============================================================================
# Build and publication safety tests (FIX-04, FIX-06)
# ============================================================================

@test "build: failed compilation does not publish artifacts" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=1
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc123
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        FORCE_BUILD=false
        cmake() { return 1; }
        acquire_lock
        execute_build
    '
    [ "$status" -ne 0 ]
    [ ! -d "${TEST_RUNTIME_HOME}/releases/test-build" ]
    [ -z "$(find "${TEST_RUNTIME_HOME}/releases" -maxdepth 1 -name '.tmp-release-*' -print)" ]
}

@test "build: missing llama-server executable fails before staging" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=1
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc123
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        FORCE_BUILD=false
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 3.28.3"; fi
            return 0
        }
        acquire_lock
        execute_build
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "not found" ]]
    [ ! -d "${TEST_RUNTIME_HOME}/releases/test-build" ]
}

@test "build: failed smoke test does not publish artifacts" {
    local build_dir="${TEST_RUNTIME_HOME}/builds/test-build"
    mkdir -p "${build_dir}"
    cat > "${build_dir}/llama-server" <<'EOF'
#!/bin/sh
exit 1
EOF
    chmod +x "${build_dir}/llama-server"

    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=1
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc123
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        FORCE_BUILD=false
        acquire_lock
        stage_release "$TEST_RUNTIME_HOME/builds/test-build"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Validation failed" ]]
    [ ! -d "${TEST_RUNTIME_HOME}/releases/test-build" ]
    [ -z "$(find "${TEST_RUNTIME_HOME}/releases" -maxdepth 1 -name '.tmp-release-*' -print)" ]
}

@test "build: failed forced rebuild preserves existing release unchanged" {
    local release_dir="${TEST_RUNTIME_HOME}/releases/test-build"
    mkdir -p "${release_dir}"
    cat > "${release_dir}/metadata.json" <<'EOF'
{"schema_version":1,"build_configuration_fingerprint":"abc123","validation_status":"BUILD_VERIFIED","binary_sha256":"oldsha"}
EOF
    cat > "${release_dir}/llama-server" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then echo "old-version"; exit 0; fi
if [ "$1" = "--help" ]; then exit 0; fi
exit 0
EOF
    chmod +x "${release_dir}/llama-server"
    local old_sha old_meta
    old_sha=$(sha256_file "${release_dir}/llama-server")
    old_meta=$(cat "${release_dir}/metadata.json")

    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=1
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc123
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        FORCE_BUILD=true
        cmake() { return 1; }
        acquire_lock
        execute_build
    '
    [ "$status" -ne 0 ]
    [ -d "${release_dir}" ]
    local new_sha new_meta
    new_sha=$(sha256_file "${release_dir}/llama-server")
    new_meta=$(cat "${release_dir}/metadata.json")
    [ "${new_sha}" = "${old_sha}" ]
    [ "${new_meta}" = "${old_meta}" ]
}

@test "build: failed publication preserves existing release unchanged" {
    local release_dir="${TEST_RUNTIME_HOME}/releases/test-build"
    local new_build_dir="${TEST_RUNTIME_HOME}/newbuild"
    mkdir -p "${release_dir}" "${new_build_dir}"
    cat > "${release_dir}/metadata.json" <<'EOF'
{"schema_version":1,"build_configuration_fingerprint":"abc123","validation_status":"BUILD_VERIFIED","binary_sha256":"oldsha"}
EOF
    echo "old-release-binary" > "${release_dir}/llama-server"
    chmod +x "${release_dir}/llama-server"
    local old_sha old_meta
    old_sha=$(sha256_file "${release_dir}/llama-server")
    old_meta=$(cat "${release_dir}/metadata.json")

    cat > "${new_build_dir}/llama-server" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then echo "llama-server test"; exit 0; fi
if [ "$1" = "--help" ]; then echo "usage"; exit 0; fi
exit 0
EOF
    chmod +x "${new_build_dir}/llama-server"

    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=1
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc123
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        FORCE_BUILD=true
        _mv_count=0
        mv() {
            _mv_count=$((_mv_count + 1))
            # mv calls: 1=lock owner file, 2=backup release, 3=stage->release (fail this)
            if [ "${_mv_count}" -eq 3 ]; then
                return 1
            fi
            command mv "$@"
        }
        acquire_lock
        stage_release "$TEST_RUNTIME_HOME/newbuild"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Publication failed; restoring previous release" ]]
    [ -d "${release_dir}" ]
    local new_sha new_meta
    new_sha=$(sha256_file "${release_dir}/llama-server")
    new_meta=$(cat "${release_dir}/metadata.json")
    [ "${new_sha}" = "${old_sha}" ]
    [ "${new_meta}" = "${old_meta}" ]
    [ -z "$(find "${TEST_RUNTIME_HOME}/releases" -maxdepth 1 -name '.backup-release-*' -print)" ]
    [ -z "$(find "${TEST_RUNTIME_HOME}/releases" -maxdepth 1 -name '.tmp-release-*' -print)" ]
}

@test "build: distinct configurations produce distinct identities" {
    run bash -c '
        source "$LRB_SCRIPT"
        cmake() { echo "cmake version 3.28.3"; }
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF)
        compute_build_fingerprint
        fp1="$BUILD_FINGERPRINT"
        id1="$BUILD_ID"
        BUILD_CMAKE_ARGS=(-DGGML_CUDA=ON)
        compute_build_fingerprint
        fp2="$BUILD_FINGERPRINT"
        id2="$BUILD_ID"
        [ "$fp1" != "$fp2" ]
        [ "$id1" != "$id2" ]
        BUILD_CMAKE_ARGS=(-DGGML_CUDA=ON)
        compute_build_fingerprint
        [ "$BUILD_FINGERPRINT" = "$fp2" ]
        [ "$BUILD_ID" = "$id2" ]
    '
    [ "$status" -eq 0 ]
}

@test "CMake: commented-out options are not recognized" {
    local src_dir="${TEST_RUNTIME_HOME}/src"
    mkdir -p "${src_dir}/ggml"
    cat > "${src_dir}/CMakeLists.txt" <<'EOF'
# option(GGML_CUDA "commented out" ON)
option(GGML_METAL "real option" ON)
EOF
    cat > "${src_dir}/ggml/CMakeLists.txt" <<'EOF'
# option(LLAMA_CUDA "old commented out" ON)
EOF

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$TEST_RUNTIME_HOME/src"
        if option_defined GGML_CUDA; then exit 1; fi
        if ! option_defined GGML_METAL; then exit 2; fi
        exit 0
    '
    [ "$status" -eq 0 ]
}

@test "CMake: missing mandatory backend option fails clearly" {
    local src_dir="${TEST_RUNTIME_HOME}/src"
    mkdir -p "${src_dir}/ggml"
    cat > "${src_dir}/CMakeLists.txt" <<'EOF'
# option(GGML_CUDA "commented out" ON)
option(GGML_METAL "real option" ON)
EOF
    : > "${src_dir}/ggml/CMakeLists.txt"

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$TEST_RUNTIME_HOME/src"
        SELECTED_BACKEND=cuda
        DRY_RUN=false
        configure_build
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "does not support CUDA build options" ]]
}

# ============================================================================
# Platform, CUDA and CLI safety tests
# ============================================================================

@test "platform: unsupported platform fails clearly" {
    run bash -c '
        source "$LRB_SCRIPT"
        uname() { echo "Windows"; }
        detect_platform
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Unsupported operating system" ]]
}

@test "backend: unsupported backend fails clearly" {
    run bash "${LRB_SCRIPT}" --latest --backend opencl --output "${TEST_RUNTIME_HOME}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid backend" ]]
}

@test "cuda: NVIDIA GPU without CUDA Toolkit fails with actionable error" {
    run bash -c '
        source "$LRB_SCRIPT"
        uname() {
            case "$1" in
                -s) echo "Linux" ;;
                -m) echo "x86_64" ;;
                *) echo "Linux" ;;
            esac
        }
        nproc() { echo 4; }
        gcc() {
            if [ "$1" = "-dumpfullversion" ]; then echo "13.3.0"; else echo "gcc 13.3.0"; fi
        }
        nvidia-smi() {
            if [ "$1" = "-L" ]; then echo "GPU 0: NVIDIA RTX 3060"; return 0; fi
            return 1
        }
        have_cmd() {
            case "$1" in
                nvcc) return 1 ;;
                nvidia-smi) return 0 ;;
                *) command -v "$1" >/dev/null 2>&1 ;;
            esac
        }
        SELECTED_BACKEND=auto
        show_info
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CUDA Toolkit (nvcc) is missing" ]]
}

@test "cuda: unknown GPU does not silently default to 86" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset LLAMA_CUDA_ARCH || true
        have_cmd() {
            if [ "$1" = "nvidia-smi" ]; then return 0; fi
            command -v "$1" >/dev/null 2>&1
        }
        nvidia-smi() {
            case "$*" in
                *compute_cap*) return 0 ;;
                *--query-gpu=name*) echo "NVIDIA Mystery GPU 9999"; return 0 ;;
                *) return 0 ;;
            esac
        }
        detect_cuda_arch
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Unknown NVIDIA GPU" ]]
}

@test "cuda: compute capability detection returns 86 for capability 8.6" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset LLAMA_CUDA_ARCH || true
        have_cmd() {
            if [ "$1" = "nvidia-smi" ]; then return 0; fi
            command -v "$1" >/dev/null 2>&1
        }
        nvidia-smi() {
            case "$*" in
                *compute_cap*) echo "8.6"; return 0 ;;
                *--query-gpu=name*) echo "NVIDIA Mystery GPU"; return 0 ;;
                *) return 0 ;;
            esac
        }
        detect_cuda_arch
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "86" ]]
}

@test "cuda: explicit LLAMA_CUDA_ARCH override is honored" {
    run bash -c '
        source "$LRB_SCRIPT"
        export LLAMA_CUDA_ARCH=86
        detect_cuda_arch
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "86" ]]
}

@test "cuda: invalid LLAMA_CUDA_ARCH override fails clearly" {
    run bash -c '
        source "$LRB_SCRIPT"
        export LLAMA_CUDA_ARCH=invalid
        detect_cuda_arch
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid LLAMA_CUDA_ARCH" ]]
}

@test "dry-run: does not create or modify persistent runtime files" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_cli_mock_bin "${mock_bin}"
    mkdir -p "${TEST_RUNTIME_HOME}/releases"
    echo "keep" > "${TEST_RUNTIME_HOME}/releases/sentinel-file"
    local before
    before=$(sha256_file "${TEST_RUNTIME_HOME}/releases/sentinel-file")

    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [ ! -d "${TEST_RUNTIME_HOME}/source" ]
    [ ! -d "${TEST_RUNTIME_HOME}/builds" ]
    [ ! -d "${TEST_RUNTIME_HOME}/state" ]
    [ ! -d "${TEST_RUNTIME_HOME}/logs" ]
    [ -f "${TEST_RUNTIME_HOME}/releases/sentinel-file" ]
    local after
    after=$(sha256_file "${TEST_RUNTIME_HOME}/releases/sentinel-file")
    [ "${before}" = "${after}" ]
}

@test "source: unexpected local source modifications are rejected" {
    local repo="${TEST_RUNTIME_HOME}/source/llama.cpp"
    mkdir -p "${repo}"
    git -C "${repo}" init -q
    git -C "${repo}" config user.email "test@example.com"
    git -C "${repo}" config user.name "Test"
    git -C "${repo}" remote add origin "https://github.com/ggml-org/llama.cpp.git"
    echo "original" > "${repo}/file.txt"
    git -C "${repo}" add file.txt
    git -C "${repo}" commit -q -m "init"
    echo "modified" >> "${repo}/file.txt"

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source/llama.cpp"
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        DRY_RUN=false
        LOG_FILE="$TEST_RUNTIME_HOME/test.log"
        git() {
            if [ "$1" = "-C" ] && [ "$3" = "fetch" ]; then return 0; fi
            if [ "$1" = "-C" ] && [ "$3" = "checkout" ]; then return 0; fi
            command git "$@"
        }
        manage_source
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Local modifications or untracked files detected" ]]
    [[ "$output" =~ "Unexpected changes are rejected" ]]
    grep -q "^modified$" "${repo}/file.txt"
    [ -z "$(git -C "${repo}" stash list)" ]
}

@test "LARM: existing production binaries remain unchanged" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_cli_mock_bin "${mock_bin}"
    local fake_home="${TEST_RUNTIME_HOME}/home"
    mkdir -p "${fake_home}/AI/runtime/bin"
    echo "larm-production-binary" > "${fake_home}/AI/runtime/bin/llama-server"
    chmod +x "${fake_home}/AI/runtime/bin/llama-server"
    echo "larm-config-original" > "${fake_home}/AI/runtime/config.yaml"
    local orig_bin_sha orig_config_sha
    orig_bin_sha=$(sha256_file "${fake_home}/AI/runtime/bin/llama-server")
    orig_config_sha=$(sha256_file "${fake_home}/AI/runtime/config.yaml")

    run env HOME="${fake_home}" PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --output "${fake_home}/AI/runtime"
    [ "$status" -eq 0 ]

    local new_bin_sha new_config_sha
    new_bin_sha=$(sha256_file "${fake_home}/AI/runtime/bin/llama-server")
    new_config_sha=$(sha256_file "${fake_home}/AI/runtime/config.yaml")
    [ "${orig_bin_sha}" = "${new_bin_sha}" ]
    [ "${orig_config_sha}" = "${new_config_sha}" ]
}

# ============================================================================
# LRB-001.FIX-1 Regression Tests: Command Substitution & Output Contamination
# ============================================================================

@test "fix1: CUDA architecture detection returns exactly 86" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset LLAMA_CUDA_ARCH || true
        have_cmd() {
            if [ "$1" = "nvidia-smi" ]; then return 0; fi
            command -v "$1" >/dev/null 2>&1
        }
        nvidia-smi() {
            case "$*" in
                *compute_cap*) echo "8.6"; return 0 ;;
                *) return 0 ;;
            esac
        }
        out=$(detect_cuda_arch 2>"$TEST_RUNTIME_HOME/stderr.log")
        printf "%s" "$out" > "$TEST_RUNTIME_HOME/stdout.out"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/stdout.out")" = "86" ]
    grep -q "Detected GPU compute capability: 86" "${TEST_RUNTIME_HOME}/stderr.log"
}

@test "fix1: logging does not contaminate captured function output" {
    run bash -c '
        source "$LRB_SCRIPT"
        LOG_FILE="$TEST_RUNTIME_HOME/test.log"
        touch "$LOG_FILE"
        captured=$( { info "test log message"; echo "clean_value"; } 2>"$TEST_RUNTIME_HOME/stderr.log" )
        printf "%s" "$captured" > "$TEST_RUNTIME_HOME/captured.out"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/captured.out")" = "clean_value" ]
    grep -q "test log message" "${TEST_RUNTIME_HOME}/stderr.log"
    grep -q "test log message" "${TEST_RUNTIME_HOME}/test.log"
}

@test "fix1: CMake receives exactly -DCMAKE_CUDA_ARCHITECTURES=86" {
    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=""
        detect_cuda_arch() { echo "86"; }
        configure_build
        printf "%s\n" "${BUILD_CMAKE_ARGS[@]}" > "$TEST_RUNTIME_HOME/cmake_args"
    '
    [ "$status" -eq 0 ]
    grep -qxF -- "-DCMAKE_CUDA_ARCHITECTURES=86" "${TEST_RUNTIME_HOME}/cmake_args"
    [ "$(grep -c "CMAKE_CUDA_ARCHITECTURES" "${TEST_RUNTIME_HOME}/cmake_args")" -eq 1 ]
    [ "$(grep -c "INFO" "${TEST_RUNTIME_HOME}/cmake_args")" -eq 0 ]
}

@test "fix1: invalid CUDA architecture value is rejected" {
    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=""
        detect_cuda_arch() { printf "[INFO] noise\n86\n"; }
        configure_build
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid CUDA architecture" ]]
}

@test "fix1: commit resolution returns only the resolved SHA" {
    run bash -c '
        source "$LRB_SCRIPT"
        git() {
            if [ "$1" = "ls-remote" ]; then
                echo "1234567890abcdef1234567890abcdef12345678 HEAD"
                return 0
            fi
            return 0
        }
        out=$( { resolve_nightly; printf "%s" "$RESOLVED_COMMIT"; } 2>"$TEST_RUNTIME_HOME/resolve.err" )
        printf "%s" "$out" > "$TEST_RUNTIME_HOME/resolve.out"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/resolve.out")" = "1234567890abcdef1234567890abcdef12345678" ]
    grep -q "Resolving nightly" "${TEST_RUNTIME_HOME}/resolve.err"
}

@test "fix1: release resolution returns only the expected value" {
    run bash -c '
        source "$LRB_SCRIPT"
        curl() {
            local out=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    -o) out="$2"; shift 2 ;;
                    *) shift ;;
                esac
            done
            echo "[{\"tag_name\":\"b100\",\"target_commitish\":\"1234567890abcdef1234567890abcdef12345678\",\"draft\":false,\"prerelease\":false,\"published_at\":\"2026-01-01T00:00:00Z\"}]" > "$out"
            printf "200"
            return 0
        }
        git() {
            echo "1234567890abcdef1234567890abcdef12345678 refs/tags/b100"
            return 0
        }
        out=$( { resolve_latest_release; printf "%s|%s" "$RESOLVED_TAG" "$RESOLVED_COMMIT"; } 2>"$TEST_RUNTIME_HOME/release.err" )
        printf "%s" "$out" > "$TEST_RUNTIME_HOME/release.out"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/release.out")" = "b100|1234567890abcdef1234567890abcdef12345678" ]
    grep -q "Resolving latest release from git tags" "${TEST_RUNTIME_HOME}/release.err"
}

@test "fix1: dry-run with git failure clearly reports unresolved version information" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    echo "fatal: Could not resolve host: github.com" >&2
    exit 128
fi
exit 0
EOF
    chmod +x "${mock_bin}/git"

    # Make curl exit 0 just in case something still tries to use it
    cat > "${mock_bin}/curl" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "${mock_bin}/curl"

    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Failed to list upstream tags" ]] || [[ "$output" =~ "Could not resolve latest release" ]]
    [[ "$output" =~ "unresolved" ]]
    [[ ! "$output" =~ "Build ID: COMMIT_SHA_PENDING" ]]
}

# ============================================================================
# LRB-001.FIX.2 Toolchain Detection and Build Identity Regression Tests
# ============================================================================

@test "fix2-01: default compiler detection resolves default executables and versions" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/gcc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "13.3.0"; else echo "gcc (Ubuntu) 13.3.0"; fi
EOF
    chmod +x "${mock_bin}/gcc"
    run bash -c '
        source "$LRB_SCRIPT"
        PATH="'"${mock_bin}"':${PATH}"
        unset CC
        res=$(resolve_effective_compiler "CC" "gcc")
        echo "$res"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "${mock_bin}/gcc|13.3.0" ]]
}

@test "fix2-02: CC override respects environment variable and detects version" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/my-gcc-12" <<'EOF'
#!/bin/sh
echo "12.4.0"
EOF
    chmod +x "${mock_bin}/my-gcc-12"
    run bash -c '
        source "$LRB_SCRIPT"
        export CC="'"${mock_bin}"'/my-gcc-12"
        res=$(resolve_effective_compiler "CC" "gcc")
        echo "$res"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "${mock_bin}/my-gcc-12|12.4.0" ]]
}

@test "fix2-03: CXX override respects environment variable and detects version" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/my-g++-12" <<'EOF'
#!/bin/sh
echo "12.4.0"
EOF
    chmod +x "${mock_bin}/my-g++-12"
    run bash -c '
        source "$LRB_SCRIPT"
        export CXX="'"${mock_bin}"'/my-g++-12"
        res=$(resolve_effective_compiler "CXX" "g++")
        echo "$res"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "${mock_bin}/my-g++-12|12.4.0" ]]
}

@test "fix2-04: CUDAHOSTCXX override respects environment variable" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/host-g++" <<'EOF'
#!/bin/sh
echo "12.4.0"
EOF
    chmod +x "${mock_bin}/host-g++"
    run bash -c '
        source "$LRB_SCRIPT"
        export CUDAHOSTCXX="'"${mock_bin}"'/host-g++"
        res=$(resolve_effective_compiler "CUDAHOSTCXX" "g++")
        echo "$res"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "${mock_bin}/host-g++|12.4.0" ]]
}

@test "fix2-05: CUDACXX override respects environment variable and parses cuda version" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/my-nvcc" <<'EOF'
#!/bin/sh
echo "Cuda compilation tools, release 12.0, V12.0.140"
EOF
    chmod +x "${mock_bin}/my-nvcc"
    run bash -c '
        source "$LRB_SCRIPT"
        export CUDACXX="'"${mock_bin}"'/my-nvcc"
        res=$(resolve_effective_compiler "CUDACXX" "nvcc")
        echo "$res"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "${mock_bin}/my-nvcc|12.0.140" ]]
}

@test "fix2-06: invalid compiler executable fails clearly" {
    run bash -c '
        source "$LRB_SCRIPT"
        export CC="/nonexistent/path/compiler"
        resolve_effective_compiler "CC" "gcc"
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "is not an executable file" ]]
}

@test "fix2-07: different toolchains produce different fingerprints" {
    run bash -c '
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        BUILD_CMAKE_ARGS=()
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CC_VERSION="13.3.0"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CXX_VERSION="13.3.0"
        compute_build_fingerprint
        fp1="$BUILD_FINGERPRINT"

        EFFECTIVE_CC_PATH="/usr/bin/gcc-12"
        EFFECTIVE_CC_VERSION="12.4.0"
        compute_build_fingerprint
        fp2="$BUILD_FINGERPRINT"
        [ "$fp1" != "$fp2" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix2-08: identical toolchains produce identical fingerprints" {
    run bash -c '
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        BUILD_CMAKE_ARGS=()
        EFFECTIVE_CC_PATH="/usr/bin/gcc-12"
        EFFECTIVE_CC_VERSION="12.4.0"
        EFFECTIVE_CXX_PATH="/usr/bin/g++-12"
        EFFECTIVE_CXX_VERSION="12.4.0"
        compute_build_fingerprint
        fp1="$BUILD_FINGERPRINT"

        compute_build_fingerprint
        fp2="$BUILD_FINGERPRINT"
        [ "$fp1" = "$fp2" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix2-09: CUDA-specific overrides do not affect unrelated CPU backend fingerprints" {
    run bash -c '
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cpu
        BUILD_CMAKE_ARGS=()
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CC_VERSION="13.3.0"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CXX_VERSION="13.3.0"
        compute_build_fingerprint
        fp1="$BUILD_FINGERPRINT"

        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION="12.0.140"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDAHOSTCXX_VERSION="13.3.0"
        compute_build_fingerprint
        fp2="$BUILD_FINGERPRINT"
        [ "$fp1" = "$fp2" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix2-10: existing build directories are not reused across incompatible toolchains" {
    local build_dir="${TEST_RUNTIME_HOME}/builds/test"
    mkdir -p "${build_dir}"
    cat > "${build_dir}/CMakeCache.txt" <<'EOF'
CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc-11
CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++-11
EOF
    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH="/usr/bin/gcc-12"
        EFFECTIVE_CXX_PATH="/usr/bin/g++-12"
        verify_existing_build "'"${build_dir}"'"
    '
    [ "$status" -ne 0 ]
}

@test "fix2-11: compiler metadata matches selected toolchain" {
    local meta_file="${TEST_RUNTIME_HOME}/metadata.json"
    run bash -c '
        source "$LRB_SCRIPT"
        REQUESTED_REFERENCE=latest
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=v1.0
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        PLATFORM_COMPILER="GCC 12.4.0"
        EFFECTIVE_CC_PATH="/usr/bin/gcc-12"
        EFFECTIVE_CC_VERSION="12.4.0"
        EFFECTIVE_CXX_PATH="/usr/bin/g++-12"
        EFFECTIVE_CXX_VERSION="12.4.0"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION="12.0.140"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++-12"
        EFFECTIVE_CUDAHOSTCXX_VERSION="12.4.0"
        BUILD_CMAKE_ARGS=(-DCMAKE_BUILD_TYPE=Release)
        BUILD_FINGERPRINT=abc12345
        BINARY_SHA256=sha256fake
        BINARY_VERSION_OUTPUT="llama-server v1.0"
        VALIDATION_STATUS=BUILD_VERIFIED
        generate_metadata "'"${meta_file}"'"
        jq -r ".cc_path" "'"${meta_file}"'"
        jq -r ".cuda_compiler_version" "'"${meta_file}"'"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "/usr/bin/gcc-12" ]]
    [[ "$output" =~ "12.0.140" ]]
}

@test "fix2-12: dry-run with toolchain overrides remains non-mutating" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_cli_mock_bin "${mock_bin}"
    cat > "${mock_bin}/fake-cc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "12.4.0"; else echo "gcc 12.4.0"; fi
EOF
    cat > "${mock_bin}/fake-cxx" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "12.4.0"; else echo "g++ 12.4.0"; fi
EOF
    cat > "${mock_bin}/nvidia-smi" <<'EOF'
#!/bin/sh
exit 1
EOF
    chmod +x "${mock_bin}/fake-cc" "${mock_bin}/fake-cxx" "${mock_bin}/nvidia-smi"
    mkdir -p "${TEST_RUNTIME_HOME}/releases"
    echo "keep" > "${TEST_RUNTIME_HOME}/releases/sentinel"
    run env PATH="${mock_bin}:${PATH}" CC="${mock_bin}/fake-cc" CXX="${mock_bin}/fake-cxx" bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [ ! -d "${TEST_RUNTIME_HOME}/source" ]
    [ ! -d "${TEST_RUNTIME_HOME}/builds" ]
    [ ! -d "${TEST_RUNTIME_HOME}/logs" ]
    [ -f "${TEST_RUNTIME_HOME}/releases/sentinel" ]
}

@test "fix2-13: compiler detection output is not contaminated by logging" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/gcc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "13.3.0"; else echo "gcc (Ubuntu) 13.3.0"; fi
EOF
    chmod +x "${mock_bin}/gcc"
    run bash -c '
        source "$LRB_SCRIPT"
        PATH="'"${mock_bin}"':${PATH}"
        unset CC
        out=$( { res=$(resolve_effective_compiler "CC" "gcc"); printf "%s" "$res"; } 2>"${TEST_RUNTIME_HOME}/err.log" )
        printf "%s" "$out" > "${TEST_RUNTIME_HOME}/out.txt"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/out.txt")" = "${mock_bin}/gcc|13.3.0" ]
    grep -q "Using default CC" "${TEST_RUNTIME_HOME}/err.log"
}

# ============================================================================
# LRB-001.FIX.3 Cross-Platform Toolchain Initialization Regression Tests
# ============================================================================

make_fix3_mock_bin() {
    local mock_bin="$1"
    local os="$2"
    mkdir -p "${mock_bin}"

    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    # Parse last argument for pattern
    p=""
    for a in "$@"; do p="$a"; done
    case "$p" in
        refs/tags/b*) echo "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c refs/tags/b100"; exit 0;;
        refs/tags/b100) echo "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c refs/tags/b100"; exit 0;;
        *3ea58b1*) echo "3ea58b123c87a5a9f414fd9cd7476092655e6b8f $p"; exit 0;;
        refs/tags/*) echo "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c $p"; exit 0;;
        refs/heads/*) exit 0;;
        HEAD) echo "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c HEAD"; exit 0;;
    esac
fi
exit 0
EOF
    chmod +x "${mock_bin}/git"

    if [ "$os" = "Darwin" ]; then
        cat > "${mock_bin}/uname" <<'EOF'
#!/bin/sh
case "$1" in
    -s) echo "Darwin" ;;
    -m) echo "arm64" ;;
    -n) echo "macos-test" ;;
    *) echo "Darwin" ;;
esac
EOF
        cat > "${mock_bin}/clang" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then exit 1; fi
echo "Apple clang version 21.0.0 (clang-2100.0.0.0)"
EOF
        cp "${mock_bin}/clang" "${mock_bin}/clang++"
        chmod +x "${mock_bin}/uname" "${mock_bin}/clang" "${mock_bin}/clang++"
    else
        # Linux
        cat > "${mock_bin}/uname" <<'EOF'
#!/bin/sh
case "$1" in
    -s) echo "Linux" ;;
    -m) echo "x86_64" ;;
    *) echo "Linux" ;;
esac
EOF
        cat > "${mock_bin}/gcc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "13.3.0"; else echo "gcc 13.3.0"; fi
EOF
        cp "${mock_bin}/gcc" "${mock_bin}/g++"
        chmod +x "${mock_bin}/uname" "${mock_bin}/gcc" "${mock_bin}/g++"
    fi
}

@test "fix3-01: macOS ARM64 with Metal dry-run succeeds without CUDA toolkit" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --ref 3ea58b123c87a5a9f414fd9cd7476092655e6b8f --backend metal --jobs 8 --output "${TEST_RUNTIME_HOME}/runtime" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Platform: macos/arm64" ]]
    [[ "$output" =~ "Backend: metal" ]]
    [[ ! "$output" =~ "CUDA version" ]]
    [[ ! "$output" =~ "unbound variable" ]]
}

@test "fix3-02: macOS ARM64 with Metal dry-run succeeds without ccache" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    run env PATH="${mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        have_cmd() {
            if [ "$1" = "ccache" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        main --ref 3ea58b123c87a5a9f414fd9cd7476092655e6b8f --backend metal --jobs 2 --output "'"${TEST_RUNTIME_HOME}/runtime"'" --dry-run
    '
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "ccache enabled" ]]
    [[ ! "$output" =~ "CMAKE_C_COMPILER_LAUNCHER" ]]
}

@test "fix3-03: Linux CPU backend dry-run succeeds without CUDA toolkit" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Linux"
    run env PATH="${mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        have_cmd() {
            if [ "$1" = "nvidia-smi" ] || [ "$1" = "nvcc" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        main --latest --backend cpu --jobs 2 --output "'"${TEST_RUNTIME_HOME}/runtime"'" --dry-run
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Platform: linux/x86_64" ]]
    [[ "$output" =~ "Backend: cpu" ]]
    [[ ! "$output" =~ "CUDA version" ]]
}

@test "fix3-04: Linux CUDA dry-run respects valid explicit compiler overrides" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Linux"
    cat > "${mock_bin}/my-gcc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "12.4.0"; else echo "gcc 12.4.0"; fi
EOF
    cat > "${mock_bin}/my-g++" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "12.4.0"; else echo "g++ 12.4.0"; fi
EOF
    cat > "${mock_bin}/host-g++" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpfullversion" ]; then echo "12.4.0"; else echo "g++ 12.4.0"; fi
EOF
    cat > "${mock_bin}/my-nvcc" <<'EOF'
#!/bin/sh
echo "Cuda compilation tools, release 12.0, V12.0.140"
EOF
    chmod +x "${mock_bin}/my-gcc" "${mock_bin}/my-g++" "${mock_bin}/host-g++" "${mock_bin}/my-nvcc"
    run env PATH="${mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        nvidia-smi() {
            case "$*" in
                -L*) echo "GPU 0: NVIDIA RTX 3060"; return 0;;
                *compute_cap*) echo "8.6"; return 0;;
            esac
            return 0
        }
        nvcc() { "${CUDACXX}" "$@"; }
        have_cmd() {
            case "$1" in
                nvidia-smi|nvcc) return 0;;
            esac
            command -v "$1" >/dev/null 2>&1
        }
        export CC="'"${mock_bin}/my-gcc"'"
        export CXX="'"${mock_bin}/my-g++"'"
        export CUDACXX="'"${mock_bin}/my-nvcc"'"
        export CUDAHOSTCXX="'"${mock_bin}/host-g++"'"
        main --latest --backend cuda --jobs 2 --output "'"${TEST_RUNTIME_HOME}/runtime"'" --dry-run
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Effective CC: ${mock_bin}/my-gcc (12.4.0)" ]]
    [[ "$output" =~ "Effective CXX: ${mock_bin}/my-g++ (12.4.0)" ]]
    [[ "$output" =~ "Effective CUDACXX: ${mock_bin}/my-nvcc (12.0.140)" ]]
    [[ "$output" =~ "Effective CUDAHOSTCXX: ${mock_bin}/host-g++ (12.4.0)" ]]
    [[ "$output" =~ "CMAKE_CUDA_ARCHITECTURES=86" ]]
}

@test "fix3-05: explicit CUDA backend with missing NVCC fails with diagnostic" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Linux"
    run env PATH="${mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        nvidia-smi() { echo "GPU 0: NVIDIA RTX 3060"; return 0; }
        have_cmd() {
            case "$1" in
                nvidia-smi) return 0;;
                nvcc) return 1;;
            esac
            command -v "$1" >/dev/null 2>&1
        }
        main --latest --backend cuda --output "'"${TEST_RUNTIME_HOME}/runtime"'" --dry-run
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "CUDA backend requested but nvcc (CUDA Toolkit) is missing" ]]
}

@test "fix3-06: auto backend selection on Apple Silicon chooses metal" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --latest --dry-run --output "${TEST_RUNTIME_HOME}/runtime"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Default backend: metal" ]]
    [[ "$output" =~ "Backend: metal" ]]
}

@test "fix3-07: repeated Metal dry-runs produce consistent fingerprints" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    local run_args=(--latest --backend metal --output "${TEST_RUNTIME_HOME}/runtime" --dry-run)

    out1=$(env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" "${run_args[@]}" 2>&1)
    fp1=$(echo "$out1" | grep "Build fingerprint:" | sed 's/.*Build fingerprint: //')
    id1=$(echo "$out1" | grep "Build ID:" | sed 's/.*Build ID: //')

    out2=$(env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" "${run_args[@]}" 2>&1)
    fp2=$(echo "$out2" | grep "Build fingerprint:" | sed 's/.*Build fingerprint: //')
    id2=$(echo "$out2" | grep "Build ID:" | sed 's/.*Build ID: //')

    [ -n "$fp1" ]
    [ "$fp1" = "$fp2" ]
    [ -n "$id1" ]
    [ "$id1" = "$id2" ]
}

@test "fix3-08: no irrelevant CUDA CMake arguments in Metal and CPU configurations" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    # Metal
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --latest --backend metal --dry-run --output "${TEST_RUNTIME_HOME}/r1"
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "CMAKE_CUDA_COMPILER" ]]
    [[ ! "$output" =~ "CMAKE_CUDA_HOST_COMPILER" ]]
    [[ ! "$output" =~ "CMAKE_CUDA_ARCHITECTURES" ]]
    [[ ! "$output" =~ "GGML_CUDA=ON" ]]

    # CPU
    local cpu_mock_bin="${TEST_RUNTIME_HOME}/cpu_mock_bin"
    make_fix3_mock_bin "${cpu_mock_bin}" "Linux"
    run env PATH="${cpu_mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        have_cmd() {
            case "$1" in
                nvidia-smi|nvcc) return 1;;
            esac
            command -v "$1" >/dev/null 2>&1
        }
        main --latest --backend cpu --dry-run --output "'"${TEST_RUNTIME_HOME}/r2"'"
    '
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "CMAKE_CUDA_COMPILER" ]]
    [[ ! "$output" =~ "CMAKE_CUDA_HOST_COMPILER" ]]
    [[ ! "$output" =~ "CMAKE_CUDA_ARCHITECTURES" ]]
    [[ ! "$output" =~ "GGML_CUDA=ON" ]]
    [[ "$output" =~ "GGML_CUDA=OFF" ]]
}

@test "fix3-09: no unbound variable errors in non-CUDA paths" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    # Metal
    make_fix3_mock_bin "${mock_bin}" "Darwin"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --latest --backend metal --dry-run --output "${TEST_RUNTIME_HOME}/r1"
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "unbound variable" ]]

    # CPU
    make_fix3_mock_bin "${mock_bin}" "Linux"
    run env PATH="${mock_bin}:${PATH}" bash -c '
        source "$LRB_SCRIPT"
        have_cmd() { if [ "$1" = "nvcc" ]; then return 1; fi; command -v "$1" >/dev/null 2>&1; }
        main --latest --backend cpu --dry-run --output "'"${TEST_RUNTIME_HOME}/r2"'"
    '
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "unbound variable" ]]
}

# ============================================================================
# LRB-001.FIX.4 Backend-Aware CMake Toolchain Verification Regression Tests
# ============================================================================

# Helper to create a mock CMakeCache.txt
make_cmake_cache() {
    local cache_file="$1"
    shift
    printf '%s\n' "$@" > "${cache_file}"
}

@test "fix4-01: Metal cache with only C and C++ compiler entries succeeds" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++" \
        "GGML_METAL:BOOL=ON" \
        "GGML_METAL_EMBED_LIBRARY:BOOL=ON" \
        "GGML_NATIVE:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        toolchain_matches_cmake_cache "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix4-02: CPU cache with only C and C++ compiler entries succeeds" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "GGML_CUDA:BOOL=OFF" \
        "GGML_METAL:BOOL=OFF"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        toolchain_matches_cmake_cache "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix4-03: CUDA cache with C, C++, CUDA and CUDA host compiler entries succeeds" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER:FILEPATH=/usr/bin/nvcc" \
        "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++" \
        "GGML_CUDA:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        toolchain_matches_cmake_cache "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix4-04: Metal verification without CUDA properties under set -euo pipefail succeeds" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "CMake toolchain verification passed (backend=metal)" ]]
}

@test "fix4-05: CPU verification without CUDA properties under set -euo pipefail succeeds" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "GGML_CUDA:BOOL=OFF"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "CMake toolchain verification passed (backend=cpu)" ]]
}

@test "fix4-06: missing required C compiler property fails with diagnostic" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake C compiler property missing from cache" ]]
    [[ "$output" =~ "backend=metal" ]]
    [[ "$output" =~ "/usr/bin/clang" ]]
}

@test "fix4-07: missing required C++ compiler property fails with diagnostic" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake C++ compiler property missing from cache" ]]
    [[ "$output" =~ "backend=metal" ]]
    [[ "$output" =~ "/usr/bin/clang++" ]]
}

@test "fix4-08: missing required CUDA compiler property fails with diagnostic" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++" \
        "GGML_CUDA:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler property missing from cache" ]]
    [[ "$output" =~ "/usr/bin/nvcc" ]]
}

@test "fix4-09: missing required CUDA host compiler property fails when requested" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER:FILEPATH=/usr/bin/nvcc" \
        "GGML_CUDA:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA host compiler property missing from cache" ]]
    [[ "$output" =~ "/usr/bin/g++" ]]
}

@test "fix4-10: C and C++ compiler mismatches are rejected" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake C compiler mismatch" ]]
    [[ "$output" =~ "CMake C++ compiler mismatch" ]]
    [[ "$output" =~ "backend=metal" ]]
}

@test "fix4-11: CUDA compiler and CUDA host compiler mismatches are rejected" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER:FILEPATH=/usr/bin/nvcc" \
        "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/clang++" \
        "GGML_CUDA:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/different-nvcc"
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler mismatch" ]]
    [[ "$output" =~ "CMake CUDA host compiler mismatch" ]]
}

@test "fix4-12: missing or unreadable CMakeCache.txt fails with diagnostic" {
    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}/nonexistent"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake cache not found" ]]
}

@test "fix4-13: STRING and FILEPATH cache entry types are both handled" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:STRING=/usr/bin/clang++" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix4-14: cache values containing spaces and equals signs are preserved" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang with spaces" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++=with=equals" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang with spaces"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++=with=equals"
        toolchain_matches_cmake_cache "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix4-15: both verification functions apply consistent backend-aware rules" {
    local cache_file="${TEST_RUNTIME_HOME}/CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++" \
        "GGML_METAL:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        # Both should succeed
        toolchain_matches_cmake_cache "'"${TEST_RUNTIME_HOME}"'"
        verify_toolchain_match "'"${TEST_RUNTIME_HOME}"'"
    '
    [ "$status" -eq 0 ]
}

# Test that mocked Metal build reaches cmake --build invocation
@test "fix4-16: mocked Metal build reaches cmake --build invocation" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        touch "$LOG_FILE"
        PLATFORM_OS=macos
        PLATFORM_ARCH=arm64
        PLATFORM_COMPILER="Apple Clang 21.0.0"
        SELECTED_BACKEND=metal
        SELECTED_JOBS=2
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        RESOLVED_COMMIT=3ea58b123c87a5a9f414fd9cd7476092655e6b8f
        RESOLVED_TAG=b13448
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=f9c5940dd07b27dc
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DGGML_METAL=ON)
        FORCE_BUILD=false
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 4.5.0"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2"
                printf "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang\nCMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++\nGGML_METAL:BOOL=ON\n" > "$2/CMakeCache.txt"
                return 0
            fi
            if [ "$1" = "--build" ]; then
                echo "MOCK BUILD EXECUTED"
                mkdir -p "$2/bin"
                cat > "$2/bin/llama-server" <<EOF
#!/bin/sh
if [ "\$1" = "--version" ]; then echo "llama-server test"; exit 0; fi
if [ "\$1" = "--help" ]; then echo "usage"; exit 0; fi
exit 0
EOF
                chmod +x "$2/bin/llama-server"
                return 0
            fi
            return 1
        }
        acquire_lock
        execute_build
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "MOCK BUILD EXECUTED" ]]
    [[ "$output" =~ "CMake toolchain verification passed (backend=metal)" ]]
    [ -d "${TEST_RUNTIME_HOME}/releases/test-build" ]
    [ -f "${TEST_RUNTIME_HOME}/releases/test-build/llama-server" ]
}

# Test that mocked CPU build reaches cmake --build invocation
@test "fix4-17: mocked CPU build reaches cmake --build invocation" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        touch "$LOG_FILE"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        SELECTED_JOBS=2
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        RESOLVED_COMMIT=d05926e610eaa78888e7ef07e34e8c2d3faa8a6c
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT=abc12345
        BUILD_ID=test-build-cpu
        BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF)
        FORCE_BUILD=false
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 3.28.3"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2"
                printf "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc\nCMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++\nGGML_CUDA:BOOL=OFF\n" > "$2/CMakeCache.txt"
                return 0
            fi
            if [ "$1" = "--build" ]; then
                echo "MOCK BUILD EXECUTED"
                mkdir -p "$2/bin"
                cat > "$2/bin/llama-server" <<EOF
#!/bin/sh
if [ "\$1" = "--version" ]; then echo "llama-server test"; exit 0; fi
if [ "\$1" = "--help" ]; then echo "usage"; exit 0; fi
exit 0
EOF
                chmod +x "$2/bin/llama-server"
                return 0
            fi
            return 1
        }
        acquire_lock
        execute_build
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "MOCK BUILD EXECUTED" ]]
    [[ "$output" =~ "CMake toolchain verification passed (backend=cpu)" ]]
    [ -d "${TEST_RUNTIME_HOME}/releases/test-build-cpu" ]
}

# Test that failed verification prevents compilation and publication
@test "fix4-18: failed verification prevents compilation and publication" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        touch "$LOG_FILE"
        PLATFORM_OS=macos
        PLATFORM_ARCH=arm64
        SELECTED_BACKEND=metal
        SELECTED_JOBS=2
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        RESOLVED_COMMIT=3ea58b123c87a5a9f414fd9cd7476092655e6b8f
        BUILD_ID=test-fail
        BUILD_CMAKE_ARGS=()
        FORCE_BUILD=false
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 4.5.0"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2"
                printf "CMAKE_C_COMPILER:FILEPATH=/usr/bin/different-clang\nCMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++\n" > "$2/CMakeCache.txt"
                return 0
            fi
            if [ "$1" = "--build" ]; then
                echo "ERROR: SHOULD NOT BE CALLED"
                return 0
            fi
            return 1
        }
        acquire_lock
        execute_build
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake C compiler mismatch" ]]
    [[ "$output" =~ "Aborting build" ]]
    [[ ! "$output" =~ "SHOULD NOT BE CALLED" ]]
    [ ! -d "${TEST_RUNTIME_HOME}/releases/test-fail" ]
}

# Test that lock cleanup follows verification failure
@test "fix4-19: lock cleanup following verification failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        RELEASES_DIR="$TEST_RUNTIME_HOME/releases"
        LOGS_DIR="$TEST_RUNTIME_HOME/logs"
        STATE_DIR="$TEST_RUNTIME_HOME/state"
        LOG_FILE="$LOGS_DIR/test.log"
        mkdir -p "$SOURCE_DIR" "$BUILDS_DIR" "$RELEASES_DIR" "$LOGS_DIR" "$STATE_DIR"
        touch "$LOG_FILE"
        PLATFORM_OS=macos
        PLATFORM_ARCH=arm64
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH="/usr/bin/clang"
        EFFECTIVE_CXX_PATH="/usr/bin/clang++"
        RESOLVED_COMMIT=3ea58b123c87a5a9f414fd9cd7476092655e6b8f
        BUILD_ID=test-lock-cleanup
        cmake() {
            if [ "$1" = "--version" ]; then echo "4.5.0"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2"
                printf "CMAKE_C_COMPILER:FILEPATH=/usr/bin/wrong\n" > "$2/CMakeCache.txt"
                return 0
            fi
            return 0
        }
        acquire_lock
        execute_build
    '
    [ "$status" -ne 0 ]
    [ ! -d "${TEST_RUNTIME_HOME}/state/locks/build.lock" ]
}

# ============================================================================
# LRB-001.FIX.5.B Integrity and Locking Regression Tests
# ============================================================================

FIX5B_COMMIT="d05926e610eaa78888e7ef07e34e8c2d3faa8a6c"
FIX5B_OTHER_COMMIT="3ea58b123c87a5a9f414fd9cd7476092655e6b8f"
FIX5B_FINGERPRINT="abc12345"

make_fix5b_binary() {
    local binary="$1"
    cat > "${binary}" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "llama-server test-version"
    exit 0
fi
if [ "$1" = "--help" ]; then
    echo "usage: llama-server"
    exit 0
fi
exit 0
EOF
    chmod +x "${binary}"
}

write_fix5b_metadata() {
    local metadata_file="$1"
    local sha="$2"
    local commit="$3"
    local fingerprint="$4"
    local schema="${5:-1}"
    local status="${6:-BUILD_VERIFIED}"
    jq -n \
        --argjson schema_version "${schema}" \
        --arg resolved_commit_sha "${commit}" \
        --arg build_configuration_fingerprint "${fingerprint}" \
        --arg binary_sha256 "${sha}" \
        --arg validation_status "${status}" \
        '{
            schema_version: $schema_version,
            resolved_commit_sha: $resolved_commit_sha,
            build_configuration_fingerprint: $build_configuration_fingerprint,
            binary_sha256: $binary_sha256,
            validation_status: $validation_status
        }' > "${metadata_file}"
}

create_fix5b_release() {
    local release_dir="$1"
    local commit="$2"
    local fingerprint="$3"
    mkdir -p "${release_dir}"
    make_fix5b_binary "${release_dir}/llama-server"
    local sha
    sha=$(sha256_file "${release_dir}/llama-server")
    write_fix5b_metadata "${release_dir}/metadata.json" "${sha}" "${commit}" "${fingerprint}"
}

create_fix5b_build() {
    local build_dir="$1"
    local commit="$2"
    local fingerprint="$3"
    mkdir -p "${build_dir}/bin"
    make_fix5b_binary "${build_dir}/bin/llama-server"
    local sha
    sha=$(sha256_file "${build_dir}/bin/llama-server")
    write_fix5b_metadata "${build_dir}/metadata.json" "${sha}" "${commit}" "${fingerprint}"
}

@test "fix5b-01: full SHA real-build resolution occurs after lock acquisition" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        prepare_source_repo() {
            if [[ -d "$STATE_DIR/locks/build.lock" && -f "$STATE_DIR/locks/build.lock/owner" ]]; then
                touch "$TEST_RUNTIME_HOME/lock_present_01"
            fi
            SOURCE_REPO_PREPARED=true
            return 0
        }
        git() {
            case "$*" in
                *"rev-parse --verify"*)
                    printf "%s\n" "'"${FIX5B_COMMIT}"'"
                    return 0
                    ;;
            esac
            return 0
        }
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() {
            BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
            BUILD_ID=test-build-01
            return 0
        }
        execute_build() { touch "$TEST_RUNTIME_HOME/execute_01"; return 0; }
        main --ref "'"${FIX5B_COMMIT}"'" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/lock_present_01" ]
    [ -f "${TEST_RUNTIME_HOME}/execute_01" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5b-02: abbreviated SHA real-build resolution occurs after lock acquisition" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        prepare_source_repo() {
            if [[ -d "$STATE_DIR/locks/build.lock" && -f "$STATE_DIR/locks/build.lock/owner" ]]; then
                touch "$TEST_RUNTIME_HOME/lock_present_02"
            fi
            SOURCE_REPO_PREPARED=true
            return 0
        }
        git() {
            case "$*" in
                *"ls-remote"*) return 0 ;;
                *"rev-parse --verify"*)
                    printf "%s\n" "'"${FIX5B_COMMIT}"'"
                    return 0
                    ;;
            esac
            return 0
        }
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() {
            BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
            BUILD_ID=test-build-02
            return 0
        }
        execute_build() { touch "$TEST_RUNTIME_HOME/execute_02"; return 0; }
        main --ref abc1234 --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/lock_present_02" ]
    [ -f "${TEST_RUNTIME_HOME}/execute_02" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5b-03: source preparation cannot mutate repository before lock acquisition" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        git() {
            case "$*" in
                *"clone "*) { [[ -d "$STATE_DIR/locks/build.lock" ]] && touch "$TEST_RUNTIME_HOME/clone_with_lock_03" || touch "$TEST_RUNTIME_HOME/mutation_without_lock_03"; return 0; } ;;
                *"rev-parse --verify"*) printf "%s\n" "'"${FIX5B_COMMIT}"'"; return 0 ;;
            esac
            return 0
        }
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() { BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"; BUILD_ID=test-build-03; return 0; }
        execute_build() { return 0; }
        main --ref "'"${FIX5B_COMMIT}"'" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/clone_with_lock_03" ]
    [ ! -f "${TEST_RUNTIME_HOME}/mutation_without_lock_03" ]
}

@test "fix5b-04: clone, fetch and checkout execute while runtime lock is owned" {
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME/clone-runtime"
        SOURCE_DIR="$RUNTIME_HOME/source/llama.cpp"
        STATE_DIR="$RUNTIME_HOME/state"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=false
        git() {
            case "$*" in
                *"clone "*) { [[ -d "$STATE_DIR/locks/build.lock" ]] && touch "$TEST_RUNTIME_HOME/clone_locked" || touch "$TEST_RUNTIME_HOME/clone_unlocked"; mkdir -p "$SOURCE_DIR/.git"; return 0; } ;;
                *"remote get-url origin"*) echo "https://github.com/ggml-org/llama.cpp.git"; return 0 ;;
                *"rev-parse --verify"*) echo "$RESOLVED_COMMIT"; return 0 ;;
                *"status --porcelain"*) return 0 ;;
                *"checkout --detach"*) { [[ -d "$STATE_DIR/locks/build.lock" ]] && touch "$TEST_RUNTIME_HOME/checkout_locked" || touch "$TEST_RUNTIME_HOME/checkout_unlocked"; return 0; } ;;
            esac
            return 0
        }
        acquire_lock
        prepare_source_repo
        manage_source
        release_lock
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/clone_locked" ]
    [ -f "${TEST_RUNTIME_HOME}/checkout_locked" ]
    [ ! -f "${TEST_RUNTIME_HOME}/clone_unlocked" ]
    [ ! -f "${TEST_RUNTIME_HOME}/checkout_unlocked" ]

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME/fetch-runtime"
        SOURCE_DIR="$RUNTIME_HOME/source/llama.cpp"
        STATE_DIR="$RUNTIME_HOME/state"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=false
        mkdir -p "$SOURCE_DIR/.git"
        git() {
            case "$*" in
                *"remote get-url origin"*) echo "https://github.com/ggml-org/llama.cpp.git"; return 0 ;;
                *"fetch origin"*) { [[ -d "$STATE_DIR/locks/build.lock" ]] && touch "$TEST_RUNTIME_HOME/fetch_locked" || touch "$TEST_RUNTIME_HOME/fetch_unlocked"; return 0; } ;;
                *"rev-parse --verify"*) echo "$RESOLVED_COMMIT"; return 0 ;;
                *"status --porcelain"*) return 0 ;;
                *"checkout --detach"*) { [[ -d "$STATE_DIR/locks/build.lock" ]] && touch "$TEST_RUNTIME_HOME/fetch_checkout_locked" || touch "$TEST_RUNTIME_HOME/fetch_checkout_unlocked"; return 0; } ;;
            esac
            return 0
        }
        acquire_lock
        prepare_source_repo
        manage_source
        release_lock
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/fetch_locked" ]
    [ -f "${TEST_RUNTIME_HOME}/fetch_checkout_locked" ]
    [ ! -f "${TEST_RUNTIME_HOME}/fetch_unlocked" ]
    [ ! -f "${TEST_RUNTIME_HOME}/fetch_checkout_unlocked" ]
}

@test "fix5b-05: failed lock acquisition prevents source mutation" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local lock_dir="${runtime}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    {
        printf 'pid=%s\n' "$$"
        printf 'host=%s\n' "$(uname -n)"
        printf 'token=live-token\n'
        printf 'acquired=%s\n' "$(date +%s)"
    } > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        resolve_version() { touch "$TEST_RUNTIME_HOME/resolved_05"; return 0; }
        prepare_source_repo() { touch "$TEST_RUNTIME_HOME/prepared_05"; return 0; }
        manage_source() { touch "$TEST_RUNTIME_HOME/managed_05"; return 0; }
        execute_build() { touch "$TEST_RUNTIME_HOME/built_05"; return 0; }
        main --ref "'"${FIX5B_COMMIT}"'" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Could not acquire lock after 1s" ]]
    [ ! -f "${TEST_RUNTIME_HOME}/resolved_05" ]
    [ ! -f "${TEST_RUNTIME_HOME}/prepared_05" ]
    [ ! -f "${TEST_RUNTIME_HOME}/managed_05" ]
    [ ! -f "${TEST_RUNTIME_HOME}/built_05" ]
    [ -d "${lock_dir}/build.lock" ]
}

@test "fix5b-06: concurrent processes targeting same runtime cannot mutate shared source concurrently" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local mutation="${TEST_RUNTIME_HOME}/mutation.log"
    local ready_a="${TEST_RUNTIME_HOME}/ready_a"
    local release_a="${TEST_RUNTIME_HOME}/release_a"
    local started_b="${TEST_RUNTIME_HOME}/started_b"
    local attempt_b="${TEST_RUNTIME_HOME}/attempt_b"
    local done_a="${TEST_RUNTIME_HOME}/done_a"
    local done_b="${TEST_RUNTIME_HOME}/done_b"

    bash -c '
        source "$LRB_SCRIPT"
        STATE_DIR="$1/state"
        acquire_lock
        touch "$2"
        while [ ! -f "$3" ]; do sleep 0.05; done
        echo A >> "$4"
        release_lock
        touch "$5"
    ' _ "${runtime}" "${ready_a}" "${release_a}" "${mutation}" "${done_a}" &
    local pid_a=$!
    FIX5B_BG_PIDS="${pid_a}"

    local i=0
    while [ $i -lt 100 ] && [ ! -f "${ready_a}" ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -f "${ready_a}" ]

    LLAMA_LOCK_TIMEOUT=5 bash -c '
        source "$LRB_SCRIPT"
        STATE_DIR="$1/state"
        LOCK_FILE="$STATE_DIR/locks/build.lock"
        attempt_file="$2"
        mkdir() {
            if [ "$1" = "${LOCK_FILE}" ]; then
                touch "${attempt_file}"
            fi
            command mkdir "$@"
        }
        touch "$3"
        acquire_lock
        echo B >> "$4"
        release_lock
        touch "$5"
    ' _ "${runtime}" "${attempt_b}" "${started_b}" "${mutation}" "${done_b}" &
    local pid_b=$!
    FIX5B_BG_PIDS="${FIX5B_BG_PIDS} ${pid_b}"

    i=0
    while [ $i -lt 100 ] && [ ! -f "${started_b}" ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -f "${started_b}" ]

    i=0
    while [ $i -lt 100 ] && [ ! -f "${attempt_b}" ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -f "${attempt_b}" ]

    # B attempted lock acquisition while A still owns the lock.
    [ "$(sed -n 's/^pid=//p' "${runtime}/state/locks/build.lock/owner")" = "${pid_a}" ]
    [ ! -f "${mutation}" ]
    [ ! -f "${done_b}" ]

    touch "${release_a}"
    wait "${pid_a}"
    wait "${pid_b}"
    FIX5B_BG_PIDS=""
    [ "$(sed -n '1p' "${mutation}")" = "A" ]
    [ "$(sed -n '2p' "${mutation}")" = "B" ]
    [ "$(wc -l < "${mutation}" | tr -d ' ')" = "2" ]
    [ -f "${done_a}" ]
    [ -f "${done_b}" ]
}

@test "fix5b-07: resolution failure releases the owned lock" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        resolve_version() {
            if [[ -d "$STATE_DIR/locks/build.lock" ]]; then
                touch "$TEST_RUNTIME_HOME/lock_before_resolution_07"
            fi
            return 1
        }
        main --latest --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -ne 0 ]
    [ -f "${TEST_RUNTIME_HOME}/lock_before_resolution_07" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5b-08: source preparation failure releases the owned lock" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        prepare_source_repo() {
            if [[ -d "$STATE_DIR/locks/build.lock" ]]; then
                touch "$TEST_RUNTIME_HOME/lock_before_source_08"
            fi
            return 1
        }
        main --ref "'"${FIX5B_COMMIT}"'" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -ne 0 ]
    [ -f "${TEST_RUNTIME_HOME}/lock_before_source_08" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5b-09: dependency validation failure does not acquire a lock" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 1; }
        acquire_lock() { touch "$TEST_RUNTIME_HOME/lock_called_09"; return 0; }
        main --latest --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -ne 0 ]
    [ ! -f "${TEST_RUNTIME_HOME}/lock_called_09" ]
    [ ! -d "${runtime}/state/locks" ]
}

@test "fix5b-10: dry-run does not acquire a persistent lock or mutate source" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        acquire_lock() { touch "$TEST_RUNTIME_HOME/lock_called_10"; return 0; }
        prepare_source_repo() { touch "$TEST_RUNTIME_HOME/prepare_called_10"; return 0; }
        manage_source() { touch "$TEST_RUNTIME_HOME/manage_called_10"; return 0; }
        git() { [[ "$1" == "ls-remote" ]] && return 0; touch "$TEST_RUNTIME_HOME/git_mutation_10"; return 0; }
        main --dry-run --ref "'"${FIX5B_COMMIT}"'" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_RUNTIME_HOME}/lock_called_10" ]
    [ ! -f "${TEST_RUNTIME_HOME}/prepare_called_10" ]
    [ ! -f "${TEST_RUNTIME_HOME}/manage_called_10" ]
    [ ! -f "${TEST_RUNTIME_HOME}/git_mutation_10" ]
    [ ! -d "${runtime}/state" ]
    [ ! -d "${runtime}/source" ]
}

@test "fix5b-11: informational commands do not acquire a build lock" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    run bash "$LRB_SCRIPT" --help
    [ "$status" -eq 0 ]
    [ ! -d "${runtime}/state/locks" ]

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        acquire_lock() { touch "$TEST_RUNTIME_HOME/info_lock_11"; return 0; }
        main --info --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_RUNTIME_HOME}/info_lock_11" ]
    [ ! -d "${runtime}/state/locks" ]

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=2
            PLATFORM_COMPILER="GCC 13.3.0"
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CC_VERSION=13.3.0
            EFFECTIVE_CXX_PATH=/usr/bin/g++
            EFFECTIVE_CXX_VERSION=13.3.0
            EFFECTIVE_CUDACXX_PATH=""
            EFFECTIVE_CUDACXX_VERSION=""
            EFFECTIVE_CUDAHOSTCXX_PATH=""
            EFFECTIVE_CUDAHOSTCXX_VERSION=""
        }
        validate_dependencies() { return 0; }
        acquire_lock() { touch "$TEST_RUNTIME_HOME/check_lock_11"; return 0; }
        main --check --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_RUNTIME_HOME}/check_lock_11" ]
    [ ! -d "${runtime}/state/locks" ]
}

@test "fix5b-12: existing ownership and stale-lock protections remain functional" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks"
    mkdir -p "${lock_dir}/build.lock"
    sleep 0.1 &
    local dead_pid=$!
    wait "${dead_pid}" 2>/dev/null || true
    {
        printf 'pid=%s\n' "${dead_pid}"
        printf 'host=%s\n' "$(uname -n)"
        printf 'token=dead-token\n'
        printf 'acquired=%s\n' "$(date +%s)"
    } > "${lock_dir}/build.lock/owner"

    run env LLAMA_LOCK_TIMEOUT=1 bash -c 'source "$LRB_SCRIPT"; STATE_DIR="$TEST_RUNTIME_HOME/state"; acquire_lock'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "not running" ]]
    [[ "$output" =~ "Manual removal required" ]]
    [ -d "${lock_dir}/build.lock" ]
    [ -f "${lock_dir}/build.lock/owner" ]

    run bash -c 'source "$LRB_SCRIPT"; LOCK_FILE="$TEST_RUNTIME_HOME/state/locks/build.lock"; LOCK_TOKEN="other-token"; LOCK_ACQUIRED=true; release_lock; [ -d "$LOCK_FILE" ]'
    [ "$status" -eq 0 ]
    [[ "$output" =~ "not owned by this invocation" ]]
    [ -d "${lock_dir}/build.lock" ]
}

@test "fix5b-13: valid release with matching independently calculated SHA256 is reused" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=test-build
        FORCE_BUILD=false
        cmake() { echo "SHOULD_NOT_BUILD"; return 1; }
        execute_build
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Existing verified release found" ]]
    [[ "$output" =~ "Reused release SHA256" ]]
}

@test "fix5b-14: valid existing build with matching SHA256 is reusable" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local build_dir="${runtime}/builds/test-build"
    create_fix5b_build "${build_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=test-build
        FORCE_BUILD=false
        cmake() { echo "SHOULD_NOT_BUILD"; return 1; }
        stage_release() { echo "STAGED_FROM_BUILD"; return 0; }
        execute_build
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Existing verified build found" ]]
    [[ "$output" =~ "STAGED_FROM_BUILD" ]]
}

@test "fix5b-15: modified executable is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    echo "# corrupted" >> "${release_dir}/llama-server"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Binary SHA256 mismatch" ]]
}

@test "fix5b-16: truncated executable is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    : > "${release_dir}/llama-server"
    chmod +x "${release_dir}/llama-server"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Binary SHA256 mismatch" ]]
}

@test "fix5b-17: missing executable is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    rm "${release_dir}/llama-server"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Missing executable" ]]
}

@test "fix5b-18: non-executable binary is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    chmod -x "${release_dir}/llama-server"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid executable permissions" ]]
}

@test "fix5b-19: missing metadata is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    rm "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Missing metadata" ]]
}

@test "fix5b-20: malformed JSON metadata is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    echo "{ invalid json" > "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid JSON metadata" ]]
}

@test "fix5b-21: unsupported metadata schema version is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    local sha
    sha=$(sha256_file "${release_dir}/llama-server")
    write_fix5b_metadata "${release_dir}/metadata.json" "${sha}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}" 2

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Unsupported metadata schema_version" ]]
}

@test "fix5b-22: missing stored binary SHA256 is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    jq 'del(.binary_sha256)' "${release_dir}/metadata.json" > "${release_dir}/metadata.tmp"
    mv "${release_dir}/metadata.tmp" "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Missing binary_sha256" ]]
}

@test "fix5b-23: malformed stored binary SHA256 is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    jq '.binary_sha256 = "not-a-valid-sha256"' "${release_dir}/metadata.json" > "${release_dir}/metadata.tmp"
    mv "${release_dir}/metadata.tmp" "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Malformed stored binary_sha256" ]]
}

@test "fix5b-24: incorrect stored SHA256 with unchanged binary is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    local actual_sha before_sha zero_sha
    actual_sha=$(sha256_file "${release_dir}/llama-server")
    before_sha="${actual_sha}"
    zero_sha=$(printf '%064d' 0)
    jq --arg sha "${zero_sha}" '.binary_sha256 = $sha' "${release_dir}/metadata.json" > "${release_dir}/metadata.tmp"
    mv "${release_dir}/metadata.tmp" "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Binary SHA256 mismatch" ]]
    [ "$(sha256_file "${release_dir}/llama-server")" = "${before_sha}" ]
    [ "${before_sha}" != "${zero_sha}" ]
}

@test "fix5b-25: resolved commit mismatch is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_OTHER_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Resolved commit mismatch" ]]
}

@test "fix5b-26: build fingerprint mismatch is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="deadbeefdeadbeef"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Build fingerprint mismatch" ]]
}

@test "fix5b-27: unexpected validation status is rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    jq '.validation_status = "BUILD_FAILED"' "${release_dir}/metadata.json" > "${release_dir}/metadata.tmp"
    mv "${release_dir}/metadata.tmp" "${release_dir}/metadata.json"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Unexpected validation_status" ]]
}

@test "fix5b-28: SHA256 calculation failure is reported and rejected" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        sha256_file() { return 1; }
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Failed to calculate SHA256" ]]
}

@test "fix5b-29: corrupted executable is never executed" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    local sentinel="${TEST_RUNTIME_HOME}/executed-sentinel"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    cat > "${release_dir}/llama-server" <<'EOF'
#!/bin/sh
touch "${SENTINEL_FILE}"
exit 0
EOF
    chmod +x "${release_dir}/llama-server"

    run env SENTINEL_FILE="${sentinel}" bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        verify_existing_release "'"${release_dir}"'"
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Binary SHA256 mismatch" ]]
    [ ! -f "${sentinel}" ]
}

@test "fix5b-30: invalid artifact is never reported as reused" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    echo "# corrupted" >> "${release_dir}/llama-server"

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        STATE_DIR="'"${runtime}/state"'"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=test-build
        FORCE_BUILD=false
        cmake() { return 1; }
        execute_build
    '
    [ "$status" -ne 0 ]
    [[ ! "$output" =~ "Existing verified release found" ]]
    [[ ! "$output" =~ "Reused release SHA256" ]]
    [[ "$output" =~ "Binary SHA256 mismatch" ]]
}

@test "fix5b-31: valid replacement publication replaces the previous release" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    local new_build="${TEST_RUNTIME_HOME}/newbuild"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    mkdir -p "${new_build}"
    cat > "${new_build}/llama-server" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "llama-server replacement-version"
    exit 0
fi
if [ "$1" = "--help" ]; then
    echo "usage: llama-server"
    exit 0
fi
exit 0
EOF
    chmod +x "${new_build}/llama-server"
    local new_sha
    new_sha=$(sha256_file "${new_build}/llama-server")

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        STATE_DIR="'"${runtime}/state"'"
        LOG_FILE=""
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        PLATFORM_COMPILER="GCC 13.3.0"
        SELECTED_BACKEND=cpu
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        RESOLVED_TAG=b100
        REQUESTED_REFERENCE=latest
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=test-build
        BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF)
        FORCE_BUILD=true
        cmake() { echo "cmake version 3.28.3"; }
        stage_release "'"${new_build}"'"
    '
    [ "$status" -eq 0 ]
    [ "$(sha256_file "${release_dir}/llama-server")" = "${new_sha}" ]
    [ "$(jq -r '.binary_sha256' "${release_dir}/metadata.json")" = "${new_sha}" ]
    [ -z "$(find "${runtime}/releases" -maxdepth 1 -name '.backup-release-*' -print)" ]
    [ -z "$(find "${runtime}/releases" -maxdepth 1 -name '.tmp-release-*' -print)" ]
}

@test "fix5b-32: invalid metadata is not silently regenerated" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local release_dir="${runtime}/releases/test-build"
    create_fix5b_release "${release_dir}" "${FIX5B_COMMIT}" "${FIX5B_FINGERPRINT}"
    echo "{ invalid json" > "${release_dir}/metadata.json"
    local before
    before=$(cat "${release_dir}/metadata.json")

    run bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        STATE_DIR="'"${runtime}/state"'"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=test-build
        FORCE_BUILD=false
        cmake() { return 1; }
        execute_build
    '
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Invalid JSON metadata" ]]
    [[ ! "$output" =~ "Existing verified release found" ]]
    [ "$(cat "${release_dir}/metadata.json")" = "${before}" ]
}

# ============================================================================
# LRB-001.FIX.5.C Regression Tests (fix5c-r12-01 through fix5c-r12-22)
# ============================================================================

@test "fix5c-r12-01: remote_ls_remote succeeds on valid refs output" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b1"; return 0; }
        remote_ls_remote "refs/tags/b1"
        [ "$REMOTE_LS_OUT" = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b1" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-02: remote_ls_remote returns 1 on empty output" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo ""; return 0; }
        remote_ls_remote "refs/tags/missing"
    '
    [ "$status" -eq 1 ]
}

@test "fix5c-r12-03: remote_ls_remote returns 2 on transport failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { return 128; }
        remote_ls_remote "refs/tags/b1"
    '
    [ "$status" -eq 2 ]
}

@test "fix5c-r12-04: remote_ls_remote returns 3 on malformed output bad sha length" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "shortsha refs/tags/b1"; return 0; }
        remote_ls_remote "refs/tags/b1"
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-05: remote_ls_remote returns 3 on malformed output invalid ref name" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 invalid-ref"; return 0; }
        remote_ls_remote "invalid-ref"
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-06: remote_ls_remote returns 3 on contradictory duplicate refs" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b1"
            echo "1111111111111111111111111111111111111111 refs/tags/b1"
            return 0
        }
        remote_ls_remote "refs/tags/b1"
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-07: remote_ls_remote handles empty query argument safely" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 HEAD"; return 0; }
        remote_ls_remote ""
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-08: remote_ls_remote handles multiple query patterns correctly" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b1"
            echo "1111111111111111111111111111111111111111 refs/heads/main"
            return 0
        }
        remote_ls_remote "refs/tags/b1" "refs/heads/main"
        [ -n "$REMOTE_LS_OUT" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-09: resolve_tag_ref resolves lightweight tag correctly" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b100"
            return 0
        }
        commit=$(resolve_tag_ref "b100")
        [ "$commit" = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-10: resolve_tag_ref resolves annotated tag peeled commit correctly" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b100"
            echo "2222222222222222222222222222222222222222 refs/tags/b100^{}"
            return 0
        }
        commit=$(resolve_tag_ref "b100")
        [ "$commit" = "2222222222222222222222222222222222222222" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-11: resolve_tag_ref returns 1 when tag is absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo ""; return 0; }
        resolve_tag_ref "missing"
    '
    [ "$status" -eq 1 ]
}

@test "fix5c-r12-12: resolve_tag_ref returns 2 on transport failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { return 128; }
        resolve_tag_ref "b100"
    '
    [ "$status" -eq 2 ]
}

@test "fix5c-r12-13: resolve_tag_ref returns 3 on malformed peeled without base response" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "2222222222222222222222222222222222222222 refs/tags/b100^{}"
            return 0
        }
        resolve_tag_ref "b100"
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-14: resolve_branch_ref resolves valid branch correctly" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/heads/main"
            return 0
        }
        commit=$(resolve_branch_ref "main")
        [ "$commit" = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-15: resolve_branch_ref returns 1 when branch is absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo ""; return 0; }
        resolve_branch_ref "missing"
    '
    [ "$status" -eq 1 ]
}

@test "fix5c-r12-16: resolve_branch_ref returns 2 on transport failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { return 128; }
        resolve_branch_ref "main"
    '
    [ "$status" -eq 2 ]
}

@test "fix5c-r12-17: resolve_branch_ref returns 3 on malformed response" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "badresponse"; return 0; }
        resolve_branch_ref "main"
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-18: resolve_nightly resolves default HEAD reference correctly" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 HEAD"
            echo "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/heads/main"
            return 0
        }
        resolve_nightly
        [ "$RESOLVED_COMMIT" = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-19: resolve_nightly returns 1 when HEAD is absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo ""; return 0; }
        resolve_nightly
    '
    [ "$status" -eq 1 ]
}

@test "fix5c-r12-20: resolve_nightly returns 2 on transport failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { return 128; }
        resolve_nightly
    '
    [ "$status" -eq 2 ]
}

@test "fix5c-r12-21: resolve_nightly returns 3 on malformed response" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() { echo "invalid HEAD"; return 0; }
        resolve_nightly
    '
    [ "$status" -eq 3 ]
}

@test "fix5c-r12-22: validate_remote_ls_response correctly filters valid and invalid formats" {
    run bash -c '
        source "$LRB_SCRIPT"
        validate_remote_ls_response "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 HEAD"
        validate_remote_ls_response "e3b0c44298fc1c149afbf4c8996fb92427ae41e4 refs/tags/b1"
        rc=0
        validate_remote_ls_response "shortsha refs/tags/b1" || rc=$?
        [ "$rc" -eq 3 ]
    '
    [ "$status" -eq 0 ]
}
