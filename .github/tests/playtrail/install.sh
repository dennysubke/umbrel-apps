#!/usr/bin/env bash
set -Eeuo pipefail
trap 'printf "Playtrail check failed at line %s\n" "$LINENO" >&2' ERR
umask 077
app=playtrail
container=${app}_web_1
fixture="$RUNNER_TEMP/playtrail"
repo="$fixture/repositories/umbrel-apps.git"
mkdir -p "$repo"
host() { docker exec playtrail-host "$@"; }
umbrel() { timeout --kill-after=5s 750 docker exec playtrail-host umbreld client "$@"; }
web() { host docker exec "$container" "$@"; }

cp -r "$app" "$repo/"
printf 'id: playtrail\nname: Playtrail test\n' > "$repo/umbrel-app-store.yml"
git -C "$repo" init -q --initial-branch=main
git -C "$repo" add .
git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm 'Install Playtrail'
npm install --prefix "$fixture" --ignore-scripts --no-audit --no-fund node-git-server@1.0.0
node .github/tests/playtrail/store.cjs "$fixture" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
for attempt in {1..100}; do
  if [[ -s $fixture/url ]] && umbrel user.exists.query >/dev/null 2>&1; then break; fi
  sleep 2
done
password=$(openssl rand -hex 18)
umbrel user.register.mutate --name Owner --password "$password" >/dev/null
umbrel appStore.addRepository.mutate --url "$(cat "$fixture/url")" >/dev/null
echo "Installing Playtrail on $(uname -m)"
umbrel apps.install.mutate --appId "$app"
echo "Checking manifest and data directory"
umbrel apps.details.query --appId "$app" > "$fixture/details.json"
jq -e '.requiresHttps and .port == 14110 and .id == "playtrail" and .version == "0.5.0" and .credentials.username == "admin"' "$fixture/details.json" >/dev/null

domain=$(host busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostNameFqdn | cut -d '"' -f2)
[[ $domain =~ ^[A-Za-z0-9.-]+\.local$ ]]
printf '127.0.0.1 %s\n' "$domain" | sudo tee -a /etc/hosts >/dev/null
export NODE_EXTRA_CA_CERTS="$fixture/ca.crt"
umbrel lanIngress.getCertificateStatus.query | jq -er .caCertificate > "$NODE_EXTRA_CA_CERTS"
mkdir -p "$HOME/.pki/nssdb"
if [[ ! -f "$HOME/.pki/nssdb/cert9.db" ]]; then
  certutil -N -d "sql:$HOME/.pki/nssdb" --empty-password
fi
certutil -A -d "sql:$HOME/.pki/nssdb" -t 'C,,' -n playtrail-umbrel-ci -i "$NODE_EXTRA_CA_CERTS"

ready() {
  for attempt in {1..75}; do
    if host docker inspect "$container" 2>/dev/null | jq -e '.[0].State.Health.Status == "healthy"' >/dev/null; then
      return
    fi
    if host docker inspect "$container" 2>/dev/null | jq -e '.[0].RestartCount > 3' >/dev/null; then
      echo "Web service stopped repeatedly" >&2
      return 1
    fi
    sleep 2
  done
  return 1
}

ready
host docker inspect "$container" | jq -e '.[0] |
  (.HostConfig.Privileged | not) and (.HostConfig.PortBindings // {} | length == 0) and
  .HostConfig.ReadonlyRootfs and .Config.User == "1000:1000" and
  .HostConfig.CapDrop == ["ALL"] and any(.HostConfig.SecurityOpt[]; startswith("no-new-privileges")) and
  any(.Mounts[]; .Destination == "/data" and .RW)' >/dev/null
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *) exit 1 ;;
esac
image=$(host docker inspect -f '{{.Image}}' "$container")
[[ $(host docker image inspect -f '{{.Architecture}}' "$image") == "$arch" ]]
[[ $(web stat -c '%u:%g' /data) == 1000:1000 ]]
web test -s /data/playtrail.db
web printenv ONLINE_METADATA | grep -Fxq true
web printenv PLAYTRAIL_TZ | grep -Fxq Etc/UTC
echo 'Verified storage, image architecture, settings and container privileges'

# Apply the privacy switch before submitting any sample listens.
umbrel apps.setSettings.mutate --appId "$app" --environment '[{"name":"ONLINE_METADATA","value":"false"},{"name":"PLAYTRAIL_TZ","value":"Europe/Berlin"}]' >/dev/null
for attempt in {1..60}; do
  if web printenv ONLINE_METADATA 2>/dev/null | grep -Fxq false; then break; fi
  sleep 2
done
ready
check_ui() {
  web sh -ec 'tr "\0" "\n" < /proc/$(pidof playtrail)/environ | grep -cE "^PLAYTRAIL_DISABLE_(DEEZER|ITUNES|COVER_ART_ARCHIVE|MUSICBRAINZ)=true$"' | grep -qx 4
  web printenv PLAYTRAIL_TZ | grep -Fxq Europe/Berlin
  { printf '%s\n' "$password"; jq -er '.credentials.password | select(length >= 8)' "$fixture/details.json"; } |
    python3 -u .github/tests/playtrail/browser.py "$domain" "$1"
}
check_ui install
umbrel apps.stop.mutate --appId "$app"
umbrel apps.start.mutate --appId "$app"
ready
check_ui restart
[[ $(host docker inspect -f '{{.RestartCount}}' "$container") == 0 ]]
if host docker logs "$container" 2>&1 | grep -Ei 'level=ERROR|panic:|fatal error:' > "$fixture/errors"; then
  echo 'Unexpected error in Playtrail logs'
  exit 1
fi
echo "Verified Playtrail login, scrobbling, ZIP backup and restart on $(uname -m)"
