#!/usr/bin/env bash
set -Eeuo pipefail
trap 'printf "SimpleX Chat check failed at line %s\n" "$LINENO" >&2' ERR
umask 077
app=simplex-chat
container=${app}_chat_1
fixture="$RUNNER_TEMP/simplex-chat"
repo="$fixture/repositories/umbrel-apps.git"
mkdir -p "$repo"
host() { docker exec simplex-chat-host "$@"; }
umbrel() { host umbreld client "$@"; }
chat() { host docker exec "$container" "$@"; }

cp -r "candidate/$app" "$repo/"
printf 'id: simplex\nname: SimpleX test\n' > "$repo/umbrel-app-store.yml"
git -C "$repo" init -q --initial-branch=main
git -C "$repo" add .
git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm 'Install SimpleX Chat'
npm install --prefix "$fixture" --ignore-scripts --no-audit --no-fund node-git-server@1.0.0
node .github/tests/simplex-chat/store.cjs "$fixture" &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
for attempt in {1..100}; do
  if [[ -s $fixture/url ]] && umbrel user.exists.query >/dev/null 2>&1; then break; fi
  sleep 2
done
TEST_PASSWORD=$(openssl rand -hex 18)
export TEST_PASSWORD
umbrel user.register.mutate --name Owner --password "$TEST_PASSWORD" >/dev/null
umbrel appStore.addRepository.mutate --url "$(cat "$fixture/url")" >/dev/null
umbrel apps.install.mutate --appId "$app"
umbrel apps.details.query --appId "$app" > "$fixture/details.json"
jq -e '.requiresHttps and .port == 8965 and .version == "7.1.7" and .id == "simplex-chat"' "$fixture/details.json" >/dev/null

domain=$(host busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostNameFqdn | cut -d '"' -f2)
[[ $domain =~ ^[A-Za-z0-9.-]+\.local$ ]]
printf '127.0.0.1 %s\n' "$domain" | sudo tee -a /etc/hosts >/dev/null
export NODE_EXTRA_CA_CERTS="$fixture/ca.crt"
umbrel lanIngress.getCertificateStatus.query | jq -er .caCertificate > "$NODE_EXTRA_CA_CERTS"
mkdir -p "$HOME/.pki/nssdb"
if [[ ! -f "$HOME/.pki/nssdb/cert9.db" ]]; then
  certutil -N -d "sql:$HOME/.pki/nssdb" --empty-password
fi
certutil -A -d "sql:$HOME/.pki/nssdb" -t 'C,,' -n simplex-chat-umbrel-ci -i "$NODE_EXTRA_CA_CERTS"

ready() {
  for attempt in {1..120}; do
    if host docker inspect "$container" 2>/dev/null | jq -e '.[0].State.Health.Status == "healthy"' >/dev/null &&
        chat test -s /config/.local/share/simplex/simplex_v1_chat.db &&
        chat test -s /config/.local/share/simplex/simplex_v1_agent.db; then return; fi
    sleep 2
  done
  return 1
}
ready

host docker inspect "$container" | jq -e --arg origin "SELKIES_ALLOWED_ORIGINS=https://$domain:8965" '.[0] |
  (.HostConfig.Privileged | not) and (.HostConfig.PortBindings // {} | length == 0) and
  (.NetworkSettings.Networks | keys == ["simplex-chat_desktop"]) and
  (.Config.Env | index($origin) != null) and
  (.Mounts | any(.Destination == "/runtime" and (.RW | not))) and
  (.Mounts | all(.Destination != "/exchange"))' >/dev/null
chat pgrep -u 1000 -x simplex
chat grep -q '^java-options=-Djpackage.app-version=7.1.7$' /runtime/client/lib/app/simplex.cfg
[[ $(chat uname -m) == "$(uname -m)" ]]
[[ $(curl --noproxy '*' --cacert "$NODE_EXTRA_CA_CERTS" --max-time 10 -sS -o /dev/null -w '%{http_code}' "https://$domain:8965/") == 302 ]]
python3 .github/tests/simplex-chat/browser.py "$domain" install

echo 'Testing the optional file exchange folder'
umbrel files.createDirectory.mutate --path '/Home/Attachments' >/dev/null
umbrel files.createDirectory.mutate --path '/Home/Attachments/from-files' >/dev/null
umbrel apps.setSettings.mutate --appId "$app" --folderAccess '[{"id":"exchange","sourcePath":"/Home/Attachments"}]' >/dev/null
for attempt in {1..60}; do
  if chat test -d /exchange/from-files 2>/dev/null; then break; fi
  sleep 2
done
chat test -d /exchange/from-files
ready
host docker exec --user 1000:1000 "$container" sh -ec '
  test ! -w /runtime/client/bin/simplex
  echo "attachment" > /exchange/example.txt
  echo "profile" > /config/.config/simplex/persistence-test
'
[[ $(host cat "/home/umbrel/umbrel/home/Attachments/example.txt") == attachment ]]
identity=$(chat stat -c '%i' /config/.local/share/simplex/simplex_v1_chat.db)
client=$(chat stat -c '%i' /runtime/client/bin/simplex)
echo 'Restarting SimpleX Chat with the same profile and attachment folder'
umbrel apps.stop.mutate --appId "$app"
umbrel apps.start.mutate --appId "$app"
ready
[[ $(chat cat /config/.config/simplex/persistence-test) == profile ]]
[[ $(chat cat /exchange/example.txt) == attachment ]]
[[ $(chat stat -c '%i' /config/.local/share/simplex/simplex_v1_chat.db) == "$identity" ]]
[[ $(chat stat -c '%i' /runtime/client/bin/simplex) == "$client" ]]
python3 .github/tests/simplex-chat/browser.py "$domain" restart
host docker logs --tail 8 simplex-chat_setup_1 2>&1 | grep -F 'Using cached SimpleX Chat'
host docker logs "$container" 2>&1 | grep -Ei 'error:|failed to start|unhandled|exception|denied' | cut -c1-200 || true
echo "Verified SimpleX Chat on $(uname -m)"
