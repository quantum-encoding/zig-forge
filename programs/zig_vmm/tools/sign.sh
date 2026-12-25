#!/usr/bin/env bash
# Sign zvmm for this Mac, with no identity, so that it may use Hypervisor.framework:
#   tools/sign.sh zig-out/bin/zvmm
set -euo pipefail
entitlements=$(mktemp)
trap 'unlink "$entitlements"' EXIT
cat > "$entitlements" <<'END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>
END
codesign --sign - --force --entitlements "$entitlements" "$1"
