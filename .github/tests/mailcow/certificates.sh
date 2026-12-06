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
  # Exercise the writable certificate mount from the same service that renews it.
  in_service acme-mailcow sh -ec '
    umask 077
    d=/var/lib/acme
    stage=$(mktemp -d "$d/.rotate.XXXXXXXX")
    trap '\''rm -rf -- "$stage"'\'' EXIT
    printf "%s\n" "[req]" "prompt=no" "distinguished_name=dn" "[dn]" "CN=mail.example.org" \
      "[leaf]" "subjectAltName=DNS:mail.example.org" > "$stage/openssl.cnf"
    openssl genrsa -out "$stage/key.pem" 3072
    openssl req -new -x509 -sha256 -days 2 -config "$stage/openssl.cnf" -extensions leaf \
      -key "$stage/key.pem" -out "$stage/cert.pem"
    chmod 644 "$stage/cert.pem"
    mv -f "$stage/key.pem" "$d/key.pem"
    mv -f "$stage/cert.pem" "$d/cert.pem"
    openssl x509 -in "$d/cert.pem" -outform DER | sha256sum | cut -d" " -f1
  ' > "$pin"
  [[ $(cat "$pin") =~ ^[0-9a-f]{64}$ ]]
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
