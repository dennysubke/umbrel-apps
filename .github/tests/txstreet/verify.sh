#!/usr/bin/env bash
set -Eeuo pipefail
trap 'printf "TxStreet verification failed at line %s\n" "$LINENO" >&2' ERR
umask 077
app=txstreet
fixture="$RUNNER_TEMP/txstreet"
repo="$fixture/repositories/umbrel-apps.git"
mkdir -p "$repo"
host() { docker exec street-host "$@"; }
umbrel() { host umbreld client "$@"; }

cp -r "candidate/$app" "$repo/"
printf 'id: txstreet\nname: TxStreet test\n' > "$repo/umbrel-app-store.yml"
git -C "$repo" init -q --initial-branch=main
git -C "$repo" add .
git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm 'Install TxStreet'
npm install --prefix "$fixture" --ignore-scripts --no-audit --no-fund node-git-server@1.0.0
node .github/tests/txstreet/store.cjs "$fixture" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
echo 'Waiting for the disposable umbrelOS host.'
for attempt in {1..60}; do
  if [[ -s $fixture/url ]] && timeout 15 docker exec street-host umbreld client user.exists.query >/dev/null 2>&1; then break; fi
  if (( attempt % 5 == 0 )); then echo "Still waiting for the host, attempt $attempt."; fi
  sleep 3
done
echo 'Registering the disposable owner.'
TEST_PASSWORD=$(openssl rand -hex 18)
export TEST_PASSWORD
umbrel user.register.mutate --name Owner --password "$TEST_PASSWORD" >/dev/null
echo 'Adding the TxStreet package to the registry.'
umbrel appStore.addRepository.mutate --url "$(cat "$fixture/url")" >/dev/null

# Preconfigure only the disposable CI installation. Never fund a real wallet.
host sh -ec '
  dir=/home/umbrel/umbrel/app-data/bitcoin/data/app
  mkdir -p "$dir"
  test ! -f "$dir/settings.json"
  printf "%s\n" "{\"chain\":\"regtest\",\"txindex\":false,\"prune\":1}" > "$dir/settings.json"
  chown -R 1000:1000 /home/umbrel/umbrel/app-data/bitcoin
'
# The Umbrel CLI exits immediately after writing JSON. Writing to a regular
# file inside the host avoids truncated registry output on a Docker pipe.
registry_ready() {
  host sh -ec 'umbreld client appStore.registry.query > /tmp/txstreet-registry.json && cat /tmp/txstreet-registry.json' |
    jq -e '[.[].apps[].id] | contains(["bitcoin", "txstreet"])' >/dev/null
}
for attempt in {1..50}; do
  if registry_ready; then break; fi
  if (( attempt % 5 == 0 )); then echo "Waiting for both apps, attempt $attempt."; fi
  sleep 4
done
registry_ready
echo 'Both apps are visible. Installing Bitcoin Node on a disposable chain.'
umbrel apps.install.mutate --appId bitcoin
btc() { host docker exec bitcoin_app_1 bitcoin-cli -datadir=/data/bitcoin -regtest -rpcconnect=127.0.0.1 -rpcport=8332 "$@"; }
for attempt in {1..90}; do
  if btc getblockchaininfo 2>/dev/null | jq -e '.chain == "regtest"' >/dev/null; then break; fi
  sleep 2
done
btc getblockchaininfo | jq -e '.chain == "regtest" and .pruned' >/dev/null
echo 'Bitcoin Core is running in pruned regtest mode.'
btc createwallet street-test >/dev/null
btc generatetoaddress 105 "$(btc getnewaddress)" >/dev/null
umbrel apps.install.mutate --appId "$app"
umbrel apps.details.query --appId "$app" | jq -e '.port == 18959 and .version == "1.0.0"' >/dev/null
domain=$(host busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostNameFqdn | cut -d '"' -f2)
[[ $domain =~ ^[A-Za-z0-9.-]+\.local$ ]]
printf '127.0.0.1 %s\n' "$domain" | sudo tee -a /etc/hosts >/dev/null
umbrel lanIngress.getCertificateStatus.query | jq -er .caCertificate > "$fixture/ca.crt"
export STREET_ORIGIN="https://$domain:18959"
export NODE_EXTRA_CA_CERTS="$fixture/ca.crt"
mkdir -p "$HOME/.pki/nssdb"
if [[ ! -f "$HOME/.pki/nssdb/cert9.db" ]]; then
  certutil -N -d "sql:$HOME/.pki/nssdb" --empty-password
fi
certutil -A -d "sql:$HOME/.pki/nssdb" -t 'C,,' -n txstreet-test -i "$fixture/ca.crt"

check() {
  for attempt in {1..60}; do
    code=$(curl --noproxy '*' -s --max-time 5 --cacert "$fixture/ca.crt" -o /dev/null -w "%{http_code}" "$STREET_ORIGIN/" || true)
    if [[ $code == 302 ]] && host docker exec txstreet_web_1 wget -qO- http://127.0.0.1:8080/api/street 2>/dev/null |
      jq -e '.chain == "regtest" and .status == "live" and .zmq' >/dev/null; then break; fi
    sleep 2
  done
  echo "HTTPS status before login after $1 is $code"
  host docker exec txstreet_web_1 wget -qO- http://127.0.0.1:8080/api/street |
    jq -e '{status, chain, zmq, height} | select(.chain == "regtest" and .status == "live" and .zmq)'
  host docker inspect txstreet_web_1 | jq -e '.[0] | .State.Running and
    .Config.User == "1000:1000" and .HostConfig.ReadonlyRootfs and
    (.HostConfig.Privileged == false) and (.HostConfig.PortBindings // {} | length == 0) and
    (.Mounts | all(.RW == false))' >/dev/null
  [[ "$(host docker exec txstreet_web_1 uname -m)" == "$(uname -m)" ]]
  umbrel widget.data.query --widgetId txstreet:street |
    jq -e 'select(.type == "four-stats" and .refresh == 10000 and (.items | length) == 4) | {type,refresh}'
  python3 .github/tests/txstreet/browser.py "$1"
  host docker logs txstreet_web_1 > "$fixture/server.log" 2>&1
  if grep -Eiq 'exception|fatal|error|warning|denied' "$fixture/server.log"; then
    echo 'Unexpected error in the application log.' >&2
    exit 1
  fi
  echo "Verified widget through Umbrel and inspected settled logs after $1."
}
check install
umbrel apps.stop.mutate --appId "$app"
umbrel apps.start.mutate --appId "$app"
check restart
