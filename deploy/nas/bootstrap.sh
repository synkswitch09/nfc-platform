#!/bin/sh
set -eu
umask 077

source_dir=$1
revision=$2
root=/volume1/Apps/platform/staging
repository=ghcr.io/synkswitch09/nfc-platform

case "$revision" in ""|*[!0-9a-f]*) exit 2 ;; esac
[ "${#revision}" -eq 40 ] || exit 2
[ "$(id -u)" -eq 0 ] || { echo 'Bootstrap requires local sudo on the NAS.' >&2; exit 1; }
for path in /volume1 /volume1/Apps /volume1/Apps/platform "$root"; do
  [ ! -L "$path" ] || { echo "Refusing symlink: $path" >&2; exit 1; }
done
install -d -m 0700 "$root"
cd "$root"
mkdir .deploy-lock || { echo 'Another deployment holds .deploy-lock.' >&2; exit 1; }
trap 'rmdir .deploy-lock' EXIT
trap 'exit 1' HUP INT TERM

for path in postgres postgres/data postgres/tls tapkin kosykin assistant backups gateway gateway/data gateway/config; do
  [ ! -L "$path" ] || exit 1
  [ -d "$path" ] || install -d -m 0700 "$path"
done
for product in tapkin kosykin assistant; do
  for path in "$product/media" "$product/mail" "$product/media/.nas-staging-product"; do
    [ ! -L "$path" ] || exit 1
  done
  install -d -m 0700 -o 1001 -g 1001 "$product/media" "$product/mail"
  marker="$product/media/.nas-staging-product"
  if [ -e "$marker" ]; then
    [ "$(cat "$marker")" = "$product" ] || { echo "Incorrect media mount for $product" >&2; exit 1; }
  else
    printf '%s\n' "$product" > "$marker"
    chmod 0444 "$marker"
  fi
done

[ ! -L secrets.env ] && [ ! -L postgres/tls/server.key ] && [ ! -L postgres/tls/server.crt ] && [ ! -L postgres/tls/ca.crt ] || exit 1
if [ ! -f secrets.env ]; then
  [ ! -e postgres/data/PG_VERSION ] || { echo 'Existing staging DB needs its original secrets.env.' >&2; exit 1; }
  secrets_tmp=$(mktemp .secrets.XXXXXX)
  for key in POSTGRES_PASSWORD TAPKIN_PASSWORD TAPKIN_SESSION TAPKIN_PEPPER KOSYKIN_PASSWORD KOSYKIN_SESSION KOSYKIN_PEPPER ASSISTANT_PASSWORD ASSISTANT_SESSION ASSISTANT_PEPPER; do
    value=$(openssl rand -hex 32)
    printf '%s=%s\n' "$key" "$value" >> "$secrets_tmp"
  done
  mv "$secrets_tmp" secrets.env
fi
chmod 0600 secrets.env
if [ ! -f postgres/tls/ca.crt ]; then
  tls_tmp=$(mktemp -d postgres/tls/.generate.XXXXXX)
  openssl req -x509 -nodes -newkey rsa:3072 -days 365 -subj '/CN=NAS staging PostgreSQL CA' \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout "$tls_tmp/ca.key" -out "$tls_tmp/ca.crt"
  openssl req -nodes -new -newkey rsa:3072 -subj /CN=db -keyout "$tls_tmp/server.key" -out "$tls_tmp/server.csr"
  printf '%s\n' 'subjectAltName=DNS:db' 'extendedKeyUsage=serverAuth' > "$tls_tmp/server.ext"
  openssl x509 -req -days 365 -in "$tls_tmp/server.csr" -CA "$tls_tmp/ca.crt" -CAkey "$tls_tmp/ca.key" \
    -CAcreateserial -extfile "$tls_tmp/server.ext" -out "$tls_tmp/server.crt"
  mv "$tls_tmp/server.key" "$tls_tmp/server.crt" "$tls_tmp/ca.crt" postgres/tls/
  rm -f "$tls_tmp/ca.key" "$tls_tmp/ca.srl" "$tls_tmp/server.csr" "$tls_tmp/server.ext"
  rmdir "$tls_tmp"
fi
openssl verify -verify_hostname db -CAfile postgres/tls/ca.crt postgres/tls/server.crt
chown 70:70 postgres/tls/server.key
chmod 0711 postgres/tls
chmod 0600 postgres/tls/server.key
chmod 0644 postgres/tls/server.crt postgres/tls/ca.crt

for file in compose.yml pg_hba.conf postgres-roles.sql sample-stores.sql Caddyfile; do
  install -m 0644 "$source_dir/$file" "$file"
done
export NAS_RUNNER_IMAGE="$repository:nas-$revision"
export NAS_MIGRATOR_IMAGE="$repository:nas-$revision-migrator"
compose() { docker compose --env-file secrets.env -f compose.yml "$@"; }

if [ "${3:-}" = "--local-images" ]; then
  compose pull db gateway
else
  compose --profile migration pull
fi
for image in "$NAS_RUNNER_IMAGE" "$NAS_MIGRATOR_IMAGE"; do
  image_revision=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")
  [ "$image_revision" = "$revision" ] || { echo "Image revision mismatch: $image" >&2; exit 1; }
done
compose stop tapkin kosykin assistant
compose up -d --wait db
compose exec -T -u postgres db psql -X -d postgres -f /bootstrap/roles.sql
compose exec -T db sh -ec '
  export PGPASSWORD="$TAPKIN_PASSWORD" PGSSLMODE=require PGCONNECT_TIMEOUT=5
  psql -h 127.0.0.1 -U nas_tapkin -d nas_tapkin -Atc "SELECT current_database()" | grep -qx nas_tapkin
  if psql -h 127.0.0.1 -U nas_tapkin -d nas_kosykin -Atc "SELECT 1" >/dev/null 2>&1; then
    echo "Tapkin role has access to the Kosykin database." >&2
    exit 1
  fi
'
for product in tapkin kosykin assistant; do
  compose run --rm -T "migrate-$product"
  compose exec -T -u postgres db psql -X -d "nas_$product" -v "product=$product" < sample-stores.sql
done
compose up -d --wait tapkin kosykin assistant
for product in tapkin kosykin assistant; do
  compose exec -T "$product" node -e '
    const http = require("node:http");
    const host = new URL(process.env.APP_URL).host;
    function status(path, requestHost) {
      return new Promise((resolve, reject) => {
        const request = http.get({
          hostname: "127.0.0.1",
          port: 3000,
          path,
          headers: { host: requestHost },
          timeout: 5000,
        }, response => {
          response.resume();
          resolve(response.statusCode);
        });
        request.on("error", reject);
        request.on("timeout", () => request.destroy(new Error("HTTP request timed out")));
      });
    }
    (async () => {
      for (const [path, requestHost, expected] of [
        ["/api/health/ready", host, 200],
        ["/api/health/ready", "wrong.staging.test", 404],
        ["/api/integrations/orders/process", host, 404],
        [process.env.NAS_STAGING_PRODUCT === "assistant" ? "/api/admin/products" : "/api/assistants/workspaces", host, 404],
      ]) {
        const actual = await status(path, requestHost);
        if (actual !== expected) throw new Error(requestHost + path + " returned " + actual + ", expected " + expected);
      }
    })().catch(error => { console.error(error.message); process.exitCode = 1; });
  '
done
compose up -d --wait --force-recreate gateway
ca_file=gateway/data/caddy/pki/authorities/local/root.crt
curl --fail --silent --show-error --max-time 5 http://127.0.0.1:14080/root.crt | cmp -s "$ca_file" -
[ "$(curl --silent --show-error --max-time 5 --output /dev/null --write-out '%{http_code}' http://127.0.0.1:14080/root.key)" = 404 ]
for product in tapkin kosykin assistant; do
  curl --fail --silent --show-error --retry 10 --retry-all-errors --retry-delay 1 --max-time 5 \
    --cacert "$ca_file" \
    --connect-to "$product.staging.test:443:127.0.0.1:14443" "https://$product.staging.test/api/health/ready"
  printf '\n'
  curl --fail --silent --show-error --max-time 15 --output /dev/null --cacert "$ca_file" \
    --connect-to "$product.staging.test:443:127.0.0.1:14443" "https://$product.staging.test/"
done
compose ps
