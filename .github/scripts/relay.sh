#!/bin/bash
# Runner plumbing for .github/workflows/build-relay.yml.
#
# A Chromium for Android build does not fit in one GitHub-hosted job: the job would
# need well over six hours and far more disk than the runner starts with. This script
# makes the build resumable, so the workflow can chain several jobs:
#
#   prepare  reclaim disk, copy the repo to /mnt/relay, fetch+patch+configure there
#   export   pack the build tree into four equally sized pieces for artifact upload
#   build    reclaim disk, restore the tree from the downloaded pieces, resume ninja
#
# Everything lives on /mnt, which has the room; the workspace volume does not.
set -euo pipefail

WORK=${WORK:-/mnt/relay}
PARTS=${PARTS:-/mnt/parts}

reclaim_disk() {
    echo "::group::disk before"
    df -h / /mnt || true
    echo "::endgroup::"

    # The runner image ships toolchains we do not use; dropping them frees the space a
    # third of a Chromium checkout needs.
    sudo rm -rf /usr/local/lib/android \
                /usr/local/.ghcup \
                /usr/lib/jvm \
                /usr/lib/google-cloud-sdk \
                /usr/lib/dotnet \
                /usr/share/swift \
                /opt/hostedtoolcache || true

    sudo apt-get -qq update
    sudo apt-get -qq install -y zstd

    # Official Android builds link with thin LTO, which peaks well above 16 GB.
    if [ ! -e /mnt/swapfile ]; then
        sudo fallocate -l 8G /mnt/swapfile
        sudo chmod 600 /mnt/swapfile
        sudo mkswap -f /mnt/swapfile >/dev/null
        sudo swapon /mnt/swapfile
    fi

    sudo mkdir -p "$WORK" "$PARTS"
    sudo chown -R "$(id -u):$(id -g)" /mnt

    echo "::group::disk after"
    df -h / /mnt || true
    free -h || true
    echo "::endgroup::"
}

seed_workdir() {
    rm -rf "$WORK"
    mkdir -p "$WORK"
    cp -a "$GITHUB_WORKSPACE"/. "$WORK"/
}

export_tree() {
    rm -rf "$PARTS"
    mkdir -p "$PARTS"

    echo "::group::packing build tree"
    # The gclient description and its cache travel with the tree: gn and the tool
    # bootstrappers resolve the checkout through them.
    ( cd "$WORK" && tar -cf - --exclude='chromium/src/.git' \
          $(for d in chromium/src depot_tools chromium/.gclient chromium/.gclient_entries .cipd; do
                [ -e "$d" ] && printf '%s ' "$d"
            done) ) \
        | zstd -T0 -3 -o "$PARTS/tree.tar.zst"
    size=$(stat -c%s "$PARTS/tree.tar.zst")
    # Four pieces of equal size, so the upload steps have fixed artifact names and each
    # stays under the 10 GB per-artifact limit.
    chunk=$(( size / 4 + 1 ))
    split -b "$chunk" -d -a 2 "$PARTS/tree.tar.zst" "$PARTS/tree-part-"
    rm -f "$PARTS/tree.tar.zst"
    ls -lh "$PARTS"
    echo "::endgroup::"

    total=$(du -bc "$PARTS"/tree-part-* | tail -1 | cut -f1)
    if [ $(( total / 4 )) -ge 10000000000 ]; then
        echo "FATAL: a build-tree piece would exceed the 10 GB artifact limit" >&2
        exit 1
    fi
}

restore_tree() {
    local tarball="$PARTS/tree.tar.zst"

    echo "::group::restoring build tree"
    cat "$PARTS"/tree-part-* > "$tarball"
    zstd -t "$tarball" >/dev/null || { echo "FATAL: downloaded build tree is corrupt" >&2; exit 1; }
    tar -xf "$tarball" -C "$WORK"
    # The pieces cost 17 GB; ninja needs that space more than they do, and the next
    # export packs a fresh tree anyway.
    rm -f "$tarball" "$PARTS"/tree-part-*
    du -sh "$WORK/chromium/src" || true
    echo "::endgroup::"
}

case "${1:-}" in
    prepare)
        reclaim_disk
        seed_workdir
        cd "$WORK"
        ./build.sh --prepare-only
        ;;
    build)
        reclaim_disk
        seed_workdir
        restore_tree
        cd "$WORK"
        ./build.sh --resume
        ;;
    export)
        export_tree
        ;;
    *)
        echo "usage: $0 prepare|build|export" >&2
        exit 2
        ;;
esac
