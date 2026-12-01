#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  printf '%s\n' 'Usage: ./deploy.sh' \
    'Run on the Linux deployment host. Enter the public DNS hostname when prompted.' \
    'When .env already exists, press Enter to reuse its hostname.'
  exit 0
fi
[[ $# == 0 ]] || fail 'Run ./deploy.sh and enter the hostname at the prompt.'

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd -- "$project_dir"
env_file="$project_dir/.env"
project_name=activitypub-in-rails
admin=()
if (( EUID != 0 )); then
  admin=(sudo)
fi

compose() {
  env -u DOMAIN -u POSTGRES_PASSWORD -u SECRET_KEY_BASE -u APP_SOURCE_REF \
    -u COMPOSE_PROFILES docker compose --project-name "$project_name" \
    --project-directory "$project_dir" --env-file "$env_file" \
    -f "$project_dir/compose.yaml" "$@"
}

valid_domain() {
  local LC_ALL=C label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  local tld='[a-z]([a-z0-9-]{0,61}[a-z0-9])?'
  [[ ${#1} -le 253 && $1 =~ ^($label\.)+$tld$ ]]
}

for command_name in docker certbot openssl curl flock; do
  command -v "$command_name" >/dev/null || fail "Install $command_name on the deployment host."
done
if (( EUID != 0 )); then
  command -v sudo >/dev/null || fail 'Run as root or install sudo for certificate setup.'
fi

exec 9>>"$project_dir/.deploy.lock"
flock -n 9 || fail 'Another deployment is already running in this checkout.'

saved_domain=
if [[ -e "$env_file" || -L "$env_file" ]]; then
  [[ -f "$env_file" && ! -L "$env_file" ]] || fail '.env must be a regular file.'
  saved_domain=$(sed -n 's/^DOMAIN=//p' "$env_file")
  valid_domain "$saved_domain" || fail 'Set a single DOMAIN=hostname entry in .env.'
fi

prompt='Public hostname (e.g. social.example.com)'
if [[ -n "$saved_domain" ]]; then
  prompt="Public hostname [$saved_domain]"
fi
printf '%s: ' "$prompt"
IFS= read -r domain || fail 'No hostname was provided.'
domain=$(printf '%s' "${domain:-$saved_domain}" | tr '[:upper:]' '[:lower:]')
valid_domain "$domain" || fail 'Enter a public DNS hostname without a scheme, port, or path.'
if [[ -n "$saved_domain" && "$domain" != "$saved_domain" ]]; then
  fail "This checkout is configured for $saved_domain. Keep that domain to preserve federation IDs."
fi

docker compose version >/dev/null || fail 'Docker Compose 2.23.1 or later is required.'
docker info >/dev/null || fail 'Connect to the local Docker engine before deploying.'
if (( EUID != 0 )); then
  sudo -v || fail 'Administrator access is required for certificate setup.'
fi

if [[ -z "$saved_domain" ]]; then
  database_volumes=$(docker volume ls --quiet --filter "name=^${project_name}_postgres_data$")
  [[ -z "$database_volumes" ]] || fail 'An existing PostgreSQL volume was found. Restore its original .env before deploying.'

  if ! (
    umask 077
    env_temp=$(mktemp "$project_dir/.env.deploy.XXXXXX") || exit 1
    trap 'rm -f -- "$env_temp"' EXIT
    database_password=$(openssl rand -hex 32) &&
      rails_secret=$(openssl rand -hex 64) &&
      printf 'DOMAIN=%s\nPOSTGRES_PASSWORD=%s\nSECRET_KEY_BASE=%s\n' \
        "$domain" "$database_password" "$rails_secret" > "$env_temp" &&
      ln -- "$env_temp" "$env_file"
  ); then
    fail 'Could not create .env. Check whether another process created it.'
  fi
fi
compose config --quiet || fail 'Compose rejected the deployment configuration. Check .env and your Compose version.'

"${admin[@]}" install -d -m 755 /var/www/activitypub-acme
cert_dir="/etc/letsencrypt/live/$domain"
certificate_renewed=false
if "${admin[@]}" test -s "$cert_dir/fullchain.pem" && "${admin[@]}" test -s "$cert_dir/privkey.pem"; then
  if "${admin[@]}" openssl x509 -in "$cert_dir/fullchain.pem" -noout -checkend 0 >/dev/null; then
    printf 'Using the existing certificate for %s.\n' "$domain"
  else
    printf 'Renewing the existing certificate for %s.\n' "$domain"
    "${admin[@]}" certbot renew --cert-name "$domain" ||
      fail 'Certbot could not renew the certificate. Check its renewal configuration.'
    certificate_renewed=true
  fi
else
  printf 'Requesting an HTTPS certificate for %s. Port 80 must be available.\n' "$domain"
  "${admin[@]}" certbot certonly --standalone --cert-name "$domain" -d "$domain" ||
    fail 'Certbot failed. Check public DNS, inbound port 80, and any process already listening on port 80.'
fi

if ! "${admin[@]}" test -s "$cert_dir/fullchain.pem" || ! "${admin[@]}" test -s "$cert_dir/privkey.pem"; then
  fail "The certificate and key must be at $cert_dir before Nginx can start."
fi

printf 'Building and starting the stack.\n'
compose build web || fail 'The Rails image build failed. See the Docker output above.'
compose up -d || fail 'Stack startup failed. Inspect docker compose logs postgres migrate web worker nginx.'
if [[ "$certificate_renewed" == true ]]; then
  compose restart nginx || fail 'Nginx could not restart with the renewed certificate.'
fi
compose ps -a

url="https://$domain"
printf 'Checking %s/up.\n' "$url"
if ! http_status=$(curl --fail --silent --show-error --retry 5 --retry-connrefused \
    --retry-max-time 45 --max-time 10 --write-out '%{http_code}' --output /dev/null "$url/up") ||
    [[ "$http_status" != 200 ]]; then
  fail "The stack was started but $url/up did not return HTTP 200. Check DNS, firewall, and docker compose logs nginx web."
fi
worker_state=$(compose ps --status running --services worker)
[[ "$worker_state" == worker ]] || fail 'Rails responded, but the ActivityPub worker is down. Inspect docker compose logs worker.'
printf 'Deployment is ready at %s\n' "$url"
