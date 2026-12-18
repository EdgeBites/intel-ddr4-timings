#!/bin/sh
# Install and enable the optional boot-time apply unit.
# All mapped profile fields are written; the unit refuses to run if the
# read-only anchor self-test fails.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
UNIT=intel-ddr4-timings-apply.service
TEMPLATE="$HERE/$UNIT.in"

if [ ! -f "$TEMPLATE" ]; then
    echo "missing template: $TEMPLATE" >&2
    exit 1
fi

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
sed "s|@PROJECT_DIR@|$ROOT|g" "$TEMPLATE" > "$TMP"
install -m 0644 "$TMP" "/etc/systemd/system/$UNIT"
systemctl daemon-reload
systemctl enable "$UNIT"
systemctl start "$UNIT"

echo
echo "installed and started $UNIT for $ROOT"
systemctl --no-pager --full status "$UNIT" || true
echo
echo "logs: journalctl -u $UNIT -b"
echo "disable: systemctl disable --now $UNIT"
