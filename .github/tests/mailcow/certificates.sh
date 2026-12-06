#!/usr/bin/env bash
source .github/tests/mailcow/helpers.sh
fingerprint() {
  python3 - "$1" <<'PY'
import hashlib, socket, ssl, sys
with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5) as raw:
    with ssl._create_unverified_context().wrap_socket(raw, server_hostname="mail.example.org") as tls:
        print(hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest())
PY
}
pin="$RUNNER_TEMP/mailcow-test-certificate"
if [[ ${1:-rotate} == rotate ]]; then
  old=$(fingerprint 12443)
  # This is the disposable CI installation's own certificate, not a public CA request.
  docker exec mailcow-host bash -euc '
    d=/home/umbrel/umbrel/app-data/mailcow/data/tls
    stage=$(mktemp -d "$d/rotate.XXXXXXXX")
    trap '\''rm -rf -- "$stage"'\'' EXIT
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=mail.example.org -addext subjectAltName=DNS:mail.example.org \
      -keyout "$stage/key.pem" -out "$stage/cert.pem" 2>/dev/null
    install -m 600 "$stage/key.pem" "$d/key.pem"
    install -m 644 "$stage/cert.pem" "$d/cert.pem"
    openssl x509 -in "$d/cert.pem" -outform DER | sha256sum | cut -d" " -f1
  ' > "$pin"
  test "$old" != "$(cat "$pin")"
  in_service acme-mailcow bash /srv/reload-configurations.sh
fi
expected=$(cat "$pin")
for port in 12443 12465 12993; do
  for attempt in $(seq 1 75); do
    current=$(fingerprint "$port" 2>/dev/null) || true
    if [[ "$current" == "$expected" ]]; then break; fi
    [[ $attempt -lt 75 ]] || { echo "Wrong certificate on $port"; exit 1; }
    sleep 2
  done
done
echo 'HTTPS, SMTP and IMAP all serve the expected certificate'
