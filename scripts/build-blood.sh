#!/usr/bin/env bash
# Builds the app in blood/ and signs it.
#
# Without options it makes build/Poscar Blood.app, a development build with its own name, passwords
# and data in ~/Library/Application Support/Poscar Blood, so it never touches the installed app.
#
# Options:
#   --release  make build/Poscar.app, which takes the place of the installed app and uses its mail
#   --zip      also create build/Poscar-<version>.zip for a release; needs --release
#   --seed     start a development build from a copy of the installed app's accounts and mail,
#              replacing an earlier copy
#   --run      start the development build after building
#
# Environment:
#   POSCAR_VERSION        version written into Info.plist (e.g. 1.2.0)
#   POSCAR_SIGN_IDENTITY  code signing identity (default: "Poscar Dev")
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${POSCAR_SIGN_IDENTITY:-Poscar Dev}"
VERSION="${POSCAR_VERSION:-}"
SOURCE="$HOME/Library/Application Support/Poscar"
DATA="$HOME/Library/Application Support/Poscar Blood"
BLOOD="$(command -v blood || echo "$HOME/.blood/bin/blood")"

RELEASE=false
ZIP=false
SEED=false
RUN=false
for arg in "$@"; do
  case "$arg" in
    --release) RELEASE=true ;;
    --zip) ZIP=true ;;
    --seed) SEED=true ;;
    --run) RUN=true ;;
    *) echo "Error: unknown option $arg (expected --release, --zip, --seed or --run)" >&2; exit 1 ;;
  esac
done

if $RELEASE && { $SEED || $RUN; }; then
  echo "Error: --seed and --run are for development builds" >&2
  exit 1
fi
if $ZIP && ! $RELEASE; then
  echo "Error: --zip needs --release" >&2
  exit 1
fi
if [[ -n "$VERSION" && ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Error: POSCAR_VERSION must look like 1.2.3, got \"$VERSION\"" >&2
  exit 1
fi
if ! security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
  echo "Error: signing identity \"$IDENTITY\" not found. Run scripts/create-cert.sh first." >&2
  exit 1
fi

if $RELEASE; then
  APP="$ROOT/build/Poscar.app"
  EXECUTABLE="Poscar"
else
  APP="$ROOT/build/Poscar Blood.app"
  EXECUTABLE="PoscarBlood"
fi
PLIST="$APP/Contents/Info.plist"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
(cd "$ROOT/blood" && "$BLOOD" build poscar.main -o "$APP/Contents/MacOS/$EXECUTABLE")
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/Mascot.png" "$APP/Contents/Resources/"
cp "$ROOT/Resources/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 15.0" "$PLIST"

if $RELEASE; then
  cp -R "$ROOT/Resources/en.lproj" "$APP/Contents/Resources/"
else
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleIdentifier io.github.aleksandargosevski.poscar.blood" \
    -c "Set :CFBundleName Poscar Blood" \
    -c "Set :CFBundleDisplayName Poscar Blood" \
    -c "Set :CFBundleExecutable $EXECUTABLE" \
    -c "Delete :LSHasLocalizedDisplayName" \
    -c "Delete :CFBundleURLTypes" "$PLIST"
fi
if [[ -n "$VERSION" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $VERSION" "$PLIST"
fi

for GOOGLE_ENV in "$ROOT/scripts/google-client.env" "$ROOT/../poscar/scripts/google-client.env"; do
  # shellcheck source=/dev/null
  [[ -z "${POSCAR_GOOGLE_CLIENT_ID:-}" && -f "$GOOGLE_ENV" ]] && source "$GOOGLE_ENV"
done
if [[ -n "${POSCAR_GOOGLE_CLIENT_ID:-}" && -n "${POSCAR_GOOGLE_CLIENT_SECRET:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :PoscarGoogleClientID string $POSCAR_GOOGLE_CLIENT_ID" \
    -c "Add :PoscarGoogleClientSecret string $POSCAR_GOOGLE_CLIENT_SECRET" "$PLIST"
else
  echo "Note: no Google client configured (scripts/google-client.env), so Google sign-in is disabled." >&2
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$PLIST")"
xattr -cr "$APP"
codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict "$APP"
if $RELEASE; then
  # Keep the build copy out of Launch Services, so notifications and the Dock take name and icon
  # from the installed app rather than from whichever copy macOS saw first.
  LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
fi
echo "Built $APP"

if $ZIP; then
  ZIP_PATH="$ROOT/build/Poscar-${VERSION:-dev}.zip"
  rm -f "$ZIP_PATH"
  # Without these flags ditto stores metadata as ._* files, which plain unzip (used by Homebrew)
  # extracts into the bundle and thereby breaks the code signature.
  ditto -c -k --keepParent --norsrc --noextattr --noacl --noqtn "$APP" "$ZIP_PATH"
  echo "Created $ZIP_PATH"
fi

if $SEED; then
  if pgrep -xq PoscarBlood; then
    echo "Error: quit Poscar Blood before replacing its data" >&2
    exit 1
  fi
  mkdir -p "$DATA"
  chmod 700 "$DATA"
  rm -f "$DATA"/mail.sqlite*
  cp "$SOURCE/accounts.json" "$DATA/"
  sqlite3 "file:$SOURCE/mail.sqlite?mode=ro" ".backup '$DATA/mail.sqlite'"
  # What the installed app still has to send is its own to send.
  sqlite3 "$DATA/mail.sqlite" "DELETE FROM pending_action; DELETE FROM outbox;"
  echo "Copied accounts and mail into $DATA"
fi

if $RUN; then
  open "$APP"
fi
