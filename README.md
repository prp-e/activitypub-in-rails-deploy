# Deploy ActivityPub in Rails

This Compose stack runs the Rails web app, its ActivityPub delivery worker,
PostgreSQL, and Nginx on one Linux server. Nginx serves HTTPS. PostgreSQL keeps
accounts, posts, signing keys, and pending deliveries in a named volume.

## Deploy interactively

On your Linux server, install Docker Engine with BuildKit, Docker Compose
2.23.1 or later, Certbot 2.3 or later, OpenSSL, curl, and `flock` (from
util-linux). Point DNS at the server first and open inbound ports 80 and 443.

```sh
git clone https://github.com/prp-e/activitypub-in-rails-deploy.git
cd activitypub-in-rails-deploy
./deploy.sh
```

Enter your hostname, such as `social.example.com`. Certbot may prompt for an
email address and agreement to the certificate authority's terms. The script
creates `.env` with private permissions, obtains or reuses the HTTPS certificate,
builds the Rails image, starts the services, and checks HTTPS and the delivery
worker.

Rerun the script from the same checkout and press Enter to reuse the saved
hostname and secrets. After the first successful deployment, follow the
[certificate renewal instructions](#renew-certificates-and-update) so
Certbot can renew while Nginx is running.

## Deploy manually

### 1. Prepare the host

- Install Docker Engine with BuildKit and Docker Compose **2.23.1 or later**.
  Install Certbot **2.3 or later** and OpenSSL on the host.
- Choose a permanent hostname, such as `social.example.com`. Point its DNS
  record at this server and allow inbound TCP ports 80 and 443. Publish an
  AAAA record only if the server is reachable over IPv6.
- Make sure ports 80 and 443 are available. Certbot takes port 80 briefly
  during initial certificate issuance. Nginx takes both ports when the stack starts.

### 2. Configure the domain and obtain a certificate

Run these commands on the deployment server. Replace `social.example.com`
with your hostname before continuing.

```sh
git clone https://github.com/prp-e/activitypub-in-rails-deploy.git
cd activitypub-in-rails-deploy

DOMAIN=social.example.com
(
  umask 077
  set -C
  printf 'DOMAIN=%s\nPOSTGRES_PASSWORD=%s\nSECRET_KEY_BASE=%s\n' \
    "$DOMAIN" "$(openssl rand -hex 32)" "$(openssl rand -hex 64)" > .env
)

sudo install -d -m 755 /var/www/activitypub-acme
sudo certbot certonly --standalone --cert-name "$DOMAIN" -d "$DOMAIN"
```

Save a private backup of `.env`. The database password is written into a
PostgreSQL URL, so keep it in the generated hexadecimal format. The same
hostname is used for TLS and for every federated actor and post identifier.
Changing it after federation starts changes those identifiers.

### 3. Build and start

```sh
docker compose config --quiet
docker compose build web
docker compose up -d
docker compose ps -a
curl --fail --show-error --retry 10 --retry-connrefused "https://$DOMAIN/up"
```

The build pulls a pinned commit from the public Rails repository and compiles
its assets. Compose starts PostgreSQL, runs the one-shot `migrate` service,
then starts Rails and the worker. An exit status of zero for `migrate` is
expected. If startup fails, check `docker compose logs postgres migrate web
worker nginx` for the cause.

## Verify federation in Mastodon

1. Open `https://<your-domain>`, sign up, and open your Rails profile.
2. In Mastodon, search for your full `@username@your-domain` address. Follow
   the profile and wait for the follow to complete.
3. Publish a new post in Rails. Look for it in your Mastodon home timeline.

To check discovery independently, replace `alice` with your Rails username.

```sh
curl -fsS --get "https://$DOMAIN/.well-known/webfinger" \
  --data-urlencode "resource=acct:alice@$DOMAIN"
curl -fsS -H 'Accept: application/activity+json' "https://$DOMAIN/users/alice"
```

The WebFinger response should link to the actor URL, and the actor response
should include the same HTTPS origin and a public key.

## Renew certificates and update

Switch Certbot to Nginx's ACME webroot so renewals can work while the stack is up.

```sh
DOMAIN=$(sed -n 's/^DOMAIN=//p' .env)
sudo certbot reconfigure --cert-name "$DOMAIN" --webroot \
  --webroot-path /var/www/activitypub-acme
sudo certbot renew --cert-name "$DOMAIN" --dry-run
```

Enable your Certbot installation's renewal timer if it is inactive. Configure
a Certbot deploy hook to run the following command after renewal. Replace the
path with the absolute path to this checkout.

```sh
docker compose --project-directory /absolute/path/to/activitypub-in-rails-deploy \
  exec -T nginx nginx -s reload
```

To back up PostgreSQL and roll out an updated deployment checkout, run:

```sh
(umask 077; docker compose exec -T postgres pg_dump -U activitypub -d activitypub -Fc > activitypub.dump)
git pull --ff-only
docker compose build --pull web
docker compose up -d
```

Store the dump privately alongside your `.env` backup. It contains account
data and ActivityPub signing keys. To use a different app revision, set
`APP_SOURCE_REF` in `.env` to a full Git commit SHA. Check that the Ruby tag in
`compose.yaml` matches that revision's `.ruby-version`.

`docker compose down` stops the stack and keeps PostgreSQL data.
