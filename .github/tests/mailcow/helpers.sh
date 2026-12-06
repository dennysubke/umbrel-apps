set -Eeuo pipefail
trap 'echo "Verification failed at ${BASH_SOURCE[0]}:${LINENO}" >&2' ERR
umbrel() { docker exec mailcow-host umbreld client "$@"; }
hostdocker() { docker exec mailcow-host docker "$@"; }
inner() { hostdocker exec mailcow_engine_1 docker --host=unix:///run/mailcow-engine/api.sock "$@"; }
service_id() { inner ps -q --filter "label=com.docker.compose.service=$1"; }
in_service() {
  local name=$1
  shift
  inner exec "$(service_id "$name")" "$@"
}
