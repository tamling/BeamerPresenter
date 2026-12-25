#!/usr/bin/env bash
#
# Verifies — or refreshes — the pdf.js bundles vendored under
# Linux/ui/vendor/pdfjs, against the facts recorded beside them in VERSION.
#
#   Tools/update-pdfjs.sh                 # check against VERSION *and* the npm registry
#   Tools/update-pdfjs.sh --offline       # check against VERSION only
#   Tools/update-pdfjs.sh 4.11.0          # fetch that release and rewrite VERSION
#
# The offline check needs nothing but sha256sum. The full check and refreshing
# need curl, tar, openssl and python3, and download from the npm registry: the
# recorded tarball is verified against the registry's own sha512 integrity for
# that version, and the vendored files must be byte-identical to the ones in it.
# CI runs the full check, so hashes in VERSION that were simply recomputed from
# edited files no longer pass.
set -euo pipefail
cd "$(dirname "$0")/.."

DIR="Linux/ui/vendor/pdfjs"
VERSION_FILE="$DIR/VERSION"
[ -f "$VERSION_FILE" ] || { echo "✗ $VERSION_FILE is missing" >&2; exit 1; }

# Read the recorded facts. Only the keys below are taken, so a stray line in the
# file cannot set a variable in this script.
read_key() { sed -n "s/^$1=//p" "$VERSION_FILE" | head -1; }
PACKAGE="$(read_key package)"
VERSION="$(read_key version)"
FLAVOUR="$(read_key flavour)"
WANT_PDF="$(read_key sha256_pdf)"
WANT_WORKER="$(read_key sha256_worker)"
RECORDED_TARBALL="$(read_key tarball)"

sum() { sha256sum "$1" | cut -d' ' -f1; }

# Only ever talk HTTPS, and treat an HTTP error as an error rather than saving
# the error page.
fetch() { curl -sS --fail --location --proto '=https' --proto-redir '=https' "$@"; }

# fetch_verified VERSION OUT — download VERSION's tarball to OUT and check it
# against the dist.integrity (sha512) the npm registry publishes for it. Prints
# the registry's tarball URL. The tarball and integrity come from the same
# registry response, so this pins the bytes to what npm serves for that
# version, not to whatever a URL happens to return.
fetch_verified() {
    local ver="$1" out="$2" meta integrity url got
    # Every step returns explicitly: errexit is off where this is called from.
    meta="$(fetch "https://registry.npmjs.org/$PACKAGE/$ver")" || return 1
    integrity="$(printf '%s' "$meta" | python3 -I -c \
        'import json,sys; print(json.load(sys.stdin)["dist"]["integrity"])')" || return 1
    url="$(printf '%s' "$meta" | python3 -I -c \
        'import json,sys; print(json.load(sys.stdin)["dist"]["tarball"])')" || return 1
    case "$url" in
        "https://registry.npmjs.org/$PACKAGE/-/"*.tgz) ;;
        *) echo "✗ unexpected tarball URL from the registry: $url" >&2; return 1 ;;
    esac
    case "$integrity" in
        sha512-*) ;;
        *) echo "✗ registry gives no sha512 integrity for $PACKAGE $ver" >&2; return 1 ;;
    esac
    fetch -o "$out" "$url" || return 1
    got="sha512-$(openssl dgst -sha512 -binary "$out" | openssl base64 -A)"
    if [ "$got" != "$integrity" ]; then
        echo "✗ $url does not match the registry integrity" >&2
        echo "    registry:   $integrity" >&2
        echo "    downloaded: $got" >&2
        return 1
    fi
    echo "✓ tarball matches the registry integrity for $PACKAGE $ver" >&2
    printf '%s\n' "$url"
}

# check_upstream — the vendored files must be byte-identical to the ones in the
# registry tarball of the recorded version.
check_upstream() {
    local tmp="$TMP/check" url ok=0
    mkdir -p "$tmp"
    url="$(fetch_verified "$VERSION" "$tmp/pdfjs.tgz")" || return 1
    if [ -n "$RECORDED_TARBALL" ] && [ "$url" != "$RECORDED_TARBALL" ]; then
        echo "✗ VERSION records tarball $RECORDED_TARBALL, registry has $url" >&2
        ok=1
    fi
    # Extracted into a scratch directory: only the two named members are taken.
    tar -xzf "$tmp/pdfjs.tgz" -C "$tmp" \
        "package/$FLAVOUR/pdf.min.mjs" "package/$FLAVOUR/pdf.worker.min.mjs" || return 1
    for file in pdf.min.mjs pdf.worker.min.mjs; do
        if cmp -s "$tmp/package/$FLAVOUR/$file" "$DIR/$file"; then
            echo "✓ $file is identical to $PACKAGE $VERSION from the registry"
        else
            echo "✗ $file differs from $PACKAGE $VERSION from the registry" >&2
            ok=1
        fi
    done
    return $ok
}

check() {
    local ok=0
    for pair in "pdf.min.mjs:$WANT_PDF" "pdf.worker.min.mjs:$WANT_WORKER"; do
        local file="${pair%%:*}" want="${pair##*:}" got
        if [ ! -f "$DIR/$file" ]; then
            echo "✗ $DIR/$file is missing" >&2; ok=1; continue
        fi
        got="$(sum "$DIR/$file")"
        if [ "$got" = "$want" ]; then
            echo "✓ $file matches VERSION ($PACKAGE $VERSION, $FLAVOUR)"
        else
            echo "✗ $file does not match VERSION" >&2
            echo "    recorded: $want" >&2
            echo "    on disk:  $got" >&2
            ok=1
        fi
    done
    return $ok
}

if [ "${1:-}" = "--offline" ]; then
    check
    exit $?
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ $# -eq 0 ]; then
    status=0
    check || status=1
    check_upstream || status=1
    exit $status
fi

NEW="$1"
case "$NEW" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) echo "✗ '$NEW' is not a version like 4.11.0" >&2; exit 1 ;;
esac

echo "▶︎ Fetching $PACKAGE $NEW"
TARBALL="$(fetch_verified "$NEW" "$TMP/pdfjs.tgz")"
# Extracted into a scratch directory first: a tarball is untrusted input, and
# nothing should land in the repo before its contents have been seen.
tar -xzf "$TMP/pdfjs.tgz" -C "$TMP" \
    "package/$FLAVOUR/pdf.min.mjs" "package/$FLAVOUR/pdf.worker.min.mjs"

NEW_PDF="$(sum "$TMP/package/$FLAVOUR/pdf.min.mjs")"
NEW_WORKER="$(sum "$TMP/package/$FLAVOUR/pdf.worker.min.mjs")"

cp "$TMP/package/$FLAVOUR/pdf.min.mjs" "$TMP/package/$FLAVOUR/pdf.worker.min.mjs" "$DIR/"

cat > "$VERSION_FILE" <<EOF
# What is vendored in this directory, in a form a tool can read.
# Refresh and verify with Tools/update-pdfjs.sh; the same facts are explained in
# prose in Linux/README.md.
package=$PACKAGE
version=$NEW
flavour=$FLAVOUR
tarball=$TARBALL
sha256_pdf=$NEW_PDF
sha256_worker=$NEW_WORKER
EOF

echo "✓ Vendored $PACKAGE $NEW and rewrote $VERSION_FILE"
echo
echo "  Still to do by hand:"
echo "    - update the version in Linux/README.md (prose, checksums and layout note)"
echo "    - open a deck in the Linux app and check that it renders"
