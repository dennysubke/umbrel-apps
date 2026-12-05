#!/usr/bin/env bash
source .github/tests/mailcow/helpers.sh

test "$(hostdocker info --format '{{.ID}}')" != "$(inner info --format '{{.ID}}')"
test "$(docker exec mailcow-host stat -Lc '%d:%i' /var/run/docker.sock)" != "$(hostdocker exec mailcow_engine_1 stat -Lc '%d:%i' /run/mailcow-engine/api.sock)"
test "$(docker exec mailcow-host readlink /proc/self/ns/net)" != "$(hostdocker exec mailcow_engine_1 readlink /proc/self/ns/net)"
if docker exec mailcow-host ip link show br-mailcow >/dev/null 2>&1; then echo 'mailcow bridge on the outer host' >&2; exit 1; fi
hostdocker exec mailcow_engine_1 ip link show br-mailcow >/dev/null
hostdocker inspect mailcow_engine_1 mailcow_stack_1 | jq -e 'all(.[];
  .HostConfig.NetworkMode != "host" and .HostConfig.PidMode != "host" and
  all(.Mounts[]; .Type != "bind" or (.Source | startswith("/home/umbrel/umbrel/app-data/mailcow/"))))' >/dev/null
hostdocker inspect mailcow_engine_1 | jq -e '.[0].Config.Cmd | map(select(startswith("--host="))) == ["--host=unix:///run/mailcow-engine/api.sock"]' >/dev/null
for daemon_port in 2375 2376; do
  if hostdocker exec mailcow_stack_1 nc -z -w 2 mailcow_engine_1 "$daemon_port"; then echo 'Unexpected Docker TCP listener'; exit 1; fi
done
# Only the two upstream components receive the project engine socket.
for service in dockerapi-mailcow ofelia-mailcow; do
  inner inspect "$(service_id "$service")" | jq -e '.[0].Mounts | any(.[]; .Destination == "/var/run/docker.sock" and .Source == "/run/mailcow-engine/api.sock")' >/dev/null
done
expected="$RUNNER_TEMP/mailcow-expected-services"
actual="$RUNNER_TEMP/mailcow-api-services"
hostdocker exec mailcow_stack_1 docker compose -p mailcow -f /mailcow/stack.yml config --services | sort > "$expected"
for attempt in $(seq 1 50); do
  if in_service acme-mailcow curl -kfsS https://dockerapi/containers/json |
    jq -r '.[] | .Config.Labels["com.docker.compose.service"]' | sort > "$actual" && cmp -s "$actual" "$expected"; then break; fi
  [[ $attempt -lt 50 ]] || { diff -u "$expected" "$actual"; exit 1; }
  sleep 3
done
[[ "$(wc -l < "$actual")" == 18 ]]
# Exercise the web/ACME management endpoint against a disposable cache.
cache=$(service_id memcached-mailcow)
before=$(inner inspect -f '{{.State.StartedAt}}' "$cache")
outer_before=$(hostdocker inspect -f '{{.State.StartedAt}}' mailcow_engine_1)
in_service acme-mailcow curl -fkSs -X POST "https://dockerapi/containers/$cache/restart" |
  jq -e '.type == "success"' >/dev/null
test "$before" != "$(inner inspect -f '{{.State.StartedAt}}' "$cache")"
test "$outer_before" = "$(hostdocker inspect -f '{{.State.StartedAt}}' mailcow_engine_1)"
filter=$(service_id netfilter-mailcow)
inner inspect "$filter" | jq -e '.[0].HostConfig | (.Privileged == false) and (.CapAdd | any(. == "NET_ADMIN" or . == "CAP_NET_ADMIN"))' >/dev/null
in_service netfilter-mailcow sh -ec 'iptables-save -t filter 2>/dev/null | grep -iq mailcow || nft list ruleset | grep -iq mailcow'
# Confirm actual scheduled completions in each target service.
joblog="$RUNNER_TEMP/mailcow-ofelia.log"
for attempt in $(seq 1 55); do
  inner logs --tail 500 "$(service_id ofelia-mailcow)" > "$joblog" 2>&1
  if grep -Ei 'phpfpm_identity_sync.*finished' "$joblog" >/dev/null &&
     grep -Ei 'sogo_sessions.*finished' "$joblog" >/dev/null &&
     grep -Ei 'dovecot_trim_logs.*finished' "$joblog" >/dev/null; then break; fi
  [[ $attempt -lt 55 ]] || { echo 'Ofelia did not finish jobs in all three services'; grep -Ei 'scheduler|job-exec' "$joblog" | grep -Eiv 'password|secret|token' | tail -10; exit 1; }
  sleep 3
done
echo 'Separate Unix sockets, engines and network namespaces; 18 mailcow services only; a real API restart, firewall rules and three scheduled jobs verified'
