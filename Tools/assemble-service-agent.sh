#!/bin/sh
# The distribution target supplies the base host and the selected signed providers.
set -eu
staging=$(mktemp -d "$TEMP_DIR/provider-host.XXXXXX")
trap 'rm -rf "$staging"' EXIT
host="$staging/ServiceAgent.app"
/usr/bin/ditto "$SCRIPT_INPUT_FILE_1" "$host"
extensions="$host/Contents/Extensions"
/bin/mkdir -p "$extensions"
i=2
while [ "$i" -lt "$SCRIPT_INPUT_FILE_COUNT" ]; do
    provider=$(/usr/bin/printenv "SCRIPT_INPUT_FILE_$i")
    /usr/bin/ditto "$provider" "$extensions/$(basename "$provider")"
    i=$((i + 1))
done
if [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:?missing signing identity}" \
        --preserve-metadata=identifier,entitlements,flags,runtime,requirements \
        --generate-entitlement-der "$host"
fi
# A rebuilt product must also drop providers removed from the distribution.
/bin/mkdir -p "$SCRIPT_OUTPUT_FILE_0"
/usr/bin/rsync -a --checksum --delete "$host/" "$SCRIPT_OUTPUT_FILE_0/"
