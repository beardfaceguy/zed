#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$repo_root"

# This machine's only swap is zram, i.e. compressed RAM, so swapping frees far
# less than it appears to. A release build that grows unchecked drives
# memory+swap past systemd-oomd's 90% limit, and because an interactive build
# shares the terminal emulator's cgroup, oomd kills that whole unit -- every
# process in the terminal, build included, with no error written anywhere.
# Running cargo in its own scope under app.slice makes the build a sibling of
# the terminal rather than a child, and caps it, so pressure is contained here
# instead of taking the session down.

mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
mem_total_mb=$((mem_total_kb / 1024))

# Leave headroom for the desktop session; cap the build well below the point
# where oomd starts looking for something to kill. Only MemoryMax is set:
# MemoryHigh throttles via reclaim, and with almost no real swap to reclaim
# into, a compiler's anonymous memory makes that an indefinite thrash rather
# than a failure. MemoryMax instead fails the build promptly and in place.
mem_max_mb=$((mem_total_mb * 70 / 100))

# rustc peaks around 2.5G per job on this workspace, and the final thin-LTO
# link of the zed crate is the single hungriest step.
jobs_by_mem=$((mem_max_mb / 2500))
((jobs_by_mem < 1)) && jobs_by_mem=1
jobs_by_cpu="$(nproc)"
default_jobs=$((jobs_by_mem < jobs_by_cpu ? jobs_by_mem : jobs_by_cpu))
jobs="${CARGO_BUILD_JOBS:-$default_jobs}"

scope="zed-build-$$"

echo "Building with ${jobs} job(s), MemoryMax=${mem_max_mb}M, in scope ${scope}.scope"

status=0
systemd-run --user --scope --collect --quiet \
    --unit="${scope}" \
    -p "MemoryMax=${mem_max_mb}M" \
    -p "MemorySwapMax=2G" \
    -- cargo build --release --jobs "${jobs}" "$@" 2>&1 | tee build.log || status="${PIPESTATUS[0]}"

if ((status != 0)); then
    echo "Build failed with status ${status}." >&2
    if ((status == 137)) || grep -qiE "killed|signal: 9" build.log; then
        echo "The build hit its ${mem_max_mb}M memory cap and was killed inside its" >&2
        echo "own scope, leaving this terminal alone. Retry with CARGO_BUILD_JOBS=1," >&2
        echo "or set CARGO_PROFILE_RELEASE_DEBUG=0 to cut the peak memory of the" >&2
        echo "final link (that invalidates the release cache and rebuilds fully)." >&2
    fi
fi

exit "${status}"
