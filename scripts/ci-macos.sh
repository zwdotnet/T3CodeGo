#!/usr/bin/env bash
# 在独立检出的仓库根目录执行。每个任务使用独立的构建目录和证据目录。
set -euo pipefail
lane="${1:-}"
case "$lane" in
    device|iphone|ipad) ;;
    *) echo '用法: bash scripts/ci-macos.sh device|iphone|ipad' >&2; exit 2 ;;
esac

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
} 2>&1 | tee "$logs/tools.log"

logged() {
    local log="$logs/$1.log"
    shift
    "$@" 2>&1 | tee "$log"
    if grep -Ei '\.swift:[0-9]+(:[0-9]+)?: warning:|^(swift(c|-frontend|-driver)?|<unknown>):.*warning:' "$log"; then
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
    for config in debug release; do
        logged "spm-$config" swift test --package-path Packages/T3ClientCore \
            --configuration "$config" -Xswiftc -warnings-as-errors
        grep -Eq 'Executed (1[7-9]|[2-9][0-9]|[1-9][0-9]{2,}) tests, with 0 failures' "$logs/spm-$config.log"
        if grep -E '(^|: )warning:' "$logs/spm-$config.log"; then exit 1; fi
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
    assert not any('_CodeSignature/' in f or '.xctest/' in f or
                   f.lower().endswith(('.mobileprovision', '.js', '.wasm', '.onnx', 'v2-send-command.json',
                                       'v2-thread-bounded-snapshot.json', 'dispatch-text.json',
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
    exit 0
fi

xcodebuild "${project[@]}" -showdestinations > "$logs/destinations.log" 2>&1
xcrun simctl list devices available -j > "$logs/devices.json"
# 取当前 Xcode 能运行且与任务设备类别一致的模拟器，缺少任一设备即失败。
python3 - "$lane" "$logs" <<'PY' | tee "$logs/simulator.log"
import json
from pathlib import Path
import re
import sys

lane, logs = sys.argv[1], Path(sys.argv[2])
destinations = (logs / 'destinations.log').read_text().split('Ineligible destinations')[0]
choices = []
for runtime, devices in json.loads((logs / 'devices.json').read_text())['devices'].items():
    if '.iOS-' not in runtime:
        continue
    version = tuple(map(int, re.findall(r'\d+', runtime)))
    for device in devices:
        name = device['name']
        if name.lower().startswith(lane) and device['isAvailable'] and device['udid'] in destinations:
            preferred = name in ('iPhone 16', 'iPad Air 11-inch (M3)')
            choices.append((version, preferred, device['udid'], name, runtime))
if not choices:
    raise SystemExit('No eligible ' + lane + ' simulator')
_, _, udid, name, runtime = max(choices)
print(udid, name, runtime)
PY
udid=$(cut -d ' ' -f 1 "$logs/simulator.log")
xcrun simctl bootstatus "$udid" -b
appearance=light
if [[ "$lane" == iphone ]]; then appearance=dark; fi
xcrun simctl ui "$udid" appearance "$appearance"
xcrun simctl ui "$udid" content_size large
echo "appearance=$appearance content_size=large" | tee -a "$logs/simulator.log"

for suite in T3CodeGoTests T3CodeGoUITests; do
    result="$logs/$suite.xcresult"
    logged "$suite" xcodebuild "${project[@]}" -configuration Debug -sdk iphonesimulator \
        -destination "platform=iOS Simulator,id=$udid" -resultBundlePath "$result" \
        -parallel-testing-enabled NO -only-testing:"$suite" -test-timeouts-enabled YES \
        -default-test-execution-time-allowance 120 ONLY_ACTIVE_ARCH=YES \
        ENABLE_TESTABILITY=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
    xcrun xcresulttool get test-results summary --path "$result" > "$logs/$suite.json"
    python3 - "$logs/$suite.json" "$suite" <<'PY'
import json
from pathlib import Path
import sys

summary = json.loads(Path(sys.argv[1]).read_text())
expected = 25 if sys.argv[2] == 'T3CodeGoTests' else 3
assert summary['passedTests'] >= expected, summary
assert summary['failedTests'] == 0 and summary['skippedTests'] == 0, summary
PY
done

xcrun xcresulttool export attachments --path "$logs/T3CodeGoUITests.xcresult" --output-path "$logs/screenshots"
python3 - "$lane" "$logs" <<'PY'
import math
from pathlib import Path
import re
import sys

lane, logs = sys.argv[1], Path(sys.argv[2])
text = (logs / 'T3CodeGoUITests.log').read_text()
assert 'T04_DEVICE ' + lane in text, 'Simulator idiom mismatch or missing device log'
assert len(list((logs / 'screenshots').rglob('*.png'))) >= 3, 'Missing UI attachments'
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
