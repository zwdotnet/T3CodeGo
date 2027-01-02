#!/usr/bin/env bash
# 在独立检出的仓库根目录执行。每个任务使用独立的构建目录和证据目录。
set -euo pipefail
lane="${1:-}"
case "$lane" in
    device|iphone|ipad) ;;
    *) echo '用法: bash scripts/ci-macos.sh device|iphone|ipad' >&2; exit 2 ;;
esac

candidate=${CANDIDATE_ONLY:-false}
focus=${CANDIDATE_CASE:-}
if [[ "$candidate" == true ]]; then
    if [[ "$focus" == attention-ui ]]; then
        if [[ "$lane" == device ]]; then focus=build; else focus=testCandidateQueuedAttachments; fi
    fi
    if [[ "$focus" == tools-ui ]]; then
        if [[ "$lane" == device ]]; then focus=build; else focus=testCandidateDeveloperTools; fi
    fi
    if [[ "$focus" == attention && "$lane" != device ]]; then focus=testCandidateAttention; fi
    if [[ "$focus" == media && "$lane" != device ]]; then focus=testCandidateMedia; fi
    if [[ "$focus" == chat-ui ]]; then
        # 包用例已通过，底座或宿主单独修复时只构建设备并采集会话截图。
        if [[ "$lane" == device ]]; then focus=build; else focus=chat; fi
    fi
    if [[ "$lane" == device && ( "$focus" == panels || "$focus" == layout ) ]]; then focus=build; fi
    if [[ "${CHAT_ONLY:-false}" == true || "${DELIVERY_ONLY:-false}" == true || "${INTERACTION_ONLY:-false}" == true ]]; then
        echo '候选定点验证须单独选择' >&2
        exit 2
    fi
    case "$lane:$focus" in
        *:|*:fixes|*:chat|*:layout|device:build|device:attention|device:media|device:test*|iphone:storage|iphone:ui|ipad:ui|iphone:panels|ipad:panels|iphone:test*|ipad:test*) ;;
        *) echo '定点复验的任务和用例不匹配' >&2; exit 2 ;;
    esac
    if [[ "$focus" == test* ]]; then [[ "$focus" =~ ^test[A-Za-z0-9_]+$ ]]; fi
fi

mkdir -p build/evidence
work=$(mktemp -d "$PWD/build/$lane.XXXXXXXX")
logs=$(mktemp -d "$PWD/build/evidence/$lane.XXXXXXXX")
{
    git rev-parse HEAD
    sw_vers
    uname -m
    xcodebuild -version
    xcodebuild -showsdks
    xcodegen --version
    swift --version
    python3 --version
} > "$logs/tools.log" 2>&1

logged() {
    local log="$logs/$1.log"
    shift
    "$@" > "$log" 2>&1
    if grep -Eiq '\.swift:[0-9]+(:[0-9]+)?: warning:|^(swift(c|-frontend|-driver)?|<unknown>):.*warning:' "$log"; then
        echo "::error::Swift warning in $log"
        exit 1
    fi
}

logged generate xcodegen generate
logged baseline python3 scripts/verify-baseline.py --project
cp T3CodeGo.xcodeproj/project.pbxproj T3CodeGo.xcodeproj/xcshareddata/xcschemes/T3CodeGo.xcscheme "$logs/"
project=(-project T3CodeGo.xcodeproj -scheme T3CodeGo -derivedDataPath "$work/DerivedData")
logged packages xcodebuild "${project[@]}" -resolvePackageDependencies
logged targets xcodebuild -project T3CodeGo.xcodeproj -list

if [[ "$lane" == device ]]; then
    configs=(debug release)
    package_test=(swift test --package-path Packages/T3ClientCore -Xswiftc -warnings-as-errors)
    expected='(1[7-9]|[2-9][0-9]|[1-9][0-9]{2,})'
    if [[ "$candidate" == true ]]; then
        configs=(release)
        if [[ "$focus" == build ]]; then
            configs=(skip)
        elif [[ "$focus" == fixes ]]; then
            package_test+=(--filter 'ThreadLinkTests|M2RegressionTests|M4Tests|M6Tests|ChatPresentationTests|DeveloperToolsTests|CodeReviewTests|NotificationTests|LiveWorkspaceTests/testNetworkRestored|M5Tests/test(RejectedWrite|ToolDenials)')
            expected=44
        elif [[ "$focus" == testCandidateDeveloperTools ]]; then
            package_test+=(--filter DeveloperToolsTests)
            expected=9
        elif [[ "$focus" == testCandidateCodeReview ]]; then
            package_test+=(--filter CodeReviewTests)
            expected=8
        elif [[ "$focus" == testCandidateNotifications ]]; then
            package_test+=(--filter NotificationTests)
            expected=2
        elif [[ "$focus" == testCandidateSidebarActivity ]]; then
            package_test+=(--filter 'ConversationActivityTests/test(Attention|Projects)')
            expected=2
        elif [[ "$focus" == attention ]]; then
            package_test+=(--filter ConversationActivityTests)
            expected=6
        elif [[ "$focus" == media ]]; then
            package_test+=(--filter MediaAccessTests)
            expected=3
        elif [[ "$focus" == chat ]]; then
            package_test+=(--filter ChatPresentationTests)
            expected=4
        elif [[ -n "$focus" ]]; then
            package_test+=(--filter "M6Tests/$focus$")
            expected=1
        else
            package_test+=(--filter M6Tests)
            expected=4
        fi
    elif [[ "${INTERACTION_ONLY:-false}" == true ]]; then
        configs=(release)
        package_test+=(--filter M4Tests)
        expected=6
    elif [[ "${DELIVERY_ONLY:-false}" == true ]]; then
        configs=(release)
        if [[ -n "${DELIVERY_CASE:-}" ]]; then
            [[ "$DELIVERY_CASE" =~ ^test[A-Za-z0-9_]+$ ]]
            package_test+=(--filter "M3Tests/$DELIVERY_CASE$")
            expected=1
        else
            package_test+=(--filter M3Tests)
            expected='([3-9]|[1-9][0-9]+)'
        fi
    fi
    for config in "${configs[@]}"; do
        if [[ "$config" == skip ]]; then continue; fi
        logged "spm-$config" "${package_test[@]}" --configuration "$config"
        grep -Eq "Executed $expected tests?, with 0 failures" "$logs/spm-$config.log"
        if grep -Eq '(^|: )warning:' "$logs/spm-$config.log"; then exit 1; fi
    done
    for config in Debug Release; do
        logged "device-$config" xcodebuild "${project[@]}" -configuration "$config" \
            -sdk iphoneos -destination 'generic/platform=iOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
            SWIFT_TREAT_WARNINGS_AS_ERRORS=YES CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
            CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
    done

    name=T3CodeGo-iOS15-TrollStore.ipa
    app="$work/Payload/T3CodeGo.app"
    mkdir -p "$work/Payload"
    ditto "$work/DerivedData/Build/Products/Release-iphoneos/T3CodeGo.app" "$app"
    if codesign -d "$app" 2>/dev/null; then codesign --remove-signature "$app"; fi
    if codesign -d "$app/T3CodeGo" 2>/dev/null; then echo '设备程序带有签名' >&2; exit 1; fi
    [[ "$(lipo -archs "$app/T3CodeGo")" == arm64 ]]
    otool -L "$app/T3CodeGo" | tee "$logs/dependencies.log"
    xcrun vtool -show-build "$app/T3CodeGo" | tee "$logs/macho.log"
    grep -Eq 'minos[[:space:]]+15\.0([[:space:]]|$)' "$logs/macho.log"
    (cd "$work" && zip -qry "$name" Payload)
    python3 - "$work/$name" <<'PY' | tee "$logs/ipa.log"
from pathlib import Path
import plistlib
import sys
import zipfile

ipa = Path(sys.argv[1])
with zipfile.ZipFile(ipa) as archive:
    assert archive.testzip() is None
    files = archive.namelist()
    prefix = 'Payload/T3CodeGo.app/'
    assert prefix + 'T3CodeGo' in files and prefix + 'Assets.car' in files
    assert b'T3GO_CAPTURE_SCENE' not in archive.read(prefix + 'T3CodeGo')
    assert not any(Path(f).name.startswith('v2-') and f.endswith('.json') for f in files)
    assert not any('_CodeSignature/' in f or '.xctest/' in f or
                   f.lower().endswith(('.mobileprovision', '.js', '.wasm', '.onnx', 'current-v2.json', 'dispatch-text.json',
                                       'subscribe-thread.json')) for f in files)
    info = plistlib.loads(archive.read(prefix + 'Info.plist'))
    assert info['CFBundleIdentifier'] == 'dev.t3codego.app'
    assert info['CFBundleExecutable'] == info['CFBundleDisplayName'] == 'T3CodeGo'
    assert info['MinimumOSVersion'] == '15.0'
    assert sorted(info['UIDeviceFamily']) == [1, 2]
    assert info['CFBundleSupportedPlatforms'] == ['iPhoneOS']
    for key in ('CFBundleIdentifier', 'CFBundleShortVersionString', 'CFBundleVersion', 'MinimumOSVersion', 'UIDeviceFamily'):
        assert info[key] and '$(' not in str(info[key])
        print(key, info[key])
    print('bytes', ipa.stat().st_size)
PY
    cp "$work/$name" build/
    (cd build && shasum -a 256 "$name" | tee "$name.sha256" && shasum -a 256 -c "$name.sha256")
    cp "build/$name.sha256" "$logs/"
    if [[ "$candidate" == true ]]; then python3 scripts/verify-candidate.py "$lane" "$logs" "$focus"; fi
    exit 0
fi

suites=(T3CodeGoTests T3CodeGoUITests)
methods=all
if [[ "${CHAT_ONLY:-false}" == true ]]; then suites=(T3CodeGoUITests); methods=testChatPreview; fi
if [[ "${DELIVERY_ONLY:-false}" == true || "${INTERACTION_ONLY:-false}" == true ]]; then suites=(T3CodeGoTests); methods=; fi
if [[ "$candidate" == true ]]; then
    if [[ "$lane" == ipad || "$focus" == ui || "$focus" == layout || "$focus" == chat || "$focus" == panels || "$focus" == testCandidate* || "$focus" == testChatPreview || "$focus" == testSubagentThreadLink ]]; then
        suites=(T3CodeGoUITests)
    elif [[ -n "$focus" && "$focus" != fixes ]]; then
        suites=(T3CodeGoTests)
    fi
    if [[ "${suites[*]}" != *T3CodeGoUITests* ]]; then
        methods=
    elif [[ "$focus" == test* ]]; then
        methods="$focus"
    else
        methods=$(python3 scripts/verify-candidate.py "$lane" --methods "$focus")
    fi
fi

selected_ui() { [[ "$methods" == all ]] || grep -Fxq "$1" <<< "$methods"; }
simulator_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
xcrun simctl list devices available -j > "$logs/devices.json"
# 冷启动时 Xcode 可能只列出通用占位项。先从 CoreSimulator 选择与 SDK 对应的运行时。
python3 - "$lane" "$logs" "$simulator_sdk" <<'PY' | tee "$logs/simulator.log"
import json
from pathlib import Path
import sys

lane, logs, sdk = sys.argv[1:]
runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-' + sdk.replace('.', '-')
devices = json.loads((Path(logs) / 'devices.json').read_text())['devices'].get(runtime, [])
choices = [d for d in devices if d['isAvailable'] and d['name'].lower().startswith(lane)]
if not choices:
    raise SystemExit(f'No available {lane} simulator for {runtime}')
preferred = 'iPhone 16' if lane == 'iphone' else 'iPad Air 11-inch (M3)'
device = next((d for d in choices if d['name'] == preferred), choices[0])
print(device['deviceTypeIdentifier'], runtime, device['name'])
PY
read -r device_type runtime device_name < "$logs/simulator.log"
udid=$(xcrun simctl create "T3CodeGo-$lane-$(uuidgen)" "$device_type" "$runtime")
cleanup_simulator() {
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" || true
    if [[ -n "${keyboard_before:-}" ]]; then
        defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool "$keyboard_before"
    elif [[ "${keyboard_before+set}" == set ]]; then
        defaults delete com.apple.iphonesimulator ConnectHardwareKeyboard || true
    fi
}
trap cleanup_simulator EXIT
echo "$udid $device_name" >> "$logs/simulator.log"
if [[ "$lane" == ipad ]] && selected_ui testCandidateKeyboard; then
    keyboard_before=$(defaults read com.apple.iphonesimulator ConnectHardwareKeyboard 2>/dev/null || true)
    defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false
fi
xcrun simctl bootstatus "$udid" -b
if [[ "$lane" == iphone ]] && selected_ui testCandidateQueuedAttachments; then
    assets=T3CodeGo/Resources/Assets.xcassets
    xcrun simctl addmedia "$udid" "$assets/AppMark.imageset/AppMark.png" "$assets/AppIcon.appiconset/Icon-60@3x.png"
fi
xcodebuild "${project[@]}" -showdestinations > "$logs/destinations.log" 2>&1
appearance=light
if [[ "$lane" == iphone ]]; then appearance=dark; fi
xcrun simctl ui "$udid" appearance "$appearance"
xcrun simctl ui "$udid" content_size large
echo "appearance=$appearance content_size=large" | tee -a "$logs/simulator.log"

sample_workspace_launch() {
    # XCTest 在模拟器无法返回 spindump。只对当前模拟器的工作区单项采样一次。
    local pid
    until pid=$(pgrep -nf "/CoreSimulator/Devices/$udid/.*/T3CodeGo[.]app/T3CodeGo( |$)"); do
        sleep 2
    done
    sleep 10
    /usr/bin/sample "$pid" 15 50 -file "$logs/workspace-launch.log"
}

sample_ui_stall() {
    # XCTest 报告主循环未响应时才取一次实际进程栈，跳过正常运行的页面。
    local pid
    until grep -q 'App event loop idle notification not received' "$logs/T3CodeGoUITests.log" 2>/dev/null; do
        sleep 3
    done
    pid=$(pgrep -nf "/CoreSimulator/Devices/$udid/.*/T3CodeGo[.]app/T3CodeGo( |$)") || return 0
    /usr/bin/sample "$pid" 5 50 -file "$logs/ui-stall.log"
}

collect_candidate() {
    if [[ -n "${motion_recorder:-}" ]]; then
        kill -INT "$motion_recorder" 2>/dev/null || true
        wait "$motion_recorder" || true
    fi
    if [[ -n "${launch_sampler:-}" ]]; then
        kill "$launch_sampler" 2>/dev/null || true
        wait "$launch_sampler" 2>/dev/null || true
    fi
    if [[ -d "$logs/T3CodeGoUITests.xcresult" ]]; then
        xcrun xcresulttool export attachments --path "$logs/T3CodeGoUITests.xcresult" --output-path "$logs/screenshots"
    elif [[ "$#" -gt 0 ]]; then
        return
    fi
    python3 scripts/verify-candidate.py "$lane" "$logs" "$focus"
}

if [[ "$candidate" == true ]]; then
    # 任一用例中断时也先取回已经生成的截图，复验只选失败项。
    trap 'collect_candidate interrupted || true; cleanup_simulator' EXIT
    if [[ "${GITHUB_ACTIONS:-}" == true && "$lane" == ipad && ( "$focus" == testCandidateWorkspace || "$focus" == testCandidateQueuedAttachments ) ]]; then
        sample_workspace_launch &
        launch_sampler=$!
    elif [[ "${GITHUB_ACTIONS:-}" == true && ( "$focus" == panels || "$focus" == testCandidate* ) ]]; then
        sample_ui_stall &
        launch_sampler=$!
    fi
fi
for suite in "${suites[@]}"; do
    selected="$suite"
    if [[ "$suite" == T3CodeGoUITests ]]; then
        if [[ "${CHAT_ONLY:-false}" == true ]]; then selected="$suite/T3CodeGoUITests/testChatPreview"; fi
        # 候选任务每次使用干净的模拟器，首次启动时只在复制动作之后访问系统剪贴板。
        if [[ "$candidate" != true ]]; then printf 'T3CodeGo-CI' | xcrun simctl pbcopy "$udid"; fi
    fi
    selections=(-only-testing:"$selected")
    if [[ "$candidate" == true ]]; then
        if [[ "$focus" == test* ]]; then
            selected="single-$focus"
            group=CandidateStorageTests
            if [[ "$suite" == T3CodeGoUITests ]]; then group=T3CodeGoUITests; fi
            selections=(-only-testing:"$suite/$group/$focus")
            if [[ "$focus" == testCandidateNotifications && "$lane" == iphone ]]; then
                selections+=(-only-testing:T3CodeGoTests/InteractionTests/testNotificationChoicesRequireUnlockAndSubmitOnlyOnce)
            fi
        elif [[ "$suite" == T3CodeGoTests && "$focus" == fixes ]]; then
            selected=candidate-fixes
            selections=(-only-testing:T3CodeGoTests/CandidateStorageTests -only-testing:T3CodeGoTests/InteractionTests)
        elif [[ "$suite" == T3CodeGoTests ]]; then
            selected=candidate-storage
            selections=(-only-testing:T3CodeGoTests/CandidateStorageTests/testPreviousOutboxKeepsDraftIDsAndDispatchModesAcrossUpgrade
                        -only-testing:T3CodeGoTests/CandidateStorageTests/testNewThreadAndAttachmentIdentitiesSurviveInterruption
                        -only-testing:T3CodeGoTests/ComposerInputTests/testNativeMultilineHeightAndTextAfterWidthChange)
        else
            selected="candidate-ui-$lane"
            if [[ "$focus" == panels || ( "$lane" == ipad && ( "$focus" == chat || "$focus" == layout ) ) ]]; then selected="candidate-panels-$lane"; fi
            if [[ "$focus" == fixes ]]; then selected="candidate-panels-$lane"; fi
            selections=()
            while IFS= read -r method; do
                selections+=(-only-testing:"$suite/$suite/$method")
            done <<< "$methods"
        fi
    elif [[ "${INTERACTION_ONLY:-false}" == true ]]; then
        selected="interactions"
        selections=(-only-testing:T3CodeGoTests/InteractionTests)
    elif [[ "${DELIVERY_ONLY:-false}" == true ]]; then
        selected="delivery-$lane"
        selections=(-only-testing:T3CodeGoTests/ComposerInputTests)
        if [[ "$lane" == iphone ]]; then selections+=(-only-testing:T3CodeGoTests/DeliveryTests); fi
    fi
    result="$logs/$suite.xcresult"
    if [[ "$candidate" == true && "$lane" == iphone && "$suite" == T3CodeGoUITests && "$focus" != testCandidatePairingAndOffline ]]; then
        # 复用本次定点手势，保留文字与气泡的逐帧相对位置。
        xcrun simctl io "$udid" recordVideo --codec=h264 "$logs/drawer.mp4" > "$logs/video.log" 2>&1 &
        motion_recorder=$!
    fi
    logged "$suite" xcodebuild "${project[@]}" -configuration Debug -sdk iphonesimulator \
        -destination "platform=iOS Simulator,id=$udid" -destination-timeout 120 -resultBundlePath "$result" \
        -parallel-testing-enabled NO "${selections[@]}" -test-timeouts-enabled YES \
        -default-test-execution-time-allowance 120 ONLY_ACTIVE_ARCH=YES \
        ENABLE_TESTABILITY=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
    xcrun xcresulttool get test-results summary --path "$result" > "$logs/$suite.json"
    python3 - "$logs/$suite.json" "$selected" "$udid" "${#selections[@]}" <<'PY'
import json
from pathlib import Path
import subprocess
import sys
from textwrap import dedent

summary = json.loads(Path(sys.argv[1]).read_text())
selection = sys.argv[2]
expected = int(sys.argv[4]) if selection.startswith(('single-', 'candidate-ui-', 'candidate-panels-')) else {
    'T3CodeGoTests': 25, 'T3CodeGoUITests': 3, 'T3CodeGoUITests/T3CodeGoUITests/testChatPreview': 1,
    'delivery-iphone': 6, 'delivery-ipad': 1, 'interactions': 5,
    'candidate-storage': 3, 'candidate-fixes': 13
}[selection]
assert summary['passedTests'] >= expected, summary
assert summary['failedTests'] == 0 and summary['skippedTests'] == 0, summary
if selection.startswith(('T3CodeGoUITests', 'candidate-ui-')) or selection == 'single-testChatPreview':
    copied = subprocess.check_output(['xcrun', 'simctl', 'pbpaste', sys.argv[3]], text=True)
    preview = Path('T3CodeGo/Views/Chat/PreviewConversation.swift').read_text(encoding='utf-8')
    snippet = dedent(preview.split('```swift\n', 1)[1].split('```', 1)[0]).rstrip('\n')
    assert snippet and copied.rstrip('\n') == snippet, 'Preview code did not reach the simulator pasteboard'
    print('T04_CODE_COPY verified')
PY
done

if [[ "$candidate" == true ]]; then
    trap cleanup_simulator EXIT
    collect_candidate
    if [[ ! -d "$logs/screenshots" || "$focus" == fixes || "$focus" == panels || ( "$lane" == ipad && ( "$focus" == chat || "$focus" == layout ) ) || ( "$focus" == test* && "$focus" != testChatPreview ) ]]; then exit 0; fi
fi
if [[ "${INTERACTION_ONLY:-false}" == true ]]; then exit 0; fi
if [[ "${DELIVERY_ONLY:-false}" == true ]]; then
    grep -F "M3_INPUT $lane " "$logs/T3CodeGoTests.log"
    exit 0
fi

if [[ "$candidate" != true ]]; then
    xcrun xcresulttool export attachments --path "$logs/T3CodeGoUITests.xcresult" --output-path "$logs/screenshots"
fi
python3 - "$lane" "$logs" "${CHAT_ONLY:-false}" "$candidate" <<'PY'
import math
from pathlib import Path
import re
import sys

lane, logs = sys.argv[1], Path(sys.argv[2])
text = (logs / 'T3CodeGoUITests.log').read_text()
assert 'T04_DEVICE ' + lane in text, 'Simulator idiom mismatch or missing device log'
required = 2 if 'true' in sys.argv[3:] else 3
assert len(list((logs / 'screenshots').rglob('*.png'))) >= required, 'Missing UI attachments'
if lane == 'iphone':
    for prefix in ('', 'LONG_CHAT_'):
        for action in ('TOGGLE', 'COLLAPSE'):
            key = prefix + 'PROCESS_' + action + '_Y'
            pattern = (r'(?<!\w)' + key + r' before=(\S+) after=(\S+) delta=(\S+) bodyDelta=(\S+)'
                       r' bodyBefore=(\S+) bodyAfter=(\S+)')
            samples = re.findall(pattern, text)
            assert samples, key
            for sample in samples:
                before, after, delta, body_delta, body_before, body_after = map(float, sample)
                assert math.isfinite(before) and math.isfinite(body_before), key
                assert before == after and body_before == body_after and delta == body_delta == 0, key
PY
