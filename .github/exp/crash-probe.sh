#!/bin/bash
# TEMPORARY — fork-only probe. crash-probe.sh <P256K.xcframework> <iOS|tvOS> <crash|ctor|dyld>
# Builds a scratch consumer of the artifact with one injected crash, runs it on a simulator, and prints the
# result-bundle summary so the failure text Xcode 27.0 records can be compared with the verifier's fault list.
set -uo pipefail
XCF=$1 platform=$2 case=$3
case $platform in
iOS) sdk=iphonesimulator prefix=iPhone triple=arm64-apple-ios18.0-simulator dest='iOS Simulator' min='.iOS(.v18)' ;;
tvOS) sdk=appletvsimulator prefix='Apple TV' triple=arm64-apple-tvos18.0-simulator dest='tvOS Simulator' min='.tvOS(.v18)' ;;
esac
W=$(mktemp -d)/probe; mkdir -p "$W/Tests/T" "$W/Sources/Boom/include"; cd "$W" || exit 2
ln -s "$XCF" P256K.xcframework
boomdep='' boomtarget='' boomimport=''
case $case in
pass) body='_ = try P256K.Signing.PrivateKey()' ;;
crash) body='_ = try P256K.Signing.PrivateKey(); fatalError("artifact crash")' ;;
ctor | dyld)
    body='_ = try P256K.Signing.PrivateKey(); #expect(boom_value() == 1)'
    boomdep=', "Boom"' boomimport='import Boom'
    echo 'int boom_value(void);' >Sources/Boom/include/boom.h
    if [[ $case == ctor ]]; then
        printf '#include <stdlib.h>\n#include "boom.h"\n__attribute__((constructor)) static void boom_init(void) { abort(); }\nint boom_value(void) { return 1; }\n' >Sources/Boom/boom.c
        boomtarget='.target(name: "Boom"),'
    else
        L=$W/gone; mkdir -p "$L"
        printf 'int gone_value(void) { return 1; }\n' >"$L/gone.c"
        xcrun -sdk "$sdk" clang -target "$triple" -dynamiclib -install_name /nonexistent/libgone.dylib -o "$L/libgone.dylib" "$L/gone.c" || exit 2
        printf '#include "boom.h"\nint gone_value(void);\nint boom_value(void) { return gone_value(); }\n' >Sources/Boom/boom.c
        boomtarget=".target(name: \"Boom\", linkerSettings: [.unsafeFlags([\"-L$L\", \"-lgone\"])]),"
    fi
    ;;
esac
cat >Package.swift <<PKG
// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "probe", platforms: [$min],
  targets: [.binaryTarget(name: "P256K", path: "./P256K.xcframework"), $boomtarget
    .testTarget(name: "T", dependencies: ["P256K"$boomdep])])
PKG
printf 'import Testing\nimport P256K\n%s\n@Test func probe() throws { %s }\n' "$boomimport" "$body" >Tests/T/T.swift
sdkver=$(xcrun --sdk "$sdk" --show-sdk-version)
sim=$(xcrun simctl list devices available --json | jq -r --arg p "$platform" --arg v "$sdkver" --arg prefix "$prefix" '
    .devices | to_entries[] | select(.key | test("SimRuntime\\.\($p)-" + ($v | gsub("\\."; "-")) + "$"))
    | .value[] | select(.name | startswith($prefix)) | .udid' | head -1)
[[ -n $sim ]] || { echo "no $prefix on $platform $sdkver"; xcrun simctl list runtimes; exit 2; }
echo "probe: $platform $case on $sim (SDK $sdkver), $(xcodebuild -version | tr '\n' ' ')"
xcodebuild build-for-testing -scheme probe-Package -destination "platform=$dest,id=$sim" -derivedDataPath dd -quiet || exit 2
marker=$(mktemp); sleep 1
xcodebuild test-without-building -scheme probe-Package -destination "platform=$dest,id=$sim" -derivedDataPath dd \
    -resultBundlePath r.xcresult -collect-test-diagnostics never -quiet
echo "probe: xcodebuild exit $?"
xcrun xcresulttool get test-results summary --path r.xcresult --compact | jq '{result, passedTests, failedTests, testFailures}'
# Crash reports written during the run, host side and in the device's own log directory.
for f in $(find ~/Library/Logs/DiagnosticReports "$HOME/Library/Developer/CoreSimulator/Devices/$sim/data/Library/Logs/CrashReporter" \
    -newer "$marker" \( -name '*.ips' -o -name '*.crash' \) 2>/dev/null); do
    echo "probe: crash report $f"
    head -1 "$f" | jq -c '{app_name, name, bug_type}' 2>/dev/null
    tail -n +2 "$f" | jq -c '{procName, termination: (.termination | {namespace, indicator, code, reasons})}' 2>/dev/null
done
echo "probe: crash reports listed"
