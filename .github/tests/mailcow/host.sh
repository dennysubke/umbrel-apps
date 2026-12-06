#!/usr/bin/env bash
source .github/tests/mailcow/helpers.sh
wait_for_saved_hostname() {
  local service current attempt
  for attempt in $(seq 1 90); do
    for service in php-fpm sogo dovecot postfix nginx acme watchdog; do
      current=$(in_service "$service-mailcow" printenv MAILCOW_HOSTNAME 2>/dev/null) || current=
      [[ "$current" == mail.example.org ]] || break
    done
    if [[ "$current" == mail.example.org ]]; then
      echo 'All seven hostname-dependent services are running with the saved public hostname'
      return 0
    fi
    if (( attempt % 15 == 0 )); then echo "Waiting for $service to apply the hostname"; fi
    sleep 2
  done
  echo "Saved hostname did not reach $service" >&2
  return 1
}
if [[ $1 == install ]]; then
  for attempt in $(seq 1 120); do
    if umbrel user.exists.query >/dev/null 2>&1; then break; fi
    sleep 3
  done
  umbrel user.register.mutate --name Mailcow --password disposable-mailcow-host >/dev/null
  store="$RUNNER_TEMP/mailcow-store"
  repo="$store/repositories/umbrel-apps.git"
  mkdir -p "$repo"
  cp -a candidate/mailcow "$repo/"
  printf 'id: mailcow\nname: mailcow verification\n' > "$repo/umbrel-app-store.yml"
  git -C "$repo" init -q --initial-branch=main
  git -C "$repo" add .
  git -C "$repo" -c user.name=CI -c user.email=ci@example.invalid commit -qm 'Test submitted mailcow package'
  npm install --prefix "$store" --ignore-scripts --no-audit --no-fund node-git-server@1.0.0
  node fixture/.github/tests/putzonaut/umbrel-git-server.cjs "$store" &
  server_pid=$!
  trap 'kill "$server_pid" 2>/dev/null || true' EXIT
  for attempt in $(seq 1 30); do [[ ! -s "$store/url" ]] || break; sleep 1; done
  umbrel appStore.addRepository.mutate --url "$(cat "$store/url")" >/dev/null
  umbrel apps.install.mutate --appId mailcow
else
  umbrel apps.setSettings.mutate --appId mailcow --environment '[{"name":"MAILCOW_HOSTNAME","value":"mail.example.org"}]' >/dev/null
  # Saving applies the new settings asynchronously. Verify that operation before exercising a separate stop/start.
  wait_for_saved_hostname
  umbrel apps.stop.mutate --appId mailcow
  umbrel apps.start.mutate --appId mailcow
  wait_for_saved_hostname
fi
# Use the LAN hostname so that SNI, HTTP Host and canonical redirects match a real client.
# The direct TLS endpoint uses mailcow credentials. The dashboard adds the Umbrel login.
for attempt in $(seq 1 400); do
  status=$(curl -ksL --noproxy '*' --resolve umbrel.local:12443:127.0.0.1 --max-time 8 \
    https://umbrel.local:12443/admin/ -o "$RUNNER_TEMP/mailcow-login.html" -w '%{http_code}' || true)
  if [[ "$status" == 200 ]] && grep -q 'name="login_user"' "$RUNNER_TEMP/mailcow-login.html"; then break; fi
  if (( attempt % 15 == 0 )); then
    echo "Waiting for mailcow admin, attempt $attempt (HTTP $status)"
    hostdocker ps -a --filter label=com.docker.compose.project=mailcow --format '{{.Names}} {{.Status}}' || true
    inner ps -a --format '{{.Names}} {{.Status}}' 2>/dev/null || true
    hostdocker logs --tail 15 mailcow_stack_1 2>&1 | grep -Ei 'failed to (extract|mount|unpack)|no space left on device' | tail -2 || true
  fi
  [[ $attempt -lt 400 ]] || exit 1
  sleep 3
done
redirect=$(curl -ksS -o /dev/null -w '%{redirect_url}' https://umbrel.local:12480/admin/)
[[ "$redirect" == *'/app-auth?'* ]]
umbrel apps.list.query | jq -e 'any(.[]; .id == "mailcow" and .port == 12480 and .requiresHttps)' >/dev/null
in_service acme-mailcow sh -c 'echo mailcow-challenge > /var/www/acme/umbrel-ci'
[[ "$(curl -fsS http://127.0.0.1:12481/.well-known/acme-challenge/umbrel-ci)" == mailcow-challenge ]]
[[ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:12481/admin)" == 308 ]]
echo 'Verified dashboard auth redirect, mailcow login, HTTP-01 and public HTTPS'
