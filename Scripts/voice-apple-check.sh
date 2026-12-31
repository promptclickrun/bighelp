#!/bin/bash
# Run one phase at a time in a disposable Bighelp checkout with packages already resolved.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin ]] || { echo "Requires Xcode on macOS" >&2; exit 1; }
phase=${1:-check}
if [[ $phase != check && ${BIGHELP_VOICE_LOCKED:-} != "$PPID" ]]; then
    # Acquire the same machine-wide lock as all Bighelp worktrees before the resource check.
    # Refuse a busy machine immediately instead of queuing behind another heavy build.
    if [[ -d ${BIGHELP_BUILD_LOCK:-/tmp/bighelp-build.lock} ]]; then
        echo "Another Bighelp build owns the machine lock. Skipping." >&2
        exit 1
    fi
    export BIGHELP_VOICE_LOCKED=$$
    exec Scripts/with-build-lock.sh Scripts/voice-apple-check.sh "$@"
fi
work=${VOICE_CHECK_DIR:-"$HOME/Library/Developer/BighelpVoiceChecks"}
mkdir -p "$work"
xcodebuild -version
xcodebuild -showsdks
xcrun simctl list runtimes available
uptime
df -h "$work"
memory_pressure -Q
xcrun simctl list devices booted
[[ $phase != check ]] || exit 0

# Stop before starting any build if another session may be using this machine.
free=$(df -Pk "$work" | awk 'END {print $4}')
load=$(sysctl -n vm.loadavg | awk '{print $2}')
cores=$(sysctl -n hw.logicalcpu)
available=$(memory_pressure -Q | awk '/free percentage/{print $NF+0}')
if ! awk -v disk="$free" -v load="$load" -v cores="$cores" -v mem="$available" \
    'BEGIN {exit !(load != "" && cores > 0 && disk > 30*1024*1024 && load < cores/2 && mem >= 25)}' ||
    pgrep -x 'xcodebuild|swift-frontend|rustc' >/dev/null ||
    xcrun simctl list devices booted | grep '(Booted)'; then
    echo "Busy Mac, low memory, under 30 GiB free or active simulator. Skipping." >&2
    exit 1
fi
scheme=Bighelp
args=(build CODE_SIGNING_ALLOWED=NO)
case "$phase" in
    ios) dest="generic/platform=iOS" ;;
    mac) scheme=BighelpMac; dest="platform=macOS" ;;
    catalyst) scheme=BighelpCatalyst; dest="platform=macOS,variant=Mac Catalyst" ;;
    vision) scheme=BighelpVision; dest="generic/platform=visionOS Simulator" ;;
    phone|duo|ipad)
        # Create a fresh simulator. Never erase, stop or reuse someone else's device.
        runtime=${2:?Supply the installed iOS runtime identifier}
        case "$phase" in
            phone) type=iPhone-17-Pro ;;
            duo) type=iPhone-Duo ;;
            ipad) type=iPad-Pro-13-inch-M5-12GB ;;
        esac
        id=$(xcrun simctl create "Bighelp Voice $phase $$" "com.apple.CoreSimulator.SimDeviceType.${3:-$type}" "$runtime")
        trap 'xcrun simctl shutdown "$id" 2>/dev/null || true; xcrun simctl delete "$id"' EXIT
        echo "Simulator $phase on $runtime ($id)"
        dest="platform=iOS Simulator,id=$id"
        args=(test -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1
              -only-testing:BighelpUITests/VoiceSettingsUITests/testOfflinePackAndInterimOptInAreReachableWithoutDownloading)
        if [[ $phase == phone ]]; then
            for suite in VoiceModelTests LocalVoiceTurnTests ChatReplyReaderTests StreamingReaderTests \
                DirectHermesVoiceClientTests OpenClawSpeechTests TeamCallTests OnDeviceVoiceSettingsTests \
                SimpleBotDefaultVoiceTests VoiceTurnCaptureTests AgentVoiceChoicesTests; do
                args+=("-only-testing:BighelpTests/$suite")
            done
            args+=(-only-testing:BighelpUITests/VoiceSettingsUITests/testHoldMusicAndThePhoneVoiceInVoiceSettings)
        elif [[ $phase == duo ]]; then
            args+=(-only-testing:BighelpUITests/DuoLayoutUITests/testCoverScreenStandsTheBarUpInTheSideColumn)
        else
            args+=(-only-testing:BighelpUITests/DuoLayoutUITests/testOpenScreenShowsTheListBesideTheChatInBothViews)
        fi ;;
    *) echo "Choose check, ios, mac, catalyst, vision, phone, duo or ipad" >&2; exit 2 ;;
esac
run="$work/$phase-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$run"
{
    sw_vers
    xcodebuild -version
    xcodebuild -showsdks
    xcrun simctl list runtimes available
    git rev-parse HEAD
    echo "Destination $dest"
    if [[ -n ${id:-} ]]; then echo "Runtime $runtime"; fi
} > "$run/environment.txt"
export TEST_RUNNER_BIGHELP_VOICE_EVIDENCE="$run"
export TEST_RUNNER_BIGHELP_DUO_EVIDENCE="$run"
export CARGO_BUILD_JOBS=1
nice -n 10 xcodebuild -project Bighelp.xcodeproj -scheme "$scheme" -configuration Debug \
    -destination "$dest" -derivedDataPath "$work/DerivedData" -jobs 1 \
    -disableAutomaticPackageResolution -skipPackageUpdates -resultBundlePath "$run/result.xcresult" \
    "${args[@]}" 2>&1 | tee "$run/build.log"
