#!/usr/bin/env bash
set -Eeuo pipefail
trap 'printf "Failed check at line %s (caller %s)\n" "$LINENO" "${BASH_LINENO[0]:-main}"' ERR
umask 077
fixture="$RUNNER_TEMP/teamspeak"
repo="$fixture/repositories/umbrel-apps.git"
mkdir -p "$repo"
host() { docker exec teamspeak-host "$@"; }
umbrel() { host umbreld client "$@"; }
server() { host docker exec teamspeak_server_1 "$@"; }
data=/home/umbrel/umbrel/app-data/teamspeak/data
for attempt in {1..100}; do
  if umbrel user.exists.query >/dev/null 2>&1; then break; fi
  sleep 2
done
umbrel user.register.mutate --name TeamSpeak --password disposable-teamspeak-host >/dev/null
printf 'id: teamspeak\nname: TeamSpeak test\n' > "$repo/umbrel-app-store.yml"
if [[ $1 == upgrade ]]; then
  cp -r legacy/teamspeak "$repo/"
  sed -i '/^disabled: true/d' "$repo/teamspeak/umbrel-app.yml"
  # Do not accept the EULA for a CI run. The old entrypoint will print it and exit.
  sed -i 's/TS3SERVER_LICENSE: accept/TS3SERVER_LICENSE: view/' "$repo/teamspeak/docker-compose.yml"
else
  cp -r candidate/teamspeak "$repo/"
fi
git -C "$repo" init -q --initial-branch=main
git -C "$repo" add .
git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm TeamSpeak
npm install --prefix "$fixture" --ignore-scripts --no-audit --no-fund node-git-server@1.0.0
node .github/tests/teamspeak/store.cjs "$fixture" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
for attempt in {1..30}; do [[ -s "$fixture/url" ]] && break; sleep 1; done
umbrel appStore.addRepository.mutate --url "$(cat "$fixture/url")" >/dev/null
umbrel apps.install.mutate --appId teamspeak
if [[ $1 == upgrade ]]; then
  echo 'Exercising the Umbrel 3.13.7 update path with a file fixture and no live voice service'
  host test ! -f "$data/ts3server.sqlitedb"
  host sh -ec 'echo fixture > "$1/keep.txt"; chown 9987:9987 "$1/keep.txt"' sh "$data"
  host docker inspect teamspeak_server_1 | jq -r '.[0].Config.Env[] | select(startswith("TS3SERVER_SERVERADMIN_PASSWORD="))' | sha256sum > "$fixture/old"
  store=$(host find /home/umbrel/umbrel/app-stores/ -path '*/127-*/teamspeak' -type d | head -n1)
  [[ -n "$store" ]]
  tar -C candidate/teamspeak -cf - . | docker exec -i teamspeak-host tar -C "$store" -xf -
  umbrel appStore.registry.query | jq -e 'any(.[].apps[]; .id == "teamspeak" and .version == "3.13.9")' >/dev/null
  umbrel apps.update.mutate --appId teamspeak
  host docker inspect teamspeak_server_1 | jq -r '.[0].Config.Env[] | select(startswith("TS3SERVER_SERVERADMIN_PASSWORD="))' | sha256sum | cmp -s - "$fixture/old"
  host grep -qx fixture "$data/keep.txt"
fi
umbrel apps.details.query --appId teamspeak | jq -e '.port == 50371 and .version == "3.13.9"' >/dev/null
domain=$(host busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostNameFqdn | cut -d '"' -f2)
[[ $domain =~ ^[A-Za-z0-9.-]+\.local$ ]]
origin="https://$domain:50371"
umbrel lanIngress.getCertificateStatus.query | jq -er .caCertificate > "$fixture/ca.crt"
request() {
  curl --noproxy '*' --cacert "$fixture/ca.crt" \
    --resolve "$domain:443:127.0.0.1" --resolve "$domain:50371:127.0.0.1" \
    --max-time 15 -sS "$@"
}
client() { request -b "$fixture/cookies" -H "Origin: $origin" "$@"; }
request -f -c "$fixture/cookies" -H "Origin: https://$domain" -H 'Content-Type: application/json' \
  --data '{"password":"disposable-teamspeak-host"}' "https://$domain/trpc/user.login" -o /dev/null
check() {
  for attempt in {1..70}; do
    if client -f "$origin/" 2>/dev/null | grep -q 'Set up TeamSpeak'; then break; fi
    sleep 2
  done
  client -f "$origin/" | grep -q 'Set up TeamSpeak'
  client -f "$origin/license" | sha256sum | grep -q '^9e96b4e4c62a5e65f5e357373ed9585301c8071e81c3f84b206acb4d88ba3f71 '
  [[ $(request -o /dev/null -w '%{http_code}' "$origin/") == 302 ]]
  [[ $(client -o /dev/null -w '%{http_code}' -d "agree=$(printf '%064d' 0)" "$origin/accept") == 403 ]]
  server sh -ec 'test ! -e .ts3server_license_accepted && test ! -e ts3server.sqlitedb && test -w .'
  host docker inspect teamspeak_ui_1 | jq -e '.[0] | .State.Running and (.NetworkSettings.Networks | keys == ["teamspeak_teamspeak"]) and (.HostConfig.PortBindings | keys == ["30033/tcp","9987/udp"])' >/dev/null
  host docker inspect teamspeak_server_1 | jq -e '.[0] | .State.Running and .Config.User=="9987:9987" and .HostConfig.ReadonlyRootfs and (.HostConfig.NetworkMode | startswith("container:")) and (.HostConfig.PortBindings // {} | length == 0)' >/dev/null
}
echo 'Verifying the license gate and HTTPS'
check
echo 'Launching the official binary to the license prompt'
server sh -ec '
  bin=$(echo /tmp/tmp*/teamspeak3-server_linux_amd64)
  sha256sum "$bin/ts3server" | grep -q "^9e37899d3cf2b81e449ba1b23cb78cec98e6ae3116f7bc05422e5160b6d60c5f "
  if [ "$(uname -m)" = aarch64 ]; then
    root=$(dirname "$bin")
    export BOX64_LD_LIBRARY_PATH="$bin:$root/usr/x86_64-linux-gnu/lib" BOX64_DYNACACHE=0 BOX64_DYNAREC_STRONGMEM=1
    set -- "$root/usr/bin/box64" "$bin/ts3server"
  else
    export LD_LIBRARY_PATH="$bin"
    set -- "$bin/ts3server"
  fi
  result=$("$@" 2>&1) || true
  echo "$result" | head -n 16
  echo "$result" | grep -q TS3SERVER_LICENSE
  echo persisted > restart-test
'
umbrel apps.stop.mutate --appId teamspeak
umbrel apps.start.mutate --appId teamspeak
check
server grep -qx persisted restart-test
echo 'Verified package, Umbrel login, both license guards, isolated ports, binary and restart.'

# Verify the unmodified manager behind the proxy, with a stub rather than an
# accepted license or a real voice service. This namespace belongs to the UI.
echo 'Simulating ServerQuery readiness on loopback to test the manager handover'
host docker stop teamspeak_server_1 >/dev/null
host docker exec -d teamspeak_ui_1 node -e 'require("net").createServer(s=>s.end()).listen(10011,"127.0.0.1")'
for attempt in {1..25}; do
  if client -f "$origin/" -o "$fixture/index" 2>/dev/null && grep -iq 'id=\x27\?["]*app' "$fixture/index"; then break; fi
  sleep 1
done
grep -iq 'id=["]*app' "$fixture/index"
client -f "$origin/socket.io/?EIO=4&transport=polling" | grep -q '^0{"sid":'
host docker exec teamspeak_ui_1 node -e '
  const dns = require("node:dns").promises
  Promise.all(["teamspeakserver1", "teamspeak_server_1"].map(async name => {
    if ((await dns.lookup(name)).address !== "127.0.0.1") process.exit(1)
  }))'
echo 'Manager UI and Socket.IO available through Umbrel. Legacy login aliases retained.'
