#!/usr/bin/env bash
# Build, sign and notarize a menagerie-relay release on this Mac.
#
#   scripts/relay-release.sh relay-v0.6.2
#
# Releases are built here, not in CI, because the Developer ID private key lives in this
# Mac's keychain and the signing and notary keys stay off GitHub (Chirag, 2026-11-29).
# CI still runs the relay's tests on the tag (.github/workflows/relay-release.yml).
#
# Output in relay-go/dist: the four binaries the Homebrew formula names
# (menagerie-relay-<os>-<arch>) and SHA256SUMS, taken after signing. A raw Mach-O cannot
# carry a stapled ticket, so Gatekeeper checks the macOS binaries online; they are signed
# and submitted because a signature is what that check reads. The submission id goes to
# relay-go/dist/notarize.env. Publish afterwards with `gh release create`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/relay-go"

TAG="${1:?usage: scripts/relay-release.sh relay-vX.Y.Z}"
[[ "$TAG" =~ ^relay-v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "release: tag must look like relay-v0.6.2" >&2; exit 1; }
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Chirag Patnaik (ZLDMS5J4CF)}"
PROFILE="${NOTARY_PROFILE:-apple-personal-notary}"
WAIT="${NOTARY_WAIT:-60m}"

[ -z "$(git status --porcelain)" ] || { echo "release: the tree has uncommitted changes" >&2; exit 1; }

go vet ./...
go test ./...

rm -rf dist
mkdir -p dist
for t in darwin/amd64 darwin/arm64 linux/amd64 linux/arm64; do
	os="${t%/*}"; arch="${t#*/}"
	echo "==> $os/$arch"
	CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" go build -trimpath -ldflags="-s -w" \
		-o "dist/menagerie-relay-$os-$arch" ./cmd/menagerie-relay
	if [ "$os" = darwin ]; then
		codesign --force --timestamp --options runtime --sign "$IDENTITY" "dist/menagerie-relay-$os-$arch"
		codesign --verify --strict --verbose=2 "dist/menagerie-relay-$os-$arch"
	fi
done
( cd dist && shasum -a 256 menagerie-relay-* > SHA256SUMS && cat SHA256SUMS )

ZIP="dist/menagerie-relay-$TAG-notarize.zip"
( cd dist && ditto -c -k --keepParent menagerie-relay-darwin-arm64 "$(basename "$ZIP")" \
	&& zip -qg "$(basename "$ZIP")" menagerie-relay-darwin-amd64 )

LOG="dist/notarize.log"
set +e
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --timeout "$WAIT" 2>&1 | tee "$LOG"
CODE=${PIPESTATUS[0]}
set -e
ID="$(awk '/^ *id: /{print $2; exit}' "$LOG")"
STATUS="$(awk -F': ' '/^ *status: /{s=$2} END{print s}' "$LOG")"
[ -n "$ID" ] || { echo "release: Apple returned no submission id; read $LOG" >&2; exit 1; }

# Quoted, because the identity carries the team id in parentheses.
cat > dist/notarize.env <<REC
TAG='$TAG'
SUBMISSION_ID='$ID'
STATUS='$STATUS'
IDENTITY='$IDENTITY'
REC
rm -f "$ZIP"

if [ "$CODE" -ne 0 ] || [ "$STATUS" != Accepted ]; then
	echo "release: submission $ID is '$STATUS' (notarytool exit $CODE); publish only after Apple accepts it" >&2
	exit 1
fi
echo "release: $TAG signed and notarized (submission $ID); publish relay-go/dist with gh release create $TAG"
