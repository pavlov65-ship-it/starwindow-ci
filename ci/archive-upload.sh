#!/bin/bash
# Starwindow -> TestFlight (copied from duo-ci 2026-12-08, now independent). Usage: ci/archive-upload.sh signing|archive|upload|cleanup
# Runs on a public repo: never add `set -x`, never print secrets, never upload anything from $WORK as an artifact.
# The app source (private repo) has no Xcode project: one is generated here with xcodegen from app/Starwindow.
set -euo pipefail

APP=Starwindow
BUNDLE=com.yaropvlv.starwindow
WBUNDLE=com.yaropvlv.starwindow.widgets     # widget extension (app/Starwindow/Widgets); its profile comes from asc-profiles.py too
GROUP=group.com.yaropvlv.starwindow         # App Group: widget reads the app's photo + favorites (assigned in the portal 2026-12-09)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/app/$APP"
BUILD="$ROOT/build/tf"
WORK="${RUNNER_TEMP:?}/tf-signing"
KEYCHAIN="$WORK/tf.keychain-db"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
PB=/usr/libexec/PlistBuddy

need() { for v in "$@"; do [ -n "${!v:-}" ] || { echo "missing secret $v" >&2; exit 1; }; done; }

signing() {
  umask 077
  need DIST_P12_BASE64 DIST_P12_PASSWORD
  mkdir -p "$WORK/profiles" "$PROFILES"
  printf '%s' "$DIST_P12_BASE64" | base64 -D > "$WORK/dist.p12"
  local kp; kp="$(openssl rand -hex 24)"
  security create-keychain -p "$kp" "$KEYCHAIN"
  security set-keychain-settings -lut 3600 "$KEYCHAIN"
  security unlock-keychain -p "$kp" "$KEYCHAIN"
  security import "$WORK/dist.p12" -k "$KEYCHAIN" -P "$DIST_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k "$kp" "$KEYCHAIN" >/dev/null
  # shellcheck disable=SC2046
  security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
  rm -f "$WORK/dist.p12"
  # Profiles for the app and the widget extension from the App Store Connect API (ci/asc-profiles.py);
  # without the API key, the stored app profile and no widget extension.
  if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -n "${ASC_API_KEY_P8:-}" ] \
     && python3 -I "$ROOT/ci/asc-profiles.py" "$WORK/profiles" "$BUNDLE" "$WBUNDLE"; then
    echo "profiles: App Store Connect API (app + widgets)"
  else
    need PROFILE_BASE64
    rm -f "$WORK/profiles/"*
    printf '%s' "$PROFILE_BASE64" | base64 -D > "$WORK/profiles/$BUNDLE.mobileprovision"
    echo "profiles: stored app profile only (the build leaves the widget extension out)"
  fi
  local f uuid
  for f in "$WORK/profiles/"*.mobileprovision; do
    security cms -D -i "$f" > "${f%.mobileprovision}.plist" 2>/dev/null
    uuid="$($PB -c 'Print :UUID' "${f%.mobileprovision}.plist")"
    cp "$f" "$PROFILES/$uuid.mobileprovision"
  done
  security find-identity -v -p codesigning "$KEYCHAIN" | grep -c "Apple Distribution" >/dev/null \
    || { echo "no valid Apple Distribution identity in the keychain" >&2; exit 1; }
  echo "signing material installed"
}

icon() { # $1 = asset catalog to create. The app's own icon wins; otherwise a placeholder cut from the watch lid render.
  if [ -d "$SRC/Assets.xcassets/AppIcon.appiconset" ]; then cp -R "$SRC/Assets.xcassets" "$1"; echo "icon: app asset catalog"; return; fi
  local set="$1/AppIcon.appiconset" from
  mkdir -p "$set"
  if [ -f "$SRC/AppIcon.png" ]; then
    sips -s format png -z 1024 1024 "$SRC/AppIcon.png" --out "$set/icon.png" >/dev/null; echo "icon: app AppIcon.png"
  else
    from="$SRC/Resources/b4_cover.jpg"
    [ -f "$from" ] || from="$(find "$SRC/Resources" -maxdepth 1 -name '*.jpg' | sort | head -n 1)"
    [ -f "$from" ] || { echo "no image for the app icon" >&2; exit 1; }
    sips -s format png -c 1160 1160 "$from" --out "$WORK/icon-crop.png" >/dev/null
    sips -z 1024 1024 "$WORK/icon-crop.png" --out "$set/icon.png" >/dev/null; echo "icon: placeholder"
  fi
  printf '{"info":{"author":"xcode","version":1}}\n' > "$1/Contents.json"
  printf '{"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}\n' > "$set/Contents.json"
}

archive() {
  need BUILD_NUMBER
  rm -rf "$BUILD"; mkdir -p "$BUILD/src" "$BUILD/gen" "$WORK"
  cp "$SRC"/*.swift "$BUILD/src/"
  # String Catalogs (Localizable, InfoPlist): xcodegen adds them as resources, Xcode compiles them into lproj folders
  for cat in "$SRC"/*.xcstrings; do [ -f "$cat" ] && cp "$cat" "$BUILD/src/"; done
  if [ -d "$SRC/Shared" ]; then cp "$SRC"/Shared/*.swift "$BUILD/src/"; fi
  # Info.plist: drop the simulator-only keys, set build number and export compliance (no non-exempt encryption).
  local plist="$BUILD/gen/Info.plist"
  cp "$SRC/Info.plist" "$plist"
  for k in CFBundleSupportedPlatforms DTPlatformName ITSAppUsesNonExemptEncryption; do $PB -c "Delete :$k" "$plist" 2>/dev/null || true; done
  $PB -c "Set :CFBundleVersion $BUILD_NUMBER" "$plist"
  $PB -c "Add :ITSAppUsesNonExemptEncryption bool false" "$plist"
  local min; min="$($PB -c 'Print :MinimumOSVersion' "$plist" 2>/dev/null || echo 18.0)"
  # Universal app when the source Info.plist lists device family 2 (iPad); TARGETED_DEVICE_FAMILY wins over the plist.
  local family=1
  if $PB -c 'Print :UIDeviceFamily' "$plist" 2>/dev/null | grep -qw 2; then family="1,2"; fi
  echo "device family: $family"
  $PB -c "Delete :MinimumOSVersion" "$plist" 2>/dev/null || true
  icon "$BUILD/gen/Assets.xcassets"
  # Privacy manifest (required-reason APIs: UserDefaults, system uptime) unless the app ships its own.
  if [ ! -f "$SRC/Resources/PrivacyInfo.xcprivacy" ]; then
    cat > "$BUILD/gen/PrivacyInfo.xcprivacy" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>NSPrivacyTracking</key><false/>
<key>NSPrivacyTrackingDomains</key><array/>
<key>NSPrivacyCollectedDataTypes</key><array/>
<key>NSPrivacyAccessedAPITypes</key><array>
<dict><key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategoryUserDefaults</string>
<key>NSPrivacyAccessedAPITypeReasons</key><array><string>CA92.1</string></array></dict>
<dict><key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategorySystemBootTime</string>
<key>NSPrivacyAccessedAPITypeReasons</key><array><string>35F9.1</string></array></dict>
</array>
</dict></plist>
XML
  fi
  local aplist="$WORK/profiles/$BUNDLE.plist" wplist="$WORK/profiles/$WBUNDLE.plist"
  local team pname wname="" widgets=0 group=0
  team="$($PB -c 'Print :TeamIdentifier:0' "$aplist")"
  pname="$($PB -c 'Print :Name' "$aplist")"
  if [ -f "$SRC/Widgets/Info.plist" ] && [ -f "$wplist" ]; then widgets=1; wname="$($PB -c 'Print :Name' "$wplist")"; fi
  # the App Group entitlement only if both profiles carry the group (assigning it is a portal step)
  if [ "$widgets" = 1 ] && $PB -c 'Print :Entitlements:com.apple.security.application-groups' "$aplist" 2>/dev/null | grep -q "$GROUP" \
     && $PB -c 'Print :Entitlements:com.apple.security.application-groups' "$wplist" 2>/dev/null | grep -q "$GROUP"; then group=1; fi
  # aps-environment (silent push) only if the app profile carries it (asc-profiles.py turns the capability on)
  local push=0 apsenv=""
  apsenv="$($PB -c 'Print :Entitlements:aps-environment' "$aplist" 2>/dev/null || true)"
  [ -n "$apsenv" ] && push=1
  # iCloud key-value storage (favorites + album settings) only if the app profile carries it
  local kvs=0
  $PB -c 'Print :Entitlements:com.apple.developer.ubiquity-kvstore-identifier' "$aplist" >/dev/null 2>&1 && kvs=1
  echo "widgets: $widgets, app group: $group, push: $push ${apsenv}, icloud kvs: $kvs"
  # STARWINDOW_BETA = TestFlight-only «Pro (test)» switch. Only testflight.yml with beta=true sets it; a build for
  # App Review must be uploaded with beta=false (the app never decides this from the sandbox receipt).
  local flags='$(inherited)'
  if [ "${BETA:-0}" = 1 ]; then flags='$(inherited) STARWINDOW_BETA'; echo "beta: ON (STARWINDOW_BETA, never submit this build)"; else echo "beta: off"; fi
  local appent="" wext="" wdep="" wprof=""
  if [ "$group" = 1 ] || [ "$push" = 1 ] || [ "$kvs" = 1 ]; then
    local ent="$BUILD/gen/Starwindow.entitlements"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict/></plist>\n' > "$ent"
    [ "$push" = 1 ] && $PB -c "Add :aps-environment string $apsenv" "$ent"
    [ "$kvs" = 1 ] && $PB -c "Add :com.apple.developer.ubiquity-kvstore-identifier string $team.$BUNDLE" "$ent"
    if [ "$group" = 1 ]; then $PB -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string $GROUP" "$ent"; fi
    appent="        CODE_SIGN_ENTITLEMENTS: gen/Starwindow.entitlements"
  fi
  if [ "$widgets" = 1 ]; then
    mkdir -p "$BUILD/wsrc"
    cp "$SRC"/Widgets/*.swift "$BUILD/wsrc/"
    if [ -f "$SRC/Localizable.xcstrings" ]; then cp "$SRC/Localizable.xcstrings" "$BUILD/wsrc/"; fi
    if [ -d "$SRC/Shared" ]; then cp "$SRC"/Shared/*.swift "$BUILD/wsrc/"; fi
    local wplistgen="$BUILD/gen/Widgets-Info.plist" ver
    cp "$SRC/Widgets/Info.plist" "$wplistgen"
    for k in CFBundleSupportedPlatforms DTPlatformName MinimumOSVersion; do $PB -c "Delete :$k" "$wplistgen" 2>/dev/null || true; done
    ver="$($PB -c 'Print :CFBundleShortVersionString' "$plist")"
    $PB -c "Set :CFBundleVersion $BUILD_NUMBER" "$wplistgen"
    $PB -c "Set :CFBundleShortVersionString $ver" "$wplistgen"
    wdep='    dependencies:
      - target: StarwindowWidgets'
    wprof="<key>$WBUNDLE</key><string>$wname</string>"
    wext="  StarwindowWidgets:
    type: app-extension
    platform: iOS
    deploymentTarget: \"$min\"
    sources:
      - path: wsrc
    postBuildScripts:
      - name: Widget art
        basedOnDependencyAnalysis: false
        script: |
          D=\"\$TARGET_BUILD_DIR/\$UNLOCALIZED_RESOURCES_FOLDER_PATH\"
          cp -R \"$SRC/Widgets/Resources/.\" \"\$D/\"
          if [ -f \"$SRC/Widgets/PrivacyInfo.xcprivacy\" ]; then cp \"$SRC/Widgets/PrivacyInfo.xcprivacy\" \"\$D/\"; fi
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: $WBUNDLE
        INFOPLIST_FILE: gen/Widgets-Info.plist
        GENERATE_INFOPLIST_FILE: NO
        TARGETED_DEVICE_FAMILY: \"$family\"
        SWIFT_VERSION: \"5.0\"
        SKIP_INSTALL: YES
        APPLICATION_EXTENSION_API_ONLY: YES
        ENABLE_USER_SCRIPT_SANDBOXING: NO
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: \"Apple Distribution\"
        DEVELOPMENT_TEAM: $team
        PROVISIONING_PROFILE_SPECIFIER: \"$wname\"
        OTHER_CODE_SIGN_FLAGS: \"--keychain $KEYCHAIN\"
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: \"$flags\""
    [ "$group" = 1 ] && wext="$wext
        CODE_SIGN_ENTITLEMENTS: $SRC/Widgets/widgets.entitlements"
  fi
  local privacy=""
  [ -f "$BUILD/gen/PrivacyInfo.xcprivacy" ] && privacy='      - path: gen/PrivacyInfo.xcprivacy
        buildPhase: resources'
  cat > "$BUILD/project.yml" <<YML
name: $APP
targets:
  $APP:
    type: application
    platform: iOS
    deploymentTarget: "$min"
    sources:
      - path: src
      - path: gen/Assets.xcassets
$privacy
$wdep
    postBuildScripts:
      # Same layout as ci/build-sim.sh: everything in Resources/ goes to the bundle root, untouched.
      - name: Flat resources
        basedOnDependencyAnalysis: false
        script: |
          if [ -d "$SRC/Resources" ]; then cp -R "$SRC/Resources/." "\$TARGET_BUILD_DIR/\$UNLOCALIZED_RESOURCES_FOLDER_PATH/"; fi
          if [ -d "$SRC/Widgets/Resources" ]; then cp -R "$SRC/Widgets/Resources/." "\$TARGET_BUILD_DIR/\$UNLOCALIZED_RESOURCES_FOLDER_PATH/"; fi
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: $BUNDLE
        INFOPLIST_FILE: gen/Info.plist
        GENERATE_INFOPLIST_FILE: NO
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        TARGETED_DEVICE_FAMILY: "$family"
        SWIFT_VERSION: "5.0"
        ENABLE_USER_SCRIPT_SANDBOXING: NO
        CODE_SIGN_STYLE: Manual
        CODE_SIGN_IDENTITY: "Apple Distribution"
        DEVELOPMENT_TEAM: $team
        PROVISIONING_PROFILE_SPECIFIER: "$pname"
        OTHER_CODE_SIGN_FLAGS: "--keychain $KEYCHAIN"
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$flags"
$appent
$wext
YML
  (cd "$BUILD" && xcodegen generate --quiet)
  xcodebuild -project "$BUILD/$APP.xcodeproj" -scheme "$APP" -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$BUILD/dd" -archivePath "$BUILD/$APP.xcarchive" \
    archive > "$BUILD/archive.log" 2>&1 || fail "archive" "$BUILD/archive.log"
  cat > "$BUILD/ExportOptions.plist" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>export</string>
<key>teamID</key><string>$team</string>
<key>signingStyle</key><string>manual</string>
<key>signingCertificate</key><string>Apple Distribution</string>
<key>provisioningProfiles</key><dict><key>$BUNDLE</key><string>$pname</string>$wprof</dict>
<key>uploadSymbols</key><true/>
<key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
XML
  xcodebuild -exportArchive -archivePath "$BUILD/$APP.xcarchive" -exportPath "$BUILD/export" \
    -exportOptionsPlist "$BUILD/ExportOptions.plist" > "$BUILD/export.log" 2>&1 || fail "export" "$BUILD/export.log"
  ls "$BUILD/export/"*.ipa >/dev/null
  echo "archived and exported build $BUILD_NUMBER ($(du -sh "$BUILD/export/"*.ipa | cut -f1))"
  # signed app check: push entitlement + widget extension (public log: just these values)
  local app="$BUILD/$APP.xcarchive/Products/Applications/$APP.app"
  codesign -d --entitlements - --xml "$app" 2>/dev/null > "$BUILD/ent.plist" || true
  echo "signed aps-environment: $($PB -c 'Print :aps-environment' "$BUILD/ent.plist" 2>/dev/null || echo none)"
  echo "signed icloud kvs: $($PB -c 'Print :com.apple.developer.ubiquity-kvstore-identifier' "$BUILD/ent.plist" >/dev/null 2>&1 && echo yes || echo none)"
  echo "signed app group: $($PB -c 'Print :com.apple.security.application-groups' "$BUILD/ent.plist" 2>/dev/null | grep -q "$GROUP" && echo yes || echo none)"
  local wx="$app/PlugIns/StarwindowWidgets.appex"
  if [ -d "$wx" ]; then
    codesign -d --entitlements - --xml "$wx" 2>/dev/null > "$BUILD/went.plist" || true
    echo "signed widget app group: $($PB -c 'Print :com.apple.security.application-groups' "$BUILD/went.plist" 2>/dev/null | grep -q "$GROUP" && echo yes || echo none)"
  fi
  echo "signed extensions: $(ls "$app/PlugIns" 2>/dev/null | tr '\n' ' ')"
}

fail() { # public log: error lines only, paths stripped, no source lines
  echo "$1 failed (full log hidden, public repo):" >&2
  grep -E '(^|: )(error|fatal error):|^error |error:' "$2" | sed -E 's#(/[^ /:]+)+/##g' | sort -u | head -n 40 >&2 || true
  exit 1
}

upload() {
  umask 077
  need ASC_KEY_ID ASC_ISSUER_ID ASC_API_KEY_P8
  mkdir -p "$WORK/private_keys"
  printf '%s\n' "$ASC_API_KEY_P8" > "$WORK/private_keys/AuthKey_$ASC_KEY_ID.p8"
  local log="$WORK/upload.log" rc=0
  API_PRIVATE_KEYS_DIR="$WORK/private_keys" xcrun altool --upload-app -t ios -f "$BUILD/export/"*.ipa \
    --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" > "$log" 2>&1 || rc=$?
  rm -rf "$WORK/private_keys"
  if [ "$rc" -ne 0 ] || grep -qE 'UPLOAD FAILED|ERROR ITMS|\*\*\* Error|Failed to upload' "$log"; then
    echo "upload failed (exit $rc):" >&2
    grep -iE 'error|ITMS|failed|reason' "$log" | grep -viE 'bearer|token|authorization|private' | sed -E 's#(/[^ /:]+)+/##g' | cut -c1-400 | head -n 30 >&2 || true
    exit 1
  fi
  grep -E 'UPLOAD SUCCEEDED|No errors|Delivery UUID|WARNING ITMS' "$log" | cut -c1-300 | head -n 15 || true
  echo "uploaded"
}

cleanup() {
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  local f
  for f in "$WORK/profiles/"*.plist; do
    [ -f "$f" ] && rm -f "$PROFILES/$($PB -c 'Print :UUID' "$f").mobileprovision"
  done
  rm -rf "$WORK" "$BUILD"
  echo "signing material removed"
}

case "${1:-}" in signing|archive|upload|cleanup) "$1";; *) echo "usage: $0 signing|archive|upload|cleanup" >&2; exit 2;; esac
