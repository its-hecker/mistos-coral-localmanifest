#!/usr/bin/env bash
set -euo pipefail

# Name the failing command while the strict preparation steps below run,
# instead of exiting silently. Switched off before Android's own scripts run.
mist_build_error() {
    local status="$1" line="$2" command="$3"
    printf '[MistOS] Build command failed (exit %s) at line %s: %s\n' "$status" "$line" "$command" >&2
}
trap 'mist_build_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

[[ -f build/envsetup.sh ]] || { echo "Run from the MistOS Android 17 checkout root" >&2; exit 1; }
[[ -f device/google/coral/lineage_coral.mk ]] || { echo "MistOS coral device tree missing" >&2; exit 1; }
[[ -f vendor/google/coral/coral-vendor.mk ]] || { echo "Coral vendor sources missing" >&2; exit 1; }
[[ -f kernel/google/msm-4.14/Makefile ]] || { echo "Floral kernel sources missing" >&2; exit 1; }
[[ -f vendor/lunaris/dolby/dolby.mk ]] || { echo "Lunaris Dolby source missing" >&2; exit 1; }
[[ -f vendor/google/coral/camera/tools/prepare_camera.py ]] || { echo "Signed GCam payload helper missing" >&2; exit 1; }
[[ -f device/google/coral/faceunlock/tools/apply_framework_fixes.py ]] || { echo "3D Face framework compatibility helper missing" >&2; exit 1; }

grep -Fq 'MISTOS_MAINTAINER := "Hecker"' device/google/coral/lineage_coral.mk
grep -Fq 'TARGET_SUPPORTS_GFU := true' device/google/coral/lineage_coral.mk
grep -Fq 'TARGET_PROVIDES_FACE_UNLOCK_HAL := true' device/google/coral/lineage_coral.mk

# user | userdebug | eng. mistify only prints "Invalid build type" and still
# returns success for anything else, so reject a typo here.
mist_variant="${MIST_BUILD_VARIANT:-userdebug}"
case "$mist_variant" in
    user|userdebug|eng) ;;
    *) echo "Invalid MIST_BUILD_VARIANT '$mist_variant' (use user, userdebug or eng)" >&2; exit 1 ;;
esac
if [[ "$mist_variant" == "eng" ]]; then
    echo "[MistOS] ENG build: unauthenticated root adb for boot debugging. Never publish it."
fi

echo "Checking MistOS TrickyStore framework compatibility"
attestation_relative="core/java/android/security/trickystore/AttestationUtils.java"
attestation_source="frameworks/base/$attestation_relative"
[[ -f "$attestation_source" ]] || { echo "Missing $attestation_source" >&2; exit 1; }

if ! grep -Fq 'public static void invalidateFallbackBootState()' "$attestation_source" ||
   ! grep -Fq 'public static boolean isValidPatchLevel(String value)' "$attestation_source"; then
    echo "Mismatched TrickyStore API; restoring the matching MistOS AttestationUtils.java"
    mkdir -p out/mist-framework-backups
    candidate="$(mktemp out/trickystore-attestation.XXXXXX)"
    trap 'rm -f "$candidate"' EXIT

    if git -C frameworks/base show "HEAD:$attestation_relative" > "$candidate" &&
       grep -Fq 'public static void invalidateFallbackBootState()' "$candidate" &&
       grep -Fq 'public static boolean isValidPatchLevel(String value)' "$candidate"; then
        echo "Using the file from the current frameworks/base checkout HEAD"
    else
        echo "Fetching the correct file from Project-Mist-OS/frameworks_base_qpr2 17.0"
        git -C frameworks/base fetch --no-tags https://github.com/Project-Mist-OS/frameworks_base_qpr2.git refs/heads/17.0
        git -C frameworks/base show "FETCH_HEAD:$attestation_relative" > "$candidate"
        grep -Fq 'public static void invalidateFallbackBootState()' "$candidate"
        grep -Fq 'public static boolean isValidPatchLevel(String value)' "$candidate"
    fi

    backup="out/mist-framework-backups/AttestationUtils.$(date -u +%Y%m%dT%H%M%SZ).java"
    cp -p "$attestation_source" "$backup"
    cp "$candidate" "$attestation_source"
    rm -f "$candidate"
    trap - EXIT
    echo "Restored TrickyStore API compatibility; original backed up to $backup"
fi

echo "Applying MistOS lock-screen Settings key compatibility fix"
python3 .repo/local_manifests/tools/repair-mist-settings.py

echo "Preparing MistOS Settings UI helpers and matching framework APIs"
python3 .repo/local_manifests/tools/repair_mist_settings.py

echo "Preparing floral kernel and KernelSU Next"
git -C kernel/google/msm-4.14 submodule update --init --recursive

echo "Fetching original coral vendor Git LFS assets"
git -C vendor/google/coral lfs pull

echo "Validating Google Camera coral split APK payloads"
python3 vendor/google/coral/camera/tools/prepare_camera.py --check-hashes

echo "Checking GMS Git LFS objects, where applicable"
python3 .repo/local_manifests/repair-gms-lfs.py

echo "Checking and applying guarded native IR Face HAL framework fixes"
python3 device/google/coral/faceunlock/tools/apply_framework_fixes.py --check
python3 device/google/coral/faceunlock/tools/apply_framework_fixes.py --apply
python3 device/google/coral/faceunlock/tools/apply_framework_fixes.py --check

export WITH_GMS=true
export MISTOS_MAINTAINER=Hecker

# Android's envsetup.sh and the mistify/mist frontends expect ordinary
# interactive Bash options. With errexit + pipefail inherited, internal
# pipelines can return SIGPIPE (141) even though setup succeeded, and nounset
# trips on variables envsetup leaves unset. Strict mode stays on for the
# preparation above; from here every step's exit status is checked explicitly.
trap - ERR
set +e
set +u
set +o pipefail

echo "[MistOS] Sourcing Android environment"
source build/envsetup.sh
envsetup_status=$?
if ! declare -F mistify >/dev/null || ! declare -F mist >/dev/null; then
    echo "[MistOS] Environment initialization failed (envsetup exit ${envsetup_status}): mistify/mist not defined" >&2
    exit 1
fi
if (( envsetup_status != 0 )); then
    echo "[MistOS] Warning: envsetup returned ${envsetup_status}; required build functions loaded" >&2
fi

echo "[MistOS] Selecting coral ${mist_variant}"
mistify coral "$mist_variant"
selection_status=$?
if (( selection_status != 0 )); then
    echo "[MistOS] mistify coral failed (exit ${selection_status})" >&2
    exit "$selection_status"
fi
if [[ "${TARGET_PRODUCT:-}" != "lineage_coral" || "${TARGET_BUILD_VARIANT:-}" != "$mist_variant" ]]; then
    echo "[MistOS] Unexpected target after mistify: ${TARGET_PRODUCT:-<unset>}-${TARGET_BUILD_VARIANT:-<unset>} (wanted lineage_coral-${mist_variant})" >&2
    exit 1
fi

echo "[MistOS] Final Settings source repair and verification"
if ! python3 .repo/local_manifests/tools/repair-mist-settings.py; then
    echo "[MistOS] Lock-screen Settings repair failed" >&2
    exit 1
fi

mist_lock_src="packages/apps/Settings/Mistify/src/org/mist/settings/fragments/lockscreen/LockScreen.java"
if grep -Eq 'Settings\.(Secure\.(LOCK_SCREEN_STACKED_NOTIFICATIONS|LOCK_SCREEN_MOTO_COMPACT_NOTIFICATIONS)|System\.NOTIFICATION_ICONS_CENTER_ALIGNED)' "$mist_lock_src"; then
    echo "FATAL: MistOS Settings source still references missing framework symbols: $mist_lock_src" >&2
    exit 1
fi
if ! grep -n -A 4 -B 1 'mStackedNotifications = findPreference' "$mist_lock_src"; then
    echo "FATAL: expected lock-screen preference lookup not found in $mist_lock_src" >&2
    exit 1
fi
echo "VERIFIED: MistOS Settings source uses supported setting key strings"

echo "[MistOS] Starting ROM compilation (lineage_coral-${TARGET_RELEASE:-?}-${mist_variant})"
mist b
build_status=$?
if (( build_status != 0 )); then
    echo "[MistOS] ROM compilation failed (exit ${build_status})" >&2
    exit "$build_status"
fi
echo "[MistOS] Compilation command completed successfully"
echo "[MistOS] Output: ${ANDROID_PRODUCT_OUT:-out/target/product/coral}"
if [[ "$mist_variant" == "eng" ]]; then
    echo "[MistOS] ENG build is for boot debugging only. Never publish it."
fi
