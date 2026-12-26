# Scalable E-Commerce Backend

A 6-service Rust microservices order pipeline behind a Traefik gateway, JWT auth user
service, catalog + stock, Redis backed cart, order saga, Safepay payments (sandbox),
and a Resend backed notification service. Stock is reserved at checkout and released
via an idempotent compensation path when an order is cancelled or expires.

## Services

| Service             | Port | Storage  | Responsibility                                              |
| ------------------- | ---- | -------- | ----------------------------------------------------------- |
| user-service        | 8081 | Postgres | register/login, JWT issue and verify                         |
| product-service     | 8082 | Postgres | catalog CRUD, stock deltas                                 |
| cart-service        | 8083 | Redis    | per user cart that is JWT protected                         |
| order-service       | 8084 | Postgres | checkout saga, payment confirm, admin status, timeout job  |
| payment-service     | 8085 | Postgres | Safepay session/passport, signed webhook handling          |
| notification-service| 8086 | none     | Resend email confirmations (log only when `EMAIL_MOCK=true`) |

Each database backed service runs `sqlx::migrate!` on boot, so a fresh Postgres gets
its schema automatically.

## Architecture

```
client ──> Traefik (:80)
             ├── /api/users/*      → user-service     (strip /api/users)
             ├── /api/products/*   → product-service  (strip /api)
             ├── /api/cart/*       → cart-service     (strip /api)
             └── /api/orders/*     → order-service    (strip /api)

order-service ──> product-service   reserve stock at checkout
              ──> cart-service      read + clear cart
              ──> payment-service   create Safepay session
              ──> notification-service (best-effort)

Safepay (sandbox) ──webhook──> payment-service ──payment-confirm──> order-service
                                    │                 │  guarded UPDATE … WHERE status='pending'
                                    │                 ▼
                                    │          paid:     notify customer
                                    │          cancelled: restore reserved stock
                                    ▼
                              payment flags: succeeded | failed | paid_after_cancel
```

Checkout order state machine: `pending → paid | cancelled`. Admin transitions:
`pending → paid | cancelled`, `paid → shipped`, `shipped → delivered`.

### The checkout saga

1. Client adds items to cart, then `POST /api/orders`.
2. order-service reserves stock (atomic decrement), reads the cart, creates a
   `pending` order, and asks payment-service to open a Safepay session + mint a
   passport token. Any failure or persist error runs the compensation path and
   releases the reserved stock.
3. The client is redirected to Safepay's hosted checkout
   (`checkout_url` from the order response).
4. payment-service verifies the signed webhook over the internal network, then
   calls order-service's internal `payment-confirm`.
5. Successful payment: order flips `pending → paid`, notification fires.
   Failed payment, order flips `pending → cancelled`, reserved stock restored.
   Both transitions are guarded and idempotent (replayed webhooks are no-ops).

### Timeout / pending order release

A background job in order-service sweeps every 60s for `pending` orders older than
the grace period (default 15 minutes, `ORDER_TIMEOUT_MINUTES`) and cancels them,
restoring stock through the same guarded compensation path — once.

## Safepay setup

Sandbox credentials are read from `.env` (never committed):

- `SAFEPAY_API_KEY` — merchant API key (`sec_…`).
- `SAFEPAY_MERCHANT_SECRET` — used as the `X-SFPY-MERCHANT-SECRET` header for
  session/passport calls. This is *not* the same value as the webhook secret.
- `SAFEPAY_WEBHOOK_SECRET` — HMAC key for `X-SFPY-SIGNATURE` on webhooks
  (HMAC-SHA512 over the raw body, hex encoded, SHA256 accepted too).
- `SAFEPAY_ENV=sandbox`

Register the webhook endpoint as `https://<public>/webhooks/safepay`. In local
dev, expose `8085:8085` and `ngrok http <url> 8085` only for webhook testing,
then remove the port mapping. The local Traefik gateway keeps Payment Service
private. The AWS Nginx gateway exposes `/webhooks/safepay` for sandbox callbacks.

## Email via Resend

Order confirmations are sent by notification-service through [Resend](https://resend.com).
Configuration is read from `.env`:

- `RESEND_API_KEY` — account API key (`re_…`) with *Sending access*.
- `RESEND_FROM` — sender address (default `onboarding@resend.dev`).
- `EMAIL_MOCK` — when `true`, or when `RESEND_API_KEY` is unset, the service logs
  the email instead of sending. CI and `.env.example` default it to `true`.

On the free plan the default `onboarding@resend.dev` sender is test only, Resend
delivers only to the address that owns the account and rejects reserved domains
like `example.com` with `422`. It also tends to land in spam, because the shared
sender domain carries no reputation. For real inbox delivery, verify your own
domain in Resend (SPF + DKIM, plus a DMARC record) and set
`RESEND_FROM=orders@yourdomain.com`. Sending is best effort that means a failed delivery
only logs a warning and never fails checkout.

## Observability

Every request carries a correlation id. The `request_id_middleware` in
`libs/common` reads an inbound `X-Request-Id`, reuses it when it is a valid UUID
and otherwise generates one, and echoes it on the response. order-service and
payment-service propagate it on their outbound calls and log it as `trace_id`,
so one checkout can be followed across services with a single id
(`docker compose logs | grep <id>`). `e2e/regression.sh` asserts that the same id
is echoed back and appears in both services' logs.

## Tests

`cargo test --workspace` runs 38 unit tests over the pure logic, Safepay webhook
signature verification and event classification, the admin status whitelist, the
pending order timeout boundary, JWT `bearer_token` parsing, cart-item-to-stock
mapping, request-id resolution, and the email mock guard.

## Local development

```bash
cp .env.example .env       # fill in the secrets above
docker compose up -d       # network needed: builds via cargo-chef multi-stage
./e2e/seed.sh              # idempotent users + catalog (needs stack healthy)
./e2e/regression.sh        # 34-check end-to-end regression
```

`e2e/seed.sh` guarantees the users (`docker_test@example.com`, `regular@example.com`,
password `secret123`) and a 3 product catalog with stock ≥ 10. `e2e/regression.sh`
drives the whole flow through the gateway and injects *signed* synthetic webhooks
over the docker network , no real Safepay credentials needed to re verify any of the
saga, cancel, timeout, or stock compensation paths.

## CI

`.github/workflows/ci.yml` runs on every push/PR (doc-only `**.md` changes are
skipped):

1. Fast gates in one job sharing the `rust-cache` target dir: `cargo fmt --check`,
   `cargo clippy --all-targets --workspace -- -D warnings`, `cargo test --workspace`.
2. E2E (needs the gates): build the six service images in parallel with
   `docker buildx build --load` and a per-service `type=gha` layer cache, boot the
   stack with dummy `.env` values (`SAFEPAY_MOCK=true`, `EMAIL_MOCK=true`), seed,
   and run `e2e/regression.sh`.

Because the regression self signs webhooks and email is mocked, the E2E stage is
fully hermetic, no real Safepay or Resend credentials required. `--load` is what
lets compose reuse the cached images instead of rebuilding them.

## AWS deployment

Terraform provisions a single Ubuntu EC2 instance and an Elastic IP. Ansible
installs Docker, pulls the six service images from Docker Hub, obtains a Let's
Encrypt certificate, and schedules nightly certificate renewal and database backups.

```text
Internet :80/:443 → Nginx on EC2
  /api/users/*    → User Service
  /api/products/* → Product Service
  /api/cart/*     → Cart Service
  /api/orders/*   → Order Service
  /webhooks/safepay → Payment Service

Private Docker network → Notification Service, PostgreSQL, Redis
```

### First deployment

Authenticate Terraform with your AWS deployment identity. In the ignored
`deploy/terraform/terraform.tfvars`, set `ssh_cidr` to your public IPv4 address
with `/32`. Terraform defaults to `ap-south-1` and uses the region's default VPC.
It reads `~/.ssh/ecom.pub` by default. Run these commands from the repo root and
review the plan before applying it.

```bash
terraform -chdir=deploy/terraform init
terraform -chdir=deploy/terraform plan
terraform -chdir=deploy/terraform apply
server_ip=$(terraform -chdir=deploy/terraform output -raw ip)
```

Point your domain's DNS A record at the Elastic IP. Verify the server's SSH host
key and add it to your local `known_hosts`. In the ignored `deploy/.env.deploy`,
set the Docker Hub, domain, application, and integration variables listed below
as shell assignments. Generate the database passwords as hex strings so they can
be used in connection URLs.

From a clean checkout of the commit you want to deploy, publish its images and
run the playbook.

```bash
set -a
source deploy/.env.deploy
set +a
export IMAGE_TAG="$(git rev-parse HEAD)"
printf '%s\n' "$DOCKERHUB_TOKEN" | docker login --username "$DOCKERHUB_USERNAME" --password-stdin

for service in user product cart order payment notification; do
  docker buildx build --platform linux/amd64 \
    --build-context rust:latest=docker-image://rust:1.96.0-bookworm \
    -f "services/$service-service/Dockerfile" \
    -t "docker.io/$DOCKERHUB_USERNAME/ecom-$service-service:$IMAGE_TAG" \
    --push . || break
done
```

After all six images have been published, generate the inventory and deploy.

```bash
printf '[app]\necom ansible_host=%s ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/ecom\n' \
  "$server_ip" > deploy/ansible/inventory.ini
ansible-playbook -i deploy/ansible/inventory.ini deploy/ansible/playbook.yml
curl -fsS "https://$DOMAIN/healthz"
curl -fsS "https://$DOMAIN/api/products"
```

Register `https://<domain>/webhooks/safepay` in the Safepay sandbox. Product
creation over the public gateway is disabled until the application enforces
admin access on that endpoint.

### GitHub Actions secrets

Set the following in **Settings → Secrets and variables → Actions**. The manual
playbook uses the same Docker Hub, domain, application, and integration settings.

| Purpose | Names |
| --- | --- |
| Image publishing and pulls | `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN` |
| SSH from GitHub Actions | `SERVER_HOST`, `SSH_PRIVATE_KEY`, `SSH_KNOWN_HOSTS` |
| HTTPS | `DOMAIN`, `LETSENCRYPT_EMAIL` |
| Application | `JWT_SECRET` |
| Databases | `USER_DB_PASSWORD`, `PRODUCT_DB_PASSWORD`, `ORDER_DB_PASSWORD`, `PAYMENT_DB_PASSWORD` |
| Safepay sandbox | `SAFEPAY_API_KEY`, `SAFEPAY_MERCHANT_SECRET`, `SAFEPAY_WEBHOOK_SECRET` |
| Email settings | `EMAIL_MOCK`, `RESEND_API_KEY`, `RESEND_FROM` |

Use a Docker Hub token with push access. Set `SERVER_HOST` to the Elastic IP
and `SSH_KNOWN_HOSTS` to the verified host key entry for that address. Email
defaults to mock mode. Set `EMAIL_MOCK=false` and provide the Resend settings
when you're ready to send email.

The deployment runner needs SSH access to EC2. The default GitHub-hosted runner
cannot connect through an SSH rule limited to your workstation's `/32`. Set the
optional `DEPLOY_RUNNER` repository variable to the label of a trusted Linux
runner with an allowed network path if you use a different runner.

### Deploy and roll back

Once `deploy.yml` is on `main` and the deployment settings are in place, a
successful CI run on `main` publishes and deploys images tagged with that commit
SHA. To roll back, open **Actions → Deploy → Run workflow** on `main` and enter
the full SHA of a previously published release. Confirm the earlier application
version can still use the current database schema before rolling back.

### Costs and teardown

Estimate the EC2, 30 GB `gp3` disk, and public IPv4 costs for your region before
applying the plan. AWS Budgets provides spending alerts. [AWS Pricing Calculator](https://calculator.aws/)

Copy any backups you need off the EC2 host before tearing it down. The database
volumes and on-host backups are stored on its root disk.

```bash
terraform -chdir=deploy/terraform destroy
```

## Known limitations

- **No real refunds.** A `paid` order cannot be admin cancelled (rejected
  `400`), stock is never released for a paid order without an actual refund.
  Handling real refunds means the Safepay refund API plus a new state branch.
- **Late payment after timeout cancel is surfaced, not resolved.** If
  `payment.succeeded` arrives after the sweep cancelled the order, the customer
  has been charged for an order that will not be fulfilled. payment-service logs
  the event at `ERROR` and flags the payment row `paid_after_cancel` so it is
  visible and queryable, a manual refund is still required.
- **Email delivery depends on the sender domain.** Confirmations go through
  Resend, but on the free plan with the default `onboarding@resend.dev` sender
  mail is test only (account owner only, `example.com` rejected) and likely to
  land in spam; inbox delivery needs a verified domain. Sends are best-effort and
  never block checkout.
- **Sandbox only.** Payments run against Safepay's sandbox (no live KYC or real
  money movement).
- **No frontend.** After hosted checkout, the customer lands on a static
  "payment received" page served by order-service
  (`/api/orders/payment-result/<id>/success|cancelled`, base via
  `PUBLIC_BASE_URL`).
## Project URL
https://roadmap.sh/projects/scalable-ecommerce-platform
