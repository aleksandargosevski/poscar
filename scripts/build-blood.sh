#!/usr/bin/env bash
# Builds the Blood version as build/Poscar Blood.app, next to the Swift app and without touching it.
#
# Options:
#   --seed  start from a copy of the Swift app's accounts and mail, replacing an earlier copy
#   --run   start the app after building
#
# It keeps its data in ~/Library/Application Support/Poscar Blood. macOS asks once whether it may
# read the passwords the Swift app saved.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Poscar Blood.app"
PLIST="$APP/Contents/Info.plist"
IDENTITY="${POSCAR_SIGN_IDENTITY:-Poscar Dev}"
SOURCE="$HOME/Library/Application Support/Poscar"
DATA="$HOME/Library/Application Support/Poscar Blood"
BLOOD="$(command -v blood || echo "$HOME/.blood/bin/blood")"

SEED=false
RUN=false
for arg in "$@"; do
  case "$arg" in
    --seed) SEED=true ;;
    --run) RUN=true ;;
    *) echo "Error: unknown option $arg (expected --seed or --run)" >&2; exit 1 ;;
  esac
done

if ! security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
  echo "Error: signing identity \"$IDENTITY\" not found. Run scripts/create-cert.sh first." >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
(cd "$ROOT/blood" && "$BLOOD" build poscar.main -o "$APP/Contents/MacOS/PoscarBlood")
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/Mascot.png" "$APP/Contents/Resources/"
cp "$ROOT/Resources/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleIdentifier io.github.aleksandargosevski.poscar.blood" \
  -c "Set :CFBundleName Poscar Blood" \
  -c "Set :CFBundleDisplayName Poscar Blood" \
  -c "Set :CFBundleExecutable PoscarBlood" \
  -c "Set :LSMinimumSystemVersion 15.0" \
  -c "Delete :LSHasLocalizedDisplayName" \
  -c "Delete :CFBundleURLTypes" "$PLIST"

for GOOGLE_ENV in "$ROOT/scripts/google-client.env" "$ROOT/../poscar/scripts/google-client.env"; do
  # shellcheck source=/dev/null
  [[ -z "${POSCAR_GOOGLE_CLIENT_ID:-}" && -f "$GOOGLE_ENV" ]] && source "$GOOGLE_ENV"
done
if [[ -n "${POSCAR_GOOGLE_CLIENT_ID:-}" && -n "${POSCAR_GOOGLE_CLIENT_SECRET:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :PoscarGoogleClientID string $POSCAR_GOOGLE_CLIENT_ID" \
    -c "Add :PoscarGoogleClientSecret string $POSCAR_GOOGLE_CLIENT_SECRET" "$PLIST"
else
  echo "Note: no Google client configured (scripts/google-client.env), so Gmail accounts cannot connect." >&2
fi

xattr -cr "$APP"
codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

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
  # What the Swift app still has to send is its own to send.
  sqlite3 "$DATA/mail.sqlite" "DELETE FROM pending_action; DELETE FROM outbox;"
  echo "Copied accounts and mail into $DATA"
fi

if $RUN; then
  open "$APP"
fi
