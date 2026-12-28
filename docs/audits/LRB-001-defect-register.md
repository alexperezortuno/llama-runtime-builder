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

## DEF-027 — Unsafe Bash Timeout Fallback and Unconfirmed Descendant Cleanup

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
