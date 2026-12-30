#!/usr/bin/env bats
# shellcheck disable=SC2016 # Child-shell fixtures intentionally defer variable expansion.

# ============================================================================
# LRB-001 and LRB-001.FIX automated regression suite
# ============================================================================

setup() {
    export LRB_SCRIPT="${BATS_TEST_DIRNAME}/../llama-builder.sh"
    export TEST_RUNTIME_HOME="/tmp/lrb-test-$$"
    export PLATFORM_OS=linux
    export GIT_ALLOW_PROTOCOL=file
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

make_git_resolution_fixture() {
    local mock_bin="$1"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
[ "$1" = "ls-remote" ] || exit 0
printf '%s\n' "$*" >>"${R15_GIT_LOG:-/dev/null}"
shift 2
if [ -n "${R15_GIT_ERROR_TEXT:-}" ]; then
    printf '%s\n' "${R15_GIT_ERROR_TEXT}" >&2
    exit 1
fi
for pattern in "$@"; do
    case "$pattern" in
        "refs/tags/b*")
            [ -z "${R15_GIT_TAGS:-}" ] || printf '%s\n' "${R15_GIT_TAGS}"
            ;;
        HEAD)
            [ -z "${R15_GIT_HEAD_SHA:-}" ] ||
                printf '%s %s\n' "${R15_GIT_HEAD_SHA}" "HEAD"
            ;;
        refs/tags/*)
            tag="${pattern#refs/tags/}"
            peeled=false
            case "$tag" in
                *'^{}')
                    peeled=true
                    tag="${tag%'^{}'}"
                    ;;
            esac
            if [ "${tag}" = "${R15_GIT_TAG_NAME:-}" ]; then
                if [ "${peeled}" = "true" ]; then
                    [ -z "${R15_GIT_TAG_PEELED:-}" ] ||
                        printf '%s %s\n' "${R15_GIT_TAG_PEELED}" "refs/tags/${tag}^{}"
                else
                    [ -z "${R15_GIT_TAG_SHA:-}" ] ||
                        printf '%s %s\n' "${R15_GIT_TAG_SHA}" "refs/tags/${tag}"
                fi
            fi
            ;;
        refs/heads/*)
            branch="${pattern#refs/heads/}"
            if [ "${branch}" = "${R15_GIT_BRANCH_NAME:-}" ] &&
                [ -n "${R15_GIT_BRANCH_SHA:-}" ]; then
                printf '%s %s\n' "${R15_GIT_BRANCH_SHA}" "refs/heads/${branch}"
            fi
            ;;
    esac
done
exit 0
EOF
    chmod +x "${mock_bin}/git"
}

make_readelf_mock_bin() {
    local mock_bin="$1"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/readelf" <<'EOF'
#!/bin/sh
case "$1" in
    --version)
        echo "GNU readelf (GNU Binutils) 2.40"
        ;;
    --help)
        if [ "${MOCK_READELF_UNSUPPORTED:-false}" = "true" ]; then
            echo "  -W --wide   Display wide output"
        else
            echo "  -W --wide   Display wide output"
            echo "  -d --dynamic Display the dynamic section"
        fi
        ;;
    --wide)
        if [ "${MOCK_READELF_FAIL:-false}" = "true" ]; then
            echo "mock readelf inspection failure" >&2
            exit 1
        fi
        if [ -n "${MOCK_READELF_OUTPUT_FILE:-}" ]; then
            cat "${MOCK_READELF_OUTPUT_FILE}"
        else
            cat <<'OUTPUT'
Dynamic section at offset 0x0 contains 0 entries:
  Tag        Type                         Name/Value
OUTPUT
        fi
        ;;
    *)
        exit 2
        ;;
esac
EOF
    chmod +x "${mock_bin}/readelf"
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
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local tags=$'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100\ncccccccccccccccccccccccccccccccccccccccc refs/tags/b99'
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="${tags}" R15_GIT_TAG_NAME=b100 \
        R15_GIT_TAG_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        R15_GIT_TAG_PEELED=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b100" ]
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
        [ "$SELECTED_VERSION" = "latest (b100)" ]
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving latest release from git tags" ]]
}

@test "network: connection timeout produces actionable error" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_ERROR_TEXT="Connection timed out" \
        bash -c 'source "$LRB_SCRIPT"; resolve_latest_release'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to list upstream tags" ]]
    [[ "$output" =~ "Connection timed out" ]]
}

@test "network: transfer timeout produces actionable error" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_ERROR_TEXT="Operation timed out after 30000 milliseconds" \
        bash -c 'source "$LRB_SCRIPT"; resolve_latest_release'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Operation timed out" ]]
}

@test "network: git failure produces actionable error" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_ERROR_TEXT="Connection refused" \
        bash -c 'source "$LRB_SCRIPT"; resolve_latest_release'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to list upstream tags" ]]
    [[ "$output" =~ "Connection refused" ]]
}

@test "network: non-release tags are ignored" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local tags=$'dddddddddddddddddddddddddddddddddddddddd refs/tags/master\neeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee refs/tags/not-a-release'
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 R15_GIT_TAGS="${tags}" \
        bash -c 'source "$LRB_SCRIPT"; resolve_latest_release'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "No b-prefixed release tags found" ]]
}

@test "network: empty tag response produces actionable error" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        bash -c 'source "$LRB_SCRIPT"; resolve_latest_release'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "No b-prefixed release tags found" ]]
}

@test "network: empty commit API response fails resolution clearly" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        bash -c 'source "$LRB_SCRIPT"; resolve_ref deadbeef'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "empty response for commit" ]]
    [[ "$output" =~ "Failed to resolve reference" ]]
}

@test "network: lightweight tag resolves to tag object SHA" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="ffffffffffffffffffffffffffffffffffffffff refs/tags/b200" \
        R15_GIT_TAG_NAME=b200 \
        R15_GIT_TAG_SHA=ffffffffffffffffffffffffffffffffffffffff \
        bash -c '
        source "$LRB_SCRIPT"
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
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        bash -c '
        source "$LRB_SCRIPT"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        curl() { touch "$TEST_RUNTIME_HOME/curl_called"; return 1; }
        resolve_latest_release
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/curl_called" ]
}

@test "fix5c-a03: git provider works without curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        bash -c '
        source "$LRB_SCRIPT"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a04: git provider selects highest numeric bNNNN tag" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local tags=$'1111111111111111111111111111111111111111 refs/tags/b9\n2222222222222222222222222222222222222222 refs/tags/b10\n3333333333333333333333333333333333333333 refs/tags/b99\n4444444444444444444444444444444444444444 refs/tags/b100'
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 R15_GIT_TAGS="${tags}" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=4444444444444444444444444444444444444444 \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
        [ "$RESOLVED_COMMIT" = "4444444444444444444444444444444444444444" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a05: git provider ignores unrelated and malformed tags" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local tags=$'1111111111111111111111111111111111111111 refs/tags/master\n2222222222222222222222222222222222222222 refs/tags/not-a-release\n3333333333333333333333333333333333333333 refs/tags/b\n4444444444444444444444444444444444444444 refs/tags/b12x\n5555555555555555555555555555555555555555 refs/tags/b100'
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 R15_GIT_TAGS="${tags}" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=5555555555555555555555555555555555555555 \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b100" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a06: git provider orders numeric suffixes numerically" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local tags=$'1111111111111111111111111111111111111111 refs/tags/b9\n2222222222222222222222222222222222222222 refs/tags/b10'
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 R15_GIT_TAGS="${tags}" \
        R15_GIT_TAG_NAME=b10 R15_GIT_TAG_SHA=2222222222222222222222222222222222222222 \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release_git
        [ "$RESOLVED_TAG" = "b10" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a07a: git provider resolves annotated tags to peeled commit" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b100" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        R15_GIT_TAG_PEELED=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release_git
        [ "$RESOLVED_COMMIT" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a07b: git provider resolves lightweight tags to tag commit" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="cccccccccccccccccccccccccccccccccccccccc refs/tags/b200" \
        R15_GIT_TAG_NAME=b200 R15_GIT_TAG_SHA=cccccccccccccccccccccccccccccccccccccccc \
        bash -c '
        source "$LRB_SCRIPT"
        resolve_latest_release_git
        [ "$RESOLVED_COMMIT" = "cccccccccccccccccccccccccccccccccccccccc" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-a08: explicit github provider uses releases/latest endpoint" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAG_NAME=b100 \
        R15_GIT_TAG_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        R15_GIT_TAG_PEELED=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
        bash -c '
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
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
: >"$R15_GIT_MARKER"
exit 0
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R15_GIT_MARKER="${TEST_RUNTIME_HOME}/git_called" bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() { return 1; }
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
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
        bash -c '
        source "$LRB_SCRIPT"
        RELEASE_PROVIDER=github
        curl() { touch "$TEST_RUNTIME_HOME/curl_called"; return 1; }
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
    local mock_bin="${TEST_RUNTIME_HOME}/mirror-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    shift
    [ "$1" = "https://github.com/ggml-org/llama.cpp.git" ] && shift
    set -- ls-remote "$R15_GIT_MIRROR" "$@"
fi
exec "$R15_REAL_GIT" "$@"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R15_GIT_MIRROR="${mirror}" R15_REAL_GIT="$(command -v git)" \
        bash -c 'source "$LRB_SCRIPT"; GIT_RETRY=1; GIT_TIMEOUT=10; resolve_latest_release_git 2>/dev/null; printf "%s|%s" "$RESOLVED_TAG" "$RESOLVED_COMMIT"'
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
        validate_linux_elf() { return 0; }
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
        validate_linux_elf() { return 0; }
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
    [[ "$output" == *"CUDA Toolkit (nvcc) is missing"* ]]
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
    local resolved_sha
    resolved_sha=$(git -C "${repo}" rev-parse HEAD)

    run env RESOLVED_SHA="${resolved_sha}" bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$TEST_RUNTIME_HOME/source/llama.cpp"
        RESOLVED_COMMIT="$RESOLVED_SHA"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        LOG_FILE="$TEST_RUNTIME_HOME/test.log"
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
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_HEAD_SHA=1234567890abcdef1234567890abcdef12345678 \
        bash -c '
        source "$LRB_SCRIPT"
        out=$( { resolve_nightly; printf "%s" "$RESOLVED_COMMIT"; } 2>"$TEST_RUNTIME_HOME/resolve.err" )
        printf "%s" "$out" > "$TEST_RUNTIME_HOME/resolve.out"
    '
    [ "$status" -eq 0 ]
    [ "$(cat "${TEST_RUNTIME_HOME}/resolve.out")" = "1234567890abcdef1234567890abcdef12345678" ]
    grep -q "Resolving nightly" "${TEST_RUNTIME_HOME}/resolve.err"
}

@test "fix1: release resolution returns only the expected value" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    make_git_resolution_fixture "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" GIT_RETRY=1 \
        R15_GIT_TAGS="1234567890abcdef1234567890abcdef12345678 refs/tags/b100" \
        R15_GIT_TAG_NAME=b100 R15_GIT_TAG_SHA=1234567890abcdef1234567890abcdef12345678 \
        bash -c '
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
    [[ "$output" == *"${mock_bin}/gcc|13.3.0"* ]]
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
    [[ "$output" == *"${mock_bin}/my-gcc-12|12.4.0"* ]]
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
    [[ "$output" == *"${mock_bin}/my-g++-12|12.4.0"* ]]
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
    [[ "$output" == *"${mock_bin}/host-g++|12.4.0"* ]]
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
    [[ "$output" == *"${mock_bin}/my-nvcc|12.0.140"* ]]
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
    [[ "$output" == *"12.0.140"* ]]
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
        make_readelf_mock_bin "${mock_bin}"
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
    local toolkit_bin="${mock_bin}/toolkit/bin"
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
    mkdir -p "${toolkit_bin}"
    mv "${mock_bin}/my-nvcc" "${toolkit_bin}/nvcc"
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
        export CUDACXX="'"${toolkit_bin}/nvcc"'"
        export CUDAHOSTCXX="'"${mock_bin}/host-g++"'"
        main --latest --backend cuda --jobs 2 --output "'"${TEST_RUNTIME_HOME}/runtime"'" --dry-run
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"Effective CC: ${mock_bin}/my-gcc (12.4.0)"* ]]
    [[ "$output" == *"Effective CXX: ${mock_bin}/my-g++ (12.4.0)"* ]]
    [[ "$output" == *"Effective CUDACXX: ${toolkit_bin}/nvcc (12.0.140)"* ]]
    [[ "$output" == *"Effective CUDAHOSTCXX: ${mock_bin}/host-g++ (12.4.0)"* ]]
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
    [[ "$output" == *"CUDA backend requested but nvcc (CUDA Toolkit) is missing"* ]]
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
    local cmake_version identity_file
    cmake_version=$(cmake --version | head -n 1 | awk '{print $3}')
    identity_file="${TEST_RUNTIME_HOME}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake"
    mkdir -p "${TEST_RUNTIME_HOME}/CMakeFiles/${cmake_version}"
    cat >"${identity_file}" <<'EOF'
set(CMAKE_CUDA_COMPILER "/usr/bin/nvcc")
set(CMAKE_CUDA_HOST_COMPILER "/usr/bin/g++")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "12.0.140")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "/usr")
EOF
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER:FILEPATH=/usr/bin/nvcc" \
        "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER_VERSION:STRING=12.0.140" \
        "CUDAToolkit_ROOT:PATH=/usr" \
        "CUDAToolkit_NVCC_EXECUTABLE:FILEPATH=/usr/bin/nvcc" \
        "CUDA_cudart_LIBRARY:FILEPATH=/tmp/cuda/lib/libcudart.so" \
        "CUDA_cublas_LIBRARY:FILEPATH=/tmp/cuda/lib/libcublas.so" \
        "CUDA_cublasLt_LIBRARY:FILEPATH=/tmp/cuda/lib/libcublasLt.so" \
        "CMAKE_INSTALL_RPATH:STRING=/tmp/cuda/lib" \
        "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON" \
        "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF" \
        "GGML_CUDA:BOOL=ON"

    run bash -c '
        source "$LRB_SCRIPT"
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH="/usr/bin/gcc"
        EFFECTIVE_CXX_PATH="/usr/bin/g++"
        EFFECTIVE_CUDACXX_PATH="/usr/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="/usr/bin/g++"
        CUDA_TOOLKIT_ROOT=/usr
        CUDA_RUNTIME_DIRECTORIES=(/tmp/cuda/lib)
        CUDA_LIBRARY_NAMES=(cudart cublas cublasLt)
        CUDA_LIBRARY_PATHS=(/tmp/cuda/lib/libcudart.so /tmp/cuda/lib/libcublas.so /tmp/cuda/lib/libcublasLt.so)
        CUDA_LIBRARY_CLASSIFICATIONS=(SHARED SHARED SHARED)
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
    [[ "$output" == *"CMake toolchain verification passed (backend=metal)"* ]]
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
    [[ "$output" == *"CMake toolchain verification passed (backend=cpu)"* ]]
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
    [[ "$output" == *"CMake C++ compiler property missing from cache"* ]]
    [[ "$output" =~ "backend=metal" ]]
    [[ "$output" == *"/usr/bin/clang++"* ]]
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
    [[ "$output" == *"/usr/bin/g++"* ]]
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
    [[ "$output" == *"CMake C++ compiler mismatch"* ]]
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
    [[ "$output" == *"CMake toolchain verification passed (backend=metal)"* ]]
    [ -d "${TEST_RUNTIME_HOME}/releases/test-build" ]
    [ -f "${TEST_RUNTIME_HOME}/releases/test-build/llama-server" ]
}

# Test that mocked CPU build reaches cmake --build invocation
@test "fix4-17: mocked CPU build reaches cmake --build invocation" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux ELF fixture"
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
                cc -x c -o "$2/bin/llama-server" - <<EOF
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--version") == 0) { puts("llama-server test"); return 0; }
    if (argc > 1 && strcmp(argv[1], "--help") == 0) { puts("usage"); return 0; }
    return 0;
}
EOF
                return 0
            fi
            return 1
        }
        acquire_lock
        execute_build
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "MOCK BUILD EXECUTED" ]]
    [[ "$output" == *"CMake toolchain verification passed (backend=cpu)"* ]]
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
    cc -x c -o "${binary}" - <<'EOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--version") == 0) {
        puts("llama-server test-version");
    } else if (argc > 1 && strcmp(argv[1], "--help") == 0) {
        puts("usage: llama-server");
    }
    return 0;
}
EOF
}

make_cuda_toolkit_fixture() {
    local root="$1"
    local name
    mkdir -p "${root}/bin" "${root}/include" "${root}/lib64"
    cat >"${root}/bin/nvcc" <<'EOF'
#!/bin/sh
echo "Cuda compilation tools, release 12.0, V12.0.140"
EOF
    chmod +x "${root}/bin/nvcc"
    : >"${root}/include/cuda_runtime.h"
    printf '#define CUDA_VERSION 12000\n' >"${root}/include/cuda.h"
    for name in cudart cublas cublasLt; do
        printf 'int lrb_cuda_fixture(void) { return 1; }\n' >"${root}/${name}.c"
        cc -shared -fPIC -Wl,-soname,"lib${name}.so.12" \
            -o "${root}/lib64/lib${name}.so" "${root}/${name}.c"
    done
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
    local source_dir="${runtime}/source/llama.cpp"
    local origin_dir="${TEST_RUNTIME_HOME}/fixture/ggml-org/llama.cpp"
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    local real_git
    local commit
    local abbrev
    real_git=$(command -v git)
    mkdir -p "$(dirname "${origin_dir}")" "${source_dir}" "${mock_bin}"
    git init --bare -q "${origin_dir}"
    git -C "${source_dir}" init -q
    printf 'isolated abbreviated SHA fixture\n' >"${source_dir}/README"
    git -C "${source_dir}" add README
    git -C "${source_dir}" -c user.name=LRB -c user.email=lrb@example.invalid commit -qam fixture
    git -C "${source_dir}" remote add origin "${origin_dir}"
    git -C "${source_dir}" push -q origin HEAD
    commit=$(git -C "${source_dir}" rev-parse HEAD)
    abbrev="${commit:0:7}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    if [ -f "${R15_STATE_DIR}/locks/build.lock/owner" ]; then
        : >"${R15_LOCK_PRESENT}"
    else
        : >"${R15_LOCK_MISSING}"
    fi
    shift
    set -- ls-remote "${R15_LOCAL_ORIGIN}" "$@"
fi
exec "${R15_REAL_GIT}" "$@"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R15_REAL_GIT="${real_git}" R15_ABBREV="${abbrev}" \
        R15_LOCAL_ORIGIN="${origin_dir}" R15_STATE_DIR="${runtime}/state" \
        R15_LOCK_PRESENT="${TEST_RUNTIME_HOME}/lock_present_02" \
        R15_LOCK_MISSING="${TEST_RUNTIME_HOME}/lock_missing_02" \
        bash -c '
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
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() {
            BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
            BUILD_ID=test-build-02
            return 0
        }
        execute_build() { touch "$TEST_RUNTIME_HOME/execute_02"; return 0; }
        main --ref "$R15_ABBREV" --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/lock_present_02" ]
    [ ! -e "${TEST_RUNTIME_HOME}/lock_missing_02" ]
    [[ "${output}" == *"Resolved commit: ${commit}"* ]]
    [ -f "${TEST_RUNTIME_HOME}/execute_02" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5b-03: source preparation cannot mutate repository before lock acquisition" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
case " $* " in
    *" clone "*)
        if [ -d "$R15_STATE_DIR/locks/build.lock" ]; then
            : >"$R15_CLONE_LOCKED"
        else
            : >"$R15_MUTATION_UNLOCKED"
        fi
        mkdir -p "$R15_SOURCE_DIR/.git"
        ;;
    *" rev-parse "*)
        printf '%s\n' "$R15_COMMIT"
        ;;
    *" cat-file "*)
        printf '%s\n' commit
        ;;
esac
exit 0
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" \
        R15_STATE_DIR="${runtime}/state" \
        R15_SOURCE_DIR="${runtime}/source/llama.cpp" \
        R15_CLONE_LOCKED="${TEST_RUNTIME_HOME}/clone_with_lock_03" \
        R15_MUTATION_UNLOCKED="${TEST_RUNTIME_HOME}/mutation_without_lock_03" \
        R15_COMMIT="${FIX5B_COMMIT}" \
        bash -c '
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
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() { BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"; BUILD_ID=test-build-03; return 0; }
        execute_build() { return 0; }
        main --ref "$R15_COMMIT" --backend cpu --output "$TEST_RUNTIME_HOME/runtime"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/clone_with_lock_03" ]
    [ ! -f "${TEST_RUNTIME_HOME}/mutation_without_lock_03" ]
}

@test "fix5b-04: clone, fetch and checkout execute while runtime lock is owned" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
case " $* " in
    *" clone "*)
        [ -d "$R15_STATE_DIR/locks/build.lock" ] && : >"$R15_CLONE_LOCKED" || : >"$R15_CLONE_UNLOCKED"
        mkdir -p "$R15_SOURCE_DIR/.git"
        ;;
    *"remote get-url origin"*) printf '%s\n' "https://github.com/ggml-org/llama.cpp.git" ;;
    *"fetch origin"*)
        [ -d "$R15_STATE_DIR/locks/build.lock" ] && : >"$R15_FETCH_LOCKED" || : >"$R15_FETCH_UNLOCKED"
        ;;
    *"rev-parse --verify"*) printf '%s\n' "$R15_COMMIT" ;;
    *"status --porcelain"*) ;;
    *"checkout --detach"*)
        [ -d "$R15_STATE_DIR/locks/build.lock" ] && : >"$R15_CHECKOUT_LOCKED" || : >"$R15_CHECKOUT_UNLOCKED"
        ;;
esac
exit 0
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" \
        R15_STATE_DIR="${TEST_RUNTIME_HOME}/clone-runtime/state" \
        R15_SOURCE_DIR="${TEST_RUNTIME_HOME}/clone-runtime/source/llama.cpp" \
        R15_COMMIT="${FIX5B_COMMIT}" \
        R15_CLONE_LOCKED="${TEST_RUNTIME_HOME}/clone_locked" \
        R15_CLONE_UNLOCKED="${TEST_RUNTIME_HOME}/clone_unlocked" \
        R15_FETCH_LOCKED="${TEST_RUNTIME_HOME}/fetch_locked" \
        R15_FETCH_UNLOCKED="${TEST_RUNTIME_HOME}/fetch_unlocked" \
        R15_CHECKOUT_LOCKED="${TEST_RUNTIME_HOME}/checkout_locked" \
        R15_CHECKOUT_UNLOCKED="${TEST_RUNTIME_HOME}/checkout_unlocked" \
        bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME/clone-runtime"
        SOURCE_DIR="$RUNTIME_HOME/source/llama.cpp"
        STATE_DIR="$RUNTIME_HOME/state"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=false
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

    run env PATH="${mock_bin}:${PATH}" \
        R15_STATE_DIR="${TEST_RUNTIME_HOME}/fetch-runtime/state" \
        R15_SOURCE_DIR="${TEST_RUNTIME_HOME}/fetch-runtime/source/llama.cpp" \
        R15_COMMIT="${FIX5B_COMMIT}" \
        R15_FETCH_LOCKED="${TEST_RUNTIME_HOME}/fetch_locked" \
        R15_FETCH_UNLOCKED="${TEST_RUNTIME_HOME}/fetch_unlocked" \
        R15_CHECKOUT_LOCKED="${TEST_RUNTIME_HOME}/fetch_checkout_locked" \
        R15_CHECKOUT_UNLOCKED="${TEST_RUNTIME_HOME}/fetch_checkout_unlocked" \
        bash -c '
        set -euo pipefail
        source "$LRB_SCRIPT"
        RUNTIME_HOME="$TEST_RUNTIME_HOME/fetch-runtime"
        SOURCE_DIR="$RUNTIME_HOME/source/llama.cpp"
        STATE_DIR="$RUNTIME_HOME/state"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=false
        mkdir -p "$SOURCE_DIR/.git"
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
    # shellcheck disable=SC2030 # Bats test and teardown share the same subshell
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
        validate_linux_elf() { return 0; }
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

# ============================================================================
# R1.1 Regression Tests (fix5c-r11-01 through fix5c-r11-15)
# ============================================================================

@test "fix5c-r11-01: validate_network_config accepts defaults when unset" {
    run bash -c '
        source "$LRB_SCRIPT"
        unset GIT_TIMEOUT GIT_RETRY GIT_RETRY_DELAY HTTP_CONNECT_TIMEOUT HTTP_MAX_TIME
        validate_network_config
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r11-02: validate_network_config accepts minimum boundary values" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=1 GIT_RETRY=1 GIT_RETRY_DELAY=0 HTTP_CONNECT_TIMEOUT=1 HTTP_MAX_TIME=1
        validate_network_config
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r11-03: validate_network_config accepts maximum boundary values" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=3600 GIT_RETRY=10 GIT_RETRY_DELAY=60 HTTP_CONNECT_TIMEOUT=300 HTTP_MAX_TIME=3600
        validate_network_config
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r11-04: validate_network_config rejects non-integer values" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=abc
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "must be a decimal integer" ]]
}

@test "fix5c-r11-05: validate_network_config rejects values below minimum" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_RETRY=0
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-06: validate_network_config rejects values above maximum" {
    run bash -c '
        source "$LRB_SCRIPT"
        HTTP_CONNECT_TIMEOUT=301
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-07: validate_network_config rejects arithmetic expression injection" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT="1+1"
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "must be a decimal integer" ]]
}

@test "fix5c-r11-08: validate_network_config rejects oversized numeric input" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=99999999999999999999
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-09: validate_network_config normalizes leading zeros" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=0060 GIT_RETRY=0003 GIT_RETRY_DELAY=0001 HTTP_CONNECT_TIMEOUT=0010 HTTP_MAX_TIME=0030
        validate_network_config
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r11-10: validate_network_config enforces GIT_TIMEOUT range" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_TIMEOUT=3601
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-11: validate_network_config enforces GIT_RETRY range" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_RETRY=11
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-12: validate_network_config enforces GIT_RETRY_DELAY range" {
    run bash -c '
        source "$LRB_SCRIPT"
        GIT_RETRY_DELAY=61
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-13: validate_network_config enforces HTTP_CONNECT_TIMEOUT range" {
    run bash -c '
        source "$LRB_SCRIPT"
        HTTP_CONNECT_TIMEOUT=0
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-14: validate_network_config enforces HTTP_MAX_TIME range" {
    run bash -c '
        source "$LRB_SCRIPT"
        HTTP_MAX_TIME=3601
        validate_network_config
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "out of range" ]]
}

@test "fix5c-r11-15: validate_network_config invoked before network operations and runtime mutations" {
    local mock_bin="${TEST_RUNTIME_HOME}/mock_bin"
    mkdir -p "${mock_bin}"
    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    touch "$LRB_GIT_MARKER"
fi
exit 0
EOF
    chmod +x "${mock_bin}/git"
    local runtime="${TEST_RUNTIME_HOME}/runtime"

    run env PATH="${mock_bin}:${PATH}" GIT_TIMEOUT=0 LRB_GIT_MARKER="${TEST_RUNTIME_HOME}/git_marker" bash "${LRB_SCRIPT}" --check --output "${runtime}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Invalid GIT_TIMEOUT" ]]
    [ ! -d "${runtime}" ]
    [ ! -e "${TEST_RUNTIME_HOME}/git_marker" ]

    run env PATH="${mock_bin}:${PATH}" GIT_TIMEOUT=0 LRB_GIT_MARKER="${TEST_RUNTIME_HOME}/git_marker" bash "${LRB_SCRIPT}" --latest --dry-run --backend cpu --output "${runtime}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Invalid GIT_TIMEOUT" ]]
    [ ! -e "${TEST_RUNTIME_HOME}/git_marker" ]
}

# ============================================================================
# R1.2 Additional Acceptance Regression Tests (fix5c-r12-23 through fix5c-r12-29)
# ============================================================================

@test "fix5c-r12-23: real isolated git repository enumeration and tag resolution" {
    local work="${TEST_RUNTIME_HOME}/work"
    local mirror="${TEST_RUNTIME_HOME}/mirror.git"
    export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z"
    export GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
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
    git -C "${work}" branch feature
    git init -q --bare "${mirror}"
    git -C "${work}" push -q --tags "${mirror}" HEAD:refs/heads/master feature

    local lightweight_commit annotated_commit annotated_object
    lightweight_commit=$(git -C "${work}" rev-parse "b99^{commit}")
    annotated_commit=$(git -C "${work}" rev-parse "b100^{commit}")
    annotated_object=$(git -C "${work}" rev-parse "b100")
    [ "${annotated_object}" != "${annotated_commit}" ]

    local mock_bin="${TEST_RUNTIME_HOME}/mirror-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
if [ "$1" = "ls-remote" ]; then
    shift
    [ "$1" = "https://github.com/ggml-org/llama.cpp.git" ] && shift
    set -- ls-remote "$R15_GIT_MIRROR" "$@"
fi
exec "$R15_REAL_GIT" "$@"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R15_GIT_MIRROR="${mirror}" R15_REAL_GIT="$(command -v git)" \
        bash -c '
        source "$LRB_SCRIPT"
        GIT_RETRY=1
        GIT_TIMEOUT=10
        SOURCE_DIR="${TEST_RUNTIME_HOME}/source-does-not-exist"
        remote_ls_remote "" || exit 10
        printf "%s\n" "$REMOTE_LS_OUT" > "$TEST_RUNTIME_HOME/enumerated.txt"
        remote_ls_remote "refs/tags/b100" "refs/tags/b100^{}" || exit 11
        printf "%s\n" "$REMOTE_LS_OUT" > "$TEST_RUNTIME_HOME/combined.txt"
        lightweight=$(resolve_tag_ref b99) || exit 12
        annotated=$(resolve_tag_ref b100) || exit 13
        printf "%s\n%s\n" "$lightweight" "$annotated" > "$TEST_RUNTIME_HOME/resolved.txt"
    '
    [ "$status" -eq 0 ]
    grep -q "refs/heads/master" "${TEST_RUNTIME_HOME}/enumerated.txt"
    grep -q "refs/heads/feature" "${TEST_RUNTIME_HOME}/enumerated.txt"
    grep -q "refs/tags/b99" "${TEST_RUNTIME_HOME}/enumerated.txt"
    grep -q "refs/tags/b100" "${TEST_RUNTIME_HOME}/enumerated.txt"
    grep -q "refs/tags/b100^{}" "${TEST_RUNTIME_HOME}/combined.txt"
    [ "$(sed -n '1p' "${TEST_RUNTIME_HOME}/resolved.txt")" = "${lightweight_commit}" ]
    [ "$(sed -n '2p' "${TEST_RUNTIME_HOME}/resolved.txt")" = "${annotated_commit}" ]
    [ ! -d "${TEST_RUNTIME_HOME}/source-does-not-exist" ]
}

@test "fix5c-r12-24: remote advertisement is not equivalent to local commit verification" {
    local work="${TEST_RUNTIME_HOME}/work"
    git init -q "${work}"
    git -C "${work}" config user.email test@example.com
    git -C "${work}" config user.name Test
    printf "one\n" > "${work}/file.txt"
    git -C "${work}" add file.txt
    git -C "${work}" commit -qm one
    local local_sha remote_sha
    local_sha=$(git -C "${work}" rev-parse HEAD)
    remote_sha="2222222222222222222222222222222222222222"
    [ "${local_sha}" != "${remote_sha}" ]

    run bash -c '
        source "$LRB_SCRIPT"
        repo="$1"
        local_sha="$2"
        remote_sha="$3"
        SOURCE_DIR="$repo"
        run_git_network() {
            printf "%s %s\n" "$remote_sha" "refs/heads/main"
            return 0
        }
        remote_sha_advertised "$remote_sha" || exit 10
        verify_local_commit_exact "$remote_sha" && exit 11
        verify_local_commit_exact "$local_sha" || exit 12
        remote_sha_advertised "$local_sha" && exit 13
        exit 0
    ' _ "${work}" "${local_sha}" "${remote_sha}"
    [ "$status" -eq 0 ]
}

@test "fix5c-r12-25: github provider rejects JSON array response" {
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
            printf "%s" "[{\"tag_name\":\"b100\",\"draft\":false,\"prerelease\":false}]" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Malformed JSON response" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-r12-26: github provider rejects missing required boolean fields" {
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
            printf "%s" "{\"tag_name\":\"b100\",\"draft\":false}" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "missing required fields" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-r12-27: github provider rejects null required fields" {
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
            printf "%s" "{\"tag_name\":\"b100\",\"draft\":null,\"prerelease\":false}" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "invalid field types" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-r12-28: github provider rejects incorrect boolean field types" {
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
            printf "%s" "{\"tag_name\":\"b100\",\"draft\":\"false\",\"prerelease\":false}" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "invalid field types" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

@test "fix5c-r12-29: github provider rejects malformed JSON response" {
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
            printf "%s" "{\"tag_name\":" > "$out"
            printf "200"
        }
        resolve_latest_release
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Malformed JSON response" ]]
    [[ "$output" =~ "--release-provider git" ]]
}

# ============================================================================
# R1.3 Regression Tests (fix5c-r13-01 through fix5c-r13-24)
# ============================================================================

@test "fix5c-r13-01: unqualified ref resolves tag when branch absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
                *refs/heads/*)
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo || exit 10
        [ "$RESOLVED_COMMIT" = "1111111111111111111111111111111111111111" ] || exit 11
        [ "$RESOLVED_TAG" = "demo" ] || exit 12
        [ "$SELECTED_VERSION" = "ref (demo)" ] || exit 13
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r13-02: unqualified ref resolves branch when tag absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "2222222222222222222222222222222222222222 refs/heads/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo || exit 10
        [ "$RESOLVED_COMMIT" = "2222222222222222222222222222222222222222" ] || exit 11
        [ -z "$RESOLVED_TAG" ] || exit 12
        [ "$SELECTED_VERSION" = "ref (demo)" ] || exit 13
    '
    [ "$status" -eq 0 ]
}

@test "fix5c-r13-03: unqualified tag and branch point to different commits rejected as ambiguous" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "2222222222222222222222222222222222222222 refs/heads/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Ambiguous reference" ]]
}

@test "fix5c-r13-04: unqualified tag and branch pointing to same commit rejected as ambiguous" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/heads/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Ambiguous reference" ]]
}

@test "fix5c-r13-05: tag transport failure is not concealed by found branch" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "tag transport failure" >&2
                    return 128
                    ;;
                *refs/heads/*)
                    printf "%s\n" "2222222222222222222222222222222222222222 refs/heads/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-06: branch transport failure is not concealed by found tag" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "branch transport failure" >&2
                    return 128
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-07: tag transport failure fails even when branch absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "tag transport failure" >&2
                    return 128
                    ;;
                *refs/heads/*)
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-08: branch transport failure fails even when tag absent" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "branch transport failure" >&2
                    return 128
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-09: both namespace queries failing produces failure" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "tag transport failure" >&2
                    return 128
                    ;;
                *refs/heads/*)
                    printf "%s\n" "branch transport failure" >&2
                    return 128
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-10: invalid tag response is not concealed by valid branch" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "not-a-valid-response"
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "2222222222222222222222222222222222222222 refs/heads/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-11: invalid branch response is not concealed by valid tag" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            case "$*" in
                *refs/tags/*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
                *refs/heads/*)
                    printf "%s\n" "not-a-valid-response"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-12: both namespaces absent reports reference not found" {
    run bash -c '
        source "$LRB_SCRIPT"
        run_git_network() {
            local desc="$1"; shift 2
            return 0
        }
        resolve_ref demo
    '
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to resolve reference" ]]
    [[ ! "$output" =~ "Remote repository unavailable" ]]
}

@test "fix5c-r13-13: qualified tag queries only tag namespace" {
    local queries="${TEST_RUNTIME_HOME}/queries13"
    run bash -c '
        source "$LRB_SCRIPT"
        qfile="$1"
        run_git_network() {
            printf "%s\n" "$*" >> "$qfile"
            case "$*" in
                *refs/heads/*)
                    return 128
                    ;;
                *refs/tags/demo*)
                    printf "%s\n" "1111111111111111111111111111111111111111 refs/tags/demo"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref refs/tags/demo || exit 10
        [ "$RESOLVED_COMMIT" = "1111111111111111111111111111111111111111" ] || exit 11
        [ "$RESOLVED_TAG" = "demo" ] || exit 12
    ' _ "$queries"
    [ "$status" -eq 0 ]
    [ -f "$queries" ]
    grep -q "refs/tags/demo" "$queries"
    grep -Fq "refs/tags/demo^{}" "$queries"
    run grep -q "refs/heads/" "$queries"
    [ "$status" -eq 1 ]
    run grep -q "refs/tags/refs/tags" "$queries"
    [ "$status" -eq 1 ]
}

@test "fix5c-r13-14: qualified branch queries only branch namespace" {
    local queries="${TEST_RUNTIME_HOME}/queries14"
    run bash -c '
        source "$LRB_SCRIPT"
        qfile="$1"
        run_git_network() {
            printf "%s\n" "$*" >> "$qfile"
            case "$*" in
                *refs/tags/*)
                    return 128
                    ;;
                *refs/heads/main*)
                    printf "%s\n" "2222222222222222222222222222222222222222 refs/heads/main"
                    return 0
                    ;;
            esac
            return 1
        }
        resolve_ref refs/heads/main || exit 10
        [ "$RESOLVED_COMMIT" = "2222222222222222222222222222222222222222" ] || exit 11
        [ -z "$RESOLVED_TAG" ] || exit 12
    ' _ "$queries"
    [ "$status" -eq 0 ]
    [ -f "$queries" ]
    grep -q "refs/heads/main" "$queries"
    run grep -q "refs/tags/" "$queries"
    [ "$status" -eq 1 ]
    run grep -q "refs/heads/refs/heads" "$queries"
    [ "$status" -eq 1 ]
}

@test "fix5c-r13-15: malformed qualified reference rejected without network query" {
    local marker="${TEST_RUNTIME_HOME}/network15"
    run bash -c '
        source "$LRB_SCRIPT"
        marker="$1"
        run_git_network() {
            touch "$marker"
            return 0
        }
        for bad in "refs/tags/" "refs/heads/" "refs/tags/bad name" "refs/heads/a..b"; do
            if resolve_ref "$bad"; then
                exit 10
            fi
        done
        [ ! -e "$marker" ] || exit 11
    ' _ "$marker"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Malformed qualified reference" ]]
    [ ! -e "$marker" ]
}

@test "fix5c-r13-16: exact local commit SHA accepted" {
    local repo="${TEST_RUNTIME_HOME}/repo16"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "exact\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm exact
    local sha
    sha=$(git -C "$repo" rev-parse HEAD)

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        sha="$2"
        DRY_RUN=false
        resolve_ref "$sha" || exit 10
        [ "$RESOLVED_COMMIT" = "$sha" ] || exit 11
        [ -z "$RESOLVED_TAG" ] || exit 12
        [ "$SELECTED_VERSION" = "ref ($sha)" ] || exit 13
    ' _ "$repo" "$sha"
    [ "$status" -eq 0 ]
}

@test "fix5c-r13-17: exact local non-commit object rejected" {
    local repo="${TEST_RUNTIME_HOME}/repo17"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "base\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm base
    local blob_sha
    blob_sha=$(printf "not-a-commit\n" | git -C "$repo" hash-object -w --stdin)

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        blob_sha="$2"
        DRY_RUN=false
        resolve_ref "$blob_sha"
    ' _ "$repo" "$blob_sha"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "not a commit" ]]
}

@test "fix5c-r13-18: unadvertised exact SHA fetched and verified" {
    local work="${TEST_RUNTIME_HOME}/work18"
    local remote="${TEST_RUNTIME_HOME}/remote18.git"
    local source="${TEST_RUNTIME_HOME}/source18"
    git init -q "$work"
    git -C "$work" config user.email test@example.com
    git -C "$work" config user.name Test
    printf "one\n" > "${work}/file.txt"
    git -C "$work" add file.txt
    git -C "$work" commit -qm one
    local base_sha
    base_sha=$(git -C "$work" rev-parse HEAD)
    printf "two\n" > "${work}/file.txt"
    git -C "$work" commit -qam two
    local exact_sha
    exact_sha=$(git -C "$work" rev-parse HEAD)

    git init -q --bare "$remote"
    git -C "$work" push -q "$remote" "${base_sha}:refs/heads/master"
    git -C "$work" push -q "$remote" "${exact_sha}:refs/heads/temp"
    git -C "$remote" update-ref -d refs/heads/temp
    [ "$(git -C "$remote" cat-file -t "$exact_sha")" = "commit" ]
    [ -z "$(git ls-remote "$remote" | grep "$exact_sha" || true)" ]
    git clone -q --no-local "$remote" "$source"
    [ -z "$(git -C "$source" cat-file -t "$exact_sha" 2>/dev/null || true)" ]

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        exact_sha="$2"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        resolve_ref "$exact_sha" || exit 10
        [ "$RESOLVED_COMMIT" = "$exact_sha" ] || exit 11
        [ -z "$RESOLVED_TAG" ] || exit 12
    ' _ "$source" "$exact_sha"
    [ "$status" -eq 0 ]
    [ "$(git -C "$source" cat-file -t "$exact_sha")" = "commit" ]
}

@test "fix5c-r13-19: exact SHA fetch refused without fallback" {
    local repo="${TEST_RUNTIME_HOME}/repo19"
    local attempt_log="${TEST_RUNTIME_HOME}/fetch_attempts_19"
    local refused_sha="ffffffffffffffffffffffffffffffffffffffff"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "base\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm base

    local mock_bin="${TEST_RUNTIME_HOME}/git-bin"
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
case " $* " in
    *" fetch --no-tags origin $R15_REFUSED_SHA "*)
        printf '%s\n' "$*" >>"$R15_FETCH_ATTEMPT_LOG"
        printf '%s\n' "fatal: remote error: upload-pack: not our ref" >&2
        exit 128
        ;;
esac
exec "$R15_REAL_GIT" "$@"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R15_REAL_GIT="$(command -v git)" \
        R15_REFUSED_SHA="${refused_sha}" R15_FETCH_ATTEMPT_LOG="${attempt_log}" \
        bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        refused_sha="$2"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        GIT_RETRY=1
        resolve_ref "$refused_sha"
    ' _ "$repo" "$refused_sha"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Failed to fetch exact commit" ]]
    [[ "$output" =~ "No substitute commit" ]]
    [ "$(wc -l < "$attempt_log")" -eq 1 ]
    grep -q "$refused_sha" "$attempt_log"
    run grep -q "refs/" "$attempt_log"
    [ "$status" -eq 1 ]
}

@test "fix5c-r13-20: fetched object identity mismatch rejected" {
    local repo="${TEST_RUNTIME_HOME}/repo20"
    local marker="${TEST_RUNTIME_HOME}/fetched20"
    local requested_sha="f000000000000000000000000000000000000000"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "wrong\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm wrong
    local wrong_sha
    wrong_sha=$(git -C "$repo" rev-parse HEAD)

    local mock_bin="${TEST_RUNTIME_HOME}/git-bin20"
    local real_git
    real_git=$(command -v git)
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
case " $* " in
    *" fetch --no-tags origin $R13_REQUESTED_SHA "*)
        : >"$R13_FETCHED_MARKER"
        exit 0
        ;;
    *" rev-parse --verify $R13_REQUESTED_SHA^{commit} "*)
        if [ -f "$R13_FETCHED_MARKER" ]; then
            printf '%s\n' "$R13_WRONG_SHA"
            exit 0
        fi
        ;;
esac
exec "$R13_REAL_GIT" "$@"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:${PATH}" R13_REAL_GIT="${real_git}" \
        R13_FETCHED_MARKER="${marker}" R13_REQUESTED_SHA="${requested_sha}" \
        R13_WRONG_SHA="${wrong_sha}" GIT_RETRY=1 bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        requested_sha="$2"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        resolve_ref "$requested_sha"
    ' _ "$repo" "$requested_sha"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "identity mismatch" ]]
}

@test "fix5c-r13-21: exact SHA fetch occurs only while lock is held" {
    local runtime="${TEST_RUNTIME_HOME}/runtime21"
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
                touch "$TEST_RUNTIME_HOME/prepare_locked_21"
            else
                touch "$TEST_RUNTIME_HOME/prepare_unlocked_21"
                return 1
            fi
            SOURCE_REPO_PREPARED=true
            return 0
        }
        git() {
            case "$*" in
                *"rev-parse --verify"*)
                    if [[ -f "$TEST_RUNTIME_HOME/fetched_21" ]]; then
                        printf "%s\n" "d05926e610eaa78888e7ef07e34e8c2d3faa8a6c"
                        return 0
                    fi
                    return 1
                    ;;
                *"cat-file -t"*)
                    return 1
                    ;;
            esac
            return 0
        }
        fetch_commit_object() {
            if [[ -d "$STATE_DIR/locks/build.lock" && -f "$STATE_DIR/locks/build.lock/owner" ]]; then
                touch "$TEST_RUNTIME_HOME/fetch_locked_21"
            else
                touch "$TEST_RUNTIME_HOME/fetch_unlocked_21"
            fi
            touch "$TEST_RUNTIME_HOME/fetched_21"
            return 0
        }
        manage_source() { return 0; }
        configure_build() { BUILD_CMAKE_ARGS=(-DGGML_CUDA=OFF); return 0; }
        compute_build_fingerprint() {
            BUILD_FINGERPRINT="abc12345"
            BUILD_ID=test-build-21
            return 0
        }
        execute_build() { return 0; }
        main --ref d05926e610eaa78888e7ef07e34e8c2d3faa8a6c --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 0 ]
    [ -f "${TEST_RUNTIME_HOME}/prepare_locked_21" ]
    [ ! -f "${TEST_RUNTIME_HOME}/prepare_unlocked_21" ]
    [ -f "${TEST_RUNTIME_HOME}/fetch_locked_21" ]
    [ ! -f "${TEST_RUNTIME_HOME}/fetch_unlocked_21" ]
    [ ! -d "${runtime}/state/locks/build.lock" ]
}

@test "fix5c-r13-22: dry-run exact SHA never mutates source" {
    local repo="${TEST_RUNTIME_HOME}/repo22"
    local marker_dir="${TEST_RUNTIME_HOME}/markers22"
    local missing_sha="ffffffffffffffffffffffffffffffffffffffff"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "local\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm local
    local local_sha
    local_sha=$(git -C "$repo" rev-parse HEAD)
    local before_head before_refs
    before_head=$(git -C "$repo" rev-parse HEAD)
    before_refs=$(git -C "$repo" for-each-ref)
    mkdir -p "$marker_dir"

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        local_sha="$2"
        missing_sha="$3"
        marker_dir="$4"
        DRY_RUN=true
        prepare_source_repo() { touch "$marker_dir/prepare"; return 0; }
        fetch_commit_object() { touch "$marker_dir/fetch"; return 0; }
        run_git_network() {
            printf "%s %s\n" "$missing_sha" "refs/heads/main"
            return 0
        }
        resolve_ref "$local_sha" || exit 10
        [ "$RESOLVED_COMMIT" = "$local_sha" ] || exit 11
        resolve_ref "$missing_sha" && exit 12
        exit 0
    ' _ "$repo" "$local_sha" "$missing_sha" "$marker_dir"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Verified full commit SHA ${local_sha}"* ]]
    [[ "$output" =~ "advertised by remote refs but not locally verified" ]]
    [ ! -e "${marker_dir}/prepare" ]
    [ ! -e "${marker_dir}/fetch" ]
    [ "$(git -C "$repo" rev-parse HEAD)" = "$before_head" ]
    [ "$(git -C "$repo" for-each-ref)" = "$before_refs" ]
    [ -z "$(git -C "$repo" status --porcelain)" ]
}

@test "fix5c-r13-23: unique local abbreviated SHA resolves" {
    local repo="${TEST_RUNTIME_HOME}/repo23"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "abbrev\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm abbrev
    local full_sha abbrev
    full_sha=$(git -C "$repo" rev-parse HEAD)
    abbrev="${full_sha:0:8}"

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        full_sha="$2"
        abbrev="$3"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        run_git_network() { return 0; }
        resolve_ref "$abbrev" || exit 10
        [ "$RESOLVED_COMMIT" = "$full_sha" ] || exit 11
        [ -z "$RESOLVED_TAG" ] || exit 12
        [ "$SELECTED_VERSION" = "ref ($abbrev)" ] || exit 13
    ' _ "$repo" "$full_sha" "$abbrev"
    [ "$status" -eq 0 ]
}

@test "fix5c-r13-24: ambiguous local abbreviated SHA rejected" {
    local repo="${TEST_RUNTIME_HOME}/repo24"
    git init -q "$repo"
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name Test
    printf "ambiguous\n" > "${repo}/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -qm ambiguous

    run bash -c '
        source "$LRB_SCRIPT"
        SOURCE_DIR="$1"
        DRY_RUN=false
        SOURCE_REPO_PREPARED=true
        git() {
            case "$*" in
                *"rev-parse --verify abc1234^{commit}"*)
                    printf "%s\n" "fatal: short object ID abc1234 is ambiguous" >&2
                    return 128
                    ;;
            esac
            command git "$@"
        }
        resolve_commit_sha abc1234
    ' _ "$repo"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Ambiguous or unknown abbreviated SHA" ]]
}

# ============================================================================
# FIX.5.C.R1.4 — Optional dependency enforcement (DEF-016)
# ============================================================================

# Controlled dependency bin without curl, plus pass-through filesystem/date tools.
make_no_curl_dep_bin() {
    local mock_bin="$1"
    mkdir -p "${mock_bin}"
    local tool real_path
    for tool in git cmake ninja jq sha256sum; do
        printf '#!/bin/sh\nexit 0\n' > "${mock_bin}/${tool}"
        chmod +x "${mock_bin}/${tool}"
    done
    for tool in mkdir touch date cat head awk; do
        real_path=$(command -v "${tool}")
        printf '#!/bin/sh\nexec "%s" "$@"\n' "${real_path}" > "${mock_bin}/${tool}"
        chmod +x "${mock_bin}/${tool}"
    done
    real_path=$(command -v readelf)
    printf '#!/bin/sh\nexec "%s" "$@"\n' "${real_path}" > "${mock_bin}/readelf"
    chmod +x "${mock_bin}/readelf"
}

# Deterministic platform state so R1.4 tests isolate dependency validation.
write_r14_platform_stub() {
    local stub="$1"
    cat > "${stub}" <<'EOF'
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
EOF
}

@test "fix5c-r14-01: default latest operation does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin01"
    local stub="${TEST_RUNTIME_HOME}/stub01.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime01"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --latest --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-02: explicit Git provider does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin02"
    local stub="${TEST_RUNTIME_HOME}/stub02.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime02"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --latest --release-provider git --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-03: explicit GitHub latest provider requires curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin03"
    local stub="${TEST_RUNTIME_HOME}/stub03.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime03"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --latest --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "requires curl" ]]
    [[ "$output" =~ "--release-provider git" ]]
    [ ! -d "${runtime}" ]
}

@test "fix5c-r14-04: environment-selected GitHub latest provider requires curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin04"
    local stub="${TEST_RUNTIME_HOME}/stub04.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime04"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER
        export LLAMA_RELEASE_PROVIDER=github
        main --check --latest --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "requires curl" ]]
    [ ! -d "${runtime}" ]
}

@test "fix5c-r14-05: CLI Git provider overrides GitHub environment provider without requiring curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin05"
    local stub="${TEST_RUNTIME_HOME}/stub05.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime05"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER
        export LLAMA_RELEASE_PROVIDER=github
        main --check --latest --release-provider git --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-06: CLI GitHub provider overrides Git environment provider and requires curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin06"
    local stub="${TEST_RUNTIME_HOME}/stub06.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime06"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER
        export LLAMA_RELEASE_PROVIDER=git
        main --check --latest --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "requires curl" ]]
    [ ! -d "${runtime}" ]
}

@test "fix5c-r14-07: nightly operation does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin07"
    local stub="${TEST_RUNTIME_HOME}/stub07.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime07"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --nightly --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
    [[ "$output" =~ "Optional dependencies" ]]
    [[ ! "$output" =~ "- curl" ]]
}

@test "fix5c-r14-08: explicit tag operation does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin08"
    local stub="${TEST_RUNTIME_HOME}/stub08.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime08"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --ref b100 --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-09: explicit branch operation does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin09"
    local stub="${TEST_RUNTIME_HOME}/stub09.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime09"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --ref master --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-10: explicit SHA operation does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin10"
    local stub="${TEST_RUNTIME_HOME}/stub10.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime10"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --ref d05926e610eaa78888e7ef07e34e8c2d3faa8a6c --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}

@test "fix5c-r14-11: missing curl with GitHub latest fails without fallback, network access, or runtime mutation" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin11"
    local stub="${TEST_RUNTIME_HOME}/stub11.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime11"
    local marker="${TEST_RUNTIME_HOME}/git_invoked"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"
    cat > "${mock_bin}/git" <<'EOF'
#!/bin/sh
: > "$LRB_GIT_MARKER"
exit 0
EOF
    chmod +x "${mock_bin}/git"

    run bash -c '
        export PATH="$1"
        export LRB_GIT_MARKER="$4"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --latest --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}" "${marker}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Release provider 'github' requires curl" ]]
    [[ "$output" =~ "--release-provider git" ]]
    [[ ! "$output" =~ "Resolving latest release from git tags" ]]
    [ ! -e "${marker}" ]
    [ ! -d "${runtime}" ]
}

@test "fix5c-r14-12: help, info, and dependency reporting remain usable without curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin12"
    local stub="${TEST_RUNTIME_HOME}/stub12.sh"
    local runtime="${TEST_RUNTIME_HOME}/runtime12"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"

    run bash -c '
        export PATH="$1"
        "$BASH" "$LRB_SCRIPT" --help
    ' _ "${mock_bin}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "USAGE:" ]]

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --info --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --nightly --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}/check"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
    [[ "$output" =~ "Optional dependencies" ]]
    [[ ! "$output" =~ "- curl" ]]
}

# ============================================================================
# FIX.5.C.R1.4.FIX — Explicit version selector identity (DEF-026)
# ============================================================================

write_r14fix_git_stub() {
    local stub="$1"
    local git_bin="${stub%.sh}-bin"
    mkdir -p "${git_bin}"
    cat >"${git_bin}/git" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${R14FIX_GIT_LOG}"
if [ "$1" != "ls-remote" ]; then
    exit 0
fi
shift 2
patterns=" $* "
case "${patterns}" in
    *" refs/tags/b* "*)
        : >"${R14FIX_MARKER_DIR}/latest_resolution"
        printf '%s %s\n' "1111111111111111111111111111111111111111" "refs/tags/b99"
        printf '%s %s\n' "2222222222222222222222222222222222222222" "refs/tags/b100"
        ;;
    *" refs/tags/b100 "*)
        printf '%s %s\n' "2222222222222222222222222222222222222222" "refs/tags/b100"
        ;;
    *" refs/tags/latest "*)
        : >"${R14FIX_MARKER_DIR}/ref_resolution"
        printf '%s %s\n' "3333333333333333333333333333333333333333" "refs/tags/latest"
        ;;
    *" refs/tags/nightly "*)
        : >"${R14FIX_MARKER_DIR}/ref_resolution"
        printf '%s %s\n' "3333333333333333333333333333333333333333" "refs/tags/nightly"
        ;;
    *" HEAD "*)
        : >"${R14FIX_MARKER_DIR}/nightly_resolution"
        printf '%s %s\n' "4444444444444444444444444444444444444444" "HEAD"
        ;;
esac
exit 0
EOF
    chmod +x "${git_bin}/git"
cat > "${stub}" <<EOF
R14FIX_GIT_BIN="${git_bin}"
PATH="\${R14FIX_GIT_BIN}:\${PATH}"
export PATH
EOF
}

@test "fix5c-r14fix-01: explicit latest selector uses latest resolution" {
    local stub="${TEST_RUNTIME_HOME}/stub01.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git01.sh"
    local git_log="${TEST_RUNTIME_HOME}/git01.log"
    local markers="${TEST_RUNTIME_HOME}/markers01"
    local runtime="${TEST_RUNTIME_HOME}/runtime01"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --latest --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving latest release from git tags" ]]
    [[ "$output" =~ "Resolved tag: b100" ]]
    [ -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    [ ! -f "${markers}/ref_resolution" ]
    grep -q "refs/tags/b\\*" "${git_log}"
}

@test "fix5c-r14fix-02: explicit nightly selector uses nightly resolution" {
    local stub="${TEST_RUNTIME_HOME}/stub02.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git02.sh"
    local git_log="${TEST_RUNTIME_HOME}/git02.log"
    local markers="${TEST_RUNTIME_HOME}/markers02"
    local runtime="${TEST_RUNTIME_HOME}/runtime02"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --nightly --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving nightly" ]]
    [[ "$output" =~ "Resolved commit: 4444444444444444444444444444444444444444" ]]
    [ -f "${markers}/nightly_resolution" ]
    [ ! -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/ref_resolution" ]
    grep -q " HEAD$" "${git_log}"
}

@test "fix5c-r14fix-03: reference named latest uses explicit reference resolution" {
    local stub="${TEST_RUNTIME_HOME}/stub03.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git03.sh"
    local git_log="${TEST_RUNTIME_HOME}/git03.log"
    local markers="${TEST_RUNTIME_HOME}/markers03"
    local runtime="${TEST_RUNTIME_HOME}/runtime03"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref latest --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: latest" ]]
    [[ "$output" =~ "Resolved commit: 3333333333333333333333333333333333333333" ]]
    [[ ! "$output" =~ "Resolving latest release from git tags" ]]
    [ -f "${markers}/ref_resolution" ]
    [ ! -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    grep -q "refs/tags/latest" "${git_log}"
    grep -q "refs/heads/latest" "${git_log}"
}

@test "fix5c-r14fix-04: reference named nightly uses explicit reference resolution" {
    local stub="${TEST_RUNTIME_HOME}/stub04.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git04.sh"
    local git_log="${TEST_RUNTIME_HOME}/git04.log"
    local markers="${TEST_RUNTIME_HOME}/markers04"
    local runtime="${TEST_RUNTIME_HOME}/runtime04"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref nightly --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: nightly" ]]
    [[ "$output" =~ "Resolved commit: 3333333333333333333333333333333333333333" ]]
    [[ ! "$output" =~ "Resolving nightly" ]]
    [ -f "${markers}/ref_resolution" ]
    [ ! -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    grep -q "refs/tags/nightly" "${git_log}"
    grep -q "refs/heads/nightly" "${git_log}"
}

@test "fix5c-r14fix-05: reference named latest with GitHub provider does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin05"
    local stub="${TEST_RUNTIME_HOME}/stub05.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git05.sh"
    local git_log="${TEST_RUNTIME_HOME}/git05.log"
    local markers="${TEST_RUNTIME_HOME}/markers05"
    local runtime="${TEST_RUNTIME_HOME}/runtime05"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --ref latest --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
    [[ ! "$output" =~ "- curl" ]]

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref latest --release-provider github --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}/dry"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: latest" ]]
    [[ ! "$output" =~ "requires curl" ]]
    [ -f "${markers}/ref_resolution" ]
}

@test "fix5c-r14fix-06: reference named nightly with GitHub provider does not require curl" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin06"
    local stub="${TEST_RUNTIME_HOME}/stub06.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git06.sh"
    local git_log="${TEST_RUNTIME_HOME}/git06.log"
    local markers="${TEST_RUNTIME_HOME}/markers06"
    local runtime="${TEST_RUNTIME_HOME}/runtime06"
    make_no_curl_dep_bin "${mock_bin}"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export PATH="$1"
        source "$LRB_SCRIPT"
        source "$2"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --check --ref nightly --release-provider github --backend cpu --output "$3"
    ' _ "${mock_bin}" "${stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
    [[ ! "$output" =~ "- curl" ]]

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref nightly --release-provider github --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}/dry"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: nightly" ]]
    [[ ! "$output" =~ "requires curl" ]]
    [ -f "${markers}/ref_resolution" ]
}

@test "fix5c-r14fix-07: GitHub latest dry-run without curl fails before network access or runtime mutation" {
    local stub="${TEST_RUNTIME_HOME}/stub07.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git07.sh"
    local git_log="${TEST_RUNTIME_HOME}/git07.log"
    local markers="${TEST_RUNTIME_HOME}/markers07"
    local curl_log="${TEST_RUNTIME_HOME}/curl07.log"
    local runtime="${TEST_RUNTIME_HOME}/runtime07"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        curl() { touch "$6"; return 1; }
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --latest --release-provider github --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}" "${curl_log}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "requires curl" ]]
    [[ ! "$output" =~ "Resolving latest release from git tags" ]]
    [ ! -e "${git_log}" ]
    [ ! -e "${curl_log}" ]
    [ ! -d "${runtime}" ]
    [ ! -f "${markers}/latest_resolution" ]
}

@test "fix5c-r14fix-08: Git latest dry-run without curl reaches Git reference resolution" {
    local stub="${TEST_RUNTIME_HOME}/stub08.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git08.sh"
    local git_log="${TEST_RUNTIME_HOME}/git08.log"
    local markers="${TEST_RUNTIME_HOME}/markers08"
    local runtime="${TEST_RUNTIME_HOME}/runtime08"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        have_cmd() {
            if [ "$1" = "curl" ]; then return 1; fi
            command -v "$1" >/dev/null 2>&1
        }
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --latest --release-provider git --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving latest release from git tags" ]]
    [[ "$output" =~ "Resolved tag: b100" ]]
    [ -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    [ ! -f "${markers}/ref_resolution" ]
    grep -q "refs/tags/b100" "${git_log}"
    [ ! -d "${runtime}" ]
}

@test "fix5c-r14fix-09: explicit reference named latest reaches reference resolution during dry-run" {
    local stub="${TEST_RUNTIME_HOME}/stub09.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git09.sh"
    local git_log="${TEST_RUNTIME_HOME}/git09.log"
    local markers="${TEST_RUNTIME_HOME}/markers09"
    local runtime="${TEST_RUNTIME_HOME}/runtime09"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref latest --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: latest" ]]
    [[ ! "$output" =~ "Resolving latest release from git tags" ]]
    [[ "$output" =~ "Resolved commit: 3333333333333333333333333333333333333333" ]]
    [ -f "${markers}/ref_resolution" ]
    [ ! -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    grep -q "refs/tags/latest" "${git_log}"
    grep -q "refs/heads/latest" "${git_log}"
    [ ! -d "${runtime}" ]
}

# shellcheck disable=SC2030 # Bats run sets status/output in the test subshell
@test "fix5c-r14fix-10: explicit reference named nightly reaches reference resolution during dry-run" {
    local stub="${TEST_RUNTIME_HOME}/stub10.sh"
    local git_stub="${TEST_RUNTIME_HOME}/git10.sh"
    local git_log="${TEST_RUNTIME_HOME}/git10.log"
    local markers="${TEST_RUNTIME_HOME}/markers10"
    local runtime="${TEST_RUNTIME_HOME}/runtime10"
    write_r14_platform_stub "${stub}"
    write_r14fix_git_stub "${git_stub}"
    mkdir -p "${markers}"

    run bash -c '
        export R14FIX_GIT_LOG="$1"
        export R14FIX_MARKER_DIR="$2"
        source "$LRB_SCRIPT"
        source "$3"
        source "$4"
        unset RELEASE_PROVIDER LLAMA_RELEASE_PROVIDER
        main --dry-run --ref nightly --backend cpu --output "$5"
    ' _ "${git_log}" "${markers}" "${stub}" "${git_stub}" "${runtime}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Resolving explicit reference: nightly" ]]
    [[ ! "$output" =~ "Resolving nightly" ]]
    [[ "$output" =~ "Resolved commit: 3333333333333333333333333333333333333333" ]]
    [ -f "${markers}/ref_resolution" ]
    [ ! -f "${markers}/latest_resolution" ]
    [ ! -f "${markers}/nightly_resolution" ]
    grep -q "refs/tags/nightly" "${git_log}"
    grep -q "refs/heads/nightly" "${git_log}"
    [ ! -d "${runtime}" ]
}

# ============================================================================
# FIX.5.C.R1.5 — Safe Network Process Supervision
# ============================================================================

r15_write_process_tree() {
    local script="$1"
    cat >"${script}" <<'EOF'
#!/bin/bash
trap '' TERM
bash -c 'trap "" TERM; while [ ! -e "${R15_PID_FILE}.ready" ]; do sleep 0.01; done; sleep 30 & grandchild=$!; printf "%s\n" "$grandchild" >> "$R15_PID_FILE"; wait' &
child=$!
printf '%s\n' "$$" "$child" >"${R15_PID_FILE}"
touch "${R15_PID_FILE}.ready"
wait
EOF
    chmod +x "${script}"
}

r15_make_git_stub() {
    local mock_bin="$1"
    local body="$2"
    mkdir -p "${mock_bin}"
    {
        printf '#!/bin/sh\n'
        printf '%s\n' "${body}"
    } >"${mock_bin}/git"
    chmod +x "${mock_bin}/git"
}

r15_pid_is_gone() {
	if kill -0 "$1" 2>/dev/null; then
		return 1
	fi
	return 0
}

r15_wait_pid_gone() {
    local pid="$1"
    local attempt=0
    while [[ ${attempt} -lt 100 ]]; do
        r15_pid_is_gone "${pid}" && return 0
        sleep 0.05
        attempt=$((attempt + 1))
    done
    return 1
}

r15_signal_locked_operation() {
    local signal="$1"
    local expected_status="$2"
    local mock_bin="${TEST_RUNTIME_HOME}/signal-${signal}"
    local state_dir="${TEST_RUNTIME_HOME}/signal-${signal}-state"
    local lock_dir="${state_dir}/locks/build.lock"
    local pid_file="${TEST_RUNTIME_HOME}/signal-${signal}.pid"
    local process_file="${TEST_RUNTIME_HOME}/signal-${signal}.output"
    local supervisor_file="${TEST_RUNTIME_HOME}/signal-${signal}.supervisor"
    local controller_pid exit_status=0 attempt=0 operation_pid

    r15_make_git_stub "${mock_bin}" 'echo "$$" >"$R15_PID_FILE"; exec sleep 30'
    (
        while [[ ! -s "${supervisor_file}" && ${attempt} -lt 100 ]]; do
            sleep 0.05
            attempt=$((attempt + 1))
        done
        [[ -s "${supervisor_file}" ]] || exit 1
        supervisor_pid=$(cat "${supervisor_file}")
        attempt=0
        while [[ ! -s "${pid_file}" && ${attempt} -lt 100 ]]; do
            sleep 0.05
            attempt=$((attempt + 1))
        done
        [[ -s "${pid_file}" ]] || exit 1
        kill -s "${signal}" "${supervisor_pid}"
    ) &
    controller_pid=$!
    # shellcheck disable=SC2031 # helper shares the Bats test subshell
    FIX5B_BG_PIDS="${FIX5B_BG_PIDS:-} ${controller_pid}"

    run env PATH="${mock_bin}:/usr/bin:/bin" R15_PID_FILE="${pid_file}" \
        R15_STATE_DIR="${state_dir}" R15_SUPERVISOR_PID_FILE="${supervisor_file}" \
        GIT_TIMEOUT=4 GIT_RETRY=1 bash -c '
            printf "%s\n" "$$" >"$R15_SUPERVISOR_PID_FILE"
            source "$LRB_SCRIPT"
            STATE_DIR="$R15_STATE_DIR"
            acquire_lock
            run_git_network "signal fixture" clone https://example.invalid/repo.git
        '
    # shellcheck disable=SC2031 # helper shares the Bats test subshell
    exit_status=$status
    wait "${controller_pid}" 2>/dev/null || true
    # shellcheck disable=SC2031 # helper shares the Bats test subshell
    printf '%s\n' "${output}" >"${process_file}"
    [[ -s "${pid_file}" ]] || return 1
    [[ -e "${lock_dir}/.network-operation-active" ]] || return 1
    operation_pid=$(cat "${pid_file}")
    [[ ${exit_status} -eq ${expected_status} ]] || {
        cat "${process_file}" >&2
        printf 'signal=%s expected=%s actual=%s\n' "${signal}" "${expected_status}" "${exit_status}" >&2
        return 1
    }
    [[ -d "${lock_dir}" ]] || return 1
    [[ -e "${lock_dir}/.network-termination-unconfirmed" ]] || return 1
    r15_wait_pid_gone "${operation_pid}"
}

@test "fix5c-r15-01: detects GNU timeout with kill-after support" {
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; find_gnu_timeout; printf "%s\n" "$GNU_TIMEOUT_BIN"'
    [ "$status" -eq 0 ]
    [[ "$output" =~ "timeout" ]]
}

@test "fix5c-r15-02: rejects non-GNU timeout implementations" {
    local mock_bin="${TEST_RUNTIME_HOME}/nongnu"
    mkdir -p "${mock_bin}"
    for tool in timeout gtimeout; do
        cat >"${mock_bin}/${tool}" <<'EOF'
#!/bin/sh
echo "timeout (non-GNU)"
exit 0
EOF
        chmod +x "${mock_bin}/${tool}"
    done
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; find_gnu_timeout'
    [ "$status" -eq 1 ]
    [[ "$output" =~ "requires GNU timeout" ]]
}

@test "fix5c-r15-03: fails closed when no compatible timeout exists" {
    local mock_bin="${TEST_RUNTIME_HOME}/missing-timeout"
    mkdir -p "${mock_bin}"
    for tool in timeout gtimeout; do
        cat >"${mock_bin}/${tool}" <<'EOF'
#!/bin/sh
echo "timeout (non-GNU)"
exit 0
EOF
        chmod +x "${mock_bin}/${tool}"
    done
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_with_timeout 1 1 true'
    [ "$status" -eq 125 ]
    [[ "$output" =~ "requires GNU timeout" ]]
}

@test "fix5c-r15-04: missing compatible timeout prevents Git network execution" {
    local mock_bin="${TEST_RUNTIME_HOME}/no-timeout-bin"
    local marker="${TEST_RUNTIME_HOME}/git-called"
    mkdir -p "${mock_bin}"
    for tool in timeout gtimeout; do
        cat >"${mock_bin}/${tool}" <<'EOF'
#!/bin/sh
echo "timeout (non-GNU)"
exit 0
EOF
        chmod +x "${mock_bin}/${tool}"
    done
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
: >"$R15_GIT_MARKER"
EOF
    chmod +x "${mock_bin}/git"
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_GIT_MARKER="${marker}" GIT_RETRY=3 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network check ls-remote origin HEAD'
    [ "$status" -eq 125 ]
    [ ! -e "${marker}" ]
}

@test "fix5c-r15-05: accepts gtimeout when it exposes GNU kill-after behavior" {
    local mock_bin="${TEST_RUNTIME_HOME}/gtimeout-bin"
    local real_timeout
    real_timeout=$(command -v timeout || command -v gtimeout)
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/timeout" <<'EOF'
#!/bin/sh
echo "not GNU timeout"
exit 1
EOF
    cat >"${mock_bin}/gtimeout" <<EOF
#!/bin/sh
exec "${real_timeout}" "\$@"
EOF
    chmod +x "${mock_bin}/timeout" "${mock_bin}/gtimeout"
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; find_gnu_timeout; printf "%s\n" "$GNU_TIMEOUT_BIN"'
    [ "$status" -eq 0 ]
    [[ "$output" =~ "gtimeout" ]]
}

@test "fix5c-r15-06: rejects GNU timeout without kill-after support" {
    local mock_bin="${TEST_RUNTIME_HOME}/old-timeout"
    mkdir -p "${mock_bin}"
    for tool in timeout gtimeout; do
        cat >"${mock_bin}/${tool}" <<'EOF'
#!/bin/sh
case "$1" in
    --version) echo "timeout (GNU coreutils) 1.0" ;;
    --help) echo "Usage: timeout duration command" ;;
    *) exit 0 ;;
esac
EOF
        chmod +x "${mock_bin}/${tool}"
    done
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; find_gnu_timeout'
    [ "$status" -eq 1 ]
}

@test "fix5c-r15-07: uses fixed five-second SIGKILL grace" {
    local mock_bin="${TEST_RUNTIME_HOME}/timeout-bin"
    local args_log="${TEST_RUNTIME_HOME}/timeout.args"
    local real_timeout
    real_timeout=$(command -v timeout || command -v gtimeout)
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/timeout" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >>"${args_log}"
exec "${real_timeout}" "\$@"
EOF
    chmod +x "${mock_bin}/timeout"
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_with_timeout 3 true'
    [ "$status" -eq 0 ]
    grep -q -- '--kill-after=5s' "${args_log}"
}

@test "fix5c-r15-08: ignores removed GIT_KILL_AFTER environment configuration" {
    run env GIT_KILL_AFTER=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; validate_network_config; printf "%s\n" "$NETWORK_KILL_AFTER"'
    [ "$status" -eq 0 ]
    [ "$output" = "5" ]
}

@test "fix5c-r15-09: classifies supervised timeout as transient" {
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; is_transient_network_error "" true'
    [ "$status" -eq 0 ]
}

@test "fix5c-r15-10: does not retry an unmarked command exit 124" {
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; is_transient_network_error "" false'
    [ "$status" -eq 1 ]
}

@test "fix5c-r15-11: classifies temporary DNS failure as transient" {
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; is_transient_network_error "Could not resolve host: example.test" false'
    [ "$status" -eq 0 ]
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; is_transient_network_error "Connection timed out" false'
    [ "$status" -eq 0 ]
}

@test "fix5c-r15-12: does not classify authentication failure as transient" {
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; is_transient_network_error "Authentication failed" false'
    [ "$status" -eq 1 ]
}

@test "fix5c-r15-13: preserves successful command stdout and stderr" {
    local script="${TEST_RUNTIME_HOME}/output.sh"
    cat >"${script}" <<'EOF'
#!/bin/sh
echo network-output
echo network-diagnostic >&2
EOF
    chmod +x "${script}"
    run bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_with_timeout 3 "$1"' _ "${script}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "network-output" ]]
    [[ "$output" =~ "network-diagnostic" ]]
}

@test "fix5c-r15-14: sends SIGTERM on timeout and records confirmed timeout" {
    local script="${TEST_RUNTIME_HOME}/term.sh"
    local pid_file="${TEST_RUNTIME_HOME}/term.pid"
    local marker="${TEST_RUNTIME_HOME}/timeout.marker"
    cat >"${script}" <<'EOF'
#!/bin/sh
echo "$$" >"$R15_PID_FILE"
exec sleep 30
EOF
    chmod +x "${script}"
    run env R15_PID_FILE="${pid_file}" GIT_TIMEOUT_MARKER="${marker}" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; if run_with_timeout 1 "$1"; then rc=0; else rc=$?; fi; exit "$rc"' _ "${script}"
    [ "$status" -eq 124 ]
    [ -e "${marker}" ]
    local pid
    pid=$(cat "${pid_file}")
    r15_pid_is_gone "${pid}"
}

@test "fix5c-r15-15: escalates SIGTERM to SIGKILL for an ignoring process" {
    local script="${TEST_RUNTIME_HOME}/kill.sh"
    local pid_file="${TEST_RUNTIME_HOME}/kill.pid"
    cat >"${script}" <<'EOF'
#!/bin/sh
trap '' TERM
echo "$$" >"$R15_PID_FILE"
exec sleep 30
EOF
    chmod +x "${script}"
    run env R15_PID_FILE="${pid_file}" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; if run_with_timeout 1 "$1"; then rc=0; else rc=$?; fi; exit "$rc"' _ "${script}"
    [ "$status" -eq 137 ]
    local pid
    pid=$(cat "${pid_file}")
    r15_pid_is_gone "${pid}"
}

@test "fix5c-r15-16: terminates real parent, child, and grandchild processes" {
    local script="${TEST_RUNTIME_HOME}/tree.sh"
    local pid_file="${TEST_RUNTIME_HOME}/tree.pids"
    r15_write_process_tree "${script}"
    run env R15_PID_FILE="${pid_file}" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; if run_with_timeout 1 "$1"; then rc=0; else rc=$?; fi; exit "$rc"' _ "${script}"
    [ "$status" -eq 137 ]
    [ "$(wc -l <"${pid_file}")" -eq 3 ]
    while read -r pid; do
        r15_pid_is_gone "${pid}"
    done <"${pid_file}"
}

@test "fix5c-r15-17: reports same-group descendant after parent exits successfully" {
    local script="${TEST_RUNTIME_HOME}/orphan.sh"
    local pid_file="${TEST_RUNTIME_HOME}/orphan.pid"
    local uncertain="${TEST_RUNTIME_HOME}/orphan.uncertain"
    local pid
    local group_id
    local supervisor_status
    local group_status=0
    cat >"${script}" <<'EOF'
#!/bin/sh
sleep 30 </dev/null >/dev/null 2>&1 &
echo "$!" >"$R15_PID_FILE"
exit 0
EOF
    chmod +x "${script}"
    run env R15_PID_FILE="${pid_file}" GIT_UNCONFIRMED_MARKER="${uncertain}" \
        bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_with_timeout 3 "$1"' _ "${script}"
    supervisor_status=$status
    pid=$(cat "${pid_file}")
    FIX5B_BG_PIDS="${FIX5B_BG_PIDS:-} ${pid}"
    group_id=$(ps -o pgid= -p "${pid}" | tr -d '[:space:]')
    if bash -c 'source "$LRB_SCRIPT"; process_group_state "$1"' _ "${group_id}"; then
        group_status=0
    else
        group_status=$?
    fi
    [ "${supervisor_status}" -eq 125 ]
    [ "${group_status}" -eq 0 ]
    [ -e "${uncertain}" ]
    [[ "${output}" == *"Could not confirm termination of Git process group"* ]]
    kill "${pid}"
    r15_wait_pid_gone "${pid}"
    FIX5B_BG_PIDS=""
}

@test "fix5c-r15-18: production runner invokes executable Git fixture, not shell function" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-function"
    local marker="${TEST_RUNTIME_HOME}/executable-git-called"
    r15_make_git_stub "${mock_bin}" ': >"$R15_EXECUTABLE_MARKER"; echo executable-fixture'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_EXECUTABLE_MARKER="${marker}" GIT_RETRY=1 bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        git() { echo shell-function-must-not-run; }
        run_git_network test version
    '
    [ "$status" -eq 0 ]
    [[ "$output" =~ "executable-fixture" ]]
    [ -e "${marker}" ]
    [[ ! "$output" =~ "shell-function-must-not-run" ]]
}

@test "fix5c-r15-19: timeout terminates real executable Git child" {
    local mock_bin="${TEST_RUNTIME_HOME}/git-child"
    local pid_file="${TEST_RUNTIME_HOME}/executable-child.pid"
    r15_make_git_stub "${mock_bin}" 'sleep 30 & echo "$!" >"$R15_PID_FILE"; wait'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_PID_FILE="${pid_file}" GIT_TIMEOUT=1 GIT_RETRY=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network test ls-remote origin HEAD'
    [ "$status" -eq 124 ] || [ "$status" -eq 137 ]
    local pid
    pid=$(cat "${pid_file}")
    r15_pid_is_gone "${pid}"
}

@test "fix5c-r15-20: retries a transient connection failure then succeeds" {
    local mock_bin="${TEST_RUNTIME_HOME}/retry"
    local count_file="${TEST_RUNTIME_HOME}/retry.count"
    r15_make_git_stub "${mock_bin}" 'n=0; [ ! -f "$R15_COUNT_FILE" ] || n=$(cat "$R15_COUNT_FILE"); n=$((n + 1)); echo "$n" >"$R15_COUNT_FILE"; if [ "$n" -eq 1 ]; then echo "Connection refused" >&2; exit 1; fi; echo recovered'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=2 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 0 ]
    [ "$(cat "${count_file}")" -eq 2 ]
    [[ "$output" =~ "recovered" ]]
}

@test "fix5c-r15-21: stops transient retries at configured attempt limit" {
    local mock_bin="${TEST_RUNTIME_HOME}/retry-limit"
    local count_file="${TEST_RUNTIME_HOME}/retry-limit.count"
    r15_make_git_stub "${mock_bin}" 'n=0; [ ! -f "$R15_COUNT_FILE" ] || n=$(cat "$R15_COUNT_FILE"); n=$((n + 1)); echo "$n" >"$R15_COUNT_FILE"; echo "Connection refused" >&2; exit 1'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=2 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 1 ]
    [ "$(cat "${count_file}")" -eq 2 ]
}

@test "fix5c-r15-22: does not retry authentication failures" {
    local mock_bin="${TEST_RUNTIME_HOME}/auth"
    local count_file="${TEST_RUNTIME_HOME}/auth.count"
    r15_make_git_stub "${mock_bin}" 'n=0; [ ! -f "$R15_COUNT_FILE" ] || n=$(cat "$R15_COUNT_FILE"); n=$((n + 1)); echo "$n" >"$R15_COUNT_FILE"; echo "Authentication failed" >&2; exit 128'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 128 ]
    [ "$(cat "${count_file}")" -eq 1 ]
}

@test "fix5c-r15-23: does not retry unmarked Git exit status 124" {
    local mock_bin="${TEST_RUNTIME_HOME}/exit124"
    local count_file="${TEST_RUNTIME_HOME}/exit124.count"
    r15_make_git_stub "${mock_bin}" 'echo x >>"$R15_COUNT_FILE"; exit 124'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 124 ]
    [ "$(wc -l <"${count_file}")" -eq 1 ]
}

@test "fix5c-r15-24: retries timeout only after process-group cleanup confirms termination" {
    local mock_bin="${TEST_RUNTIME_HOME}/timeout-retry"
    local count_file="${TEST_RUNTIME_HOME}/timeout-retry.count"
    local pid_file="${TEST_RUNTIME_HOME}/timeout-retry.pids"
    r15_make_git_stub "${mock_bin}" 'echo "$$" >>"$R15_PID_FILE"; exec sleep 30'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" R15_PID_FILE="${pid_file}" GIT_TIMEOUT=1 GIT_RETRY=2 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 124 ] || [ "$status" -eq 137 ]
    [ "$(wc -l <"${pid_file}")" -eq 2 ]
    while read -r pid; do
        r15_pid_is_gone "${pid}"
    done <"${pid_file}"
}

@test "fix5c-r15-25: malformed remote response does not trigger retry" {
    local mock_bin="${TEST_RUNTIME_HOME}/malformed-remote"
    local count_file="${TEST_RUNTIME_HOME}/malformed-remote.count"
    r15_make_git_stub "${mock_bin}" 'echo x >>"$R15_COUNT_FILE"; echo "bad response"; exit 0'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; remote_ls_remote "refs/tags/b1"'
    [ "$status" -eq 3 ]
    [ "$(wc -l <"${count_file}")" -eq 1 ]
}

@test "fix5c-r15-26: ls-remote uses bounded Git network runner" {
    local mock_bin="${TEST_RUNTIME_HOME}/ls-remote"
    local log="${TEST_RUNTIME_HOME}/ls-remote.log"
    r15_make_git_stub "${mock_bin}" 'echo "$*" >>"$R15_GIT_LOG"; echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/b1"'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_GIT_LOG="${log}" GIT_RETRY=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; remote_ls_remote "refs/tags/b1"'
    [ "$status" -eq 0 ]
    grep -q '^ls-remote ' "${log}"
}

@test "fix5c-r15-27: clone execution uses bounded logged Git runner" {
    local mock_bin="${TEST_RUNTIME_HOME}/clone"
    local log="${TEST_RUNTIME_HOME}/clone.log"
    r15_make_git_stub "${mock_bin}" 'echo "$*" >>"$R15_GIT_LOG"'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_GIT_LOG="${log}" GIT_RETRY=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; LOG_FILE=""; run_network_git_logged clone clone https://example.test/repo.git /tmp/repo'
    [ "$status" -eq 0 ]
    grep -q '^clone ' "${log}"
}

@test "fix5c-r15-28: fetch execution uses bounded logged Git runner" {
    local mock_bin="${TEST_RUNTIME_HOME}/fetch"
    local log="${TEST_RUNTIME_HOME}/fetch.log"
    r15_make_git_stub "${mock_bin}" 'echo "$*" >>"$R15_GIT_LOG"'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_GIT_LOG="${log}" GIT_RETRY=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; LOG_FILE=""; run_network_git_logged fetch -C /tmp/repo fetch origin --tags --prune'
    [ "$status" -eq 0 ]
    grep -q -- '-C /tmp/repo fetch origin --tags --prune' "${log}"
}

@test "fix5c-r15-29: does not retry when process-group termination is unconfirmed" {
    local mock_bin="${TEST_RUNTIME_HOME}/unconfirmed"
    local count_file="${TEST_RUNTIME_HOME}/unconfirmed.count"
    r15_make_git_stub "${mock_bin}" 'echo x >>"$R15_COUNT_FILE"; exit 0'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        run_with_timeout() { echo 1 >"$R15_COUNT_FILE"; : >"$GIT_UNCONFIRMED_MARKER"; return 125; }
        if run_git_network test ls-remote origin HEAD; then rc=0; else rc=$?; fi
        exit "$rc"
    '
    [ "$status" -eq 125 ]
    [ "$(cat "${count_file}")" -eq 1 ]
}

@test "fix5c-r15-30: preserves owned runtime lock when termination is unconfirmed" {
    local lock_dir="${TEST_RUNTIME_HOME}/state/locks/build.lock"
    mkdir -p "${lock_dir}"
    run env LOCK_TEST_DIR="${lock_dir}" GIT_RETRY=1 bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        LOCK_FILE="${LOCK_TEST_DIR}"
        LOCK_TOKEN="r15-token"
        LOCK_ACQUIRED=true
        printf "pid=%s\nhost=%s\ntoken=%s\nacquired=1\n" "$$" "$(uname -n)" "${LOCK_TOKEN}" >"${LOCK_FILE}/owner"
        run_with_timeout() { : >"$GIT_UNCONFIRMED_MARKER"; return 125; }
        run_git_network test ls-remote origin HEAD || true
        cleanup
    '
    [ "$status" -eq 0 ]
    [ -d "${lock_dir}" ]
    [ -f "${lock_dir}/.network-termination-unconfirmed" ]
}

@test "fix5c-r15-31: operator SIGINT preserves lock during active mutable Git operation" {
    r15_signal_locked_operation INT 130
}

@test "fix5c-r15-32: operator SIGTERM preserves lock during active mutable Git operation" {
    r15_signal_locked_operation TERM 143
}

@test "fix5c-r15-33: timeout does not affect unrelated process" {
    local script="${TEST_RUNTIME_HOME}/unrelated.sh"
    local pid_file="${TEST_RUNTIME_HOME}/unrelated-git.pid"
    local unrelated_pid
    cat >"${script}" <<'EOF'
#!/bin/sh
echo "$$" >"$R15_PID_FILE"
exec sleep 30
EOF
    chmod +x "${script}"
    sleep 30 &
    unrelated_pid=$!
    run env R15_PID_FILE="${pid_file}" bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_with_timeout 1 "$1"' _ "${script}"
    local status_code=$status
    kill -0 "${unrelated_pid}" 2>/dev/null
    kill "${unrelated_pid}" 2>/dev/null || true
    wait "${unrelated_pid}" 2>/dev/null || true
    [ "${status_code}" -eq 124 ] || [ "${status_code}" -eq 137 ]
}

@test "fix5c-r15-34: missing process-group identity fails closed without extra signaling" {
    local mock_bin="${TEST_RUNTIME_HOME}/missing-group"
    local script_pid="${TEST_RUNTIME_HOME}/missing-group.pid"
    local uncertain="${TEST_RUNTIME_HOME}/missing-group.uncertain"
    r15_make_git_stub "${mock_bin}" 'echo "$$" >"$R15_PID_FILE"; rm -f "$GIT_PROCESS_GROUP_FILE"; exec sleep 30'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_PID_FILE="${script_pid}" \
        GIT_UNCONFIRMED_MARKER="${uncertain}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            run_with_timeout 1 git fixture
        '
    [ "$status" -eq 125 ]
    [ -e "${uncertain}" ]
    r15_pid_is_gone "$(cat "${script_pid}")"
    run sed -n '/^run_with_timeout()/,/^}/p' "${LRB_SCRIPT}"
    run grep -Eq 'kill.*-(TERM|KILL)' <<<"${output}"
    [ "$status" -eq 1 ]
}

@test "fix5c-r15-35: supervisor failure with transient stderr does not retry" {
    local mock_bin="${TEST_RUNTIME_HOME}/broken-timeout"
    local calls="${TEST_RUNTIME_HOME}/broken-timeout.calls"
    local git_marker="${TEST_RUNTIME_HOME}/broken-timeout.git"
    local real_timeout
    real_timeout=$(command -v timeout)
    mkdir -p "${mock_bin}"
    cat >"${mock_bin}/timeout" <<'EOF'
#!/bin/sh
case "$1" in
    --version) echo "timeout (GNU coreutils) 9.4"; exit 0 ;;
    --help) echo "--kill-after"; exit 0 ;;
esac
case " $* " in
    *" sh -c : "*) exec "$R15_REAL_TIMEOUT" "$@" ;;
esac
echo "actual" >>"$R15_TIMEOUT_CALLS"
echo "Connection refused" >&2
exit 125
EOF
    cat >"${mock_bin}/git" <<'EOF'
#!/bin/sh
: >"$R15_GIT_MARKER"
exit 0
EOF
    chmod +x "${mock_bin}/timeout" "${mock_bin}/git"
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_REAL_TIMEOUT="${real_timeout}" \
        R15_TIMEOUT_CALLS="${calls}" R15_GIT_MARKER="${git_marker}" \
        GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network failure ls-remote origin HEAD'
    [ "$status" -eq 125 ]
    [ "$(wc -l <"${calls}")" -eq 1 ]
    [ ! -e "${git_marker}" ]
}

@test "fix5c-r15-36: ambiguous exit 137 does not imply safe timeout or retry" {
    local mock_bin="${TEST_RUNTIME_HOME}/exit137"
    local count_file="${TEST_RUNTIME_HOME}/exit137.count"
    r15_make_git_stub "${mock_bin}" 'echo x >>"$R15_COUNT_FILE"; kill -KILL "$$"'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" \
        GIT_RETRY=3 GIT_RETRY_DELAY=0 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network ambiguous ls-remote origin HEAD'
    [ "$status" -eq 137 ]
    [ "$(wc -l <"${count_file}")" -eq 1 ]
}

@test "fix5c-r15-37: direct release_lock preserves uncertainty-marked owned lock" {
    local lock_dir="${TEST_RUNTIME_HOME}/direct-release/state/locks/build.lock"
    mkdir -p "${lock_dir}"
    run env LOCK_TEST_DIR="${lock_dir}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        LOCK_FILE="${LOCK_TEST_DIR}"
        LOCK_TOKEN="direct-release-token"
        LOCK_ACQUIRED=true
        printf "pid=%s\nhost=%s\ntoken=%s\nacquired=1\n" "$$" "$(uname -n)" "${LOCK_TOKEN}" >"${LOCK_FILE}/owner"
        : >"${LOCK_FILE}/.network-termination-unconfirmed"
        release_lock || rc=$?
        [ "${rc:-0}" -eq 1 ]
    '
    [ "$status" -eq 0 ]
    [ -d "${lock_dir}" ]
    [ -f "${lock_dir}/owner" ]
}

@test "fix5c-r15-38: confirmed mutable network cleanup releases owned lock" {
    local mock_bin="${TEST_RUNTIME_HOME}/confirmed-cleanup"
    local state_dir="${TEST_RUNTIME_HOME}/confirmed-state"
    r15_make_git_stub "${mock_bin}" 'echo completed'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_STATE_DIR="${state_dir}" \
        GIT_RETRY=1 bash -c '
            source "$LRB_SCRIPT"
            STATE_DIR="$R15_STATE_DIR"
            acquire_lock
            run_git_network "completed fixture" clone https://example.invalid/repo.git
            [ ! -e "${LOCK_FILE}/.network-operation-active" ]
            release_lock
            [ ! -e "${LOCK_FILE}" ]
        '
    [ "$status" -eq 0 ]
}

@test "fix5c-r15-39: exact-SHA fetch uses GNU timeout with fixed escalation" {
    local git_bin="${TEST_RUNTIME_HOME}/sha-git"
    local timeout_bin="${TEST_RUNTIME_HOME}/sha-timeout"
    local git_log="${TEST_RUNTIME_HOME}/sha-git.log"
    local timeout_log="${TEST_RUNTIME_HOME}/sha-timeout.log"
    local sha="ffffffffffffffffffffffffffffffffffffffff"
    local real_timeout
    real_timeout=$(command -v timeout)
    r15_make_git_stub "${git_bin}" 'echo "$*" >>"$R15_GIT_LOG"; echo "fatal: refused" >&2; exit 128'
    mkdir -p "${timeout_bin}"
    cat >"${timeout_bin}/timeout" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >>"${timeout_log}"
exec "${real_timeout}" "\$@"
EOF
    chmod +x "${timeout_bin}/timeout"
    run env PATH="${timeout_bin}:${git_bin}:/usr/bin:/bin" R15_GIT_LOG="${git_log}" \
        GIT_TIMEOUT=7 GIT_RETRY=1 bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            SOURCE_DIR="$TEST_RUNTIME_HOME/source"
            mkdir -p "$SOURCE_DIR"
            fetch_commit_object "$1"
        ' _ "${sha}"
    [ "$status" -eq 1 ]
    grep -q -- '--kill-after=5s 7s' "${timeout_log}"
    grep -q -- "fetch --no-tags origin ${sha}" "${git_log}"
    run grep -q 'refs/' "${git_log}"
    [ "$status" -eq 1 ]
}

@test "fix5c-r15-40: transient retries use fixed GIT_RETRY_DELAY" {
    local mock_bin="${TEST_RUNTIME_HOME}/fixed-delay"
    local count_file="${TEST_RUNTIME_HOME}/fixed-delay.count"
    r15_make_git_stub "${mock_bin}" 'n=0; [ ! -f "$R15_COUNT_FILE" ] || n=$(cat "$R15_COUNT_FILE"); n=$((n + 1)); echo "$n" >"$R15_COUNT_FILE"; if [ "$n" -lt 3 ]; then echo "Connection refused" >&2; exit 1; fi; echo recovered'
    run env PATH="${mock_bin}:/usr/bin:/bin" R15_COUNT_FILE="${count_file}" \
        GIT_RETRY=3 GIT_RETRY_DELAY=1 bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; run_git_network retry ls-remote origin HEAD'
    [ "$status" -eq 0 ]
    [ "$(cat "${count_file}")" -eq 3 ]
    [ "$(grep -c 'Retrying in 1s\.' <<<"${output}")" -eq 2 ]
    [[ "${output}" != *"Retrying in 2s."* ]]
}

@test "fix5c-r15-41: leading-zero decimal configuration is normalized" {
    run env GIT_TIMEOUT=0007 GIT_RETRY=0002 GIT_RETRY_DELAY=0000 \
        HTTP_CONNECT_TIMEOUT=0008 HTTP_MAX_TIME=0015 bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            validate_network_config
            printf "%s|%s|%s|%s|%s\n" "$GIT_TIMEOUT" "$GIT_RETRY" \
                "$GIT_RETRY_DELAY" "$HTTP_CONNECT_TIMEOUT" "$HTTP_MAX_TIME"
        '
    [ "$status" -eq 0 ]
    [ "$output" = "7|2|0|8|15" ]
}

@test "fix5c-r15-42: dry-run creates no persistent runtime state" {
    local mock_bin="${TEST_RUNTIME_HOME}/dry-run-git"
    local runtime="${TEST_RUNTIME_HOME}/dry-run-runtime"
    make_git_provider_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:${PATH}" bash "${LRB_SCRIPT}" --dry-run --latest \
        --release-provider git --backend cpu --output "${runtime}"
    [ "$status" -eq 0 ]
    [ ! -e "${runtime}" ]
}

@test "fix5d1b-01: Linux CPU dependency validation accepts GNU readelf" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-cpu"
    make_readelf_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        have_cmd() { return 0; }
        PLATFORM_OS=linux
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        validate_dependencies
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "GNU Binutils readelf:" ]]
}

@test "fix5d1b-02: Linux CUDA dependency validation accepts GNU readelf" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-cuda"
    make_readelf_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:/usr/bin:/bin" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        have_cmd() { return 0; }
        PLATFORM_OS=linux
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        EFFECTIVE_CUDACXX_PATH=/opt/cuda/bin/nvcc
        validate_dependencies
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "GNU Binutils readelf:" ]]
}

@test "fix5d1b-03: Linux rejects readelf without dynamic-section support" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-unsupported"
    make_readelf_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:/usr/bin:/bin" MOCK_READELF_UNSUPPORTED=true \
        bash -c 'source "$LRB_SCRIPT"; trap - EXIT INT TERM HUP; PLATFORM_OS=linux; resolve_readelf'
    [ "$status" -eq 1 ]
    [[ "${output}" =~ "lacks required --wide or --dynamic support" ]]
}

@test "fix5d1b-04: Linux dependency check reports missing readelf" {
    local mock_bin="${TEST_RUNTIME_HOME}/no-readelf"
    local runtime="${TEST_RUNTIME_HOME}/missing-readelf-runtime"
    mkdir -p "${mock_bin}"
    ln -s "$(command -v date)" "${mock_bin}/date"
    run env PATH="${mock_bin}" /bin/bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=1
            PLATFORM_COMPILER=GCC
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CXX_PATH=/usr/bin/g++
        }
        have_cmd() { return 0; }
        main --check --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 1 ]
    [[ "${output}" =~ "GNU Binutils readelf" ]]
    [ ! -e "${runtime}" ]
}

@test "fix5d1b-05: macOS dependency validation does not require readelf" {
    local mock_bin="${TEST_RUNTIME_HOME}/macos-no-readelf"
    mkdir -p "${mock_bin}"
    ln -s "$(command -v date)" "${mock_bin}/date"
    run env PATH="${mock_bin}" /bin/bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        have_cmd() { return 0; }
        PLATFORM_OS=macos
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH=/usr/bin/clang
        validate_dependencies
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "not required for macOS Mach-O builds" ]]
}

@test "fix5d1b-06: help and info remain available without readelf" {
    local mock_bin="${TEST_RUNTIME_HOME}/help-info-no-readelf"
    mkdir -p "${mock_bin}"
    ln -s "$(command -v cat)" "${mock_bin}/cat"
    ln -s "$(command -v date)" "${mock_bin}/date"
    run env PATH="${mock_bin}" /bin/bash "${LRB_SCRIPT}" --help
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "USAGE:" ]]

    run env PATH="${mock_bin}" /bin/bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=1
            PLATFORM_COMPILER=GCC
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CXX_PATH=/usr/bin/g++
        }
        have_cmd() { return 0; }
        main --info --backend cpu --output "'"${TEST_RUNTIME_HOME}/info-runtime"'"
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "GNU Binutils readelf" ]]
}

@test "fix5d1b-07: Linux dry-run reports missing readelf without runtime state" {
    local mock_bin="${TEST_RUNTIME_HOME}/dry-run-no-readelf"
    local runtime="${TEST_RUNTIME_HOME}/dry-run-no-readelf-runtime"
    mkdir -p "${mock_bin}"
    ln -s "$(command -v date)" "${mock_bin}/date"
    run env PATH="${mock_bin}" /bin/bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        detect_platform() {
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            PLATFORM_CPU_COUNT=1
            PLATFORM_COMPILER=GCC
            PLATFORM_CUDA_AVAILABLE=false
            PLATFORM_CUDA_VERSION=""
            PLATFORM_NVIDIA_GPU=false
            PLATFORM_METAL_AVAILABLE=false
            DEFAULT_BACKEND=cpu
            EFFECTIVE_CC_PATH=/usr/bin/gcc
            EFFECTIVE_CXX_PATH=/usr/bin/g++
        }
        main --dry-run --ref b100 --backend cpu --output "'"${runtime}"'"
    '
    [ "$status" -eq 1 ]
    [[ "${output}" =~ "GNU Binutils readelf" ]]
    [ ! -e "${runtime}" ]
}

@test "fix5d1b-08: ELF inspection distinguishes no paths from command failure" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-inspection"
    local elf_output="${TEST_RUNTIME_HOME}/readelf-output"
    make_readelf_mock_bin "${mock_bin}"
    run env PATH="${mock_bin}:/usr/bin:/bin" TEST_ELF_OUTPUT="${elf_output}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        SELECTED_BACKEND=cpu
        READELF_PATH="'"${mock_bin}"'/readelf"
        validate_linux_elf "$BASH"
        [ "$ELF_INSPECTION_STATUS" = inspected-no-dynamic-paths ]
        cat >"$TEST_ELF_OUTPUT" <<EOF
Dynamic section at offset 0x0 contains 1 entries:
  Tag        Type                         Name/Value
 0x000000000000000f (RPATH)              Library rpath: [/usr/lib]
EOF
        export MOCK_READELF_OUTPUT_FILE="$TEST_ELF_OUTPUT"
        validate_linux_elf "$BASH"
        [ "${ELF_DYNAMIC_TAGS[0]}" = RPATH ]
        MOCK_READELF_FAIL=true
        export MOCK_READELF_FAIL
        if validate_linux_elf "$BASH"; then exit 1; fi
        unset MOCK_READELF_FAIL
        printf "malformed output\\n" >"$TEST_ELF_OUTPUT"
        if validate_linux_elf "$BASH"; then exit 1; fi
        cat >"$TEST_ELF_OUTPUT" <<EOF
Dynamic section at offset 0x0 contains 2 entries:
  Tag        Type                         Name/Value
 0x000000000000000f (RPATH)              Library rpath: [/usr/lib]
 0x000000000000001d (RUNPATH)            Library runpath: [/usr/lib]
EOF
        if validate_linux_elf "$BASH"; then exit 1; fi
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "Ambiguous DT_RPATH/DT_RUNPATH" ]]
}

@test "fix5d1b-09: unsafe existing ELF is rejected before smoke execution" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-existing"
    local binary="${TEST_RUNTIME_HOME}/unsafe-existing"
    local metadata="${TEST_RUNTIME_HOME}/metadata.json"
    local elf_output="${TEST_RUNTIME_HOME}/unsafe-existing.readelf"
    make_readelf_mock_bin "${mock_bin}"
    cat >"${binary}" <<EOF
#!/bin/sh
touch "${TEST_RUNTIME_HOME}/executed"
EOF
    chmod +x "${binary}"
    cat >"${elf_output}" <<'EOF'
Dynamic section at offset 0x0 contains 1 entries:
  Tag        Type                         Name/Value
 0x000000000000001d (RUNPATH)            Library runpath: [/tmp/unsafe]
EOF
    run env PATH="${mock_bin}:/usr/bin:/bin" MOCK_READELF_OUTPUT_FILE="${elf_output}" \
        TEST_BINARY="${binary}" TEST_METADATA="${metadata}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            SELECTED_BACKEND=cpu
            BUILD_FINGERPRINT=test-fingerprint
            RESOLVED_COMMIT=test-commit
            READELF_PATH="$(command -v readelf)"
            hash=$(sha256_file "$TEST_BINARY")
            jq -n --arg hash "$hash" \
                --arg commit "$RESOLVED_COMMIT" \
                --arg fingerprint "$BUILD_FINGERPRINT" \
                "{schema_version:1,validation_status:\"BUILD_VERIFIED\",resolved_commit_sha:\$commit,build_configuration_fingerprint:\$fingerprint,binary_sha256:\$hash}" \
                >"$TEST_METADATA"
            if validate_existing_artifact release "$TEST_RUNTIME_HOME" \
                "$TEST_BINARY" "$TEST_METADATA"; then
                exit 1
            fi
        '
    [ "$status" -eq 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/executed" ]
    [[ "${output}" =~ "ELF validation failed" ]]
}

@test "fix5d1b-10: unsafe new ELF is rejected before execution or publication" {
    local mock_bin="${TEST_RUNTIME_HOME}/readelf-new"
    local build_dir="${TEST_RUNTIME_HOME}/unsafe-build"
    local elf_output="${TEST_RUNTIME_HOME}/unsafe-new.readelf"
    local runtime="${TEST_RUNTIME_HOME}/release-root"
    make_readelf_mock_bin "${mock_bin}"
    mkdir -p "${build_dir}/bin" "${runtime}/releases"
    cat >"${build_dir}/bin/llama-server" <<EOF
#!/bin/sh
touch "${TEST_RUNTIME_HOME}/executed"
EOF
    chmod +x "${build_dir}/bin/llama-server"
    cat >"${elf_output}" <<'EOF'
Dynamic section at offset 0x0 contains 1 entries:
  Tag        Type                         Name/Value
 0x000000000000001d (RUNPATH)            Library runpath: [/tmp/unsafe]
EOF
    run env PATH="${mock_bin}:/usr/bin:/bin" MOCK_READELF_OUTPUT_FILE="${elf_output}" \
        TEST_BUILD_DIR="${build_dir}" TEST_RELEASE_ROOT="${runtime}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            SELECTED_BACKEND=cpu
            BUILD_ID=unsafe
            BUILDS_DIR="$TEST_RUNTIME_HOME"
            RELEASES_DIR="$TEST_RELEASE_ROOT/releases"
            READELF_PATH="$(command -v readelf)"
            if stage_release "$TEST_BUILD_DIR"; then
                exit 1
            fi
        '
    [ "$status" -eq 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/executed" ]
    [ ! -e "${runtime}/releases/unsafe" ]
    [[ "${output}" =~ "Release not published" ]]
}

@test "fix5d1b-11: CUDA imported-library directories control linker RUNPATH and build identity" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux ELF fixture"
    local root="${TEST_RUNTIME_HOME}/cuda-rpath-fixture"
    local toolkit="${root}/toolkit"
    make_cuda_toolkit_fixture "${toolkit}"
    mkdir -p "${root}/src" "${root}/builds"
    cat >"${root}/src/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.17)
project(cuda_rpath_fixture C CXX)
find_package(CUDAToolkit REQUIRED)
add_executable(cuda-rpath-probe main.c)
target_link_libraries(cuda-rpath-probe PRIVATE
    CUDA::cudart CUDA::cublas CUDA::cublasLt)
EOF
    printf 'int main(void) { return 0; }\n' >"${root}/src/main.c"
    run env TEST_CMAKE_ROOT="${root}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CC_PATH="$(command -v cc)"
        EFFECTIVE_CXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDACXX_PATH="$TEST_CMAKE_ROOT/toolkit/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDAHOSTCXX_VERSION=test
        SOURCE_DIR="$TEST_CMAKE_ROOT/unmanaged-source"
        BUILDS_DIR="$TEST_CMAKE_ROOT/builds"
        READELF_PATH="$(command -v readelf)"
        RESOLVED_COMMIT=0123456789abcdef
        configure_build
        prepare_cuda_runtime_directories
        [ "${#CUDA_RUNTIME_DIRECTORIES[@]}" -eq 1 ]
        compute_build_fingerprint >/dev/null
        original_fingerprint="$BUILD_FINGERPRINT"
        CUDA_RUNTIME_DIRECTORIES[0]="${CUDA_RUNTIME_DIRECTORIES[0]}-changed"
        compute_build_fingerprint >/dev/null
        [ "$original_fingerprint" != "$BUILD_FINGERPRINT" ]
        CUDA_RUNTIME_DIRECTORIES[0]="${CUDA_RUNTIME_DIRECTORIES[0]%-changed}"
        build_dir="$TEST_CMAKE_ROOT/final-build"
        cmake -S "$TEST_CMAKE_ROOT/src" -B "$build_dir" "${BUILD_CMAKE_ARGS[@]}" >/dev/null
        grep -q "CMAKE_CUDA_COMPILER_VERSION" "$build_dir/CMakeCache.txt"
        grep_status=$?
        [ "${grep_status}" -eq 1 ] || exit 1
        cmake_version=$(cmake --version | head -n 1 | awk "{print \$3}")
        mkdir -p "$build_dir/CMakeFiles/$cmake_version"
        cat >"$build_dir/CMakeFiles/$cmake_version/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "$EFFECTIVE_CUDACXX_PATH")
set(CMAKE_CUDA_HOST_COMPILER "$EFFECTIVE_CUDAHOSTCXX_PATH")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "$EFFECTIVE_CUDACXX_VERSION")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "$CUDA_TOOLKIT_ROOT")
set(CMAKE_CUDA_COMPILER_TOOLKIT_VERSION "$EFFECTIVE_CUDACXX_VERSION")
EOF
        verify_toolchain_match "$build_dir"
        cmake --build "$build_dir" >/dev/null
        expected="$(IFS=:; echo "${CUDA_RUNTIME_DIRECTORIES[*]}")"
        output=$(LC_ALL=C "$READELF_PATH" --wide --dynamic "$build_dir/cuda-rpath-probe")
        parsed=$(parse_readelf_dynamic_output "$output")
        [ "$parsed" = "RUNPATH|$expected" ]
    '
    [ "$status" -eq 0 ]
}

@test "fix5d1b-12: discovery uses minimal local project without upstream or download commands" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/minimal-toolkit"
    local project_copy="${TEST_RUNTIME_HOME}/discovery-CMakeLists.txt"
    local invocation="${TEST_RUNTIME_HOME}/discovery-invocation.txt"
    make_cuda_toolkit_fixture "${toolkit}"
    run env TEST_TOOLKIT="${toolkit}" TEST_PROJECT_COPY="${project_copy}" \
        TEST_INVOCATION="${invocation}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            SELECTED_BACKEND=cuda
            DRY_RUN=true
            LLAMA_CUDA_ARCH=86
            EFFECTIVE_CC_PATH="$(command -v cc)"
            EFFECTIVE_CXX_PATH="$(command -v c++)"
            EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
            EFFECTIVE_CUDACXX_VERSION=12.0.140
            EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
            SOURCE_DIR="$TEST_RUNTIME_HOME/unmanaged-upstream"
            BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
            READELF_PATH="$(command -v readelf)"
            mkdir -p "$BUILDS_DIR"
            configure_build
            cmake() {
                cp "$2/CMakeLists.txt" "$TEST_PROJECT_COPY"
                printf "%s\n" "$*" >"$TEST_INVOCATION"
                command cmake "$@"
            }
            prepare_cuda_runtime_directories
        '
    [ "$status" -eq 0 ]
    grep -q '^project(lrb_cuda_discovery LANGUAGES NONE)$' "${project_copy}"
    grep -q 'find_package(CUDAToolkit REQUIRED)' "${project_copy}"
    run grep -Eq 'FetchContent|ExternalProject|file[[:space:]]*\([[:space:]]*DOWNLOAD' "${project_copy}"
    [ "$status" -eq 1 ]
    run grep -Fq "${TEST_RUNTIME_HOME}/unmanaged-upstream" "${invocation}"
    [ "$status" -eq 1 ]
    [[ "${output}" =~ "Selected CUDA runtime directories:" ]]
}

@test "fix5d1b-13: explicit CUDACXX selects its toolkit despite another installed toolkit" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit_a="${TEST_RUNTIME_HOME}/cuda-a"
    local toolkit_b="${TEST_RUNTIME_HOME}/cuda-b"
    make_cuda_toolkit_fixture "${toolkit_a}"
    make_cuda_toolkit_fixture "${toolkit_b}"
    run env TEST_TOOLKIT_A="${toolkit_a}" TEST_TOOLKIT_B="${toolkit_b}" \
        CUDAToolkit_ROOT="${toolkit_b}" PATH="${toolkit_b}/bin:${PATH}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            SELECTED_BACKEND=cuda
            DRY_RUN=true
            LLAMA_CUDA_ARCH=86
            EFFECTIVE_CC_PATH="$(command -v cc)"
            EFFECTIVE_CXX_PATH="$(command -v c++)"
            EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT_A/bin/nvcc"
            EFFECTIVE_CUDACXX_VERSION=12.0.140
            EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
            BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
            READELF_PATH="$(command -v readelf)"
            mkdir -p "$BUILDS_DIR"
            configure_build
            prepare_cuda_runtime_directories
            [ "$CUDA_TOOLKIT_ROOT" = "$TEST_TOOLKIT_A" ]
            [ "${CUDA_RUNTIME_DIRECTORIES[0]}" = "$TEST_TOOLKIT_A/lib64" ]
        '
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Setting CUDAToolkit_ROOT from effective CUDACXX: ${toolkit_a}"* ]]
}

@test "fix5d1b-14: ambiguous effective CUDA compiler path fails closed" {
    local toolkit="${TEST_RUNTIME_HOME}/ambiguous-toolkit"
    local wrapper="${TEST_RUNTIME_HOME}/nvcc-wrapper"
    make_cuda_toolkit_fixture "${toolkit}"
    cp "${toolkit}/bin/nvcc" "${wrapper}"
    run env TEST_NVCC_WRAPPER="${wrapper}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CUDACXX_PATH="$TEST_NVCC_WRAPPER"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        configure_build
    '
    [ "$status" -eq 1 ]
    [[ "${output}" =~ "Cannot resolve CUDA toolkit root from effective CUDACXX" ]]
}

@test "fix5d1b-15: static CUDA archives never contribute runtime directories" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/static-toolkit"
    local static_dir="${TEST_RUNTIME_HOME}/static-cublas"
    mkdir -p "${static_dir}"
    make_cuda_toolkit_fixture "${toolkit}"
    : >"${static_dir}/libcublas.a"
    run env TEST_TOOLKIT="${toolkit}" TEST_STATIC_LIBRARY="${static_dir}/libcublas.a" \
        bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            SELECTED_BACKEND=cuda
            DRY_RUN=true
            LLAMA_CUDA_ARCH=86
            EFFECTIVE_CC_PATH="$(command -v cc)"
            EFFECTIVE_CXX_PATH="$(command -v c++)"
            EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
            EFFECTIVE_CUDACXX_VERSION=12.0.140
            EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
            BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
            READELF_PATH="$(command -v readelf)"
            mkdir -p "$BUILDS_DIR"
            configure_build
            cmake() {
                command cmake "$@" "-DCUDA_cublas_LIBRARY=$TEST_STATIC_LIBRARY"
            }
            prepare_cuda_runtime_directories
            [ "${CUDA_LIBRARY_CLASSIFICATIONS[1]}" = STATIC ]
            [ "${#CUDA_RUNTIME_DIRECTORIES[@]}" -eq 1 ]
            [ "${CUDA_RUNTIME_DIRECTORIES[0]}" = "$TEST_TOOLKIT/lib64" ]
        '
    [ "$status" -eq 0 ]
}

@test "fix5d1b-16: CUDA driver stub target is rejected" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/stub-toolkit"
    make_cuda_toolkit_fixture "${toolkit}"
    local stub_dir="${toolkit}/lib64/stubs"
    mkdir -p "${stub_dir}"
    cc -shared -fPIC -o "${stub_dir}/libcublas.so" "${toolkit}/cublas.c"
    run env TEST_TOOLKIT="${toolkit}" TEST_STUB_LIBRARY="${stub_dir}/libcublas.so" \
        bash -c '
            source "$LRB_SCRIPT"
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            SELECTED_BACKEND=cuda
            DRY_RUN=true
            LLAMA_CUDA_ARCH=86
            EFFECTIVE_CC_PATH="$(command -v cc)"
            EFFECTIVE_CXX_PATH="$(command -v c++)"
            EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
            EFFECTIVE_CUDACXX_VERSION=12.0.140
            EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
            BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
            READELF_PATH="$(command -v readelf)"
            mkdir -p "$BUILDS_DIR"
            configure_build
            cmake() {
                command cmake "$@" "-DCUDA_cublas_LIBRARY=$TEST_STUB_LIBRARY"
            }
            prepare_cuda_runtime_directories
        '
    [ "$status" -ne 0 ]
    [[ "${output}" =~ "no runtime IMPORTED_LOCATION" ]]
}

@test "fix5d1b-17: distinct verified CUDA library directories are preserved" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/split-toolkit"
    make_cuda_toolkit_fixture "${toolkit}"
    local cudart_dir="${toolkit}/runtime-cudart"
    local cublas_dir="${toolkit}/runtime-cublas"
    local cublaslt_dir="${toolkit}/runtime-cublaslt"
    mkdir -p "${cudart_dir}" "${cublas_dir}" "${cublaslt_dir}"
    cp "${toolkit}/lib64/libcudart.so" "${cudart_dir}/libcudart.so"
    cp "${toolkit}/lib64/libcublas.so" "${cublas_dir}/libcublas.so"
    cp "${toolkit}/lib64/libcublasLt.so" "${cublaslt_dir}/libcublasLt.so"
    run env TEST_TOOLKIT="${toolkit}" TEST_CUDART_LIBRARY="${cudart_dir}/libcudart.so" \
        TEST_CUBLAS_LIBRARY="${cublas_dir}/libcublas.so" \
        TEST_CUBLASLT_LIBRARY="${cublaslt_dir}/libcublasLt.so" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            PLATFORM_OS=linux
            PLATFORM_ARCH=x86_64
            SELECTED_BACKEND=cuda
            DRY_RUN=true
            LLAMA_CUDA_ARCH=86
            EFFECTIVE_CC_PATH="$(command -v cc)"
            EFFECTIVE_CXX_PATH="$(command -v c++)"
            EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
            EFFECTIVE_CUDACXX_VERSION=12.0.140
            EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
            BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
            READELF_PATH="$(command -v readelf)"
            mkdir -p "$BUILDS_DIR"
            configure_build
            cmake() {
                command cmake "$@" \
                    "-DCUDA_cudart_LIBRARY=$TEST_CUDART_LIBRARY" \
                    "-DCUDA_cublas_LIBRARY=$TEST_CUBLAS_LIBRARY" \
                    "-DCUDA_cublasLt_LIBRARY=$TEST_CUBLASLT_LIBRARY"
            }
            prepare_cuda_runtime_directories
            [ "${#CUDA_RUNTIME_DIRECTORIES[@]}" -eq 3 ]
            [ "${CUDA_RUNTIME_DIRECTORIES[0]}" = "${TEST_CUDART_LIBRARY%/*}" ]
            [ "${CUDA_RUNTIME_DIRECTORIES[1]}" = "${TEST_CUBLAS_LIBRARY%/*}" ]
            [ "${CUDA_RUNTIME_DIRECTORIES[2]}" = "${TEST_CUBLASLT_LIBRARY%/*}" ]
        '
    [ "$status" -eq 0 ]
}

@test "fix5d1b-18: CUDA discovery preserves toolkit and runtime paths containing spaces" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/cuda toolkit"
    make_cuda_toolkit_fixture "${toolkit}"
    run env TEST_TOOLKIT="${toolkit}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CC_PATH="$(command -v cc)"
        EFFECTIVE_CXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        READELF_PATH="$(command -v readelf)"
        mkdir -p "$BUILDS_DIR"
        configure_build
        prepare_cuda_runtime_directories
        [ "${CUDA_TOOLKIT_ROOT}" = "$TEST_TOOLKIT" ]
        [ "${CUDA_RUNTIME_DIRECTORIES[0]}" = "$TEST_TOOLKIT/lib64" ]
        [[ "${BUILD_CMAKE_ARGS[*]}" == *"-DCMAKE_INSTALL_RPATH=$TEST_TOOLKIT/lib64"* ]]
    '
    [ "$status" -eq 0 ]
}

@test "fix5d1b-19: discovery failure cleans only invocation-owned temporary files" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/failed-toolkit"
    local probe_record="${TEST_RUNTIME_HOME}/failed-probe-path"
    local unrelated="${TEST_RUNTIME_HOME}/unrelated-temporary"
    make_cuda_toolkit_fixture "${toolkit}"
    : >"${unrelated}"
    run env TEST_TOOLKIT="${toolkit}" TEST_PROBE_RECORD="${probe_record}" bash -c '
        source "$LRB_SCRIPT"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CC_PATH="$(command -v cc)"
        EFFECTIVE_CXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        READELF_PATH="$(command -v readelf)"
        mkdir -p "$BUILDS_DIR"
        configure_build
        cmake() {
            printf "%s\n" "$CUDA_PROBE_DIR" >"$TEST_PROBE_RECORD"
            return 73
        }
        prepare_cuda_runtime_directories || exit 73
    '
    [ "$status" -eq 73 ]
    [ ! -e "$(cat "${probe_record}")" ]
    [ -e "${unrelated}" ]
    [[ "${output}" =~ "Isolated CUDA runtime discovery failed" ]]
}

@test "fix5d1b-20: malformed discovery result fails closed and cleans temporary files" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/invalid-result-toolkit"
    local probe_record="${TEST_RUNTIME_HOME}/invalid-probe-path"
    make_cuda_toolkit_fixture "${toolkit}"
    run env TEST_TOOLKIT="${toolkit}" TEST_PROBE_RECORD="${probe_record}" bash -c '
        source "$LRB_SCRIPT"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CC_PATH="$(command -v cc)"
        EFFECTIVE_CXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        READELF_PATH="$(command -v readelf)"
        mkdir -p "$BUILDS_DIR"
        configure_build
        cmake() {
            printf "%s\n" "$CUDA_PROBE_DIR" >"$TEST_PROBE_RECORD"
            mkdir -p "$4"
            printf "INVALID|result\n" >"$4/cuda-discovery.txt"
        }
        prepare_cuda_runtime_directories
    '
    [ "$status" -eq 1 ]
    [ ! -e "$(cat "${probe_record}")" ]
    [[ "${output}" =~ "Invalid CUDA discovery result record" ]]
}

@test "fix5d1b-21: interrupted CUDA discovery removes its temporary project" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    local toolkit="${TEST_RUNTIME_HOME}/interrupted-toolkit"
    local probe_record="${TEST_RUNTIME_HOME}/interrupted-probe-path"
    make_cuda_toolkit_fixture "${toolkit}"
    run env TEST_TOOLKIT="${toolkit}" TEST_PROBE_RECORD="${probe_record}" bash -c '
        source "$LRB_SCRIPT"
        PLATFORM_OS=linux
        PLATFORM_ARCH=x86_64
        SELECTED_BACKEND=cuda
        DRY_RUN=true
        LLAMA_CUDA_ARCH=86
        EFFECTIVE_CC_PATH="$(command -v cc)"
        EFFECTIVE_CXX_PATH="$(command -v c++)"
        EFFECTIVE_CUDACXX_PATH="$TEST_TOOLKIT/bin/nvcc"
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
        BUILDS_DIR="$TEST_RUNTIME_HOME/builds"
        READELF_PATH="$(command -v readelf)"
        mkdir -p "$BUILDS_DIR"
        configure_build
        cmake() {
            printf "%s\n" "$CUDA_PROBE_DIR" >"$TEST_PROBE_RECORD"
            kill -TERM "$$"
            return 0
        }
        prepare_cuda_runtime_directories
    '
    [ "$status" -eq 143 ]
    [ ! -e "$(cat "${probe_record}")" ]
}

@test "fix5d1b-22: final CMake toolkit or library mismatch is rejected" {
    local cache_file="${TEST_RUNTIME_HOME}/mismatched-CMakeCache.txt"
    make_cmake_cache "${cache_file}" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER:FILEPATH=/opt/cuda/bin/nvcc" \
        "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++" \
        "CMAKE_CUDA_COMPILER_VERSION:STRING=12.0.140" \
        "CUDAToolkit_ROOT:PATH=/opt/cuda-other" \
        "CUDA_cudart_LIBRARY:FILEPATH=/opt/cuda/lib/libcudart.so" \
        "CUDA_cublas_LIBRARY:FILEPATH=/opt/cuda/lib/libcublas.so" \
        "CUDA_cublasLt_LIBRARY:FILEPATH=/opt/cuda/lib/libcublasLt.so" \
        "CMAKE_INSTALL_RPATH:STRING=/opt/cuda/lib" \
        "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON" \
        "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF"
    run env TEST_CACHE_FILE="${cache_file}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        SELECTED_BACKEND=cuda
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        EFFECTIVE_CUDACXX_PATH=/opt/cuda/bin/nvcc
        EFFECTIVE_CUDACXX_VERSION=12.0.140
        EFFECTIVE_CUDAHOSTCXX_PATH=/usr/bin/g++
        CUDA_TOOLKIT_ROOT=/opt/cuda
        CUDA_RUNTIME_DIRECTORIES=(/opt/cuda/lib)
        CUDA_LIBRARY_NAMES=(cudart cublas cublasLt)
        CUDA_LIBRARY_PATHS=(/opt/cuda/lib/libcudart.so /opt/cuda/lib/libcublas.so /opt/cuda/lib/libcublasLt.so)
        CUDA_LIBRARY_CLASSIFICATIONS=(SHARED SHARED SHARED)
        if toolchain_matches_cmake_cache "$(dirname "$TEST_CACHE_FILE")"; then
            exit 1
        fi
        echo "MISMATCH_REJECTED"
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "MISMATCH_REJECTED" ]]
}

@test "fix5d1b-23: valid CUDA-configured release reuse skips upstream configure and build" {
    local runtime="${TEST_RUNTIME_HOME}/cuda-reuse-runtime"
    local release_dir="${runtime}/releases/cuda-release"
    local cmake_marker="${TEST_RUNTIME_HOME}/full-configure-called"
    local binary="${release_dir}/llama-server"
    local binary_sha cuda_dirs
    mkdir -p "${release_dir}"
    cc -x c -Wl,-rpath,/opt/cuda/lib -o "${binary}" - <<'EOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--version") == 0) puts("cuda fixture");
    if (argc > 1 && strcmp(argv[1], "--help") == 0) puts("usage");
    return 0;
}
EOF
    binary_sha=$(sha256_file "${binary}")
    cuda_dirs='["/opt/cuda/lib"]'
    jq -n --arg hash "${binary_sha}" --arg commit "${FIX5B_COMMIT}" \
        --arg fingerprint "${FIX5B_FINGERPRINT}" --argjson cuda_dirs "${cuda_dirs}" \
        '{schema_version:1,validation_status:"BUILD_VERIFIED",
          resolved_commit_sha:$commit,build_configuration_fingerprint:$fingerprint,
          binary_sha256:$hash,cuda_runtime_library_directories:$cuda_dirs}' \
        >"${release_dir}/metadata.json"
    run env TEST_CMAKE_MARKER="${cmake_marker}" bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        PLATFORM_OS=linux
        SELECTED_BACKEND=cuda
        RUNTIME_HOME="'"${runtime}"'"
        BUILDS_DIR="'"${runtime}/builds"'"
        RELEASES_DIR="'"${runtime}/releases"'"
        RESOLVED_COMMIT="'"${FIX5B_COMMIT}"'"
        BUILD_FINGERPRINT="'"${FIX5B_FINGERPRINT}"'"
        BUILD_ID=cuda-release
        CUDA_RUNTIME_DIRECTORIES=(/opt/cuda/lib)
        READELF_PATH="$(command -v readelf)"
        FORCE_BUILD=false
        resolve_readelf
        cmake() { : >"$TEST_CMAKE_MARKER"; return 1; }
        execute_build
    '
    [ "$status" -eq 0 ]
    [ ! -e "${cmake_marker}" ]
    [[ "${output}" =~ "Existing verified release found" ]]
}

@test "fix5d1b-24: CUDA dry-run reports provisional identity without discovery" {
    local runtime="${TEST_RUNTIME_HOME}/dry-run-cuda-runtime"
    local cmake_calls="${TEST_RUNTIME_HOME}/dry-run-cmake-calls"
    local discovery_marker="${TEST_RUNTIME_HOME}/dry-run-discovery-called"
    run env LLAMA_CUDA_ARCH=86 TEST_CMAKE_CALLS="${cmake_calls}" \
        TEST_DISCOVERY_MARKER="${discovery_marker}" TEST_RUNTIME="${runtime}" bash -c '
            source "$LRB_SCRIPT"
            trap - EXIT INT TERM HUP
            detect_platform() {
                PLATFORM_OS=linux
                PLATFORM_ARCH=x86_64
                PLATFORM_CUDA_AVAILABLE=true
                PLATFORM_CUDA_VERSION=12.4
                PLATFORM_NVIDIA_GPU=true
                PLATFORM_METAL_AVAILABLE=false
                DEFAULT_BACKEND=cuda
                EFFECTIVE_CC_PATH="$(command -v cc)"
                EFFECTIVE_CC_VERSION=test
                EFFECTIVE_CXX_PATH="$(command -v c++)"
                EFFECTIVE_CXX_VERSION=test
                EFFECTIVE_CUDACXX_PATH=/opt/cuda/bin/nvcc
                EFFECTIVE_CUDACXX_VERSION=12.0.140
                EFFECTIVE_CUDAHOSTCXX_PATH="$(command -v c++)"
                EFFECTIVE_CUDAHOSTCXX_VERSION=test
            }
            resolve_version() {
                RESOLVED_COMMIT=0123456789abcdef0123456789abcdef01234567
                RESOLVED_TAG=test
            }
            validate_readelf_dependency() { READELF_PATH=/usr/bin/readelf; }
            cmake() {
                printf "%s\n" "$*" >>"$TEST_CMAKE_CALLS"
                if [[ "$1" == "--version" ]]; then
                    echo "cmake version 3.28.3"
                else
                    : >"$TEST_DISCOVERY_MARKER"
                fi
            }
            main --ref test --backend cuda --dry-run --output "$TEST_RUNTIME"
        '
    [ "$status" -eq 0 ]
    [ ! -e "${discovery_marker}" ]
    [ ! -e "${runtime}" ]
    [ "$(cat "${cmake_calls}")" = "--version" ]
    [[ "${output}" =~ "CUDA runtime directories: unresolved" ]]
    [[ "${output}" =~ "provisional; CUDA discovery is not run in dry-run" ]]
}

@test "fix5d1b-25: missing and invalid platform context cannot bypass ELF validation" {
    run bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        unset PLATFORM_OS
        if validate_linux_elf "$BASH"; then exit 1; fi
        PLATFORM_OS=windows
        if validate_linux_elf "$BASH"; then exit 1; fi
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "Platform context is missing" ]]
    [[ "${output}" =~ "Unsupported platform context 'windows'" ]]
}

@test "fix5d1b-26: artifact and CUDA verification require explicit valid platform context" {
    run bash -c '
        source "$LRB_SCRIPT"
        trap - EXIT INT TERM HUP
        unset PLATFORM_OS
        if validate_existing_artifact release /tmp /missing /missing; then exit 1; fi
        if verify_cuda_runtime_cache /missing; then exit 1; fi
        if verify_cuda_rpath_cache /missing; then exit 1; fi
        PLATFORM_OS=windows
        if validate_existing_artifact release /tmp /missing /missing; then exit 1; fi
        if verify_cuda_runtime_cache /missing; then exit 1; fi
        if verify_cuda_rpath_cache /missing; then exit 1; fi
        if validate_dependencies; then exit 1; fi
    '
    [ "$status" -eq 0 ]
    [[ "${output}" =~ "Platform context is missing" ]]
    [[ "${output}" =~ "Unsupported platform context 'windows'" ]]
}

# ============================================================================
# LRB-001.FIX.5.D.1.B.FIX.2 CUDA Compiler Identity Regression Tests
# ============================================================================

FIX2_CMAKE_VERSION="3.28.3"
FIX2_NVCC="/usr/local/cuda-12.8/bin/nvcc"
FIX2_HOST="/usr/bin/g++-13"
FIX2_VERSION="12.8.93"
FIX2_ROOT="/usr/local/cuda-12.8"

write_fix2_cache() {
    local build_dir="$1"
    local omit_version="${2:-false}"
    local nvcc="${FIX2_NVCC}"
    local host="${FIX2_HOST}"
    local root="${FIX2_ROOT}"
    mkdir -p "${build_dir}"
    {
        echo "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc"
        echo "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++"
        echo "CMAKE_CUDA_COMPILER:FILEPATH=${nvcc}"
        echo "CMAKE_CUDA_HOST_COMPILER:FILEPATH=${host}"
        if [[ "${omit_version}" != "true" ]]; then
            echo "CMAKE_CUDA_COMPILER_VERSION:STRING=${FIX2_VERSION}"
        fi
        echo "CUDAToolkit_ROOT:PATH=${root}"
        echo "CUDAToolkit_NVCC_EXECUTABLE:FILEPATH=${nvcc}"
        echo "CUDA_cudart_LIBRARY:FILEPATH=${root}/lib64/libcudart.so"
        echo "CUDA_cublas_LIBRARY:FILEPATH=${root}/lib64/libcublas.so"
        echo "CUDA_cublasLt_LIBRARY:FILEPATH=${root}/lib64/libcublasLt.so"
        echo "CMAKE_INSTALL_RPATH:STRING=${root}/lib64"
        echo "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON"
        echo "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF"
    } >"${build_dir}/CMakeCache.txt"
}

write_fix2_identity() {
    local build_dir="$1"
    local cmake_version="${2:-${FIX2_CMAKE_VERSION}}"
    local compiler="${3:-${FIX2_NVCC}}"
    local host="${4:-${FIX2_HOST}}"
    local compiler_id="${5:-NVIDIA}"
    local version="${6-${FIX2_VERSION}}"
    local root="${7:-${FIX2_ROOT}}"
    mkdir -p "${build_dir}/CMakeFiles/${cmake_version}"
    cat >"${build_dir}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${compiler}")
set(CMAKE_CUDA_HOST_COMPILER "${host}")
set(CMAKE_CUDA_COMPILER_ID "${compiler_id}")
set(CMAKE_CUDA_COMPILER_VERSION "${version}")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${root}")
set(CMAKE_CUDA_COMPILER_TOOLKIT_VERSION "${version}")
EOF
}

write_fix2_verify_runner() {
    local runner="$1"
    cat >"${runner}" <<'EOF'
#!/usr/bin/env bash
source "$LRB_SCRIPT"
cmake() {
    if [[ "$1" == "--version" ]]; then
        if [[ "${FIX2_CMAKE_AMBIGUOUS:-false}" == "true" ]]; then
            printf 'cmake version 3.28.3\ncmake version 3.29.0\n'
        else
            echo "cmake version 3.28.3"
        fi
        return 0
    fi
    command cmake "$@"
}
PLATFORM_OS=linux
SELECTED_BACKEND=cuda
EFFECTIVE_CC_PATH=/usr/bin/gcc
EFFECTIVE_CXX_PATH=/usr/bin/g++
EFFECTIVE_CUDACXX_PATH="${FIX2_NVCC:-/usr/local/cuda-12.8/bin/nvcc}"
EFFECTIVE_CUDACXX_VERSION="${FIX2_VERSION:-12.8.93}"
EFFECTIVE_CUDAHOSTCXX_PATH="${FIX2_HOST:-/usr/bin/g++-13}"
CUDA_TOOLKIT_ROOT="${FIX2_ROOT:-/usr/local/cuda-12.8}"
: "${CUDA_LIBRARY_PATHS[@]:-}"
CUDA_RUNTIME_DIRECTORIES=("${FIX2_ROOT:-/usr/local/cuda-12.8}/lib64")
CUDA_LIBRARY_NAMES=(cudart cublas cublasLt)
CUDA_LIBRARY_PATHS=("${FIX2_ROOT:-/usr/local/cuda-12.8}/lib64/libcudart.so" "${FIX2_ROOT:-/usr/local/cuda-12.8}/lib64/libcublas.so" "${FIX2_ROOT:-/usr/local/cuda-12.8}/lib64/libcublasLt.so")
CUDA_LIBRARY_CLASSIFICATIONS=(SHARED SHARED SHARED)
READELF_PATH="${READELF_PATH:-$(command -v readelf)}"
if [[ "${FIX2_CHECK_BOTH:-false}" == "true" ]]; then
    toolchain_matches_cmake_cache "$BUILD_DIR" || exit 11
fi
verify_toolchain_match "$BUILD_DIR"
EOF
    chmod +x "${runner}"
}

@test "fix5d1b-fix2-T01: Version absent from cache but present in active compiler identity file" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -eq 0 ]
}

@test "fix5d1b-fix2-T02: Correct compiler identity with matching cache properties" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    write_fix2_identity "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -eq 0 ]
}

@test "fix5d1b-fix2-T03: Compiler identity file missing" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler identity file not found" ]]
}

@test "fix5d1b-fix2-T04: Required compiler version missing" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    mkdir -p "${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}"
    cat >"${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${FIX2_NVCC}")
set(CMAKE_CUDA_HOST_COMPILER "${FIX2_HOST}")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${FIX2_ROOT}")
EOF
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Missing required CMake CUDA compiler identity value: CMAKE_CUDA_COMPILER_VERSION" ]]
}

@test "fix5d1b-fix2-T05: Empty compiler version" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${FIX2_NVCC}" "${FIX2_HOST}" "NVIDIA" ""
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Empty, unresolved, or executable CMake CUDA compiler identity value" ]]
}

@test "fix5d1b-fix2-T06: Compiler version mismatch" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${FIX2_NVCC}" "${FIX2_HOST}" "NVIDIA" "11.0.1"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler version mismatch" ]]
}

@test "fix5d1b-fix2-T07: Compiler path mismatch" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "/usr/local/cuda-11.0/bin/nvcc"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake generated CUDA compiler mismatch" ]]
}

@test "fix5d1b-fix2-T08: Toolkit root mismatch" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${FIX2_NVCC}" "${FIX2_HOST}" "NVIDIA" "${FIX2_VERSION}" "/usr/local/cuda-11.0"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA toolkit root mismatch" ]]
}

@test "fix5d1b-fix2-T09: Host compiler mismatch" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${FIX2_NVCC}" "/usr/bin/g++-12"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA host compiler mismatch" ]]
}

@test "fix5d1b-fix2-T10: Unexpected compiler identification" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${FIX2_NVCC}" "${FIX2_HOST}" "Clang"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler identification mismatch: expected NVIDIA, got Clang" ]]
}

@test "fix5d1b-fix2-T11: Conflicting duplicate identity values" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    mkdir -p "${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}"
    cat >"${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${FIX2_NVCC}")
set(CMAKE_CUDA_HOST_COMPILER "${FIX2_HOST}")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "${FIX2_VERSION}")
set(CMAKE_CUDA_COMPILER_VERSION "11.0.1")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${FIX2_ROOT}")
EOF
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Conflicting duplicate CMAKE_CUDA_COMPILER_VERSION values" ]]
}

@test "fix5d1b-fix2-T12: Malformed or executable identity expressions" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    local marker="${TEST_RUNTIME_HOME}/pwned"
    write_fix2_cache "${build_dir}" "true"
    mkdir -p "${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}"
    cat >"${build_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${FIX2_NVCC}")
set(CMAKE_CUDA_HOST_COMPILER "${FIX2_HOST}")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "\$(touch ${marker})")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${FIX2_ROOT}")
EOF
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [ ! -e "${marker}" ]
    [[ "$output" =~ "unresolved, or executable CMake CUDA compiler identity value" ]]

    local malformed_dir="${TEST_RUNTIME_HOME}/build-malformed"
    write_fix2_cache "${malformed_dir}" "true"
    mkdir -p "${malformed_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}"
    cat >"${malformed_dir}/CMakeFiles/${FIX2_CMAKE_VERSION}/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${FIX2_NVCC}")
set(CMAKE_CUDA_HOST_COMPILER "${FIX2_HOST}")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "${FIX2_VERSION}" extra)
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${FIX2_ROOT}")
EOF
    run env BUILD_DIR="${malformed_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Malformed or unsupported CMake CUDA compiler identity assignment" ]]
}

@test "fix5d1b-fix2-T13: Paths containing spaces" {
    local build_dir="${TEST_RUNTIME_HOME}/build space"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    local nvcc="/opt/cuda tool kit/bin/nvcc"
    local host="/usr/bin/g++-13"
    local root="/opt/cuda tool kit"
    mkdir -p "${build_dir}"
    {
        echo "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc"
        echo "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++"
        echo "CMAKE_CUDA_COMPILER:FILEPATH=${nvcc}"
        echo "CMAKE_CUDA_HOST_COMPILER:FILEPATH=${host}"
        echo "CUDAToolkit_ROOT:PATH=${root}"
        echo "CUDAToolkit_NVCC_EXECUTABLE:FILEPATH=${nvcc}"
        echo "CUDA_cudart_LIBRARY:FILEPATH=${root}/lib64/libcudart.so"
        echo "CUDA_cublas_LIBRARY:FILEPATH=${root}/lib64/libcublas.so"
        echo "CUDA_cublasLt_LIBRARY:FILEPATH=${root}/lib64/libcublasLt.so"
        echo "CMAKE_INSTALL_RPATH:STRING=${root}/lib64"
        echo "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON"
        echo "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF"
    } >"${build_dir}/CMakeCache.txt"
    write_fix2_identity "${build_dir}" "${FIX2_CMAKE_VERSION}" "${nvcc}" "${host}" "NVIDIA" "${FIX2_VERSION}" "${root}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" FIX2_NVCC="${nvcc}" FIX2_HOST="${host}" FIX2_ROOT="${root}" \
        bash "${runner}"
    [ "$status" -eq 0 ]
}

@test "fix5d1b-fix2-T14: Stale identity file from another CMake version" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    mkdir -p "${build_dir}/CMakeFiles/3.27.0"
    cat >"${build_dir}/CMakeFiles/3.27.0/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "${FIX2_NVCC}")
set(CMAKE_CUDA_HOST_COMPILER "${FIX2_HOST}")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "${FIX2_VERSION}")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "${FIX2_ROOT}")
EOF
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "stale compiler identity files are not selected" ]]

    write_fix2_identity "${build_dir}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -eq 0 ]
}

@test "fix5d1b-fix2-T15: Ambiguous active identity source" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}" "true"
    write_fix2_identity "${build_dir}" "3.28.3"
    write_fix2_identity "${build_dir}" "3.29.0"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" FIX2_CMAKE_AMBIGUOUS=true bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "active identity source is missing or ambiguous" ]]
}

@test "fix5d1b-fix2-T16: Contradictory cache and generated identity" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    sed -i 's/^CMAKE_CUDA_COMPILER_VERSION:STRING=.*/CMAKE_CUDA_COMPILER_VERSION:STRING=11.0.1/' "${build_dir}/CMakeCache.txt"
    write_fix2_identity "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "CMake CUDA compiler version cache contradicts generated identity" ]]
}

@test "fix5d1b-fix2-T17: Both affected verification paths use consistent identity checks" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    write_fix2_cache "${build_dir}"
    write_fix2_identity "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" FIX2_CHECK_BOTH=true bash "${runner}"
    [ "$status" -eq 0 ]

    rm -rf "${build_dir}/CMakeFiles"
    run env BUILD_DIR="${build_dir}" FIX2_CHECK_BOTH=true bash "${runner}"
    [ "$status" -ne 0 ]
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
}

@test "fix5d1b-fix2-T18: CPU and Metal do not require CUDA identity files" {
    local cpu_dir="${TEST_RUNTIME_HOME}/cpu-build"
    local metal_dir="${TEST_RUNTIME_HOME}/metal-build"
    mkdir -p "${cpu_dir}" "${metal_dir}"
    make_cmake_cache "${cpu_dir}/CMakeCache.txt" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++"
    make_cmake_cache "${metal_dir}/CMakeCache.txt" \
        "CMAKE_C_COMPILER:FILEPATH=/usr/bin/clang" \
        "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++"

    run bash -c '
        source "$LRB_SCRIPT"
        PLATFORM_OS=linux
        SELECTED_BACKEND=cpu
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        verify_toolchain_match "'"${cpu_dir}"'"
        PLATFORM_OS=macos
        SELECTED_BACKEND=metal
        EFFECTIVE_CC_PATH=/usr/bin/clang
        EFFECTIVE_CXX_PATH=/usr/bin/clang++
        verify_toolchain_match "'"${metal_dir}"'"
    '
    [ "$status" -eq 0 ]
}

@test "fix5d1b-fix2-T19: Identity verification failure prevents compilation and publication" {
    run env TEST_RUNTIME_HOME="${TEST_RUNTIME_HOME}" bash -c '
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
        SELECTED_BACKEND=cuda
        SELECTED_JOBS=2
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        EFFECTIVE_CUDACXX_PATH=/usr/local/cuda-12.8/bin/nvcc
        EFFECTIVE_CUDACXX_VERSION=12.8.93
        EFFECTIVE_CUDAHOSTCXX_PATH=/usr/bin/g++-13
        CUDA_TOOLKIT_ROOT=/usr/local/cuda-12.8
        CUDA_RUNTIME_DIRECTORIES=(/usr/local/cuda-12.8/lib64)
        CUDA_LIBRARY_NAMES=(cudart cublas cublasLt)
        CUDA_LIBRARY_PATHS=(/usr/local/cuda-12.8/lib64/libcudart.so /usr/local/cuda-12.8/lib64/libcublas.so /usr/local/cuda-12.8/lib64/libcublasLt.so)
        CUDA_LIBRARY_CLASSIFICATIONS=(SHARED SHARED SHARED)
        READELF_PATH="$(command -v readelf)"
        RESOLVED_COMMIT=0123456789abcdef0123456789abcdef01234567
        BUILD_ID=fix2-fail
        BUILD_CMAKE_ARGS=()
        FORCE_BUILD=false
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 3.28.3"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2/CMakeFiles/3.28.3"
                printf "%s\n" \
                    "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
                    "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
                    "CMAKE_CUDA_COMPILER:FILEPATH=/usr/local/cuda-12.8/bin/nvcc" \
                    "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++-13" \
                    "CUDAToolkit_ROOT:PATH=/usr/local/cuda-12.8" \
                    "CUDAToolkit_NVCC_EXECUTABLE:FILEPATH=/usr/local/cuda-12.8/bin/nvcc" \
                    "CUDA_cudart_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcudart.so" \
                    "CUDA_cublas_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcublas.so" \
                    "CUDA_cublasLt_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcublasLt.so" \
                    "CMAKE_INSTALL_RPATH:STRING=/usr/local/cuda-12.8/lib64" \
                    "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON" \
                    "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF" >"$2/CMakeCache.txt"
                cat >"$2/CMakeFiles/3.28.3/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "/usr/local/cuda-12.8/bin/nvcc")
set(CMAKE_CUDA_HOST_COMPILER "/usr/bin/g++-13")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "11.0.1")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "/usr/local/cuda-12.8")
EOF
                return 0
            fi
            if [ "$1" = "--build" ]; then
                : >"$TEST_RUNTIME_HOME/build-called"
                return 0
            fi
            return 1
        }
        execute_build
    '
    [ "$status" -ne 0 ]
    [ ! -e "${TEST_RUNTIME_HOME}/build-called" ]
    [ ! -d "${TEST_RUNTIME_HOME}/releases/fix2-fail" ]
    [[ "$output" =~ "CMake CUDA compiler version mismatch" ]]
}

@test "fix5d1b-fix2-T20: Historical artifact remains unchanged after verification failure" {
    local runtime="${TEST_RUNTIME_HOME}/runtime"
    mkdir -p "${runtime}/releases/fix2-historical"
    printf 'historical-binary\n' >"${runtime}/releases/fix2-historical/llama-server"
    printf 'historical-metadata\n' >"${runtime}/releases/fix2-historical/metadata.json"
    local before
    before=$(cat "${runtime}/releases/fix2-historical/llama-server" "${runtime}/releases/fix2-historical/metadata.json")

    run env TEST_RUNTIME_HOME="${runtime}" bash -c '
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
        SELECTED_BACKEND=cuda
        SELECTED_JOBS=2
        EFFECTIVE_CC_PATH=/usr/bin/gcc
        EFFECTIVE_CXX_PATH=/usr/bin/g++
        EFFECTIVE_CUDACXX_PATH=/usr/local/cuda-12.8/bin/nvcc
        EFFECTIVE_CUDACXX_VERSION=12.8.93
        EFFECTIVE_CUDAHOSTCXX_PATH=/usr/bin/g++-13
        CUDA_TOOLKIT_ROOT=/usr/local/cuda-12.8
        CUDA_RUNTIME_DIRECTORIES=(/usr/local/cuda-12.8/lib64)
        CUDA_LIBRARY_NAMES=(cudart cublas cublasLt)
        CUDA_LIBRARY_PATHS=(/usr/local/cuda-12.8/lib64/libcudart.so /usr/local/cuda-12.8/lib64/libcublas.so /usr/local/cuda-12.8/lib64/libcublasLt.so)
        CUDA_LIBRARY_CLASSIFICATIONS=(SHARED SHARED SHARED)
        READELF_PATH="$(command -v readelf)"
        RESOLVED_COMMIT=0123456789abcdef0123456789abcdef01234567
        BUILD_ID=fix2-historical
        BUILD_CMAKE_ARGS=()
        FORCE_BUILD=true
        cmake() {
            if [ "$1" = "--version" ]; then echo "cmake version 3.28.3"; return 0; fi
            if [ "$1" = "-B" ]; then
                mkdir -p "$2/CMakeFiles/3.28.3"
                printf "%s\n" \
                    "CMAKE_C_COMPILER:FILEPATH=/usr/bin/gcc" \
                    "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" \
                    "CMAKE_CUDA_COMPILER:FILEPATH=/usr/local/cuda-12.8/bin/nvcc" \
                    "CMAKE_CUDA_HOST_COMPILER:FILEPATH=/usr/bin/g++-13" \
                    "CUDAToolkit_ROOT:PATH=/usr/local/cuda-12.8" \
                    "CUDAToolkit_NVCC_EXECUTABLE:FILEPATH=/usr/local/cuda-12.8/bin/nvcc" \
                    "CUDA_cudart_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcudart.so" \
                    "CUDA_cublas_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcublas.so" \
                    "CUDA_cublasLt_LIBRARY:FILEPATH=/usr/local/cuda-12.8/lib64/libcublasLt.so" \
                    "CMAKE_INSTALL_RPATH:STRING=/usr/local/cuda-12.8/lib64" \
                    "CMAKE_BUILD_WITH_INSTALL_RPATH:BOOL=ON" \
                    "CMAKE_INSTALL_RPATH_USE_LINK_PATH:BOOL=OFF" >"$2/CMakeCache.txt"
                cat >"$2/CMakeFiles/3.28.3/CMakeCUDACompiler.cmake" <<EOF
set(CMAKE_CUDA_COMPILER "/usr/local/cuda-12.8/bin/nvcc")
set(CMAKE_CUDA_HOST_COMPILER "/usr/bin/g++-13")
set(CMAKE_CUDA_COMPILER_ID "NVIDIA")
set(CMAKE_CUDA_COMPILER_VERSION "11.0.1")
set(CMAKE_CUDA_COMPILER_TOOLKIT_ROOT "/usr/local/cuda-12.8")
EOF
                return 0
            fi
            return 1
        }
        execute_build
    '
    [ "$status" -ne 0 ]
    local after
    after=$(cat "${runtime}/releases/fix2-historical/llama-server" "${runtime}/releases/fix2-historical/metadata.json")
    [ "${before}" = "${after}" ]
    [ -z "$(find "${runtime}/releases" -maxdepth 1 -name '.tmp-release-*' -print)" ]
    [ -z "$(find "${runtime}/releases" -maxdepth 1 -name '.backup-release-*' -print)" ]
}

@test "fix5d1b-fix2-T21: Minimal real CMake CUDA configuration uses generated identity file" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    command -v cmake >/dev/null 2>&1 || skip "cmake unavailable"
    command -v nvcc >/dev/null 2>&1 || skip "local CUDA toolkit unavailable"
    local nvcc_real nvcc_version host_gxx
    nvcc_real=$(readlink -f "$(command -v nvcc)")
    nvcc_version=$(nvcc --version 2>/dev/null | sed -n 's/.*V\([0-9][0-9.]*\).*/\1/p' | head -n 1)
    [[ -n "${nvcc_version}" ]] || skip "local nvcc version unavailable"
    host_gxx="/usr/bin/g++-12"
    [[ -x "${host_gxx}" ]] || host_gxx="/usr/bin/g++-11"
    [[ -x "${host_gxx}" ]] || host_gxx="$(command -v g++)"

    run env TEST_RUNTIME_HOME="${TEST_RUNTIME_HOME}" NVCC_REAL="${nvcc_real}" NVCC_VERSION="${nvcc_version}" HOST_GXX="${host_gxx}" bash -c '
        source "$LRB_SCRIPT"
        root="$(dirname "$(dirname "$NVCC_REAL")")"
        mkdir -p "$TEST_RUNTIME_HOME/project"
        cat >"$TEST_RUNTIME_HOME/project/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.17)
project(lrb_cuda_identity_probe LANGUAGES CXX CUDA)
find_package(CUDAToolkit REQUIRED)
EOF
        build_dir="$TEST_RUNTIME_HOME/real-build"
        env -u CUDAHOSTCXX -u CC -u CXX cmake -S "$TEST_RUNTIME_HOME/project" -B "$build_dir" \
            -DCMAKE_BUILD_TYPE=Release \
            "-DCMAKE_CUDA_COMPILER=$NVCC_REAL" \
            "-DCMAKE_CUDA_HOST_COMPILER=$HOST_GXX" \
            "-DCUDAToolkit_ROOT=$root" \
            "-DCMAKE_CUDA_FLAGS=-allow-unsupported-compiler" >/dev/null
        ! grep -q "^CMAKE_CUDA_COMPILER_VERSION" "$build_dir/CMakeCache.txt"
        cmake_version=$(cmake --version | head -n 1 | awk "{print \$3}")
        test -f "$build_dir/CMakeFiles/$cmake_version/CMakeCUDACompiler.cmake"
        PLATFORM_OS=linux
        SELECTED_BACKEND=cuda
        EFFECTIVE_CUDACXX_PATH="$NVCC_REAL"
        EFFECTIVE_CUDACXX_VERSION="$NVCC_VERSION"
        EFFECTIVE_CUDAHOSTCXX_PATH="$HOST_GXX"
        CUDA_TOOLKIT_ROOT="$root"
        CUDA_TOOLKIT_VERSION="$NVCC_VERSION"
        verify_cuda_cmake_identity "$build_dir"
    '
    [ "$status" -eq 0 ]
}


# ============================================================================
# T22: Explicit toolchain selection respects CC, CXX, CUDACXX, CUDAHOSTCXX
# ============================================================================

@test "fix5d1b-fix2-T22: Explicit toolchain selection respects environment variables" {
    local mock_bin="${TEST_RUNTIME_HOME}/bin"
    mkdir -p "${mock_bin}"
    for tool in my-cc my-cxx my-nvcc my-host-g++; do
        cat >"${mock_bin}/${tool}" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "Cuda compilation tools, release 12.3, V12.3.0"
else
    echo "12.3.0"
fi
EOF
        chmod +x "${mock_bin}/${tool}"
    done

    run env \
        CC="${mock_bin}/my-cc" \
        CXX="${mock_bin}/my-cxx" \
        CUDACXX="${mock_bin}/my-nvcc" \
        CUDAHOSTCXX="${mock_bin}/my-host-g++" \
        bash -c '
            source "$LRB_SCRIPT"
            resolve_effective_compiler CC gcc
            resolve_effective_compiler CXX g++
            resolve_effective_compiler CUDACXX nvcc
            resolve_effective_compiler CUDAHOSTCXX g++
        '
    [ "$status" -eq 0 ]
    [[ "$output" == *"${mock_bin}/my-cc|12.3.0"* ]]
    [[ "$output" == *"${mock_bin}/my-cxx|12.3.0"* ]]
    [[ "$output" == *"${mock_bin}/my-nvcc|12.3.0"* ]]
    [[ "$output" == *"${mock_bin}/my-host-g++|12.3.0"* ]]
}

# ============================================================================
# T23: Conflicting inherited compiler variables do not override fixture configuration
# ============================================================================

@test "fix5d1b-fix2-T23: Conflicting inherited compiler variables do not override fixture configuration" {
    [[ "$(uname -s)" == "Linux" ]] || skip "Linux CMake fixture"
    command -v cmake >/dev/null 2>&1 || skip "cmake unavailable"
    command -v nvcc >/dev/null 2>&1 || skip "local CUDA toolkit unavailable"
    local nvcc_real host_gxx
    nvcc_real=$(readlink -f "$(command -v nvcc)")
    host_gxx="/usr/bin/g++-12"
    [[ -x "${host_gxx}" ]] || host_gxx="/usr/bin/g++-11"
    [[ -x "${host_gxx}" ]] || host_gxx="$(command -v g++)"

    run env TEST_RUNTIME_HOME="${TEST_RUNTIME_HOME}" \
        NVCC_REAL="${nvcc_real}" HOST_GXX="${host_gxx}" \
        CC="/usr/bin/conflicting-cc" CXX="/usr/bin/conflicting-cxx" \
        CUDAHOSTCXX="/usr/bin/conflicting-host-g++" \
        bash -c '
        source "$LRB_SCRIPT"
        root="$(dirname "$(dirname "$NVCC_REAL")")"
        mkdir -p "$TEST_RUNTIME_HOME/project"
        cat >"$TEST_RUNTIME_HOME/project/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.17)
project(lrb_cuda_identity_probe LANGUAGES CXX CUDA)
find_package(CUDAToolkit REQUIRED)
EOF
        build_dir="$TEST_RUNTIME_HOME/real-build"
        env -u CUDAHOSTCXX -u CC -u CXX cmake -S "$TEST_RUNTIME_HOME/project" -B "$build_dir" \
            -DCMAKE_BUILD_TYPE=Release \
            "-DCMAKE_CUDA_COMPILER=$NVCC_REAL" \
            "-DCMAKE_CUDA_HOST_COMPILER=$HOST_GXX" \
            "-DCUDAToolkit_ROOT=$root" \
            "-DCMAKE_CUDA_FLAGS=-allow-unsupported-compiler" >/dev/null
        grep -q "CMAKE_CUDA_HOST_COMPILER" "$build_dir/CMakeCache.txt"
        grep "CMAKE_CUDA_HOST_COMPILER" "$build_dir/CMakeCache.txt" | grep -Fq "$HOST_GXX"
    '
    [ "$status" -eq 0 ]
}

# ============================================================================
# T24: Configuration failure prevents further verification
# ============================================================================

@test "fix5d1b-fix2-T24: Configuration failure prevents further verification" {
    local build_dir="${TEST_RUNTIME_HOME}/build"
    local runner="${TEST_RUNTIME_HOME}/verify.sh"
    mkdir -p "${build_dir}"
    write_fix2_verify_runner "${runner}"
    run env BUILD_DIR="${build_dir}" bash "${runner}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CMake cache not found at ${build_dir}/CMakeCache.txt. Configuration may have failed."* ]]
}

# ============================================================================
# T25: Explicit invalid toolchain rejection
# ============================================================================

@test "fix5d1b-fix2-T25: Explicit invalid toolchain rejection" {
    local missing="${TEST_RUNTIME_HOME}/missing-cc"
    run env CC="${missing}" bash -c '
        source "$LRB_SCRIPT"
        resolve_effective_compiler CC gcc
    '
    [ "$status" -ne 0 ]
    [[ "$output" == *"is not an executable file."* ]]

    run env CXX="definitely-missing-cxx" bash -c '
        source "$LRB_SCRIPT"
        resolve_effective_compiler CXX g++
    '
    [ "$status" -ne 0 ]
    [[ "$output" == *"not found in PATH."* ]]
}
