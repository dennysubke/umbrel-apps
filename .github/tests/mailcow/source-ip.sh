#!/usr/bin/env bash
source .github/tests/mailcow/helpers.sh
# Run a normal SMTP greeting from a second LAN peer on the disposable runner.
sudo ip netns add mailcow-peer
cleanup() {
  [[ -z "${peer_pid:-}" ]] || kill "$peer_pid" 2>/dev/null || true
  sudo ip netns delete mailcow-peer || true
  sudo ip link delete mc-host 2>/dev/null || true
}
trap cleanup EXIT
sudo ip link add mc-host type veth peer name mc-peer
sudo ip link set mc-peer netns mailcow-peer
sudo ip addr add 198.18.96.1/30 dev mc-host
sudo ip link set mc-host up
sudo ip netns exec mailcow-peer ip addr add 198.18.96.2/30 dev mc-peer
sudo ip netns exec mailcow-peer ip link set lo up
sudo ip netns exec mailcow-peer ip link set mc-peer up
ready="$RUNNER_TEMP/mailcow-peer-ready"
sudo ip netns exec mailcow-peer python3 - "$ready" <<'PY' &
import socket, sys, time
from pathlib import Path
with socket.create_connection(("198.18.96.1",12587), timeout=20) as peer:
    assert peer.recv(4096).startswith(b"220")
    Path(sys.argv[1]).touch()
    time.sleep(20)
PY
peer_pid=$!
for attempt in $(seq 1 40); do [[ ! -e "$ready" ]] || break; sleep 1; done
test -e "$ready"
# Linux tcp/tcp6 reports IPv4 address words in native (little-endian) order on both architectures.
in_service postfix-mailcow cat /proc/net/tcp /proc/net/tcp6 | awk '$2 ~ /:024B$/ && $3 ~ /026012C6:/ && $4=="01" {matched=1} END {exit !matched}'
echo 'Postfix saw the original SMTP client 198.18.96.2'
