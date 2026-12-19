#!/bin/bash
set -euo pipefail
: "${BUNDLE_ID:=com.example.PhotoCurator}"
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || exit 2
xcodebuild -project PhotoCurator.xcodeproj -scheme PhotoCurator \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/build/unsigned" \
  CURATOR_BUNDLE_ID="$BUNDLE_ID" CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 必须是 iphoneos 产物。模拟器二进制无法用于真机重签。
app="build/unsigned/Build/Products/Release-iphoneos/PhotoCurator.app"
test -x "$app/PhotoCurator"
if [[ "${WITH_WIDGET:-yes}" != no ]]; then
  test -x "$app/PlugIns/ProgressExtension.appex/ProgressExtension"
fi
mkdir -p output
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/PhotoCurator.app"
ditto -c -k --keepParent "$stage/Payload" output/PhotoCurator-unsigned.ipa
unzip -tq output/PhotoCurator-unsigned.ipa
unzip -Z1 output/PhotoCurator-unsigned.ipa | grep -Fx 'Payload/PhotoCurator.app/PhotoCurator'
