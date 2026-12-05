#!/bin/bash
source common.sh

# Signing is optional: without keystore secrets the APKs keep the debug signature
# that the Chromium build already applies, which installs fine for personal use.
if [ -n "$LOCAL_TEST_JKS" ] && [ -n "$STORE_TEST_JKS" ]; then
    set_keys
    export SIGN=1
fi

# Phases for the GitHub-hosted relay in .github/workflows/build-relay.yml, which has
# to split one long build across several jobs. No arguments runs the whole build, as
# before. RELAY=1 restricts the build to arm64 so a stage can finish in its budget.
RESUME=0
PREPARE_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --prepare-only) PREPARE_ONLY=1 ;;
        --resume) RESUME=1 ;;
        *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
done

# VERSION stays the bare Chromium tag: it is what gets fetched and what patch.sh
# compares against. microG artifacts only differ in their file name.
export VERSION=$(git -C vanadium describe --tags | grep -m1 -o '^[0-9]\+\(\.[0-9]\+\)\{3\}')
export APK_VERSION=$VERSION
# microG builds install as a separate app, so name the artifacts apart too.
if [ "$MICROG" = "1" ] || [ "$MICROG" = "true" ]; then
    export APK_VERSION=$APK_VERSION-microg
fi
export CHROMIUM_SOURCE=https://chromium.googlesource.com/chromium/src.git # https://github.com/chromium/chromium.git
export DEBIAN_FRONTEND=noninteractive
export PATH="$SCRIPT_DIR/depot_tools:$PATH"

install_deps() {
    sudo apt-get update
    sudo apt-get install -y sudo lsb-release file nano git curl python3 python3-pillow imagemagick librsvg2-bin
    sudo dpkg --add-architecture i386; sudo apt-get update; sudo apt-get install -y libgcc-s1:i386
}

prepare_tree() {
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git || exit 1
    mkdir -p chromium/src/out/Default; cd chromium/src
    git init
    git remote add origin $CHROMIUM_SOURCE
    git fetch --depth 1 $CHROMIUM_SOURCE +refs/tags/$VERSION:chromium_$VERSION || exit 1
    git checkout $VERSION || exit 1
    cp $SCRIPT_DIR/.gclient ../.gclient

    # https://grapheneos.org/build#browser-and-webview
    rm -rf $SCRIPT_DIR/vanadium/patches/*trichrome-{apk-build-targets,browser-apk-targets}.patch
    rm -rf $SCRIPT_DIR/vanadium/patches/*{detailed,supported}-language*.patch
    rm -rf $SCRIPT_DIR/vanadium/patches/*javascript-optimizer-{site-setting,settings-UI}.patch
    rm -rf $SCRIPT_DIR/vanadium/patches/*component-updates.patch
    # microG: the account reconcilor reads the account cookie jar through GAIA, and this
    # patch stubs the fetcher out entirely.
    if [ "$MICROG" = "1" ] || [ "$MICROG" = "true" ]; then
        rm -rf $SCRIPT_DIR/vanadium/patches/0101-disable-GaiaAuthFetcher-code-due-to-upstream-bug.patch
    fi
    rm -rf $SCRIPT_DIR/vanadium/patches/*{pdf,PDF,for-content-public,toolbar-button,configs-from-config-app,config-app-parsing,new-tab-card,predictive-back}*.patch
    # rm -rf $SCRIPT_DIR/vanadium/patches/*crashpad*.patch
    replace "$SCRIPT_DIR/vanadium/patches" "VANADIUM" "TITANIUM"
    replace "$SCRIPT_DIR/vanadium/patches" "Vanadium" "Titanium"
    replace "$SCRIPT_DIR/vanadium/patches" "vanadium" "titanium"
    git am --whitespace=nowarn --keep-non-patch $SCRIPT_DIR/vanadium/patches/*.patch || exit 1

    gclient sync -D --no-history --nohooks || exit 1
    gclient runhooks || exit 1
    ./build/install-build-deps.sh --no-prompt || exit 1

    # microG: Google accounts and tokens come from a microG GMS replacement instead of
    # Google's own OAuth client.
    if [ "$MICROG" = "1" ] || [ "$MICROG" = "true" ]; then
        git apply --whitespace=nowarn $SCRIPT_DIR/microg/patches/*.patch || exit 1
    fi

    source $SCRIPT_DIR/patch.sh
    cp $SCRIPT_DIR/args.gn out/Default/args.gn
    if [ "$MICROG" = "1" ] || [ "$MICROG" = "true" ]; then
        sed -i 's|^chrome_public_manifest_package = .*|chrome_public_manifest_package = "io.github.jqssun.helium.microg"|' out/Default/args.gn
    fi
    if [ "$RELAY" = "1" ]; then
        sed -i 's/target_cpu = "arm"/target_cpu = "arm64"/' out/Default/args.gn
    fi
    gn gen out/Default || exit 1 # gn args out/Default; echo 'treat_warnings_as_errors = false' >> out/Default/args.gn
    mkdir -p out/tmp out/release
}

# Runs ninja under a time budget when NINJA_TIMEOUT is set. Reaching the budget is not
# a failure: the tree keeps its ninja log, so the next relay stage carries on where this
# one stopped. A genuine build error still fails the job.
budget_ninja() {
    rc=0
    if [ -n "$NINJA_TIMEOUT" ]; then
        echo "ninja budget: $NINJA_TIMEOUT"
        timeout -k 5m -s INT "$NINJA_TIMEOUT" autoninja -C out/Default "$@" || rc=$?
    else
        autoninja -C out/Default "$@" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        case "$rc" in
            124|130|137)
                echo "ninja reached the $NINJA_TIMEOUT budget with work remaining"
                echo "status=running" >> "${GITHUB_OUTPUT:-/dev/null}"
                exit 0 ;;
            *)
                echo "ninja failed with exit code $rc" >&2
                exit "$rc" ;;
        esac
    fi
}

build_and_sign() {
    mkdir -p out/tmp out/release

    if [ "$RELAY" = "1" ]; then
        budget_ninja chrome_public_apk chrome_public_bundle
        mv $(find out/Default/apks -name 'Chrome*.apk') out/tmp/$APK_VERSION-arm64-v8a.apk || exit 1
        mv $(find out/Default/apks -name 'Chrome*.aab') out/tmp/$APK_VERSION-arm64-v8a.aab || exit 1
    else
        # An apk already staged by a previous stage means the build is done.
        if [ ! -f out/tmp/$APK_VERSION-arm64-v8a.apk ] && [ ! -f out/release/$APK_VERSION-arm64-v8a.apk ]; then
            budget_ninja chrome_public_apk
            mv $(find out/Default/apks -name 'Chrome*.apk') out/tmp/$APK_VERSION-armeabi-v7a.apk || exit 1
            sed -i 's/target_cpu = "arm"/target_cpu = "arm64"/' out/Default/args.gn
            budget_ninja chrome_public_apk chrome_public_bundle
            mv $(find out/Default/apks -name 'Chrome*.apk') out/tmp/$APK_VERSION-arm64-v8a.apk || exit 1
            mv $(find out/Default/apks -name 'Chrome*.aab') out/tmp/$APK_VERSION-arm64-v8a.aab || exit 1
        fi
    fi

    export PATH=$PWD/third_party/jdk/current/bin/:$PATH
    export ANDROID_HOME=$PWD/third_party/android_sdk/public
    if [ -n "$SIGN" ]; then
        if [ "$RELAY" != "1" ]; then
            sign_apk out/tmp/$APK_VERSION-armeabi-v7a.apk out/release/$APK_VERSION-armeabi-v7a.apk
        fi
        sign_apk out/tmp/$APK_VERSION-arm64-v8a.apk out/release/$APK_VERSION-arm64-v8a.apk
        sign_aab out/tmp/$APK_VERSION-arm64-v8a.aab out/release/$APK_VERSION-arm64-v8a.aab
        rm -rf $SCRIPT_DIR/keys
    elif [ "$RELAY" = "1" ]; then
        mv out/tmp/$APK_VERSION-arm64-v8a.apk out/tmp/$APK_VERSION-arm64-v8a.aab out/release/ || exit 1
    else
        mv out/tmp/$APK_VERSION-armeabi-v7a.apk out/tmp/$APK_VERSION-arm64-v8a.apk out/tmp/$APK_VERSION-arm64-v8a.aab out/release/ || exit 1
    fi

    if [ "$RELAY" = "1" ]; then
        echo "status=completed" >> "${GITHUB_OUTPUT:-/dev/null}"
    fi
}

install_deps

if [ "$RESUME" = "1" ]; then
    # The restored tree is already fetched, patched and configured, but the packages
    # install-build-deps pulls in belong to the runner, not to the tree.
    cd $SCRIPT_DIR/chromium/src || exit 1
    ./build/install-build-deps.sh --no-prompt || exit 1
    # Only regenerate if the previous stage did not get as far as writing it: the gn
    # wrapper needs the gclient checkout description, which the tree does not carry.
    if [ ! -f out/Default/build.ninja ]; then
        gn gen out/Default || exit 1
    fi
    build_and_sign
else
    prepare_tree
    if [ "$PREPARE_ONLY" = "1" ]; then
        echo "prepare complete: tree fetched, patched and generated"
        exit 0
    fi
    build_and_sign
fi
