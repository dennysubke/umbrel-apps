#!/usr/bin/env bash
set -Eeuo pipefail
trap 'printf "Failed validation at line %s\n" "$LINENO" >&2' ERR
umask 077
fixture="$RUNNER_TEMP/dashy"
repo="$fixture/repositories/umbrel-apps.git"
mkdir -p "$repo"
cp -r candidate/dashy "$repo/"
cp .github/tests/dashy/browser.cjs "$fixture/"
printf 'id: dashy\nname: Dashy test\n' > "$repo/umbrel-app-store.yml"
git -C "$repo" init -q --initial-branch=main
git -C "$repo" add .
git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm Dashy
node .github/tests/dashy/store.cjs "$fixture" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT

host() { docker exec dashy-host "$@"; }
umbrel() { host umbreld client "$@"; }
web() { host docker exec dashy_web_1 "$@"; }
for attempt in {1..100}; do
  if umbrel user.exists.query >/dev/null 2>&1; then break; fi
  sleep 2
done
TEST_PASSWORD=$(openssl rand -hex 18)
export TEST_PASSWORD
umbrel user.register.mutate --name Dashy --password "$TEST_PASSWORD" >/dev/null
umbrel appStore.addRepository.mutate --url "$(cat "$fixture/url")" >/dev/null
# Umbrel starts this image before installing the first app. Report pull failures separately.
compat=/opt/umbreld/source/modules/apps/legacy-compat/docker-compose.yml
image=$(host cat "$compat" | grep -Eo 'ghcr.io/getumbrel/tor:[^@ ]+@sha256:[a-f0-9]{64}' || true)
if [[ -n "$image" ]]; then
  for attempt in 1 2 3; do
    if host docker pull "$image"; then break; fi
    sleep 5
  done
fi
umbrel apps.install.mutate --appId dashy
umbrel apps.details.query --appId dashy | jq -e '.port == 4445 and .version == "4.10.4"' >/dev/null
domain=$(host busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostNameFqdn | cut -d '"' -f2)
[[ $domain =~ ^[A-Za-z0-9.-]+\.local$ ]]
origin="https://$domain:4445"
umbrel lanIngress.getCertificateStatus.query | jq -er .caCertificate > "$fixture/ca.crt"
request() {
  curl --noproxy '*' --cacert "$fixture/ca.crt" \
    --resolve "$domain:443:127.0.0.1" --resolve "$domain:4445:127.0.0.1" \
    --max-time 15 -sS "$@"
}
client() { request -b "$fixture/cookies" -H "Origin: $origin" "$@"; }
jq -nc '{password: env.TEST_PASSWORD}' | request -f -c "$fixture/cookies" -H "Origin: https://$domain" \
  --json @- "https://$domain/trpc/user.login" -o /dev/null
ready() {
  for attempt in {1..60}; do
    if client -f "$origin/conf.yml" > "$fixture/conf" 2>/dev/null && grep -Fq "$1" "$fixture/conf"; then
      client -f "$origin/healthz" >/dev/null
      return 0
    fi
    sleep 2
  done
  return 1
}
echo 'Checking initial configuration, Umbrel login and HTTP/HTTPS launch'
ready 'Welcome to your new dashboard'
status=$(request -o /dev/null -w '%{http_code}' "$origin/conf.yml")
[[ $status =~ ^(302|303|307|308|401|403)$ ]]
web sh -ec 'test "$(id -u)" = 1000 && cmp dist/conf.yml user-data/conf.yml && test -w user-data && test -w user-data/conf.yml'
web node /app/services/healthcheck.js
host docker inspect dashy_web_1 | jq -e '.[0] | .State.Running and (.Mounts | any(.Destination == "/app/user-data" and .RW)) and ((.HostConfig.PortBindings // {}) | length == 0)' >/dev/null
node "$fixture/browser.cjs" 'Getting Started'
echo 'Saving a dashboard via the Umbrel HTTPS gateway'
edited='pageInfo:
  title: My dashboard
sections:
  - name: Favorites
    items:
      - title: Umbrel docs
        url: https://umbrel.com/
'
jq -nc --arg config "$edited" '{config: $config}' |
  client -f --json @- "$origin/config-manager/save" | jq -e '.success == true'
web sh -ec 'mkdir -p user-data/item-icons && echo saved > user-data/item-icons/test.txt'
echo 'Restarting through Umbrel and checking the saved bookmark, icon file and backup'
umbrel apps.stop.mutate --appId dashy
umbrel apps.start.mutate --appId dashy
ready 'Umbrel docs'
[[ $(client -f "$origin/item-icons/test.txt") == saved ]]
web sh -ec 'grep -l "Welcome to your new dashboard" user-data/config-backups/conf-*.backup.yml'
node "$fixture/browser.cjs" 'Umbrel docs'
web node /app/services/healthcheck.js
echo 'Fresh install, authentication, browser, dashboard editing, restart and persistence passed.'
