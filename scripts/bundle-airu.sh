#!/bin/sh
set -eu

# Sign copies, never the vendored originals. Encoders inherit only the app's sandbox.
destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Encoders"
/usr/bin/ditto "$SRCROOT/Vendor/Airu/Encoders" "$destination"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [ -z "$identity" ]; then identity="-"; fi
# Ad-hoc signatures have no Team ID; hardened library validation cannot match them.
# Developer ID builds keep the hardened runtime, with all helpers signed by the same team.
sign_options=runtime
if [ "$identity" = "-" ]; then sign_options=0; fi
for library in "$destination"/lib/*; do
    /usr/bin/codesign --force --sign "$identity" --options "$sign_options" --timestamp=none "$library"
done
for encoder in "$destination"/bin/*; do
    /usr/bin/codesign --force --sign "$identity" --options "$sign_options" --timestamp=none \
        --entitlements "$SRCROOT/Config/AiruEncoder.entitlements" "$encoder"
done
/usr/bin/python3 "$SRCROOT/scripts/update-airu-manifest.py" "$destination"
