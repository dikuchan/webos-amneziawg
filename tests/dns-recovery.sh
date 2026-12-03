#!/bin/sh
# Test the production restore script in a disposable Linux container.
# Mount IDs come from the real kernel; no mount or unmount is performed.
set -eu
[ -f /.dockerenv ] || {
  echo 'Run this test in its disposable Docker container.' >&2
  exit 1
}
DNS_SCRIPT=${1:?Pass the production dns.sh path}
STATE=/var/lib/webosbrew/amneziawg/run/dns
[ ! -e "$STATE" ] || {
  echo 'DNS recovery state already exists; refusing to replace it.' >&2
  exit 1
}
WORK=$(mktemp -d)
cleanup() { rm -rf "$STATE" "$WORK"; }
trap cleanup EXIT HUP INT TERM
cp /etc/resolv.conf "$WORK/resolv.before"
mkdir "$WORK/bin"
export DNS_TEST_UNMOUNT_MARKER="$WORK/unmount-called"
cat >"$WORK/bin/umount" <<'UNMOUNT'
#!/bin/sh
: >"$DNS_TEST_UNMOUNT_MARKER"
exit 1
UNMOUNT
chmod 700 "$WORK/bin/umount"
PATH="$WORK/bin:$PATH"
export PATH
resolver_mount=$(awk '$5=="/etc/resolv.conf" {id=$1} END {print id}' /proc/self/mountinfo)
other_mount=$(awk '$5=="/proc" {id=$1} END {print id}' /proc/self/mountinfo)
[ -n "$resolver_mount" ] && [ -n "$other_mount" ] && [ "$resolver_mount" != "$other_mount" ]

prepare_state() {
  mkdir -p "$STATE"
  cat /proc/sys/kernel/random/boot_id >"$STATE/boot-id"
  printf '/etc/resolv.conf\n' >"$STATE/target"
  printf '%s\n' "$resolver_mount" >"$STATE/original-mount-id"
  printf '%s\n' "$1" >"$STATE/mount-id"
  printf 'nameserver 203.0.113.53\n' >"$STATE/resolv.conf"
}

test_reused_id_at_another_path() {
  # Arrange: the saved DNS mount is gone; its ID now identifies another path.
  prepare_state "$other_mount"

  # Act.
  sh "$DNS_SCRIPT" restore

  # Assert: stale state is cleared without touching either live mount.
  [ ! -e "$STATE" ]
  [ ! -e "$DNS_TEST_UNMOUNT_MARKER" ]
  cmp /etc/resolv.conf "$WORK/resolv.before"
  awk -v id="$other_mount" '$1==id && $5=="/proc" {found=1} END {exit !found}' /proc/self/mountinfo
  echo 'PASS: reused mount ID at another path does not block DNS recovery'
}

test_foreign_mount_at_dns_target() {
  # Arrange: the recorded ID is at the resolver path, but its inode is foreign.
  prepare_state "$resolver_mount"

  # Act.
  if sh "$DNS_SCRIPT" restore >"$WORK/foreign-result" 2>&1; then
    echo 'Foreign DNS mount was accepted as owned.' >&2
    exit 1
  fi

  # Assert: keep recovery state and never attempt to unmount the foreign file.
  [ -d "$STATE" ]
  [ ! -e "$DNS_TEST_UNMOUNT_MARKER" ]
  cmp /etc/resolv.conf "$WORK/resolv.before"
  rm -rf "$STATE"
  echo 'PASS: foreign resolver mount is left alone and recovery state retained'
}

test_reused_id_at_another_path
test_foreign_mount_at_dns_target
