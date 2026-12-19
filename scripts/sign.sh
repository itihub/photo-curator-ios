#!/bin/bash
# 只在独立的 GitHub macOS 临时 runner 上使用。签名材料不放在检出目录。
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}" "${BUNDLE_ID:?缺少 IOS_BUNDLE_ID}" "${TEAM_ID:?缺少 IOS_TEAM_ID}"
: "${P12_BASE64:?缺少 IOS_P12_BASE64}" "${P12_PASSWORD:?缺少 IOS_P12_PASSWORD}"
: "${PROFILE_BASE64:?缺少 IOS_PROFILE_BASE64}"
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ && "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || exit 2

work="$(mktemp -d "$RUNNER_TEMP/curator.XXXXXX")"
chain="$work/curator.keychain-db"
password="$(openssl rand -hex 24)"
profile=""
widget_profile=""
cleanup() {
  if [[ -n "$profile" ]]; then rm -f "$profile"; fi
  if [[ -n "$widget_profile" ]]; then rm -f "$widget_profile"; fi
  security delete-keychain "$chain" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

printf '%s' "$P12_BASE64" | base64 -D > "$work/distribution.p12"
printf '%s' "$PROFILE_BASE64" | base64 -D > "$work/profile.mobileprovision"
if [[ -n "${WIDGET_PROFILE_BASE64:-}" ]]; then
  printf '%s' "$WIDGET_PROFILE_BASE64" | base64 -D > "$work/widget.mobileprovision"
  security cms -D -i "$work/widget.mobileprovision" > "$work/widget.plist"
else
  echo "未配置扩展签名或已关闭扩展，打包主 App。"
fi
unset P12_BASE64 PROFILE_BASE64 WIDGET_PROFILE_BASE64
security cms -D -i "$work/profile.mobileprovision" > "$work/profile.plist"
# 从描述文件读取签名名称和 UUID，检查 Team、App ID、有效期和设备列表。
python3 - "$work" <<'PY'
import datetime, os, pathlib, plistlib, sys, uuid
root = pathlib.Path(sys.argv[1])
team, app = os.environ["TEAM_ID"], os.environ["BUNDLE_ID"]
profiles = {}
def validate(label, identifier):
    p = plistlib.loads((root / (label + ".plist")).read_bytes())
    ent = p["Entitlements"]
    if (team not in p["TeamIdentifier"] or ent["application-identifier"] != team + "." + identifier
            or ent.get("get-task-allow") or not p.get("ProvisionedDevices")
            or p["ExpirationDate"] <= datetime.datetime.utcnow()):
        sys.exit("需要有效的 Ad Hoc 描述文件，请核对团队和 App ID " + identifier)
    uid = str(uuid.UUID(p["UUID"])).upper()
    (root / (label + ".uuid")).write_text(uid)
    profiles[identifier] = uid
    return set(p["ProvisionedDevices"])
devices = validate("profile", app)
if (root / "widget.plist").exists():
    if not devices.issubset(validate("widget", app + ".Progress")):
        sys.exit("Widget 描述文件必须覆盖主应用的全部测试设备")
with (root / "options.plist").open("wb") as out:
    plistlib.dump(dict(method="release-testing", teamID=team, signingStyle="manual",
                      signingCertificate="Apple Distribution", destination="export",
                      provisioningProfiles=profiles), out)
PY
uuid="$(cat "$work/profile.uuid")"
directory="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$directory"
test ! -e "$directory/$uuid.mobileprovision"
profile="$directory/$uuid.mobileprovision"
cp "$work/profile.mobileprovision" "$profile"
widget_uuid=""
if [[ -e "$work/widget.uuid" ]]; then
  widget_uuid="$(cat "$work/widget.uuid")"
  test ! -e "$directory/$widget_uuid.mobileprovision"
  widget_profile="$directory/$widget_uuid.mobileprovision"
  cp "$work/widget.mobileprovision" "$widget_profile"
fi
security create-keychain -p "$password" "$chain"
security set-keychain-settings -lut 1800 "$chain"
security unlock-keychain -p "$password" "$chain"
security import "$work/distribution.p12" -k "$chain" -P "$P12_PASSWORD" -T /usr/bin/codesign
unset P12_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$chain" >/dev/null
security list-keychains -d user -s "$chain" "$HOME/Library/Keychains/login.keychain-db"

xcodebuild -project PhotoCurator.xcodeproj -scheme PhotoCurator \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$work/PhotoCurator.xcarchive" \
  CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER}" CURATOR_BUNDLE_ID="$BUNDLE_ID" \
  DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution" \
  CURATOR_APP_PROFILE="$uuid" CURATOR_WIDGET_PROFILE="$widget_uuid" archive
xcodebuild -exportArchive -archivePath "$work/PhotoCurator.xcarchive" \
  -exportOptionsPlist "$work/options.plist" -exportPath "$work/export"
mkdir -p output
cp "$work/export/PhotoCurator.ipa" output/PhotoCurator-AdHoc.ipa
unzip -q output/PhotoCurator-AdHoc.ipa -d "$work/check"
app="$work/check/Payload/PhotoCurator.app"
test -s "$app/embedded.mobileprovision"
if [[ -n "$widget_uuid" ]]; then
  test -s "$app/PlugIns/ProgressExtension.appex/embedded.mobileprovision"
else
  test ! -d "$app/PlugIns/ProgressExtension.appex"
fi
codesign --verify --deep --strict "$app"
