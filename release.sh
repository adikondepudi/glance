#!/bin/bash
set -e

VERSION=$(grep 'MARKETING_VERSION' project.yml | head -1 | sed 's/.*: *"\(.*\)"/\1/')
APP_NAME="glance"
BUNDLE_ID="com.glance.app"
# The Developer ID team every public release is signed by. Installed copies only
# install an update signed by their own team, so a release signed by any other
# team would never reach them.
RELEASE_TEAM_ID="5U5NHMKB4Q"
DMG_NAME="Glance-${VERSION}.dmg"
TAG="v${VERSION}"
BUILD_DIR="./build"
RELEASE_DIR="./release"
APP_PATH="${BUILD_DIR}/Build/Products/Release/${APP_NAME}.app"
ENTITLEMENTS="glance/glance.entitlements"
NOTARIZED=false

# --no-upload: skip the GitHub-release section (build + sign/notarize only, for dry runs)
NO_UPLOAD=false
for arg in "$@"; do
    case "$arg" in
        --no-upload)
            NO_UPLOAD=true
            ;;
        *)
            echo "Unknown argument: $arg"
            echo "Usage: $0 [--no-upload]"
            exit 1
            ;;
    esac
done

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Couldn't read a MAJOR.MINOR.PATCH MARKETING_VERSION from project.yml (got '${VERSION}')."
    exit 1
fi

# The code requirement installed copies check before installing an update:
# Apple's anchor, the Developer ID intermediate and leaf markers, the team as
# the leaf certificate's OU and, for the app, its bundle identifier. It must
# stay identical to UpdateSignature.developerIDRequirement in
# glance/Managers/UpdateLogic.swift.
developer_id_requirement() {
    local requirement="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$1\""
    if [ -n "${2:-}" ]; then
        requirement="${requirement} and identifier \"$2\""
    fi
    printf '%s' "$requirement"
}

# Checks an app the way the updater does before installing it: strict, nested
# code, every architecture, APP_REQUIREMENT, and the bundle id and version.
verify_update_app() {
    local app=$1 id version
    if ! codesign --verify --deep --strict --test-requirement="=${APP_REQUIREMENT}" "$app"; then
        echo "${app} doesn't satisfy the updater's code requirement:"
        echo "  ${APP_REQUIREMENT}"
        return 1
    fi
    id=$(plutil -extract CFBundleIdentifier raw -o - "${app}/Contents/Info.plist" 2>/dev/null || true)
    version=$(plutil -extract CFBundleShortVersionString raw -o - "${app}/Contents/Info.plist" 2>/dev/null || true)
    if [ "$id" != "$BUNDLE_ID" ] || [ "$version" != "$VERSION" ]; then
        echo "${app} is '${id}' version '${version}'; the updater needs ${BUNDLE_ID} ${VERSION}."
        return 1
    fi
}

# none, draft or published. A gh error (not signed in, offline) reads as
# none; creating the release then fails loudly.
github_release_state() {
    local is_draft
    if ! is_draft=$(gh release view "$TAG" --json isDraft -q .isDraft 2>/dev/null); then
        echo none
    elif [ "$is_draft" = true ]; then
        echo draft
    else
        echo published
    fi
}

# Installed copies update themselves from the latest published GitHub
# release, so publishing is the rollout. A release must be built from a
# clean, pushed commit, and goes up as a draft for the maintainer to publish.
if [ "$NO_UPLOAD" != true ]; then
    if ! command -v gh &> /dev/null; then
        echo "gh CLI not found. Install with: brew install gh"
        echo "For a build without the GitHub release, use: $0 --no-upload"
        exit 1
    fi
    if [ -n "$(git status --porcelain)" ]; then
        echo "The working tree has uncommitted or untracked changes:"
        git status --short
        echo ""
        echo "A release is built from a committed, pushed commit. Commit (and push) or stash them first."
        exit 1
    fi
    HEAD_SHA=$(git rev-parse HEAD)
    if [ -z "$(git branch -r --contains "$HEAD_SHA")" ]; then
        echo "HEAD (${HEAD_SHA}) isn't on any remote branch. Push it first."
        echo "(If it was pushed from another machine, run git fetch.)"
        exit 1
    fi
    if ! REMOTE_TAG=$(git ls-remote --tags origin "refs/tags/${TAG}" "refs/tags/${TAG}^{}"); then
        echo "Couldn't reach origin to check for an existing ${TAG} tag."
        exit 1
    fi
    TAG_COMMIT=$(printf '%s\n' "$REMOTE_TAG" | awk -v t="refs/tags/${TAG}" \
        '$2 == t {plain = $1} $2 == t "^{}" {peeled = $1} END {print (peeled != "" ? peeled : plain)}')
    if [ -n "$TAG_COMMIT" ] && [ "$TAG_COMMIT" != "$HEAD_SHA" ]; then
        echo "Tag ${TAG} already exists on origin at ${TAG_COMMIT}, not HEAD (${HEAD_SHA})."
        echo "Bump MARKETING_VERSION in project.yml for a new release."
        exit 1
    fi
    if [ "$(github_release_state)" = published ]; then
        echo "Release ${TAG} is already published, and installed copies may be updating to it."
        echo "Its DMG must never be replaced. Bump MARKETING_VERSION in project.yml for a new release."
        exit 1
    fi
fi

# Look for a "Developer ID Application" signing identity. SIGN_IDENTITY overrides detection.
if [ -z "${SIGN_IDENTITY:-}" ]; then
    DEVID_LINES=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" || true)
    DEVID_COUNT=$(printf '%s' "$DEVID_LINES" | grep -c . || true)
    if [ "$DEVID_COUNT" -gt 1 ]; then
        echo "Found ${DEVID_COUNT} 'Developer ID Application' signing identities:"
        printf '%s\n' "$DEVID_LINES"
        echo ""
        echo "Choose one with SIGN_IDENTITY (its name, or its SHA-1 hash if names repeat), e.g.:"
        echo "  SIGN_IDENTITY=\"Developer ID Application: Your Name (TEAMID1234)\" $0"
        echo "Use the team previous releases were signed with: installed copies only"
        echo "install an update signed by their own team."
        exit 1
    fi
    SIGN_IDENTITY=$(printf '%s' "$DEVID_LINES" | sed -E 's/.*"(.+)"/\1/')
fi

# Installed copies only update to a Developer ID signed, notarized build, so
# never publish anything else. Unsigned builds are for --no-upload dry runs.
if [ -z "$SIGN_IDENTITY" ] && [ "$NO_UPLOAD" != true ]; then
    echo "No 'Developer ID Application' signing identity found."
    echo "A release must be signed and notarized. For an unsigned local build, use: $0 --no-upload"
    echo "See RELEASING.md for the one-time Apple Developer / notarization setup."
    exit 1
fi

echo "=== Building Glance v${VERSION} ==="
echo ""

# Always regenerate: a stale glance.xcodeproj would build the previous
# MARKETING_VERSION (and miss new files) under this version's name.
if ! command -v xcodegen &> /dev/null; then
    echo "xcodegen not found. Install with: brew install xcodegen"
    exit 1
fi
echo "Generating Xcode project..."
xcodegen generate
echo ""

# Build
echo "Compiling..."
BUILD_LOG=$(mktemp)
xcodebuild \
    -scheme "$APP_NAME" \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    build \
    2>&1 | tee "$BUILD_LOG"
# A pipeline's status is its last command's (tee); xcodebuild's is PIPESTATUS[0].
BUILD_STATUS=${PIPESTATUS[0]}

if [ "$BUILD_STATUS" -ne 0 ] || ! grep -q "BUILD SUCCEEDED" "$BUILD_LOG"; then
    echo ""
    echo "Build failed."
    grep "error:" "$BUILD_LOG" | head -20
    rm "$BUILD_LOG"
    exit 1
fi
rm "$BUILD_LOG"

echo ""
echo "Build succeeded."

# The DMG and tag are named after VERSION, and the updater rejects a download
# whose app version doesn't match its release, so they must agree.
BUILT_VERSION=$(plutil -extract CFBundleShortVersionString raw -o - "${APP_PATH}/Contents/Info.plist" 2>/dev/null || true)
if [ "$BUILT_VERSION" != "$VERSION" ]; then
    echo ""
    echo "Version mismatch: project.yml says ${VERSION}, but the built app is '${BUILT_VERSION}'."
    exit 1
fi
echo "Built app version: ${BUILT_VERSION}"

if [ -n "$SIGN_IDENTITY" ]; then
    echo ""
    echo "=== Signing (identity: ${SIGN_IDENTITY}) ==="
    codesign --force --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS" \
        --sign "$SIGN_IDENTITY" \
        "$APP_PATH"
    codesign --verify --strict --verbose=2 "$APP_PATH"

    # The team the app is signed by. Installed copies only install an update
    # from their own team, so it must be the team previous releases used.
    TEAM_ID=$(codesign -dv "$APP_PATH" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    if ! [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
        echo "Couldn't read a team identifier from the signed app (got '${TEAM_ID}')."
        exit 1
    fi
    if [ "$TEAM_ID" != "$RELEASE_TEAM_ID" ]; then
        echo "The app is signed by team ${TEAM_ID}, but releases are signed by team ${RELEASE_TEAM_ID}."
        echo "Installed copies would refuse this update."
        # A local --no-upload build may use another team (a fork, say).
        if [ "$NO_UPLOAD" != true ]; then exit 1; fi
    fi
    TEAM_IN_NAME_RE='\(([A-Z0-9]{10})\)$'
    if [[ "$SIGN_IDENTITY" =~ $TEAM_IN_NAME_RE ]] && [ "${BASH_REMATCH[1]}" != "$TEAM_ID" ]; then
        echo "The identity names team ${BASH_REMATCH[1]}, but the app is signed by team ${TEAM_ID}."
        exit 1
    fi
    APP_REQUIREMENT=$(developer_id_requirement "$TEAM_ID" "$BUNDLE_ID")
    DMG_REQUIREMENT=$(developer_id_requirement "$TEAM_ID")

    echo "Checking the app against the updater's code requirement (team ${TEAM_ID})..."
    if ! verify_update_app "$APP_PATH"; then
        exit 1
    fi
    echo "App signed."
else
    echo ""
    echo "No 'Developer ID Application' signing identity found — building unsigned (ad-hoc) for a local dry run."
    echo "See RELEASING.md for one-time Apple Developer / notarization setup."
fi

# Prepare release directory
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

# Check for create-dmg (nicer DMGs with background, icon layout, etc.)
if command -v create-dmg &> /dev/null; then
    echo "Creating DMG with create-dmg..."
    create-dmg \
        --volname "Glance" \
        --volicon "${APP_PATH}/Contents/Resources/AppIcon.icns" \
        --window-pos 200 120 \
        --window-size 660 400 \
        --icon-size 128 \
        --icon "$APP_NAME.app" 180 190 \
        --hide-extension "$APP_NAME.app" \
        --app-drop-link 480 190 \
        --no-internet-enable \
        "${RELEASE_DIR}/${DMG_NAME}" \
        "$APP_PATH" \
        2>/dev/null || {
            # create-dmg returns 2 on "image already exists" — retry after cleanup
            rm -f "${RELEASE_DIR}/${DMG_NAME}"
            create-dmg \
                --volname "Glance" \
                --window-pos 200 120 \
                --window-size 660 400 \
                --icon-size 128 \
                --icon "$APP_NAME.app" 180 190 \
                --hide-extension "$APP_NAME.app" \
                --app-drop-link 480 190 \
                --no-internet-enable \
                "${RELEASE_DIR}/${DMG_NAME}" \
                "$APP_PATH"
        }
else
    echo "Creating DMG..."
    echo "(Tip: brew install create-dmg for a nicer DMG with drag-to-Applications layout)"
    echo ""

    # Create a temporary directory for DMG contents
    DMG_STAGING=$(mktemp -d)
    cp -r "$APP_PATH" "$DMG_STAGING/"
    ln -s /Applications "$DMG_STAGING/Applications"

    # Create DMG
    hdiutil create \
        -volname "Glance" \
        -srcfolder "$DMG_STAGING" \
        -ov \
        -format UDZO \
        "${RELEASE_DIR}/${DMG_NAME}"

    rm -rf "$DMG_STAGING"
fi

echo ""
echo "DMG: ${RELEASE_DIR}/${DMG_NAME}"
echo ""

# Sign + notarize the DMG if we have a Developer ID identity
if [ -n "$SIGN_IDENTITY" ]; then
    echo "=== Notarizing ==="

    echo "Signing DMG..."
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "${RELEASE_DIR}/${DMG_NAME}"

    NOTARY_PROFILE="${NOTARY_PROFILE:-glance-notary}"
    echo "Submitting to notary service (keychain profile: ${NOTARY_PROFILE})..."
    NOTARY_LOG=$(mktemp)
    xcrun notarytool submit "${RELEASE_DIR}/${DMG_NAME}" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait \
        2>&1 | tee "$NOTARY_LOG"
    # A pipeline's status is its last command's (tee); notarytool's is PIPESTATUS[0].
    NOTARY_STATUS=${PIPESTATUS[0]}

    if [ "$NOTARY_STATUS" -ne 0 ] || ! grep -q "status: Accepted" "$NOTARY_LOG"; then
        echo ""
        echo "Notarization failed or was not accepted (notarytool exit status ${NOTARY_STATUS})."
        SUBMISSION_ID=$(grep -m1 "  id:" "$NOTARY_LOG" | awk '{print $2}')
        if [ -n "$SUBMISSION_ID" ]; then
            echo "Fetching notarization log for submission ${SUBMISSION_ID}..."
            xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$NOTARY_PROFILE" || true
        fi
        rm -f "$NOTARY_LOG"
        exit 1
    fi
    rm -f "$NOTARY_LOG"
    echo "Notarization accepted."

    echo "Stapling ticket..."
    xcrun stapler staple "${RELEASE_DIR}/${DMG_NAME}"

    echo "Verifying Gatekeeper assessment..."
    if ! spctl -a -t open --context context:primary-signature -v "${RELEASE_DIR}/${DMG_NAME}"; then
        echo ""
        echo "Gatekeeper assessment failed."
        exit 1
    fi

    # Check the stapled DMG, and the one app in it, exactly as an installed
    # copy will before installing them.
    echo "Checking the DMG against the updater's code requirements..."
    if ! codesign --verify --strict --test-requirement="=${DMG_REQUIREMENT}" "${RELEASE_DIR}/${DMG_NAME}"; then
        echo "The DMG doesn't satisfy the updater's code requirement:"
        echo "  ${DMG_REQUIREMENT}"
        exit 1
    fi
    VERIFY_MOUNT=$(mktemp -d)
    if ! hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$VERIFY_MOUNT" \
        "${RELEASE_DIR}/${DMG_NAME}" > /dev/null; then
        echo "Couldn't mount the DMG to check the app inside it."
        rmdir "$VERIFY_MOUNT" 2>/dev/null || true
        exit 1
    fi
    DMG_APP=$(find "$VERIFY_MOUNT" -mindepth 1 -maxdepth 1 -name '*.app' -type d)
    DMG_APP_OK=false
    if [ -n "$DMG_APP" ] && [ "$(printf '%s\n' "$DMG_APP" | wc -l)" -eq 1 ] && verify_update_app "$DMG_APP"; then
        DMG_APP_OK=true
    fi
    hdiutil detach "$VERIFY_MOUNT" > /dev/null || hdiutil detach -force "$VERIFY_MOUNT" > /dev/null || true
    rmdir "$VERIFY_MOUNT" 2>/dev/null || true
    if [ "$DMG_APP_OK" != true ]; then
        echo "The DMG must hold exactly one app that passes the updater's checks; it doesn't."
        exit 1
    fi

    NOTARIZED=true
    echo "DMG signed, notarized, stapled, and accepted by the updater's checks."
    echo ""
fi

if [ "$NO_UPLOAD" = true ]; then
    echo "--no-upload specified — skipping GitHub release."
    echo ""
    echo "=== Done ==="
    exit 0
fi

# Belt and braces: the identity check above should make this unreachable.
if [ "$NOTARIZED" != true ]; then
    echo "Refusing to upload: this build isn't Developer ID signed and notarized."
    exit 1
fi

# The DMG must be exactly the commit checked at the start.
if [ "$(git rev-parse HEAD)" != "$HEAD_SHA" ] || [ -n "$(git status --porcelain)" ]; then
    echo "The checkout changed during the build (new HEAD or working-tree changes)."
    echo "Not uploading. Run $0 again from a clean, pushed commit."
    exit 1
fi

# Upload as a draft. Drafts are invisible to installed copies (the updater
# reads the latest published release); publishing it is the rollout.
case "$(github_release_state)" in
    published)
        echo "Release ${TAG} was published during the build. Not replacing its DMG."
        exit 1
        ;;
    draft)
        echo "Draft release ${TAG} exists. Pointing it at ${HEAD_SHA} and replacing its DMG..."
        gh release edit "$TAG" --target "$HEAD_SHA"
        gh release upload "$TAG" "${RELEASE_DIR}/${DMG_NAME}" --clobber
        ;;
    *)
        echo "Creating draft GitHub release ${TAG} at ${HEAD_SHA}..."
        # The maintainer writes the notes on the draft: --notes "" keeps gh
        # from generating them or prompting for them.
        gh release create "$TAG" \
            "${RELEASE_DIR}/${DMG_NAME}" \
            --draft \
            --target "$HEAD_SHA" \
            --title "Glance ${VERSION}" \
            --notes ""
        ;;
esac

echo ""
echo "=== Draft uploaded — NOT published ==="
echo "Draft: $(gh release view "$TAG" --json url -q .url)"
echo ""
echo "Nothing has reached users yet. Next (see RELEASING.md):"
echo "  1. Write the release notes on the draft, for users: what changed for them."
echo "  2. Run the update test: an older version must update itself to ${DMG_NAME}."
echo "  3. Publish the draft as the latest release. This starts the rollout to every installed copy."
echo "  4. Update the Homebrew cask."
