#!/usr/bin/env bats

setup() {
    export LRB_SCRIPT="${BATS_TEST_DIRNAME}/../llama-builder.sh"
    export TEST_RUNTIME_HOME="/tmp/lrb-test-$$"
    mkdir -p "${TEST_RUNTIME_HOME}"
}

teardown() {
    rm -rf "${TEST_RUNTIME_HOME}"
}

@test "help output succeeds" {
    run bash "${LRB_SCRIPT}" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "USAGE:" ]]
}

@test "missing version selector fails" {
    run bash "${LRB_SCRIPT}" --backend cpu --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "ERROR" ]]
}

@test "mutually exclusive version selectors fail" {
    run bash "${LRB_SCRIPT}" --latest --nightly --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "ERROR" ]]
}

@test "dry run latest cpu succeeds" {
    run bash "${LRB_SCRIPT}" --dry-run --latest --backend cpu --jobs 2 --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "DRY RUN SUMMARY" ]]
    [[ "$output" =~ "cpu" ]]
}

@test "dry run invalid ref logs error and continues with placeholder" {
    run bash "${LRB_SCRIPT}" --dry-run --ref nonexistent-ref-123 --backend cpu --jobs 2 --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Failed to resolve reference" ]]
    [[ "$output" =~ "DRY RUN SUMMARY" ]]
}

@test "check dependencies option succeeds" {
    run bash "${LRB_SCRIPT}" --check --output "${TEST_RUNTIME_HOME}"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Dependency validation passed" ]]
}
