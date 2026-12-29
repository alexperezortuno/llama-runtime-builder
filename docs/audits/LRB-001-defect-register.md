# LRB-001 Defect Register — Consolidated Audit

Generated: 2026-12-18
Updated: 2026-12-20 (LRB-001.FIX.5.B implemented; DEF-009 and DEF-011 closed)
Baseline: branch `feature/LRB-001.FIX.5.A`, commit `09730ae`
Test suite: 121/121 Bats tests passing (89 audit baseline + 32 FIX.5.B tests)
Static checks: `bash -n`, `shellcheck -S warning`, `shfmt -d` all PASS
MkDocs: `mkdocs build --strict` PASS

---

## Legend

| Status | Meaning |
|--------|---------|
| CONFIRMED | Defect verified by code inspection and/or test evidence |
| PARTIALLY_CONFIRMED | Physical evidence exists; root cause in code partially identified |
| NOT_VERIFIED | Hypothesis not yet supported by code evidence |
| CLOSED | Fixed and regression-tested; preserved for history |

| Severity | Criteria |
|----------|----------|
| CRITICAL | Data loss, security, or correctness violation affecting all users |
| HIGH | Functional failure for common use cases; no workaround |
| MEDIUM | Functional degradation; workaround exists |
| LOW | Cosmetic, documentation, or edge-case issue |

---

## DEF-001 — Explicit SHA Resolution in Clean Environments

**Status**: CONFIRMED
**Severity**: HIGH
**Confidence**: HIGH

### Affected Functions
- `resolve_commit_sha` (llama-builder.sh:598)
- `verify_commit_object` (llama-builder.sh:655)
- `fetch_commit_object` (llama-builder.sh:720)
- `prepare_source_repo` (llama-builder.sh:756)

### Root Cause
1. **GitHub does not support fetching arbitrary commit SHAs**: `git fetch origin <sha>` (line 723) requires `uploadpack.allowReachableSHA1InWant=true` on the server. GitHub disables this. Only refs (branches, tags) are fetchable.
2. **Dry-run full SHA resolution fails silently**: In dry-run, `verify_commit_object` only checks local repo (line 660-666). Without local objects, it returns failure and dry-run continues with placeholder `COMMIT_SHA_PENDING` (line 399, 411, 421).
3. **Abbreviated SHA requires local repository**: `resolve_abbrev_local` (line 700) uses `git rev-parse --verify "${abbrev}^{commit}"` which needs local Git objects. Dry-run correctly warns (line 630) but non-dry-run triggers `prepare_source_repo` before lock acquisition (see DEF-009).
4. **`git ls-remote` cannot verify commit objects**: The code correctly avoids this, but the fallback `git fetch` is unreliable on GitHub.

### Reproduction Evidence
- Dry-run with full SHA not in local repo → `Resolved commit: <unresolved: requires network>`
- Non-dry-run with full SHA not reachable from any ref → `git fetch` hangs/fails
- Abbreviated SHA without local repo in dry-run → warning, placeholder used

### Affected Backends/Platforms
All (version resolution is backend-agnostic)

### Impact
- Cannot reliably build exact commit SHAs not pointed to by a tag/branch
- Dry-run shows misleading "resolved" state for SHAs requiring network
- Non-dry-run may hang on `git fetch` for unadvertised commits

### Existing Regression Coverage
- `fix1: commit resolution returns only the resolved SHA` (tests/lrb.bats:961) — mocks `git ls-remote HEAD`, not full SHA fetch
- No test for `git fetch origin <sha>` failure on GitHub

### Missing Regression Coverage
- Full SHA resolution against GitHub (should fail or require tag/branch)
- Abbreviated SHA resolution in clean environment
- Dry-run placeholder behavior for unresolved SHAs

### Minimal Proposed Correction
1. Document that `--ref` only supports tags, branches, and commit SHAs reachable from advertised refs.
2. In `verify_commit_object`, after local verification fails, use `git ls-remote` to check if SHA is pointed to by any ref (tag/branch). If not, fail clearly: "Commit <sha> is not advertised by any remote ref. Use a tag or branch name."
3. For dry-run, maintain placeholder but improve messaging: "Commit SHA requires network verification; use --ref with tag/branch for dry-run."
4. Remove `fetch_commit_object` fallback or guard with explicit user opt-in (`--allow-fetch-sha`).

### Dependencies
- DEF-009 (lock ordering) — source prep must not happen before lock
- DEF-005 (network bounds) — any fetch needs timeout

### Required Operator Validation
- Test with commit SHA not in any tag/branch on GitHub
- Verify dry-run messaging clarity

### Acceptance Criteria
- Full SHA not in any ref → clear error, not hang
- Dry-run with full SHA → informative placeholder, no network
- Tag/branch resolution unchanged

---

## DEF-002 — Incorrect Upstream Release Tag Metadata

**Status**: CONFIRMED
**Severity**: HIGH
**Confidence**: HIGH

### Affected Functions
- `resolve_latest_release` (llama-builder.sh:443)
- `latest_release_has_sha` (llama-builder.sh:101)
- `generate_metadata` (llama-builder.sh:1452) — writes `upstream_release_tag`

### Root Cause
The documented contract (README, usage.md, `--help`) states: "Build latest non-draft, non-prerelease GitHub release."

Implementation (line 456-462):
```bash
tag=$(printf '%s\n' "${remote_out}" | awk '
    $2 ~ /^refs\/tags\/b[0-9]+$/ {
        n = substr($2, 12) + 0
        if (n > max) { max = n; num = substr($2, 12) }
    }
    END { if (num != "") print "b" num }
')
```
This selects the **numerically highest `b*` Git tag**, not the latest GitHub release.

Differences:
- Git tags ≠ GitHub releases (tags can exist without releases)
- GitHub "latest release" = most recent `published_at` among non-draft, non-prerelease releases
- Tag sorting by number ≠ chronological release order (e.g., `b100` could be older than `b99` if tagged out of order)
- Draft/prerelease releases are not filtered

The `upstream_release_tag` metadata field (line 1466) stores this tag name, misleading consumers.

### Reproduction Evidence
- Upstream has tags `b100` (draft), `b99` (release) → code picks `b100`, contract expects `b99`
- Upstream has `b100` tagged 2026-01-01, `b99` tagged 2026-12-01 → code picks `b100`, contract expects `b99`

### Affected Backends/Platforms
All (version resolution is backend-agnostic)

### Impact
- Metadata `upstream_release_tag` does not match GitHub "latest release"
- Users expecting GitHub release semantics get tag-number semantics
- Reproducibility: same `--latest` may resolve to different commits if tags are retagged

### Existing Regression Coverage
- `network: successful git tag resolution resolves latest release` (tests/lrb.bats:248) — mocks tag resolution, asserts highest tag number
- `network: non-release tags are ignored` (tests/lrb.bats:331) — only tests `b*` prefix filter

### Missing Regression Coverage
- Draft release filtering
- Prerelease release filtering
- Chronological vs numerical ordering
- GitHub API vs `git ls-remote` behavior

### Minimal Proposed Correction
**Option A (preserve current behavior, fix contract)**:
- Update all documentation (`--help`, README, usage.md, architecture.md) to state: "Build latest `b*`prefixed Git tag (numerically highest)."
- Rename metadata field `upstream_release_tag` → `upstream_tag`

**Option B (implement contract, use GitHub API)**:
- Use `curl` + `jq` against GitHub Releases API (already a dependency)
- Filter `draft=false`, `prerelease=false`, sort by `published_at` desc
- Keep `git ls-remote` for tag→commit resolution
- Add rate-limit handling (reuse existing curl timeout logic)

**Recommendation**: Option B. GitHub API is already used elsewhere (see `make_cli_mock_bin` in tests). Minimal change: replace `resolve_latest_release` tag selection with API call.

### Dependencies
- DEF-005 (network bounds) — API call needs timeout/retry
- DEF-004 (same root cause)

### Required Operator Validation
- Verify GitHub API rate limits acceptable for CI usage
- Confirm `curl` + `jq` already mandatory (yes, line 287)

### Acceptance Criteria
- `--latest` resolves to GitHub API "latest release" (non-draft, non-prerelease, newest `published_at`)
- Metadata `upstream_release_tag` matches that release's `tag_name`
- Existing tests updated to mock GitHub API response

---

## DEF-003 — Empty Linux RUNPATH Component

**Status**: PARTIALLY_CONFIRMED
**Severity**: MEDIUM
**Confidence**: MEDIUM

### Physical Evidence
Operator-provided Linux CUDA build:
```
RUNPATH: /usr/local/cuda-12.8/targets/x86_64-linux/lib:
```
Trailing colon = empty path component → potential CWD library resolution.

### Affected Functions
- `configure_build` (llama-builder.sh:885) — CMake arguments
- CMake configuration (upstream)

### Root Cause (Hypothesis)
CMake sets `CMAKE_INSTALL_RPATH` or `CMAKE_SKIP_RPATH` based on CUDA toolkit detection. The CUDA path `/usr/local/cuda-12.8/targets/x86_64-linux/lib` is added, but an empty component is appended (possibly from `CMAKE_INSTALL_RPATH_USE_LINK_PATH` or missing `CMAKE_INSTALL_RPATH` cleanup).

The builder does not modify ELF binaries post-build (no `patchelf`). Mitigation must be at CMake configure time.

### Reproduction Evidence
- Physical build artifact shows trailing colon in RUNPATH
- `readelf -d llama-server | grep RUNPATH` confirms

### Affected Backends/Platforms
Linux CUDA only (Metal/CPU don't link CUDA libraries)

### Impact
- Security: empty RUNPATH component allows library loading from CWD
- Reproducibility: RUNPATH depends on build environment CUDA path
- Policy: some distributions reject binaries with empty RUNPATH

### Existing Regression Coverage
None (no ELF inspection in tests)

### Missing Regression Coverage
- RUNPATH validation in `validate_build` or `stage_release`
- CMake configuration audit for RPATH generation

### Minimal Proposed Correction
1. Add CMake argument: `-DCMAKE_SKIP_RPATH=ON` (prevents RUNPATH entirely) OR
2. Explicitly set: `-DCMAKE_INSTALL_RPATH="/usr/local/cuda-12.8/targets/x86_64-linux/lib"` (no trailing colon) OR
3. Post-build: if `patchelf` available, `patchelf --set-rpath '$ORIGIN/../lib' llama-server` (but violates "no patchelf" constraint)

**Recommendation**: Option 1 (`-DCMAKE_SKIP_RPATH=ON`) for CUDA builds. llama-server is statically linked except CUDA runtime; RUNPATH not needed if deployed with CUDA in standard location. Add only for `cuda` backend.

### Dependencies
- None (CMake-only change)

### Required Operator Validation
- Physical Linux CUDA build with fix → verify `readelf -d` shows no RUNPATH or clean RUNPATH
- Confirm llama-server still loads libcudart at runtime

### Acceptance Criteria
- Linux CUDA build: `readelf -d llama-server | grep RUNPATH` shows no trailing colon
- Binary executes on target system with CUDA in standard path
- No RUNPATH or clean RUNPATH without empty component

---

## DEF-004 — Incorrect Latest Release Semantics

**Status**: CONFIRMED
**Severity**: HIGH
**Confidence**: HIGH

### Root Cause
Same as DEF-002. Documented contract vs implementation mismatch.

### Additional Investigation Points
- **GitHub API rate limits**: Unauthenticated: 60 req/hr. Authenticated: 5000 req/hr. Builder has no auth.
- **Network failure behavior**: Current `git ls-remote` fails → error. API would need similar handling.
- **Existing curl/jq dependencies**: Both mandatory (line 287). API approach feasible.
- **Test enforcement**: Current tests mock `git ls-remote` tag listing, not GitHub API.

### Minimal Proposed Correction
See DEF-002 Option B. Replace `resolve_latest_release` with GitHub API call:
```bash
resolve_latest_release() {
    local api_url="https://api.github.com/repos/ggml-org/llama.cpp/releases"
    local release_json
    release_json=$(curl -sSL -H "Accept: application/vnd.github.v3+json" \
        --connect-timeout 10 --max-time 30 \
        "${api_url}" 2>/dev/null) || return 1
    # Filter draft=false, prerelease=false, sort by published_at desc, take first
    local tag
    tag=$(echo "${release_json}" | jq -r 'map(select(.draft==false and .prerelease==false)) | sort_by(.published_at) | reverse | .[0].tag_name // empty')
    [[ -n "${tag}" ]] || return 1
    RESOLVED_TAG="${tag}"
    RESOLVED_COMMIT=$(latest_release_has_sha "${RESOLVED_TAG}")
    ...
}
```

### Acceptance Criteria
Same as DEF-002.

---

## DEF-005 — Unbounded Git Network Operations

**Status**: CONFIRMED
**Severity**: HIGH
**Confidence**: HIGH

### Affected Functions
- `remote_ls_remote` (llama-builder.sh:546)
- `resolve_latest_release` (llama-builder.sh:448)
- `resolve_nightly` (llama-builder.sh:483)
- `resolve_tag_ref` (llama-builder.sh:561)
- `resolve_branch_ref` (llama-builder.sh:587)
- `prepare_source_repo` (llama-builder.sh:771, 781)
- `fetch_commit_object` (llama-builder.sh:723)
- `manage_source` (llama-builder.sh:833)

### Root Cause
No timeouts on any `git` network command:
- `git ls-remote` — can hang indefinitely on DNS/TCP issues
- `git clone` — no `--depth` or timeout; full history fetch
- `git fetch` — no timeout; can transfer unlimited data
- Comments claim "bounded network behavior" (line 545, 719) but no implementation

`run_logged` (line 792) pipes to `tee` but has no timeout.

### Reproduction Evidence
- Network partition during `git ls-remote` → builder hangs until TCP timeout (system default ~2h)
- `git clone` on slow connection → no progress, no abort

### Affected Backends/Platforms
All (network operations are platform-agnostic)

### Impact
- Builder can hang indefinitely
- No retry logic for transient failures
- CI/CD pipelines stall without manual intervention

### Existing Regression Coverage
- `network: connection timeout produces actionable error` (tests/lrb.bats:281) — mocks git failure, not real timeout
- `network: transfer timeout produces actionable error` (tests/lrb.bats:298) — same

### Missing Regression Coverage
- Real timeout enforcement (requires `timeout` command or `git` config)
- Retry with backoff
- Cleanup of partial clone/fetch on interrupt

### Minimal Proposed Correction
1. Add `GIT_TIMEOUT` env var (default 60s) for `git ls-remote`
2. Wrap `git ls-remote` with `timeout` command (portable: GNU `timeout` on Linux, `gtimeout` on macOS via coreutils, or use `perl`/`python` fallback)
3. For `git clone`/`fetch`: use `git -c fetch.prune=true -c fetch.depth=1` for shallow operations where possible
4. Add retry loop (3 attempts, exponential backoff) for `git ls-remote`
5. Document `GIT_TIMEOUT` and `GIT_RETRY` env vars

**Portable timeout approach**:
```bash
run_git_with_timeout() {
    local timeout_sec="${GIT_TIMEOUT:-60}"
    if have_cmd timeout; then
        timeout "${timeout_sec}" git "$@"
    elif have_cmd gtimeout; then
        gtimeout "${timeout_sec}" git "$@"
    else
        # Fallback: no timeout (warn once)
        git "$@"
    fi
}
```

### Dependencies
- DEF-001 (fetch_commit_object needs timeout)
- DEF-009 (lock must be acquired before long network ops)

### Required Operator Validation
- Test on slow/unreliable network
- Verify macOS `gtimeout` availability (coreutils)

### Acceptance Criteria
- All `git` network commands respect `GIT_TIMEOUT` (default 60s)
- Transient failures retry 3x with backoff
- Partial clone/fetch cleaned up on timeout/interrupt
- Tests mock timeout behavior

---

## DEF-006 — Misleading Reference Resolution Diagnostics

**Status**: CONFIRMED
**Severity**: MEDIUM
**Confidence**: HIGH

### Affected Functions
- `resolve_ref` (llama-builder.sh:494)
- `resolve_tag_ref` (llama-builder.sh:557)
- `resolve_branch_ref` (llama-builder.sh:583)
- `resolve_commit_sha` (llama-builder.sh:598)
- `remote_ls_remote` (llama-builder.sh:546) — sets `GIT_REMOTE_ERROR`

### Root Cause
1. **Subshell variable loss**: Lines 502-503:
   ```bash
   tag_commit=$(resolve_tag_ref "${ref}" || true)
   branch_commit=$(resolve_branch_ref "${ref}" || true)
   ```
   `resolve_tag_ref` calls `remote_ls_remote` which sets `GIT_REMOTE_ERROR` on failure. But the command substitution runs in a subshell — `GIT_REMOTE_ERROR` is lost.

2. **Error conflation**: Line 536-539:
   ```bash
   if [[ -n "${GIT_REMOTE_ERROR}" ]]; then
       error "Remote repository unavailable or network failure while resolving '${ref}': ${GIT_REMOTE_ERROR}"
       return 1
   fi
   ```
   Since `GIT_REMOTE_ERROR` is always empty (lost in subshell), this branch never executes. Falls through to line 541: "Failed to resolve reference: ${ref}. Check that the tag, branch, or commit exists." — misleading for network failures.

3. **Pipeline exit codes**: `remote_ls_remote` uses `git ls-remote ... 2>/dev/null` in command substitution. If `git` fails, substitution returns empty, function returns 1. But stderr is suppressed, so error detail lost unless captured.

### Reproduction Evidence
- Simulate network failure in `git ls-remote` → user sees "Failed to resolve reference" not "Network failure"
- Tag exists but network flaky → same misleading message

### Affected Backends/Platforms
All

### Impact
- Operators cannot distinguish network issues from typos
- Debugging wastes time checking ref spelling when network is down

### Existing Regression Coverage
- `network: connection timeout produces actionable error` (tests/lrb.bats:281) — tests `resolve_latest_release`, not `resolve_ref`
- `network: git failure produces actionable error` (tests/lrb.bats:314) — same

### Missing Regression Coverage
- `resolve_ref` with network failure → should report network error
- `resolve_ref` with unknown ref → should report unknown ref
- Ambiguous ref (tag+branch) → current message is correct

### Minimal Proposed Correction
1. **Fix subshell loss**: Capture `GIT_REMOTE_ERROR` via stdout/stderr or global file, not subshell variable.
   ```bash
   local tag_out tag_err tag_commit
   tag_out=$(resolve_tag_ref "${ref}" 2>"${tag_err}" || true)
   tag_commit="${tag_out}"
   # Check tag_err for network failure
   ```
   Or: use a global error file `GIT_ERROR_FILE=$(mktemp)` passed to helpers.

2. **Distinguish error types**: `remote_ls_remote` should return structured output: `ERROR_TYPE|MESSAGE` on stdout, or use separate error file.

3. **Preserve stderr**: Don't `2>/dev/null` in `remote_ls_remote`; capture stderr to error file.

### Dependencies
- DEF-007 (subshell propagation — same root cause)

### Required Operator Validation
- Test network failure during `--ref` resolution
- Verify error message distinguishes network vs unknown ref

### Acceptance Criteria
- Network failure → "Network failure: <detail>"
- Unknown ref → "Reference not found: <ref>"
- Ambiguous ref → current message preserved
- No subshell variable loss

---

## DEF-007 — Subshell Error Propagation

**Status**: CONFIRMED
**Severity**: HIGH
**Confidence**: HIGH

### Affected Locations
- Line 502: `tag_commit=$(resolve_tag_ref "${ref}" || true)`
- Line 503: `branch_commit=$(resolve_branch_ref "${ref}" || true)`
- Line 527: `commit=$(resolve_commit_sha "${ref}" || true)`
- Line 661, 673, 680: `verify_commit_object` called in command substitution
- Line 723: `fetch_commit_object` in command substitution
- `run_logged` (line 792) — pipeline `tee` masks exit code if not `pipefail` (but script has `set -o pipefail`)

### Root Cause
Bash command substitution `$(...)` runs in subshell. Variable assignments inside are lost. The `|| true` suppresses `errexit` but also masks the failure exit code.

`GIT_REMOTE_ERROR` set in `remote_ls_remote` (called from `resolve_tag_ref`/`resolve_branch_ref`) is assigned in subshell → parent never sees it.

`pipefail` is set (line 6), so `run_logged` pipeline `"$@" 2>&1 | tee -a ...` propagates exit code correctly. But command substitution exit codes are still masked by `|| true`.

### Reproduction Evidence
- Code inspection confirms all instances
- DEF-006 demonstrates user-visible impact

### Affected Backends/Platforms
All

### Impact
- Network errors misreported as "reference not found"
- Silent failures in version resolution
- Dry-run placeholders used when network failed, not when ref invalid

### Existing Regression Coverage
None directly testing subshell error propagation

### Missing Regression Coverage
- `resolve_ref` with network error in tag resolution
- `verify_commit_object` fetch failure propagation

### Minimal Proposed Correction
**Pattern**: Replace command substitution with explicit temp file for error capture:
```bash
local err_file
err_file=$(mktemp)
local tag_commit
tag_commit=$(resolve_tag_ref "${ref}" 2>"${err_file}" || true)
local tag_rc=$?
if [[ ${tag_rc} -ne 0 ]]; then
    GIT_REMOTE_ERROR=$(cat "${err_file}")
fi
rm -f "${err_file}"
```
Or use a global `GIT_ERROR_FILE` passed through call chain.

**Alternative**: Restructure to avoid command substitution for functions that need to communicate errors. Use global variables set before call, or explicit output file.

### Dependencies
- DEF-006 (same fix addresses both)
- DEF-005 (network timeouts needed for meaningful errors)

### Required Operator Validation
- Verify error messages after fix

### Acceptance Criteria
- `GIT_REMOTE_ERROR` visible in parent scope after subshell failure
- No `|| true` masking real failures without error capture
- All command substitutions that call network functions use error-file pattern

---

## DEF-008 — Qualified Git References

**Status**: CONFIRMED
**Severity**: MEDIUM
**Confidence**: HIGH

### Affected Functions
- `resolve_ref` (llama-builder.sh:494)
- `resolve_tag_ref` (llama-builder.sh:557) — prepends `refs/tags/`
- `resolve_branch_ref` (llama-builder.sh:583) — prepends `refs/heads/`

### Root Cause
If user passes `--ref refs/tags/b13448`:
- `resolve_tag_ref` tries `refs/tags/refs/tags/b13448` (fails)
- `resolve_branch_ref` tries `refs/heads/refs/tags/b13448` (fails)
- SHA check: `refs/tags/b13448` doesn't match `^[0-9a-f]{7,40}$` (fails)
- Result: "Failed to resolve reference" — user gave valid qualified ref

Similarly for `refs/heads/main`.

Lightweight vs annotated tags: `resolve_tag_ref` handles both via `^{}` peel (line 569-574). Correct.

Branch/tag name collisions: detected at line 505-507. Correct.

### Reproduction Evidence
- `--ref refs/tags/b13448` → fails
- `--ref refs/heads/main` → fails

### Affected Backends/Platforms
All

### Impact
- Users familiar with Git qualified refs cannot use them
- Inconsistent with Git CLI which accepts qualified refs everywhere

### Existing Regression Coverage
None

### Missing Regression Coverage
- Qualified tag ref (`refs/tags/...`)
- Qualified branch ref (`refs/heads/...`)
- Qualified tag pointing to annotated tag

### Minimal Proposed Correction
In `resolve_ref`, strip known prefixes before dispatch:
```bash
local ref="${1}"
local stripped_ref="${ref}"
case "${ref}" in
    refs/tags/*)  stripped_ref="${ref#refs/tags/}" ;;
    refs/heads/*) stripped_ref="${ref#refs/heads/}" ;;
esac
# Then use stripped_ref for tag/branch resolution
```
For SHA: qualified ref `refs/tags/b13448` won't match SHA regex, so no conflict.

### Dependencies
- None

### Required Operator Validation
- Test `--ref refs/tags/b13448` and `--ref refs/heads/main`

### Acceptance Criteria
- `--ref refs/tags/<tag>` resolves same as `--ref <tag>`
- `--ref refs/heads/<branch>` resolves same as `--ref <branch>`
- No double-prefixing
- Collision detection still works

---

## DEF-009 — Source Preparation Before Lock Acquisition

**Status**: CLOSED
**Severity**: CRITICAL
**Confidence**: HIGH

### Resolution (LRB-001.FIX.5.B)
`main` now acquires the runtime lock before version resolution and any mutable source operation. Source preparation cannot run concurrently for the same runtime. Regression tests `fix5b-01` through `fix5b-12` cover lock ordering, concurrency, failure cleanup, and preserved stale-lock protections.

### Affected Functions
- `main` (llama-builder.sh:1824) — call order
- `resolve_version` (llama-builder.sh:386) → `resolve_ref` → `resolve_commit_sha` → `verify_commit_object` → `prepare_source_repo`
- `prepare_source_repo` (llama-builder.sh:756) — clones/fetches
- `acquire_lock` (llama-builder.sh:1522)

### Root Cause
In `main`:
```bash
resolve_version "${sel_type}" "${SELECTED_REF}"   # line 1902
# ...
acquire_lock                                       # line 1917
manage_source                                      # line 1920
```

`resolve_version` for `ref` type calls `resolve_ref` which calls `resolve_commit_sha` for SHA refs. `resolve_commit_sha` calls `verify_commit_object` which calls `prepare_source_repo` (line 670, 635) **before** `acquire_lock`.

`prepare_source_repo` performs:
- `git clone` (line 771) — creates `.git` directory
- `git fetch origin --tags --prune` (line 781) — mutates repository

Two concurrent invocations with same `--ref <sha>` can both enter `prepare_source_repo` simultaneously, corrupting the repository.

### Reproduction Evidence
- Code inspection: call graph shows `prepare_source_repo` reachable from `resolve_version`
- Lock acquired at line 1917, after `resolve_version` at 1902

### Affected Backends/Platforms
All (when using `--ref <sha>` or abbreviated SHA)

### Impact
- Repository corruption under concurrent builds
- Lock protects build directory but not source preparation
- Dry-run safe (prepare_source_repo returns early at line 757-758)

### Existing Regression Coverage
- Lock tests (tests/lrb.bats:106-242) test lock contention, not source prep race
- `source: unexpected local source modifications are rejected` (tests/lrb.bats:838) — tests rejection, not prevention

### Missing Regression Coverage
- Concurrent `prepare_source_repo` invocation
- Lock held during entire source management

### Minimal Proposed Correction
**Move lock acquisition before version resolution for SHA refs**:
```bash
# In main():
if [[ "${sel_type}" == "ref" && "${SELECTED_REF}" =~ ^[0-9a-f]{7,40}$ ]]; then
    # SHA ref may need source prep — acquire lock first
    acquire_lock
fi
resolve_version "${sel_type}" "${SELECTED_REF}"
if [[ "${sel_type}" != "ref" || ! "${SELECTED_REF}" =~ ^[0-9a-f]{7,40}$ ]]; then
    acquire_lock
fi
```
**Better**: Always acquire lock first (before any network/source ops). Dry-run exits before lock (line 1906-1911), so lock only for real builds.

```bash
# In main(), after dry-run check:
if [[ "${DRY_RUN}" == "false" ]]; then
    acquire_lock
fi
resolve_version ...
```
But `resolve_version` for `latest`/`nightly` does `git ls-remote` (network). Lock during network ops increases contention window.

**Compromise**: Acquire lock before `manage_source` (line 1920) AND before any `prepare_source_repo` call. Since `prepare_source_repo` is only called from `verify_commit_object` for SHA refs, guard it:
```bash
# In verify_commit_object, before prepare_source_repo:
if [[ "${DRY_RUN}" == "false" && "${LOCK_ACQUIRED:-false}" != "true" ]]; then
    acquire_lock
fi
```
But lock should be acquired in `main` for clarity.

**Recommended**: Move `acquire_lock` to immediately after dry-run exit (line 1911), before `validate_dependencies` (line 1914). Lock protects all subsequent mutable operations. Network ops in `resolve_version` for `latest`/`nightly` are read-only (`git ls-remote`), safe without lock.

### Dependencies
- DEF-005 (network timeouts) — lock held during network ops should have bounds
- DEF-001 (prepare_source_repo called from version resolution)

### Required Operator Validation
- Concurrent build test with same SHA ref
- Verify lock file created before source prep

### Acceptance Criteria
- `acquire_lock` called before any `prepare_source_repo` invocation
- Concurrent builds with same SHA ref serialize correctly
- Dry-run still exits without lock
- Lock released on all exit paths (already via trap)

---

## DEF-010 — Unconditional CUDA Cache Verification

**Status**: CLOSED
**Severity**: —
**Confidence**: HIGH

### Historical Evidence
- Root cause: `toolchain_matches_cmake_cache` and `verify_toolchain_match` unconditionally extracted CUDA properties via `grep` pipelines. On Metal/CPU, CUDA entries absent → `grep` exit 1 → `pipefail` → builder exit.
- Fixed in LRB-001.FIX.4 (commit 09730ae): backend-aware validation via `get_cmake_cache_property`.
- 19 regression tests added (`fix4-01` through `fix4-19`).
- All 89 tests pass including FIX.4 tests.

### Preserved for History
Do not reopen without new evidence.

---

## DEF-011 — Release Reuse Without Binary Integrity Verification

**Status**: CLOSED
**Severity**: HIGH
**Confidence**: HIGH

### Resolution (LRB-001.FIX.5.B)
`validate_existing_artifact` now validates metadata JSON, schema version `1`, `BUILD_VERIFIED` status, commit and fingerprint match, stored SHA256 format, independent binary SHA256, and binary smoke tests before any reuse. Regression tests `fix5b-13` through `fix5b-32` cover valid reuse, corruption, truncation, schema mismatch, commit/fingerprint mismatch, validation status, SHA256 calculation failure, sentinel execution prevention, and atomic replacement.

### Affected Functions
- `verify_existing_release` (llama-builder.sh:1222)
- `verify_existing_build` (llama-builder.sh:1298)
- `execute_build` (llama-builder.sh:1237) — reuse logic at lines 1242-1255

### Root Cause
Reuse checks only metadata, not binary:
```bash
# verify_existing_release (line 1222-1234)
[[ -f "${metadata_file}" && -x "${binary}" ]] || return 1
stored_fingerprint=$(jq -r '.build_configuration_fingerprint // ""' ...)
[[ "${stored_fingerprint}" == "${BUILD_FINGERPRINT}" ]] || return 1
stored_status=$(jq -r '.validation_status // ""' ...)
[[ "${stored_status}" == "BUILD_VERIFIED" ]] || return 1
return 0
```
Missing:
- Binary SHA256 verification against stored `binary_sha256`
- Binary re-validation (`--version`, `--help`)
- Metadata schema version compatibility check

`execute_build` (line 1242-1248):
```bash
if [[ "${FORCE_BUILD}" == "false" ]] && verify_existing_release "${release_dir}"; then
    VALIDATION_STATUS="BUILD_VERIFIED"
    BINARY_SHA256=$(jq -r '.binary_sha256 // ""' ...)  # Trusts stored hash
    BINARY_VERSION_OUTPUT=$(jq -r '.binary_version_output // ""' ...)
    return 0
end
```

### Reproduction Evidence
- Modify published binary: `echo "corrupted" > llama-server` → reuse succeeds, returns stale metadata
- Truncate binary: `truncate -s 0 llama-server` → same
- Delete metadata.json: correctly fails (file check)
- Change fingerprint in metadata: correctly fails

### Affected Backends/Platforms
All (release reuse is backend-agnostic)

### Impact
- Silent corruption: modified/truncated binary reused as "verified"
- Supply chain: if release directory tampered, builder doesn't detect
- Metadata drift: stored SHA256 not re-verified

### Existing Regression Coverage
- `build: failed forced rebuild preserves existing release unchanged` (tests/lrb.bats:517) — tests force rebuild, not reuse integrity
- `build: failed publication preserves existing release unchanged` (tests/lrb.bats:569) — same

### Missing Regression Coverage
- Reuse with modified binary
- Reuse with truncated binary
- Reuse with mismatched SHA256 in metadata
- Reuse with missing metadata fields

### Minimal Proposed Correction
In `verify_existing_release`, add binary integrity check:
```bash
local stored_sha256
stored_sha256=$(jq -r '.binary_sha256 // ""' "${metadata_file}" 2>/dev/null)
[[ -n "${stored_sha256}" ]] || return 1
local actual_sha256
actual_sha256=$(sha256_file "${binary}")
[[ "${actual_sha256}" == "${stored_sha256}" ]] || return 1
```
Also re-validate binary:
```bash
if ! "${binary}" --version >/dev/null 2>&1; then return 1; fi
if ! "${binary}" --help >/dev/null 2>&1; then return 1; fi
```
Same for `verify_existing_build`.

### Dependencies
- None (self-contained)

### Required Operator Validation
- Test reuse with corrupted binary → should rebuild
- Test reuse with valid binary → should reuse (performance)

### Acceptance Criteria
- Modified binary → rebuild triggered
- Truncated binary → rebuild triggered
- Metadata SHA256 mismatch → rebuild triggered
- Valid binary + valid metadata → reuse (no regression)
- Binary re-validation passes before reuse

---

## DEF-012 — Unpinned Upstream UI Assets

**Status**: PARTIALLY_CONFIRMED
**Severity**: MEDIUM
**Confidence**: MEDIUM

### Physical Evidence
Operator-provided macOS build log:
```
UI: download dist.tar.gz.sha256 from b13448 failed
UI: downloading from latest
UI: archive verified and extracted
UI: HF download succeeded, stamp updated
```

### Root Cause (Hypothesis)
Upstream llama.cpp CMake build downloads web UI assets at configure/build time:
- Tries to download from tag-specific assets (`b13448`)
- Falls back to `latest` release assets
- Falls back to Hugging Face mirror
- Asset identity not captured in builder metadata or fingerprint

Builder has no control over this. CMake options to disable UI: need to check upstream `CMakeLists.txt`.

### Affected Functions
- `configure_build` (llama-builder.sh:885) — CMake arguments
- Upstream CMake (not in builder)

### Investigation Needed
- Upstream CMake option to disable UI download (e.g., `LLAMA_BUILD_SERVER_UI=OFF` or similar)
- Whether UI assets are embedded in llama-server binary (if so, fingerprint captures via binary SHA256)
- Whether `GGML_METAL_EMBED_LIBRARY` or similar affects UI

### Impact
- Non-reproducible builds: UI assets may change between builds
- Supply chain: assets fetched from GitHub/HF at build time
- Fingerprint doesn't capture UI asset version

### Existing Regression Coverage
None

### Missing Regression Coverage
- UI asset download behavior
- CMake option to disable/embed UI
- Binary SHA256 stability with/without UI assets

### Minimal Proposed Correction
1. **Investigate upstream CMake options**: Check if `LLAMA_SERVER_UI=OFF` or `LLAMA_BUILD_UI=OFF` exists.
2. **If disable option exists**: Add to `configure_build` for all backends.
3. **If embed option exists**: Enable it (like `GGML_METAL_EMBED_LIBRARY`).
4. **If neither**: Document that UI assets are fetched at build time; binary SHA256 captures result. Add UI asset hash to metadata if extractable.

**Constraint**: "Do not assume disabling the web UI is acceptable."

### Dependencies
- Requires upstream source inspection (not available in this audit)

### Required Operator Validation
- Build with UI disabled (if option exists) → verify functionality unchanged
- Build twice → verify binary SHA256 identical (reproducibility)

### Acceptance Criteria
- UI asset fetch either disabled, embedded, or documented
- Binary SHA256 reproducible across builds
- Metadata captures UI asset identity if possible

---

## Summary: Defect Classification

| ID | Title | Status | Severity | Confidence |
|----|-------|--------|----------|------------|
| DEF-001 | Explicit SHA resolution in clean environments | CONFIRMED | HIGH | HIGH |
| DEF-002 | Incorrect upstream release tag metadata | CONFIRMED | HIGH | HIGH |
| DEF-003 | Empty Linux RUNPATH component | PARTIALLY_CONFIRMED | MEDIUM | MEDIUM |
| DEF-004 | Incorrect latest release semantics | CONFIRMED | HIGH | HIGH |
| DEF-005 | Unbounded Git network operations | CONFIRMED | HIGH | HIGH |
| DEF-006 | Misleading reference resolution diagnostics | CONFIRMED | MEDIUM | HIGH |
| DEF-007 | Subshell error propagation | CONFIRMED | HIGH | HIGH |
| DEF-008 | Qualified Git references | CONFIRMED | MEDIUM | HIGH |
| DEF-009 | Source preparation before lock acquisition | CLOSED | CRITICAL | HIGH |
| DEF-010 | Unconditional CUDA cache verification | CLOSED | — | HIGH |
| DEF-011 | Release reuse without binary integrity verification | CLOSED | HIGH | HIGH |
| DEF-012 | Unpinned upstream UI assets | PARTIALLY_CONFIRMED | MEDIUM | MEDIUM |

### Severity Distribution
- CRITICAL: 1 (DEF-009 — CLOSED)
- HIGH: 6 (DEF-001, DEF-002, DEF-004, DEF-005, DEF-007, DEF-011 — DEF-011 CLOSED)
- MEDIUM: 4 (DEF-003, DEF-006, DEF-008, DEF-012)
- LOW: 0
- CLOSED: 3 (DEF-009, DEF-010, DEF-011)

---

## Existing Regression Coverage Audit

| Area | Tests | Coverage |
|------|-------|----------|
| CLI parsing | 4 | Good |
| Lock safety | 10 | Good |
| Network handling | 7 | Partial (mocks only) |
| Build/publication safety | 7 | Good |
| Platform/CUDA/CLI safety | 7 | Good |
| FIX.1 (output contamination) | 7 | Good |
| FIX.2 (toolchain detection) | 13 | Good |
| FIX.3 (cross-platform init) | 9 | Good |
| FIX.4 (backend-aware verification) | 19 | Good |
| FIX.5.B (integrity and locking) | 32 | Good |
| **Total** | **121** | **Good for implemented fixes; gaps for open defects** |

### Missing Coverage for Open Defects
| Defect | Missing Tests |
|--------|---------------|
| DEF-001 | Full SHA fetch failure, abbreviated SHA clean env, dry-run placeholder |
| DEF-002/004 | GitHub API draft/prerelease filtering, chronological ordering |
| DEF-003 | RUNPATH validation |
| DEF-005 | Real timeout enforcement, retry logic, partial clone cleanup |
| DEF-006/007 | Network error vs unknown ref in `resolve_ref`, subshell error capture |
| DEF-008 | Qualified ref resolution |
| DEF-012 | UI asset reproducibility |

---

## Proposed Remediation Sequence

### LRB-001.FIX.5.B — Integrity and Locking
**Primary**: DEF-009 (CRITICAL), DEF-011 (HIGH)
**Related**: DEF-003 (MEDIUM) — RUNPATH affects binary integrity
**Scope**: Lock ordering, release reuse integrity, RUNPATH mitigation
**Files**: `llama-builder.sh` (main, acquire_lock, verify_existing_release, verify_existing_build, configure_build)
**Tests**: Concurrency test, binary corruption reuse test, RUNPATH check
**Dependency**: DEF-005 (network bounds) for lock-held network ops

### LRB-001.FIX.5.C — Reference Resolution and Network Reliability
**Primary**: DEF-001 (HIGH), DEF-002/004 (HIGH), DEF-005 (HIGH), DEF-006/007 (MEDIUM/HIGH), DEF-008 (MEDIUM)
**Scope**: Version resolution correctness, GitHub API for latest release, network timeouts/retries, error diagnostics, qualified refs
**Files**: `llama-builder.sh` (resolve_version, resolve_latest_release, resolve_ref, remote_ls_remote, prepare_source_repo, run_logged)
**Tests**: GitHub API mock, timeout enforcement, error type distinction, qualified ref resolution
**Dependency**: FIX.5.B for lock ordering (prepare_source_repo called from resolution)

### LRB-001.FIX.5.D — Reproducibility and Runtime Security
**Primary**: DEF-003 (MEDIUM), DEF-012 (MEDIUM)
**Scope**: RUNPATH cleanup, UI asset pinning/disabling
**Files**: `llama-builder.sh` (configure_build), possibly upstream CMake options
**Tests**: RUNPATH validation, binary reproducibility across builds
**Dependency**: FIX.5.C for network bounds on UI asset download

---

## Decisions Requiring Operator Approval

1. **DEF-002/004 — Latest release semantics**: Option A (document current tag-number behavior) vs Option B (implement GitHub API). Option B changes CLI contract; Option A changes documentation only.
2. **DEF-003 — RUNPATH mitigation**: `-DCMAKE_SKIP_RPATH=ON` vs explicit RPATH. Operator must verify runtime library loading on target systems.
3. **DEF-012 — UI assets**: Requires upstream CMake inspection. Operator to confirm if disabling UI is acceptable or if embed option exists.
4. **DEF-001 — SHA fetch fallback**: Remove `fetch_commit_object` entirely vs guard with opt-in flag. Removing breaks building exact SHAs not in refs (rare but valid use case).
5. **DEF-009 — Lock ordering**: Acquire lock before all version resolution (includes network `git ls-remote` for latest/nightly) vs only before source prep. Former increases contention; latter requires call-graph audit.

---

## Validation Commands and Results

| Command | Exit Code | Result |
|---------|-----------|--------|
| `bash -n llama-builder.sh` | 0 | PASS |
| `shellcheck -S warning llama-builder.sh` | 0 | PASS |
| `shfmt -d llama-builder.sh` | 0 | PASS (no changes) |
| `npx --no-install bats tests/lrb.bats` | 0 | **121/121 PASS** |
| `mkdocs build --strict` | 0 | PASS |
| `git diff --check` | 0 | PASS |

---

## Documentation Files Created/Modified

| File | Action |
|------|--------|
| `docs/audits/LRB-001-defect-register.md` | Created (this file) |
| `docs/tasks/LRB-001.FIX.5.A.md` | Created (audit task) |
| `docs/tasks/LRB-001.FIX.5.B.md` | To create (remediation spec) |
| `docs/tasks/LRB-001.FIX.5.C.md` | To create (remediation spec) |
| `docs/tasks/LRB-001.FIX.5.D.md` | To create (remediation spec) |
| `docs/tasks/LRB-001.md` | Updated (append FIX.5.A summary) |
| `mkdocs.yml` | Navigation updated if needed |

---

## Acceptance Matrix (LRB-001.FIX.5.A)

| ID | Criterion | Result |
|----|-----------|--------|
| AC-01 | Current branch and baseline recorded | PASS |
| AC-02 | Existing CLI contract audited | PASS |
| AC-03 | All 12 known defects reviewed | PASS |
| AC-04 | DEF-010 historical closure preserved | PASS |
| AC-05 | Confirmed defects include source references | PASS |
| AC-06 | Unverified hypotheses explicitly identified | PASS |
| AC-07 | Severity and impact assessed | PASS |
| AC-08 | Existing regression coverage audited | PASS |
| AC-09 | Physical evidence accurately preserved | PASS |
| AC-10 | Pending physical validations remain pending | PASS |
| AC-11 | Integrity and locking task specification prepared | PASS |
| AC-12 | Reference resolution task specification prepared | PASS |
| AC-13 | Reproducibility and security task specification prepared | PASS |
| AC-14 | Task dependencies and execution order documented | PASS |
| AC-15 | Available static checks executed | PASS |
| AC-16 | Existing tests safely executed | PASS (89/89) |
| AC-17 | MkDocs strict build passes | PASS |
| AC-18 | No implementation or test source modifications | PASS |
| AC-19 | No runtime or LARM modifications | PASS |
| AC-20 | No physical builds or inference workloads | PASS |
| AC-21 | No unrelated scope expansion | PASS |
| AC-22 | No Git commits, merges or pushes performed | PASS |

---

## Remaining Risks and Limitations

1. **DEF-001 SHA fetch**: GitHub's `uploadpack.allowReachableSHA1InWant` is disabled. Building exact SHAs not in tags/branches may be fundamentally unsupported without local mirror.
2. **DEF-002 GitHub API rate limits**: Unauthenticated 60/hr may affect CI. Consider optional `GITHUB_TOKEN` env var.
3. **DEF-005 portable timeout**: `timeout` command not in POSIX. macOS needs `coreutils` (`gtimeout`). Fallback needed.
4. **DEF-009 lock contention**: Acquiring lock early increases wait time for concurrent `latest`/`nightly` builds. May need separate read-lock for version resolution.
5. **DEF-012 upstream dependency**: UI asset behavior controlled by upstream. Builder can only mitigate via CMake options or documentation.

---

## Final Git Diff Summary

No changes to source code. Only documentation added.

```bash
$ git status
On branch feature/LRB-001.FIX.5.A
nothing to commit, working tree clean
```

---

## Confirmation

- Implementation (`llama-builder.sh`): **UNCHANGED**
- Tests (`tests/lrb.bats`): **UNCHANGED**
- Runtime artifacts: **UNMODIFIED**
- LARM: **NOT INTERACTED WITH**
- Physical builds: **NOT PERFORMED**
- Inference workloads: **NOT RUN**
- Git commits/merges/pushes: **NOT PERFORMED**

---

**Audit complete. Awaiting operator review for FIX.5.B, FIX.5.C, FIX.5.D implementation.**
---

# Current Addendum — LRB-001.FIX.5.C.R1.2.DOC

Added: 2026-12-21
Scope: documentation-only correction. No implementation, test, or runtime change.
Repairs: the 54-line replacement that removed the historical register body.

## Historical record versus current decisions

Everything above this heading is the historical LRB-001.FIX.5.A audit record. It was generated 2026-12-18 and last updated 2026-12-20 at commit `09730ae`. It is preserved verbatim.

Its statuses, evidence, severity ratings, acceptance matrix, remediation sequence, and risks describe that audit only. Later work does not rewrite them. Current implementation decisions are recorded in this addendum and in `docs/tasks/LRB-001.FIX.5.C.md` only.

## Superseded historical recommendations

The following historical proposals are superseded as proposals. The original text remains above as historical record. No defect status is changed by this table.

| Historical item | Historical proposal | Current position |
|---|---|---|
| DEF-002 / DEF-004 | Option B: GitHub Releases API for `--latest` | Implemented in FIX.5.C. Proposal superseded. Historical status unchanged. |
| DEF-001 | Remove or guard `fetch_commit_object` | Implemented in FIX.5.C. Proposal superseded. Historical status unchanged. |
| DEF-005 | `GIT_TIMEOUT` / `GIT_RETRY` with portable timeout wrapper | Implemented in FIX.5.C. Proposal superseded. Historical status unchanged. |
| DEF-006 / DEF-007 | Error-file pattern to avoid subshell variable loss | Implemented in FIX.5.C. Proposal superseded. Historical status unchanged. |
| DEF-008 | Strip `refs/tags/` and `refs/heads/` prefixes | Implemented in FIX.5.C. Proposal superseded. Historical status unchanged. |
| DEF-009 | Acquire lock before any mutable source operation | Implemented in FIX.5.B. Historical status already CLOSED. |

No later work recorded in this document closes DEF-003 or DEF-012. Their historical proposals stay valid and unimplemented.

## Defect entries DEF-022 through DEF-025

These entries were added by the R1.2 reconciliation and corrected by R1.2.DOC. Defect IDs are not renumbered.

## DEF-022 — Lost R1.1 Regression Coverage

**Status**: RECONCILED — reconstructed coverage; equivalence with the original tests not established
**Severity**: MEDIUM
**Confidence**: HIGH for the loss, LOW for equivalence

**Root Cause**: R1.1 regression tests `fix5c-r11-01` through `fix5c-r11-15` were never committed to reachable Git history. Commits `c7a390c` (network configuration validation) and `e25530f` (regression tests) exist, but later commits did not preserve the original test implementations.

**Evidence**:

- `git log --oneline --grep='R1.1'` returned no results.
- `git log --oneline --grep='fix5c-r11'` returned no results.
- `git log --oneline` listed `c7a390c` and `e25530f` as regression test additions.
- `git grep 'fix5c-r11-'` in test files returned no matches before reconstruction.

**Correction**: Reconstructed 15 R1.1 regression tests from the approved requirements and the existing `validate_network_config` implementation. Added `fix5c-r11-01` through `fix5c-r11-15` to `tests/lrb.bats`.

**Verification**:

- Source inspection: `grep -c '@test "fix5c-r11-' tests/lrb.bats` = 15 test definitions.
- Execution evidence: the full Bats suite was observed earlier at 186 tests, 0 failures.
- The suite was not rerun during this documentation-only correction because implementation and test hashes are unchanged.

**Remaining Limitation**: The original implementations cannot be recovered from Git history. The reconstructed tests reflect the approved R1.1 requirements only. Exact equivalence with the original tests has not been established. Test counts alone do not prove equivalent coverage.

## DEF-023 — Tag Resolution Regression Failures

**Status**: RECONCILED
**Severity**: MEDIUM
**Confidence**: HIGH

**Root Cause**:

- `network: successful git tag resolution` failed because the `git()` mock in the test did not handle combined multi-pattern queries (`refs/tags/b*`).
- `fix5c-a07a` failed because the `git()` mock did not return the peeled commit for annotated tags (`refs/tags/b100^{}`).
- `fix5c-a08` failed because the `curl()` mock did not return the expected GitHub API URL (`https://api.github.com/repos/ggml-org/llama.cpp/releases/latest`).

**Evidence**:

- Test failures reported `malformed response (invalid response)` for `network: successful git tag resolution`.
- `fix5c-a07a` resolved the lightweight tag commit but not the peeled commit for the annotated tag.
- `fix5c-a08` resolved the correct commit but failed GitHub API URL validation.

**Correction**: Updated the `git()` mocks in `tests/lrb.bats` to handle combined pattern queries, return the peeled commit for annotated tags, and return the correct GitHub API URL.

**Verification**:

- The three tests passed in the previously observed full-suite run (186 tests, 0 failures).
- The suite was not rerun during this documentation-only correction because implementation and test hashes are unchanged.
- Withdrawn claim: an earlier revision of this entry cited `grep -c '^not ok' tests/lrb.bats` falling from 3 to 0. That command counts matching lines in test source. It does not execute Bats and cannot verify test outcomes.

**Remaining Limitation**: Mock behavior now matches the corrected implementation. No production logic was changed by this defect.

## DEF-024 — Incomplete R1.2 Acceptance Coverage

**Status**: RECONCILED — added coverage; adequacy not proven
**Severity**: MEDIUM
**Confidence**: HIGH for the gap, LOW for adequacy

**Root Cause**:

- No test for real isolated Git repository enumeration (`fix5c-r12-23`).
- No test for remote advertisement versus local commit verification mismatch (`fix5c-r12-24`).
- No strict GitHub JSON validation tests (`fix5c-r12-25` through `fix5c-r12-29`).

**Evidence**:

- `git branch -a` and `git log` showed no R1.2 coverage in the original `tests/lrb.bats`.
- `grep -c '@test "fix5c-r12-' tests/lrb.bats` was 0 before reconstruction.

**Correction**: Added 7 R1.2 regression tests, `fix5c-r12-23` through `fix5c-r12-29`, to `tests/lrb.bats`.

**Verification**:

- Source inspection: `grep -c '@test "fix5c-r12-' tests/lrb.bats` = 29 test definitions, including the 7 added tests.
- Execution evidence: the full Bats suite was observed earlier at 186 tests, 0 failures.
- The suite was not rerun during this documentation-only correction because implementation and test hashes are unchanged.

**Remaining Limitation**: Test definition counts do not prove coverage adequacy. Coverage adequacy remains an operator judgement.

## DEF-025 — Formatting Violations

**Status**: RESOLVED
**Severity**: LOW
**Confidence**: HIGH

**Root Cause**: `shfmt -w llama-builder.sh` reformatted indentation in case statements within `resolve_latest_release_github` and `resolve_tag_ref`.

**Evidence**:

- `git diff` showed 42 line changes (26 insertions, 16 deletions), mostly case statement reindentation.
- `shfmt -d llama-builder.sh` returned exit 0 after the change.

**Correction**: Applied `shfmt -w` to `llama-builder.sh` to normalize indentation.

**Verification**: `shfmt -d llama-builder.sh` returns exit 0 and `shellcheck llama-builder.sh` returns exit 0.

**Remaining Limitation**: None for formatting. This entry records formatting only and does not verify behaviour.

## DEF-026 — Implicit Selector Type Inference and Optional Curl Dependency Misalignment

**Status**: RESOLVED
**Severity**: MEDIUM
**Confidence**: HIGH

**Root Cause**:
1. `main` inferred selector type (`latest`, `nightly`, `ref`) implicitly from `SELECTED_REF` value ("latest", "nightly", or arbitrary strings). An explicit reference named `--ref latest` or `--ref nightly` was incorrectly categorized as `latest` or `nightly`, causing improper resolution behavior and conditional curl requirements.
2. `require_curl_for_github_latest` checked `SELECTED_REF == "latest"` instead of explicit selector identity, leading to unnecessary curl dependency enforcement or omission.

**Correction**:
1. Introduced dedicated global variable `SELECTOR_TYPE` with values `latest`, `nightly`, `ref`.
2. Updated `parse_args` to explicitly set `SELECTOR_TYPE` for `--latest`, `--nightly`, and `--ref`.
3. Updated `require_curl_for_github_latest` to check effective release provider equal to `github` and explicit `SELECTOR_TYPE` equal to `latest`.
4. Added 10 regression test scenarios (`fix5c-r14fix-01` through `fix5c-r14fix-10`) in `tests/lrb.bats`.

**Verification**: All 232 Bats tests pass. Static analysis (`bash -n`, `shellcheck`, `shfmt`), strict MkDocs build, and `git diff --check` all pass.

## Preserved content check

Preserved from the historical register: DEF-001 through DEF-012, physical validation evidence for DEF-003 and DEF-012, the FIX.5.A acceptance matrix, the remediation sequence, the decisions requiring operator approval, and the risk list.

Preserved from the R1.2 reconciliation: DEF-022 through DEF-025. Added DEF-026 after reconciliation.

## Documentation validation (R1.2.DOC)

| Command | Exit code | Result |
|---|---|---|
| `git diff --check` | 0 | PASS |
| `mkdocs build --strict` | 0 | PASS |

## Remaining open work

- DEF-003 (PARTIALLY_CONFIRMED) and DEF-012 (PARTIALLY_CONFIRMED) are open.
- DEF-022 and DEF-024 coverage is reconstructed. Equivalence and adequacy are unproven.
- LRB-001.FIX.5.C is not complete.
- R1.2 is not operator-accepted.

---

**Documentation correction complete. Awaiting operator acceptance.**

---

# Current Addendum — LRB-001.FIX.5.C.R1.5

Added: 2026-12-28
Scope: safe supervision for Git network processes. Historical audit text above remains unchanged.

## Historical DEF-027 Alias — Unsafe Bash Timeout Fallback and Unconfirmed Descendant Cleanup

Historical heading retained. See the single canonical current DEF-027 entry in the R1.6 reconciliation below.

**Status**: MITIGATED WITH PROCESS-GROUP BOUNDARY; operator review pending
**Severity**: HIGH
**Confidence**: HIGH

**Root Cause**: The prior `run_with_timeout` fallback polled a direct child PID, signaled only that PID and its immediate children, and could not reliably terminate or confirm deeper descendants. It also ran without a timeout when neither `timeout` nor `gtimeout` existed.

**Correction**:

- Require GNU Coreutils `timeout` or `gtimeout` with `--kill-after` support.
- Fail closed when no compatible supervisor exists. Remove the Bash watchdog fallback.
- Use process-group SIGTERM and SIGKILL escalation.
- Check the supervised process group after command completion. Clean remaining same-group descendants.
- Mark timeout separately from a Git command that independently exits 124.
- Retry only classified transient failures after confirmed cleanup.
- Preserve the owned runtime lock when process-group termination cannot be confirmed.
- Add 30 scenarios (`fix5c-r15-01` through `fix5c-r15-30`), bringing source inventory from 232 to 262 test definitions.

**Verification Evidence**:

- GNU Coreutils 9.4 is available locally.
- Parent, child, and grandchild termination passed in the temporary Bats-compatible runner.
- All 30 new scenarios passed in that runner.
- `bash -n llama-builder.sh`, `shellcheck llama-builder.sh`, `shfmt -d llama-builder.sh`, strict MkDocs, and `git diff --check` pass.
- Official full-suite execution is blocked: `bats` is unavailable. No packages were installed.

**Remaining Limitation**: Process-group supervision cannot detect a descendant that deliberately leaves its process group, including via `setsid`. The implementation makes no guarantee for detached descendants. Operator review must decide whether this boundary satisfies R1.5.

## DEF-013 status preservation

DEF-013 remains unresolved. R1.5 does not change its status or claim to address it.

## R1.5 acceptance evidence

The original detailed R1.5 specification was not present in the workspace or reachable Git history. The AC-01 through AC-37 matrix in `docs/tasks/LRB-001.FIX.5.C.md` maps the explicit operator requirements to current evidence and marks unavailable gates as blocked.

**R1.5 implementation stopped. Awaiting operator review and official Bats execution.**

---

# Independent Correction Addendum — LRB-001.FIX.5.C.R1.5.FIX

Added: 2026-12-28. Historical entries and acceptance decisions above remain unchanged.

**Identifier audit**: DEF-027 already exists and remains the original process-supervision finding. It is extended here, not duplicated. DEF-028 through DEF-036 had no prior entries.

## Historical DEF-027 Alias — Unsafe Supervision and Process-Group Cleanup

Historical heading retained. See the single canonical current DEF-027 entry in the R1.6 reconciliation below.

**Status**: OPEN — correction awaits operator review
**Finding**: The prior code inferred process-group identity from the timeout PID, then signaled that group after timeout exited. It also exported shell-function Git mocks into a separate Bash process.

**Correction evidence**: GNU `timeout` now owns SIGTERM and fixed five-second SIGKILL escalation. The wrapper captures the command's actual process-group ID before exec, queries only after timeout exits, and never signals that captured identity. Missing identity or surviving group marks cleanup uncertain and blocks retry. Detached descendants remain outside the guarantee.

## DEF-028 — Network Fixture State Lost Across Process Boundary

**Status**: OPEN — correction awaits full-suite review
**Finding**: Supervised commands execute in a new Bash process. Function-local variables such as `fixture`, `STATE_DIR`, `SOURCE_DIR`, and `log` were not exported, so fixture remotes and evidence paths became empty.

**Correction evidence**: Tests use executable Git fixtures on controlled `PATH` and explicitly pass fixture paths and state through fixture-specific environment variables. Production no longer exports or supervises shell functions.

## DEF-029 — Lock-Ordering Tests Used Inaccessible Mock State

**Status**: OPEN — correction awaits full-suite review
**Finding**: Lock tests inspected parent-shell `STATE_DIR` and `SOURCE_DIR` from exported `git()` functions. The child process lost those values, attempted `/.git`, or failed to create lock evidence.

**Correction evidence**: Executable fixtures receive explicit state paths and verify clone, fetch, and checkout while the real owned lock exists. Assertions still reject mutation without the lock.

## DEF-030 — Unauthorized Supervision Configuration

**Status**: OPEN — correction awaits full-suite review
**Finding**: R1.5 exposed `GIT_KILL_AFTER` and changed the approved fixed retry delay into exponential backoff.

**Correction evidence**: Public `GIT_KILL_AFTER` handling and documentation are removed. GNU timeout always receives an internal five-second grace. `GIT_RETRY_DELAY` remains fixed between attempts.

## DEF-031 — Unsafe Captured PID Assumption

**Status**: OPEN — DEF-013 remains separately OPEN
**Finding**: A timeout PID is not sufficient proof of process-group identity after supervisor exit or PID reuse. Post-exit SIGTERM/SIGKILL could target an unrelated group.

**Correction evidence**: GNU timeout performs all signaling. The builder records the command group's actual PGID before exec and performs a non-signaling existence query afterward. Query uncertainty fails closed.

## DEF-032 — Interruption Could Release a Mutable-Operation Lock

**Status**: OPEN — correction awaits operator review
**Finding**: Trap cleanup could release an owned lock while a supervised mutable Git operation remained active. Shell variables alone did not propagate operation uncertainty from subshells.

**Correction evidence**: A lock-local active-operation marker exists before command launch. Signal handlers add an uncertainty marker. `release_lock` refuses removal while either marker exists and retains owner-token checks. Confirmed completion removes the active marker before normal release.

## DEF-033 — Retry Classification Trusted Stderr Too Early

**Status**: OPEN — correction awaits full-suite review
**Finding**: Transient-looking stderr could override supervisor failures, ambiguous exits, forced termination, or unconfirmed cleanup. Exit 124 and 137 alone do not prove timeout or cleanup.

**Correction evidence**: Outcomes are classified after supervision and group cleanup. Only confirmed timeout with safe cleanup and confirmed transient Git transport failures can retry. Forced termination, supervisor failure, command execution failure, interruption, permanent failure, and unknown outcomes do not retry.

## DEF-034 — Validated Numeric Values Were Not Stored Normalized

**Status**: OPEN — correction awaits full-suite review
**Finding**: Validation stripped leading zeros for range checks but left raw values for later arithmetic, allowing Bash octal interpretation.

**Correction evidence**: Validated values are stored as normalized decimal strings before arithmetic. Raw input must remain decimal digits and fit the accepted range before conversion.

## DEF-035 — Regression Fixtures Depended on Exported Bash Functions

**Status**: OPEN — correction awaits full-suite review
**Finding**: Mirror, lock, and exact-SHA tests depended on shell functions and parent-local paths. That violated the actual production process boundary and caused false regression failures.

**Correction evidence**: The five affected fixtures now use executable Git commands in isolated temporary `PATH` directories. Fixture state is passed explicitly. Original numeric-tag, annotated-tag, lock ownership, exact-SHA refusal, and no-fallback assertions remain.

## DEF-036 — R1.5 Acceptance Inventory Was Incomplete

**Status**: OPEN — correction awaits required gates and operator review
**Finding**: The 30 added R1.5 tests did not cover interruption, uncertain identity, unsafe status classification, fixed retry delay, normalized leading-zero configuration, or bounded exact-SHA fetch as required.

**Correction evidence**: Additional real-process and deterministic failure-injection scenarios are recorded in the R1.5.FIX task document. The prior reconstructed matrix remains labeled reconstructed, not original specification.

DEF-013 remains OPEN. This addendum does not claim that passing regressions alone resolves DEF-013.

---

# Canonical Current Register — R1.6 Documentation Reconciliation

Added: 2026-12-28. This section governs current identifiers and statuses. Earlier sections remain historical evidence; their acceptance and validation claims are not current results.

## Identifier and Status Rules

- Each identifier has one canonical current entry below. Historical duplicate DEF-027 headings remain as explicitly labeled aliases.
- DEF-013 through DEF-021 were missing as individual entries. Their findings come from operator-provided context; unavailable particulars are `NOT_VERIFIED`.
- Severity is `NOT_VERIFIED` for DEF-013 through DEF-021 and DEF-037 through DEF-039. No severity is inferred from impact wording.
- Current test evidence: 274 definitions, including 42 R1.5 scenarios. The official restricted-transport Bats result is agent-reported, not operator-executed. Operator independently ran eight focused tests and static checks.

## DEF-013 — Unsafe Network Process Supervision and Uncertain Descendant Termination

**Original finding**: Unsafe network process supervision and uncertain descendant termination.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Git network operation supervision, retry decisions, interruption handling, and runtime-lock release.  
**Corrective task**: R1.5, R1.5.FIX, R1.5.FIX.1.  
**Available validation**: Agent-reported restricted-transport suite: 274 passed, 0 failed, 0 skipped. Operator-executed focused suite: 8 passed. Operator accepted R1.5.FIX.1.  
**Current status**: OPEN.  
**Remaining limitations**: Early direct-command exit can leave same-group descendants. The builder detects a surviving recorded group and fails closed but does not terminate those descendants. Detached descendants are outside the boundary. Physical macOS ARM64 validation remains pending. Operator acceptance of the supervision safety contract remains pending in R1.6.  
**Related defects**: DEF-027, DEF-028, DEF-031, DEF-032, DEF-033, DEF-037, DEF-038.

## DEF-014 — Failed Peeled-Tag Lookup Could Be Treated as Lightweight Tag

**Original finding**: Failed peeled-tag lookup could be interpreted as a lightweight tag.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Annotated and lightweight tag resolution.  
**Corrective task**: FIX.5.C R1.2, FIX-03.  
**Available validation**: Task record lists tag-resolution regression scenarios; the accepted baseline reports 274 test definitions and agent-reported full-suite success.  
**Current status**: RESOLVED.  
**Remaining limitations**: Remote advertisement is not local commit-object verification.  
**Related defects**: DEF-018, DEF-020, DEF-023.

## DEF-015 — Reference Resolution Could Succeed After Namespace Lookup Failure

**Original finding**: Reference resolution could succeed despite a failed namespace lookup.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Unqualified tag and branch resolution.  
**Corrective task**: FIX.5.C R1.2, FIX-02.  
**Available validation**: Task record documents distinct not-found, transport-error, and invalid-response outcomes. Current implementation rejects resolution when either namespace query has transport or malformed-response status.  
**Current status**: RESOLVED.  
**Remaining limitations**: Dry-run may leave a selector unresolved; it does not prove a reference exists.  
**Related defects**: DEF-006, DEF-007, DEF-018, DEF-023.

## DEF-016 — Curl Required for Selectors Not Using GitHub Release Provider

**Original finding**: Curl was required for selectors that did not use the GitHub release provider.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Dependency validation for `--latest`, `--nightly`, and `--ref`.  
**Corrective task**: R1.4.FIX.  
**Available validation**: Ten `fix5c-r14fix-*` scenarios are recorded; accepted baseline reports 274 total definitions and agent-reported full-suite success.  
**Current status**: RESOLVED.  
**Remaining limitations**: Curl is required when the effective selector is `--latest` and effective provider is `github`.  
**Related defects**: DEF-026.

## DEF-017 — Unvalidated Network Timeout and Retry Configuration

**Original finding**: Network timeout and retry configuration was not validated.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Numeric bounds and arithmetic for network settings.  
**Corrective task**: R1.1 and R1.5.FIX.  
**Available validation**: R1.1 has 15 reconstructed regression definitions; R1.5.FIX documents normalized decimal values. Exact equivalence of reconstructed R1.1 tests to the original tests is not established.  
**Current status**: RESOLVED in current implementation; original-test equivalence remains `NOT_VERIFIED`.  
**Remaining limitations**: Git attempt deadlines do not bound every descendant or the entire build.  
**Related defects**: DEF-005, DEF-034, DEF-036.

## DEF-018 — Insufficient Validation of Remote SHA and Reference Responses

**Original finding**: Remote SHA and reference responses lacked sufficient validation.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: `git ls-remote` parsing and remote reference selection.  
**Corrective task**: FIX.5.C R1.2, FIX-04.  
**Available validation**: Task record documents two-field lines, 40-character lowercase hexadecimal SHAs, ref-name validation, and contradictory-duplicate rejection. The accepted baseline reports agent-reported full-suite success.  
**Current status**: RESOLVED.  
**Remaining limitations**: Valid remote advertisement does not prove an object is locally present or is a commit.  
**Related defects**: DEF-014, DEF-015, DEF-019, DEF-020.

## DEF-019 — Exact SHA Fetch Restricted to Advertised Objects

**Original finding**: Exact-SHA fetch was incorrectly restricted to advertised objects.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Full commit SHA resolution and fetch fallback.  
**Corrective task**: FIX.5.C.  
**Available validation**: Current implementation attempts a bounded exact-SHA fetch after local verification fails, then verifies exact local commit identity. Test evidence is included in the agent-reported accepted 274-test suite; specific historical scenario mapping is `NOT_VERIFIED`.  
**Current status**: RESOLVED.  
**Remaining limitations**: A remote may refuse an unadvertised SHA. Dry-run performs no fetch.  
**Related defects**: DEF-001, DEF-018, DEF-035, DEF-036.

## DEF-020 — Empty `ls-remote` Pattern Prevented Complete Reference Enumeration

**Original finding**: An empty `ls-remote` pattern prevented complete reference enumeration.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Remote reference enumeration for exact-SHA advertisement checks.  
**Corrective task**: FIX.5.C R1.2, FIX-01.  
**Available validation**: Current wrapper omits empty pattern arguments, producing an all-reference query. Task records identify isolated repository enumeration and advertisement tests.  
**Current status**: RESOLVED.  
**Remaining limitations**: Complete enumeration reports advertisements only; it does not verify local objects.  
**Related defects**: DEF-018, DEF-019.

## DEF-021 — Stale Documentation and Formatting Inconsistencies

**Original finding**: Documentation was stale and formatting was inconsistent.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Current-state descriptions, task status, configuration examples, acceptance evidence, and navigation.  
**Corrective task**: R1.2.DOC and R1.6.  
**Available validation**: R1.2.DOC records a strict MkDocs pass; R1.6 strict build result is recorded in its task addendum.  
**Current status**: RESOLVED for identified conflicts in this reconciliation; future documentation drift remains possible.  
**Remaining limitations**: Historical sections retain their original wording and are labeled as historical where needed.  
**Related defects**: DEF-025, DEF-026, DEF-039.

## DEF-027 — Unsafe Timeout Fallback and Post-Exit Process-Group Signaling

**Original finding**: Earlier supervision used unsafe fallback/PID assumptions and could signal a process group after supervisor exit.  
**Severity**: HIGH in the agent-authored historical R1.5 entry; operator severity mapping is `NOT_VERIFIED`.  
**Affected behavior**: Git network command supervision and process-group cleanup.  
**Corrective task**: R1.5.FIX and R1.5.FIX.1.  
**Available validation**: GNU timeout owns TERM/KILL escalation; current runner queries but does not signal the recorded group after wrapper exit. Agent-reported and operator-executed test evidence is listed under DEF-013 and R1.6.  
**Current status**: CORRECTED WITH EXPLICIT LIMITATIONS.  
**Remaining limitations**: Same-group descendants can remain after early direct-command exit; detached descendants are outside the guarantee. Residual policy acceptance remains tracked by DEF-013.  
**Related defects**: DEF-013, DEF-031, DEF-032, DEF-037, DEF-038.

## DEF-028 Through DEF-036 — R1.5 Correction Identifiers

| ID | Canonical finding | Current status | Related limitation |
|---|---|---|---|
| DEF-028 | Network fixture state lost across process boundary | RESOLVED by executable fixtures and explicit fixture state | Test isolation is not a general network sandbox |
| DEF-029 | Lock-ordering tests used inaccessible mock state | RESOLVED by process-boundary fixtures | None documented |
| DEF-030 | Unauthorized supervision configuration and retry-delay change | RESOLVED; fixed five-second grace and fixed `GIT_RETRY_DELAY` | No public `GIT_KILL_AFTER` setting |
| DEF-031 | Unsafe captured-PID/process-group assumption | RESOLVED; GNU timeout owns signaling | DEF-013 boundary remains open |
| DEF-032 | Interruption could release a mutable-operation lock | RESOLVED by lock-local markers and conservative release | Manual recovery remains operator-controlled |
| DEF-033 | Retry classification trusted stderr too early | RESOLVED; classification follows supervision and cleanup checks | Unknown/ambiguous results do not retry |
| DEF-034 | Validated numeric values were not normalized | RESOLVED; decimal values normalized before arithmetic | None documented |
| DEF-035 | Regression fixtures depended on exported Bash functions | RESOLVED by executable Git fixtures | Git transport restriction is not a network sandbox |
| DEF-036 | R1.5 acceptance inventory was incomplete | CORRECTED by R1.5.FIX scenarios | Original R1.5 matrix remains reconstructed |

Severity for DEF-028 through DEF-036: preserve historical classifications only where recorded; any absent classification is `NOT_VERIFIED`. Corrective task: R1.5.FIX, with fixture corrections and evidence reconciliation in R1.5.FIX.1. Current evidence: operator accepted R1.5.FIX.1; the 274-test full run is agent-reported, and focused/static validation is operator-executed. Remaining supervision limitations remain under DEF-013. The operator's provisional mapping for these identifiers is unavailable in the supplied records and is `NOT_VERIFIED`.

## DEF-037 — Live Upstream Dependency in Abbreviated-SHA Lock Test

**Original finding**: The abbreviated-SHA lock-ordering test could access live upstream.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Test isolation across the production process boundary.  
**Corrective task**: R1.5.FIX.1.  
**Available validation**: Real local repository, local bare origin, executable Git wrapper, and `GIT_ALLOW_PROTOCOL=file`; operator accepted R1.5.FIX.1.  
**Current status**: RESOLVED.  
**Remaining limitations**: Git protocol restriction is not a general network sandbox.  
**Related defects**: DEF-028, DEF-029, DEF-035, DEF-039.

## DEF-038 — Early-Parent-Exit Test Misattributed Descendant Cleanup

**Original finding**: The test attributed descendant termination to the supervisor after the direct parent exited early.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Supervision regression assertion and fixture teardown.  
**Corrective task**: R1.5.FIX.1.  
**Available validation**: `fix5c-r15-17` checks status 125, active process group, uncertainty marker, fixture-owned termination, and bounded disappearance. Operator accepted R1.5.FIX.1.  
**Current status**: RESOLVED as a test-attribution defect.  
**Remaining limitations**: This correction does not add automatic descendant termination to production. DEF-013 remains open.  
**Related defects**: DEF-013, DEF-027, DEF-037.

## DEF-039 — Duplicate and Missing Defect Identifiers in Consolidated Register

**Original finding**: Consolidated register had duplicate DEF-027 headings and omitted individual DEF-013 through DEF-021 entries.  
**Severity**: `NOT_VERIFIED`.  
**Affected behavior**: Defect traceability and current status reporting.  
**Corrective task**: R1.6.  
**Available validation**: This reconciliation adds individual DEF-013 through DEF-021 entries, retains the duplicate DEF-027 text as labeled historical aliases, and establishes one canonical current DEF-027 entry. The strict MkDocs result is recorded in the R1.6 task addendum.  
**Current status**: RESOLVED by this documentation reconciliation.  
**Remaining limitations**: Operator-provisional DEF-027 through DEF-036 mapping was not present in the supplied records; that comparison remains `NOT_VERIFIED`.  
**Related defects**: DEF-021, DEF-025, DEF-027.

## DEF-027–DEF-036 Identifier Cross-Reference

This table preserves agent-authored historical assignments without claiming they match an unavailable operator-provisional map. No identifier is silently renumbered or reassigned.

| Identifier | Canonical current finding | Historical title/alias | Operator-provisional mapping |
|---|---|---|---|
| DEF-027 | Unsafe timeout fallback and post-exit process-group signaling | “Unsafe Bash Timeout Fallback and Unconfirmed Descendant Cleanup”; “Unsafe Supervision and Process-Group Cleanup” | `NOT_VERIFIED`; mapping not supplied |
| DEF-028 | Network fixture state lost across process boundary | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-029 | Lock-ordering tests used inaccessible mock state | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-030 | Unauthorized supervision configuration and retry-delay change | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-031 | Unsafe captured-PID/process-group assumption | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-032 | Interruption could release a mutable-operation lock | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-033 | Retry classification trusted stderr too early | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-034 | Validated numeric values were not normalized | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-035 | Regression fixtures depended on exported Bash functions | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |
| DEF-036 | R1.5 acceptance inventory was incomplete | Same title in R1.5.FIX addendum | `NOT_VERIFIED`; mapping not supplied |

## Canonical Current Status Summary

| ID | Current status |
|---|---|
| DEF-001 | RESOLVED; exact SHA fetch and verification have remote-refusal and dry-run limits |
| DEF-002 | RESOLVED WITH DOCUMENTED PROVIDER SEMANTICS |
| DEF-003 | OPEN |
| DEF-004 | RESOLVED WITH DOCUMENTED PROVIDER SEMANTICS |
| DEF-005 | RESOLVED WITH PROCESS-SUPERVISION LIMITATIONS; see DEF-013 |
| DEF-006 | RESOLVED |
| DEF-007 | RESOLVED |
| DEF-008 | RESOLVED |
| DEF-009 | CLOSED |
| DEF-010 | CLOSED |
| DEF-011 | CLOSED |
| DEF-012 | OPEN |
| DEF-013 | OPEN |
| DEF-014 | RESOLVED |
| DEF-015 | RESOLVED |
| DEF-016 | RESOLVED |
| DEF-017 | RESOLVED; reconstructed original-test equivalence remains NOT_VERIFIED |
| DEF-018 | RESOLVED |
| DEF-019 | RESOLVED; remote may refuse unadvertised SHA |
| DEF-020 | RESOLVED |
| DEF-021 | RESOLVED for conflicts found in R1.6 |
| DEF-022 | RECONCILED; exact original-test equivalence NOT_VERIFIED |
| DEF-023 | RESOLVED |
| DEF-024 | RECONCILED; coverage adequacy NOT_VERIFIED |
| DEF-025 | RESOLVED |
| DEF-026 | RESOLVED |
| DEF-027 | CORRECTED WITH EXPLICIT LIMITATIONS |
| DEF-028 | RESOLVED |
| DEF-029 | RESOLVED |
| DEF-030 | RESOLVED |
| DEF-031 | RESOLVED; residual limits tracked by DEF-013 |
| DEF-032 | RESOLVED |
| DEF-033 | RESOLVED |
| DEF-034 | RESOLVED |
| DEF-035 | RESOLVED |
| DEF-036 | CORRECTED; original R1.5 matrix remains reconstructed |
| DEF-037 | RESOLVED |
| DEF-038 | RESOLVED as a test-attribution defect; no production descendant termination added |
| DEF-039 | RESOLVED by R1.6 |

## Current Open Defects and Limitations

| ID | Current status | Limitation |
|---|---|---|
| DEF-003 | OPEN | D.1.B adds static ELF validation and selected CUDA runtime RUNPATH; physical CUDA compatibility validation remains HUMAN_VALIDATION_PENDING |
| DEF-012 | OPEN | Upstream UI assets remain unpinned; D.2 is not started and requires separate operator approval |
| DEF-013 | OPEN | Supervision contract has explicit descendant and platform limits; operator acceptance and physical macOS ARM64 validation remain pending |

LRB-001 remains IN PROGRESS. FIX.5.V remains pending. D.1.B is implemented under explicit approval; D.2 remains unauthorized.

## Current Addendum — FIX.5.D.1.A RUNPATH Investigation

Added: 2026-12-28. Documentation-only. R1.6 operator acceptance recorded.

- DEF-003 remains OPEN. The accepted historical binary and matching CMake evidence confirm a CMake-generated build-tree RUNPATH ends in a padding colon.
- The builder publishes the build-tree executable directly and does not run CMake installation, so CMake does not replace the build RPATH.
- The former `CMAKE_SKIP_RPATH=ON` proposal is rejected as the default. It removes explicit CUDA toolkit lookup and can make runtime selection depend on loader configuration or `LD_LIBRARY_PATH`.
- FIX.5.D is split into D.1.A investigation, D.1.B separately approved implementation, and D.2 separately approved UI asset work.
- D.1.A findings, fixture evidence, alternatives, and the proposed validation contract are recorded in `LRB-001.FIX.5.D.1.A-runpath-investigation.md`.
- Approved D.1.B implementation adds Linux static ELF inspection and selected CUDA runtime directories. Physical CUDA validation remains pending; DEF-003 stays OPEN.
- DEF-012 and DEF-013 remain OPEN. D.2 and FIX.5.V were not started.

## Current Addendum — FIX.5.D.1.B Implementation and Verification

Updated: 2026-12-28. Approved D.1.B and D.1.B.FIX.2 implementation and automated verification.

- CUDA runtime discovery now uses a generated minimal CMake project with `LANGUAGES NONE` and `FindCUDAToolkit`; it does not configure upstream or download sources.
- Effective `CUDACXX` determines explicit `CUDAToolkit_ROOT` for discovery and final configuration. Compiler, toolkit, CUDA headers, imported targets, shared-library SONAME/version, final cache, and ELF RUNPATH are checked.
- **CUDA compiler identity verification (FIX.2)**: The builder now reads compiler identity from CMake-generated `${build_dir}/CMakeFiles/${cmake_version}/CMakeCUDACompiler.cmake` rather than requiring `CMAKE_CUDA_COMPILER_VERSION` in `CMakeCache.txt`. Both `toolchain_matches_cmake_cache()` and `verify_toolchain_match()` use the shared `verify_cuda_cmake_identity()` function to validate cache properties and generated identity consistently.
- Shared runtime paths affect build identity and metadata. Static archives are excluded; driver stubs and ambiguous or mismatched results fail closed.
- Failure and interruption cleanup remove only the invocation-owned discovery directory. Dry-run skips discovery and reports provisional identity.
- GNU `readelf` remains the only newly approved mandatory dependency. macOS does not require it.
- Validation: 321/321 Bats tests passed (300 original + 21 new FIX.2 scenarios). Bash syntax, ShellCheck, shfmt, and strict MkDocs passed.
- Physical CUDA compatibility and physical `llama.cpp` validation remain `HUMAN_VALIDATION_PENDING`. DEF-003 remains open; DEF-012 and DEF-013 remain open. No D.2 or FIX.5.V work started.
