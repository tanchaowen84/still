#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { printf '%s\n' "$*" >&2; exit 1; }

arch="$(uname -m)"
if [[ -n "${STILL_ARCH:-}" ]]; then arch="$STILL_ARCH"; fi
app="${STILL_APP_PATH:-build/Still.app}"
sources=(native/*.swift)
sign_identity="${STILL_SIGN_IDENTITY:-}"
identity_file=".still-signing-identity"
requirement_file="scripts/release-signing.requirement"
test_build="${STILL_TESTS:-0}"

if [[ "$test_build" == 1 ]]; then
    app="build/test/Still.app"
    sources+=(-D STILL_TESTS tests/Tests.swift)
    sign_identity="-"
else
    if [[ -z "$sign_identity" && -f "$identity_file" ]]; then sign_identity="$(cat "$identity_file")"; fi
    [[ -n "$sign_identity" && "$sign_identity" != "-" ]] ||
        fail "Still updates require an Apple code-signing identity. Set STILL_SIGN_IDENTITY or configure the local signing identity."
    [[ -s "$requirement_file" ]] || fail "Still's fixed release signing requirement is missing."
    expected="$(cat "$requirement_file")"
fi

if [[ "$app" != /* ]]; then app="$PWD/$app"; fi
bundle_id="ai.still.context"
if [[ "$test_build" == 1 ]]; then bundle_id="ai.still.context.tests"; fi

ensure_not_running() {
    if /usr/sbin/lsof -a -d txt -t "$1/Contents/MacOS/Still" >/dev/null 2>&1; then
        fail "Still is running at the output path. Choose a staging path with STILL_APP_PATH."
    fi
}

validate_output() {
    [[ "$app" == *.app && ! -L "$app" ]] || fail "STILL_APP_PATH must name an app bundle, not a symlink."
    if [[ -e "$app" ]]; then
        [[ -d "$app" && -f "$app/Contents/Info.plist" && -x "$app/Contents/MacOS/Still" ]] ||
            fail "The output path is not a Still app."
        local installed_id
        installed_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" ||
            fail "The output app has an invalid Info.plist."
        [[ "$installed_id" == "$bundle_id" ]] || fail "The output app has a different bundle identifier."
        ensure_not_running "$app"
    fi
}

rename_bundle() {
    [[ ! -e "$2" && ! -L "$2" ]] || return 1
    /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\\n";' "$1" "$2"
}

parent="$(dirname "$app")"
lock="$PWD/build/.still-build.lock"
mkdir -p build
/usr/bin/shlock -f "$lock" -p "$$" || fail "Another Still build is running in this checkout."
stage=""
previous=""
installed=0
cleanup() {
    if [[ -n "$previous" && -d "$previous" && "$installed" == 0 ]] &&
       ! rename_bundle "$previous" "$app"; then
        printf 'Previous Still app preserved at %s\n' "$previous" >&2
    elif [[ -n "$stage" ]]; then
        rm -r "$stage"
    fi
    rm "$lock"
}
trap cleanup EXIT

validate_output
mkdir -p "$parent"
stage="$(mktemp -d "$parent/.still-build.XXXXXX")"
candidate="$stage/Still.app"
previous="$stage/Previous.app"

if [[ ! -d web/node_modules ]]; then npm --prefix web ci; fi
npm --prefix web run build
mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources/"{web,licenses}
bash scripts/build-cipher.sh "$arch"
cipher="$PWD/build/cipher-4.20.0-$arch"
cp "$cipher/LICENSE.md" "$candidate/Contents/Resources/licenses/SQLCipher.md"
{
    printf '%s\n' 'enum StillSigningPolicy { static let requirement = #"""'
    printf '%s\n' "$(cat "$requirement_file")"
    printf '%s\n' '"""#' '}'
} > "$stage/StillSigningPolicy.swift"
sources+=("$stage/StillSigningPolicy.swift")
swiftc -I native/CStillCipher -Xcc "-I$cipher" "$cipher/libStillCipher.a" -swift-version 5 -target "$arch-apple-macos14.0" -O -whole-module-optimization "${sources[@]}" -o "$candidate/Contents/MacOS/Still"
cp scripts/Info.plist "$candidate/Contents/Info.plist"
if [[ "$test_build" == 1 ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier ai.still.context.tests' "$candidate/Contents/Info.plist"
fi
cp native/*.schema.json "$candidate/Contents/Resources/"
cp web/native.html "$candidate/Contents/Resources/web/index.html"
cp web/dist/still.js web/dist/still.css "$candidate/Contents/Resources/web/"
swift scripts/icon.swift "$stage/Still.iconset"
iconutil -c icns -o "$candidate/Contents/Resources/Still.icns" "$stage/Still.iconset"
cp THIRD-PARTY.md web/dist/licenses.md "$candidate/Contents/Resources/licenses/"

/usr/bin/codesign --force --sign "$sign_identity" "$candidate"
/usr/bin/codesign --verify --deep --strict --verbose=1 "$candidate"
if [[ "$test_build" != 1 ]]; then
    /usr/bin/codesign --verify --strict -R '=identifier "ai.still.context" and anchor apple generic and certificate leaf[subject.OU] = "97TY7MP54S"' "$candidate"
    actual="$(/usr/bin/codesign -d -r- "$candidate" 2>&1 | sed -n 's/^designated => //p')"
    [[ -n "$actual" ]] || fail "Still's signing requirement could not be read."
    [[ "$actual" == "$expected" ]] || fail "This signature changes Still's release identity. The previous app is intact."
    /usr/bin/codesign --verify --strict -R "=$expected" "$candidate"
fi

validate_output
if [[ "$test_build" != 1 ]]; then
    [[ "$(cat "$requirement_file")" == "$expected" ]] ||
        fail "The release signing requirement changed while building. The previous app is intact."
    printf '%s\n' "$sign_identity" > "$stage/identity"
    mv "$stage/identity" "$identity_file"
fi
if [[ -e "$app" ]]; then
    rename_bundle "$app" "$previous"
    ensure_not_running "$previous"
fi
rename_bundle "$candidate" "$app"
installed=1
printf 'Built and verified %s\n' "$app"
