# Deploying the Scalable E-Commerce Backend on AWS

*Docker Compose, Terraform, Ansible, GitHub Actions and Nginx with HTTPS. A step-by-step guide for your Rust microservices repo. Written November 15, 2026.*

## 0. What you are building

You will take the platform you already built (six Rust services, Postgres databases, Redis, Traefik for local dev) and run it on one AWS EC2 server that redeploys automatically on every push to `main`. This covers all four parts of the roadmap.sh multi-container project:

1. **Docker Compose:** a production compose file that only pulls images.
2. **Remote server:** Terraform creates the AWS resources, Ansible configures the server and starts the stack.
3. **CI/CD:** GitHub Actions builds the images, pushes them to Docker Hub and deploys over SSH.
4. **Bonus:** an Nginx reverse proxy on your own domain with a Let's Encrypt certificate.

Target architecture:

```
Internet :80 / :443
  └─ nginx  (the only container with published ports)
       ├─ /api/users/*     -> user-service:8081     (strip /api/users)
       ├─ /api/products/*  -> product-service:8082  (strip /api)
       ├─ /api/cart/*      -> cart-service:8083     (strip /api)
       ├─ /api/orders/*    -> order-service:8084    (strip /api)
       └─ /webhooks/*      -> payment-service:8085  (path unchanged, Safepay calls this)

Private Docker network only: notification-service:8086, the Postgres databases, Redis
```

**Out of scope:** server hardening (SSH lockdown, fail2ban, firewall tuning, automatic updates) is your separate project. Until you do it, keep SSH limited to your own IP in the AWS security group and treat this server as a learning environment.

**What was corrected compared with the earlier draft of this guide**

- AWS Ubuntu images log in as `ubuntu`, not `root`.
- The Terraform blocks are valid multi-line HCL (one-line blocks with several arguments do not parse).
- Certbot runs as a container next to the Nginx container. The host-level `certbot --nginx` plugin cannot edit a containerised Nginx.
- Nginx rewrite rules no longer add a trailing slash (`/api/products` stays `/products`).
- Secrets travel as environment variables, not as `-e` command-line arguments, and `IMAGE_TAG` is stored in the server's `.env` so you can run `docker compose` by hand after a deploy.
- The playbook waits for `cloud-init`, which holds the apt lock on first boot.
- The root disk is enlarged, because the 8 GB default fills up with Rust images.
- The test accounts created by `e2e/seed.sh` must not be created on the server.

## 1. Repository layout

**Use the same repository.** CI needs your Dockerfiles and source to build images, and the deployment files describe this one application. Put everything under a `deploy/` folder and work on a branch such as `feat/deployment`.

```
.github/workflows/
  ci.yml                      (existing)
  deploy.yml                  (new)
deploy/
  docker-compose.prod.yml
  nginx/
    routes.conf
    default.local.conf
    default.conf.j2
  terraform/
    main.tf
    variables.tf
    outputs.tf
  ansible/
    playbook.yml
    templates/env.j2
    templates/backup.sh.j2
```

Add to `.gitignore`:

```
deploy/terraform/.terraform/
deploy/terraform/*.tfstate*
deploy/terraform/*.tfvars
deploy/ansible/inventory.ini
deploy/.env
deploy/.env.deploy
*.pem
```

Terraform state can contain sensitive values and must never be committed. Local state is fine for this project; an S3 backend is a later improvement.

## 2. Accounts and tools

| You need | Notes |
| --- | --- |
| AWS account | Create an IAM user (not the root account) with `AmazonEC2FullAccess`, enable MFA, create an access key and run `aws configure`. Create a monthly budget alert in AWS Budgets before creating any resources. |
| Docker Hub | Create an access token (Account settings, Security). Use public repositories so you avoid private repo limits. |
| GitHub | The existing repository. |
| Domain | Required for HTTPS. Any registrar works. You will point an A record at the server's Elastic IP. |
| Local tools | Docker with buildx, Terraform, Ansible (`pip install ansible-core`), AWS CLI, an ssh client. On Windows use WSL2 for Terraform and Ansible. |

Generate the SSH key pair for the server:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/ecom -C ecom
```

Cost: a `t3.medium` is roughly $30 per month, plus the public IPv4 address and disk. Check current prices in the AWS console and run `terraform destroy` whenever you are not using the server.

## 3. The production compose file

Keep your existing `docker-compose.yml` for local development. Create `deploy/docker-compose.prod.yml` with these rules:

- `image:` only, never `build:`. The server only pulls, it never compiles Rust.
- No `ports:` on anything except nginx. Your dev compose publishes database ports (54321 to 54325); none of that goes to production.
- `restart: unless-stopped` on every service.
- Named volumes for every database.
- Log rotation, so container logs cannot fill the disk.
- No hard-coded secrets. Everything comes from a `.env` file next to the compose file.
- No Traefik. Nginx replaces it. Traefik's dev dashboard (`--api.insecure`) must never be public.

**Important:** the skeleton below uses the variable names from your README (`DATABASE_URL`, `JWT_SECRET`, `PUBLIC_BASE_URL`, `SAFEPAY_*`, `RESEND_*`, `EMAIL_MOCK`, `ORDER_TIMEOUT_MINUTES`). Copy the exact names, ports and internal service URLs for every service from your dev `docker-compose.yml` and `.env.example`. Where this guide says "same shape", repeat the pattern.

```yaml
x-logging: &logging
  driver: json-file
  options:
    max-size: "10m"
    max-file: "3"

services:
  # ---------- data stores ----------
  user-db:
    image: postgres:16
    restart: unless-stopped
    logging: *logging
    environment:
      POSTGRES_USER: user_svc
      POSTGRES_PASSWORD: ${USER_DB_PASSWORD}
      POSTGRES_DB: users
    volumes:
      - user_db_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U user_svc -d users"]
      interval: 5s
      timeout: 5s
      retries: 10

  # product-db, order-db, payment-db: same shape, each with its own
  # user, password variable, database name and volume.

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    logging: *logging
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - redis_data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 10

  # ---------- application services ----------
  user-service:
    image: ${IMAGE_PREFIX}/ecom-user-service:${IMAGE_TAG}
    restart: unless-stopped
    logging: *logging
    environment:
      DATABASE_URL: postgres://user_svc:${USER_DB_PASSWORD}@user-db:5432/users
      JWT_SECRET: ${JWT_SECRET}
    depends_on:
      user-db:
        condition: service_healthy

  # product-service: same shape (own database, JWT_SECRET if it verifies tokens)
  # cart-service: same shape, but REDIS_URL instead of a database

  order-service:
    image: ${IMAGE_PREFIX}/ecom-order-service:${IMAGE_TAG}
    restart: unless-stopped
    logging: *logging
    environment:
      DATABASE_URL: postgres://order_svc:${ORDER_DB_PASSWORD}@order-db:5432/orders
      JWT_SECRET: ${JWT_SECRET}
      PUBLIC_BASE_URL: https://${DOMAIN}
      ORDER_TIMEOUT_MINUTES: "15"
      # plus the internal URLs of the product, cart, payment and notification
      # services, named exactly as in your dev compose file
    depends_on:
      order-db:
        condition: service_healthy
      product-service:
        condition: service_started
      cart-service:
        condition: service_started
      payment-service:
        condition: service_started

  payment-service:
    image: ${IMAGE_PREFIX}/ecom-payment-service:${IMAGE_TAG}
    restart: unless-stopped
    logging: *logging
    environment:
      DATABASE_URL: postgres://payment_svc:${PAYMENT_DB_PASSWORD}@payment-db:5432/payments
      SAFEPAY_API_KEY: ${SAFEPAY_API_KEY}
      SAFEPAY_MERCHANT_SECRET: ${SAFEPAY_MERCHANT_SECRET}
      SAFEPAY_WEBHOOK_SECRET: ${SAFEPAY_WEBHOOK_SECRET}
      SAFEPAY_ENV: sandbox
      SAFEPAY_MOCK: "false"
      # plus the internal URL of order-service
    depends_on:
      payment-db:
        condition: service_healthy

  notification-service:
    image: ${IMAGE_PREFIX}/ecom-notification-service:${IMAGE_TAG}
    restart: unless-stopped
    logging: *logging
    environment:
      RESEND_API_KEY: ${RESEND_API_KEY}
      RESEND_FROM: ${RESEND_FROM}
      EMAIL_MOCK: ${EMAIL_MOCK}

  # ---------- edge ----------
  nginx:
    image: nginx:1.27-alpine
    restart: unless-stopped
    logging: *logging
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ${NGINX_CONF:-./nginx/default.conf}:/etc/nginx/conf.d/default.conf:ro
      - ./nginx/routes.conf:/etc/nginx/routes.conf:ro
      - ./certbot/www:/var/www/certbot:ro
      - ./certbot/conf:/etc/letsencrypt:ro
    depends_on:
      - user-service
      - product-service
      - cart-service
      - order-service
      - payment-service

  certbot:
    image: certbot/certbot
    profiles: ["tools"]
    volumes:
      - ./certbot/www:/var/www/certbot
      - ./certbot/conf:/etc/letsencrypt

volumes:
  user_db_data:
  product_db_data:
  order_db_data:
  payment_db_data:
  redis_data:
```

Notes on this file:

- **Passwords:** generate them with `openssl rand -hex 24`. Hex strings are safe inside `DATABASE_URL`; characters like `@` or `/` would break the URL.
- **JWT\_SECRET:** every service that verifies tokens must receive the same value as user-service, which issues them.
- **Database count:** your README lists four Postgres-backed services (user, product, order, payment), Redis for the cart, and no storage for notifications. Match whatever your dev compose actually has.
- **Service healthchecks:** the database healthchecks matter most, because each service runs `sqlx::migrate!` on boot and must not start before its database. Healthchecks on the Rust services need a health route and a binary like `curl` inside the image, which slim or distroless images do not have. Skip them for now and rely on `restart: unless-stopped`.
- **Migrations on boot** are fine with one replica. If you ever run several replicas, move migrations to a separate one-off step.
- **The `certbot` service** is under the `tools` profile, so `docker compose up` never starts it. You run it on demand with `docker compose run --rm certbot ...`.

## 4. Nginx routing

The routing rules live in one file, `deploy/nginx/routes.conf`, which both the local test config and the production HTTPS config include. It reproduces your Traefik strip rules exactly.

```nginx
# Included inside a server block.
client_max_body_size 2m;
proxy_http_version 1.1;
proxy_set_header Host $host;
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;

location = /healthz {
    access_log off;
    return 200 "ok\n";
}

location /api/users {
    rewrite ^/api/users/?(.*)$ /$1 break;
    proxy_pass http://user-service:8081;
}

location /api/products {
    rewrite ^/api/(.*)$ /$1 break;
    proxy_pass http://product-service:8082;
}

location /api/cart {
    rewrite ^/api/(.*)$ /$1 break;
    proxy_pass http://cart-service:8083;
}

location /api/orders {
    rewrite ^/api/(.*)$ /$1 break;
    proxy_pass http://order-service:8084;
}

# Safepay must reach this from the internet. The path is NOT rewritten,
# and Nginx must not touch the body: the HMAC is computed over the raw bytes.
location /webhooks/ {
    proxy_pass http://payment-service:8085;
}

# Do not add /api/payments or /api/notifications. They stay private.
```

For local testing, add `deploy/nginx/default.local.conf`:

```nginx
server {
    listen 80;
    server_name localhost;
    include /etc/nginx/routes.conf;
}
```

The production HTTPS config is a template, covered in section 7 with Ansible.

How public URLs map to services:

| Public URL | Reaches |
| --- | --- |
| `/api/users/login` | user-service `/login` |
| `/api/products/123` | product-service `/products/123` |
| `/api/cart` | cart-service `/cart` |
| `/api/orders/payment-result/ID/success` | order-service `/orders/payment-result/ID/success` |
| `/webhooks/safepay` | payment-service `/webhooks/safepay` |

Check that your services really use these paths. If your dev Traefik labels differ from what is written here, the labels win.

## 5. Build the images and test the production stack locally

Prove the whole production setup on your own machine before touching AWS. Run this from the repo root to build all six images:

```bash
for s in user product cart order payment notification; do docker buildx build --load -f services/$s-service/Dockerfile -t local/ecom-$s-service:dev . ; done
```

If your machine is not x86-64 (for example Apple Silicon), add `--platform linux/amd64`, because the EC2 server is x86-64.

Create `deploy/.env` (gitignored) with throwaway values:

```
IMAGE_PREFIX=local
IMAGE_TAG=dev
DOMAIN=localhost
NGINX_CONF=./nginx/default.local.conf
JWT_SECRET=<openssl rand -hex 32>
USER_DB_PASSWORD=<openssl rand -hex 16>
PRODUCT_DB_PASSWORD=<openssl rand -hex 16>
ORDER_DB_PASSWORD=<openssl rand -hex 16>
PAYMENT_DB_PASSWORD=<openssl rand -hex 16>
SAFEPAY_API_KEY=dummy
SAFEPAY_MERCHANT_SECRET=dummy
SAFEPAY_WEBHOOK_SECRET=dummy
RESEND_API_KEY=
RESEND_FROM=onboarding@resend.dev
EMAIL_MOCK=true
```

Start it and check:

```bash
cd deploy
docker compose -f docker-compose.prod.yml up -d
docker compose -f docker-compose.prod.yml ps
curl -i http://localhost/healthz
curl -i http://localhost/api/products
curl -i -X POST http://localhost/webhooks/safepay
```

Expected results:

- `ps` shows every container running and only nginx with published ports.
- `/healthz` returns 200.
- `/api/products` returns your catalog (an empty list is fine).
- The webhook POST returns a 4xx from the payment service (missing signature). A 404 or 502 means routing is wrong.
- Stop and start the stack (`down` then `up -d`) and confirm your data survived. That proves the volumes work.

If you want the full regression, adapt `e2e/regression.sh` to take a base URL. Do not skip this section: every problem found here is ten times cheaper to fix than on the server.

## 6. Terraform: create the AWS infrastructure

Terraform only creates infrastructure (the server, firewall rules, key pair and fixed IP). Ansible configures what runs on it.

`deploy/terraform/variables.tf`:

```hcl
variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "instance_type" {
  type    = string
  default = "t3.medium"
}

variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/ecom.pub"
}

variable "ssh_cidr" {
  description = "Who may reach port 22, for example 203.0.113.10/32"
  type        = string
}
```

`deploy/terraform/main.tf`:

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "aws_key_pair" "app" {
  key_name   = "ecom"
  public_key = file(var.ssh_public_key_path)
}

resource "aws_security_group" "app" {
  name        = "ecom-sg"
  description = "ecom web and ssh"

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.ssh_cidr]
  }

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  key_name               = aws_key_pair.app.key_name
  vpc_security_group_ids = [aws_security_group.app.id]

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  tags = {
    Name = "ecom-prod"
  }
}

resource "aws_eip" "app" {
  domain   = "vpc"
  instance = aws_instance.app.id
}
```

`deploy/terraform/outputs.tf`:

```hcl
output "ip" {
  value = aws_eip.app.public_ip
}
```

Why these choices:

- **30 GB gp3 root disk:** six Rust images plus Postgres data outgrow the default 8 GB.
- **Elastic IP:** a normal public IP changes when the instance stops and starts, which would break your DNS record and the Safepay webhook URL.
- **`ssh_cidr` is a variable:** set it to your own IP in `terraform.tfvars` (gitignored). Find it with `curl ifconfig.me` and write it as `x.x.x.x/32`.
- **Region `ap-south-1` (Mumbai)** is the simplest close region. The Middle East regions need opt-in.

Run it:

```bash
cd deploy/terraform
terraform init
terraform plan
terraform apply
ssh -i ~/.ssh/ecom ubuntu@$(terraform output -raw ip)
```

Then create a DNS **A record** at your registrar pointing your domain (for example `shop.yourdomain.com`) to that IP and confirm it with `dig +short shop.yourdomain.com`. The certificate step in section 7 fails if DNS has not propagated.

To tear everything down later: `terraform destroy`.

## 7. Ansible: configure the server, deploy the stack, get HTTPS

Ansible logs into the server as `ubuntu`, installs Docker, copies your compose file and Nginx config, writes the secrets file, starts everything, obtains the Let's Encrypt certificate on the first run, and installs the renewal and backup cron jobs. Everything is idempotent, so you can re-run it safely.

### 7.1 Inventory and secrets

Generate the inventory from Terraform's output:

```bash
cd deploy/ansible
printf "[app]\necom ansible_host=%s ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/ecom\n" "$(terraform -chdir=../terraform output -raw ip)" > inventory.ini
```

Create `deploy/.env.deploy` (gitignored). Ansible reads these as environment variables on your machine, so secrets never appear on a command line:

```
DOCKERHUB_USERNAME=your-dockerhub-user
DOCKERHUB_TOKEN=...
DOMAIN=shop.yourdomain.com
LETSENCRYPT_EMAIL=you@yourdomain.com
JWT_SECRET=...
USER_DB_PASSWORD=...
PRODUCT_DB_PASSWORD=...
ORDER_DB_PASSWORD=...
PAYMENT_DB_PASSWORD=...
SAFEPAY_API_KEY=...
SAFEPAY_MERCHANT_SECRET=...
SAFEPAY_WEBHOOK_SECRET=...
RESEND_API_KEY=...
RESEND_FROM=onboarding@resend.dev
EMAIL_MOCK=true
```

Keep `EMAIL_MOCK=true` unless you have verified your own domain in Resend. Use `SAFEPAY_ENV=sandbox` credentials only.

### 7.2 Templates

`deploy/ansible/templates/env.j2` becomes `/opt/ecom/.env` on the server:

```
IMAGE_PREFIX=docker.io/{{ lookup('env', 'DOCKERHUB_USERNAME') }}
IMAGE_TAG={{ image_tag }}
DOMAIN={{ domain }}
JWT_SECRET={{ lookup('env', 'JWT_SECRET') }}
USER_DB_PASSWORD={{ lookup('env', 'USER_DB_PASSWORD') }}
PRODUCT_DB_PASSWORD={{ lookup('env', 'PRODUCT_DB_PASSWORD') }}
ORDER_DB_PASSWORD={{ lookup('env', 'ORDER_DB_PASSWORD') }}
PAYMENT_DB_PASSWORD={{ lookup('env', 'PAYMENT_DB_PASSWORD') }}
SAFEPAY_API_KEY={{ lookup('env', 'SAFEPAY_API_KEY') }}
SAFEPAY_MERCHANT_SECRET={{ lookup('env', 'SAFEPAY_MERCHANT_SECRET') }}
SAFEPAY_WEBHOOK_SECRET={{ lookup('env', 'SAFEPAY_WEBHOOK_SECRET') }}
RESEND_API_KEY={{ lookup('env', 'RESEND_API_KEY') }}
RESEND_FROM={{ lookup('env', 'RESEND_FROM') }}
EMAIL_MOCK={{ lookup('env', 'EMAIL_MOCK') }}
```

Because `IMAGE_TAG` lives in this file, you can later run plain `docker compose up -d` on the server and get the version that was last deployed.

`deploy/nginx/default.conf.j2` is the production Nginx config. It serves only HTTP until a certificate exists, then switches to HTTPS with a redirect:

```nginx
{% if tls_ready %}
server {
    listen 80;
    server_name {{ domain }};

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }
    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    listen 443 ssl;
    http2 on;
    server_name {{ domain }};

    ssl_certificate     /etc/letsencrypt/live/{{ domain }}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/{{ domain }}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    include /etc/nginx/routes.conf;
}
{% else %}
server {
    listen 80;
    server_name {{ domain }};

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }
    include /etc/nginx/routes.conf;
}
{% endif %}
```

`deploy/ansible/templates/backup.sh.j2` dumps every database nightly and keeps seven days. Adjust the database users and names to match your compose file:

```bash
#!/usr/bin/env bash
set -euo pipefail
cd {{ app_dir }}
stamp=$(date +%F-%H%M)
for pair in user-db:user_svc:users product-db:product_svc:products order-db:order_svc:orders payment-db:payment_svc:payments; do
  IFS=: read -r svc dbuser db <<< "$pair"
  docker compose exec -T "$svc" pg_dump -U "$dbuser" "$db" | gzip > "backups/${db}-${stamp}.sql.gz"
done
find backups -name '*.sql.gz' -mtime +7 -delete
```

### 7.3 The playbook

`deploy/ansible/playbook.yml`:

```yaml
- name: Deploy the e-commerce stack
  hosts: app
  become: true
  vars:
    app_dir: /opt/ecom
    domain: "{{ lookup('env', 'DOMAIN') }}"
    image_tag: "{{ lookup('env', 'IMAGE_TAG') | default('latest', true) }}"
    letsencrypt_email: "{{ lookup('env', 'LETSENCRYPT_EMAIL') }}"
    required_env:
      - DOCKERHUB_USERNAME
      - DOCKERHUB_TOKEN
      - DOMAIN
      - LETSENCRYPT_EMAIL
      - JWT_SECRET
      - USER_DB_PASSWORD
      - PRODUCT_DB_PASSWORD
      - ORDER_DB_PASSWORD
      - PAYMENT_DB_PASSWORD
      - SAFEPAY_API_KEY
      - SAFEPAY_MERCHANT_SECRET
      - SAFEPAY_WEBHOOK_SECRET
      - EMAIL_MOCK

  pre_tasks:
    - name: Fail early if a secret is missing on the control machine
      ansible.builtin.assert:
        that: lookup('env', item) | length > 0
        fail_msg: "{{ item }} is not set"
        quiet: true
      loop: "{{ required_env }}"
      delegate_to: localhost
      become: false
      run_once: true

    - name: Wait for the server to accept SSH
      ansible.builtin.wait_for_connection:
        timeout: 120

    - name: Wait for cloud-init to finish (it holds the apt lock on first boot)
      ansible.builtin.command: cloud-init status --wait
      changed_when: false

  tasks:
    - name: Install packages needed to add the Docker repository
      ansible.builtin.apt:
        name: [ca-certificates, curl]
        update_cache: true

    - name: Create the apt keyrings directory
      ansible.builtin.file:
        path: /etc/apt/keyrings
        state: directory
        mode: "0755"

    - name: Add the Docker GPG key
      ansible.builtin.get_url:
        url: https://download.docker.com/linux/ubuntu/gpg
        dest: /etc/apt/keyrings/docker.asc
        mode: "0644"

    - name: Add the Docker apt repository
      ansible.builtin.apt_repository:
        repo: "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu {{ ansible_distribution_release }} stable"
        filename: docker

    - name: Install Docker Engine and the Compose plugin
      ansible.builtin.apt:
        name:
          - docker-ce
          - docker-ce-cli
          - containerd.io
          - docker-buildx-plugin
          - docker-compose-plugin
        update_cache: true

    - name: Make sure Docker starts at boot
      ansible.builtin.service:
        name: docker
        state: started
        enabled: true

    - name: Let the ubuntu user run docker
      ansible.builtin.user:
        name: ubuntu
        groups: docker
        append: true

    - name: Create app directories
      ansible.builtin.file:
        path: "{{ item }}"
        state: directory
        mode: "0755"
      loop:
        - "{{ app_dir }}"
        - "{{ app_dir }}/nginx"
        - "{{ app_dir }}/certbot/www"
        - "{{ app_dir }}/certbot/conf"
        - "{{ app_dir }}/backups"

    - name: Copy the compose file
      ansible.builtin.copy:
        src: ../docker-compose.prod.yml
        dest: "{{ app_dir }}/docker-compose.yml"
        mode: "0644"

    - name: Copy the shared Nginx routes
      ansible.builtin.copy:
        src: ../nginx/routes.conf
        dest: "{{ app_dir }}/nginx/routes.conf"
        mode: "0644"

    - name: Write the secrets file
      ansible.builtin.template:
        src: env.j2
        dest: "{{ app_dir }}/.env"
        mode: "0600"
      no_log: true

    - name: Log in to Docker Hub
      ansible.builtin.shell: echo "$DH_TOKEN" | docker login -u "$DH_USER" --password-stdin
      environment:
        DH_TOKEN: "{{ lookup('env', 'DOCKERHUB_TOKEN') }}"
        DH_USER: "{{ lookup('env', 'DOCKERHUB_USERNAME') }}"
      no_log: true
      changed_when: false

    - name: Check whether a certificate already exists
      ansible.builtin.stat:
        path: "{{ app_dir }}/certbot/conf/live/{{ domain }}/fullchain.pem"
      register: cert

    - name: Remember whether TLS is ready
      ansible.builtin.set_fact:
        tls_ready: "{{ cert.stat.exists | bool }}"

    - name: Render the Nginx config
      ansible.builtin.template:
        src: ../../nginx/default.conf.j2
        dest: "{{ app_dir }}/nginx/default.conf"
        mode: "0644"
      register: nginx_conf

    - name: Pull the images
      ansible.builtin.command: docker compose pull
      args:
        chdir: "{{ app_dir }}"
      changed_when: true

    - name: Start or update the stack
      ansible.builtin.command: docker compose up -d --remove-orphans
      args:
        chdir: "{{ app_dir }}"
      changed_when: true

    - name: Reload Nginx when its config changed
      ansible.builtin.command: docker compose exec -T nginx nginx -s reload
      args:
        chdir: "{{ app_dir }}"
      when: nginx_conf.changed

    - name: Get a certificate (first deploy only)
      when: not tls_ready
      block:
        - name: Request the certificate from Let's Encrypt
          ansible.builtin.command: >-
            docker compose run --rm certbot certonly --webroot -w /var/www/certbot
            -d {{ domain }} --email {{ letsencrypt_email }} --agree-tos --no-eff-email
          args:
            chdir: "{{ app_dir }}"

        - name: Switch to the HTTPS config
          ansible.builtin.set_fact:
            tls_ready: true

        - name: Render the HTTPS Nginx config
          ansible.builtin.template:
            src: ../../nginx/default.conf.j2
            dest: "{{ app_dir }}/nginx/default.conf"
            mode: "0644"

        - name: Reload Nginx with HTTPS enabled
          ansible.builtin.command: docker compose exec -T nginx nginx -s reload
          args:
            chdir: "{{ app_dir }}"

    - name: Renew certificates every night
      ansible.builtin.cron:
        name: certbot renew
        minute: "17"
        hour: "3"
        job: "cd {{ app_dir }} && docker compose run --rm certbot renew --quiet && docker compose exec -T nginx nginx -s reload"

    - name: Install the backup script
      ansible.builtin.template:
        src: backup.sh.j2
        dest: "{{ app_dir }}/backup.sh"
        mode: "0750"

    - name: Run backups every night
      ansible.builtin.cron:
        name: database backup
        minute: "0"
        hour: "2"
        job: "{{ app_dir }}/backup.sh"

    - name: Remove old unused images
      ansible.builtin.command: docker image prune -af --filter until=72h
      changed_when: false
```

### 7.4 First manual run

Push images to Docker Hub by hand once, because CI does not exist yet. Then run the playbook:

```bash
set -a; source deploy/.env.deploy; set +a
for s in user product cart order payment notification; do docker buildx build --platform linux/amd64 -f services/$s-service/Dockerfile -t docker.io/$DOCKERHUB_USERNAME/ecom-$s-service:manual1 --push . ; done

export IMAGE_TAG=manual1
cd deploy/ansible
ansible-playbook -i inventory.ini playbook.yml
```

The DNS A record from section 6 must already resolve, and port 80 must be open, or the certificate step fails. Let's Encrypt limits repeated failures, so if you are experimenting, add `--staging` to the certbot command and later delete `/opt/ecom/certbot/conf` before requesting the real certificate.

When it finishes, open `https://your-domain/healthz` in a browser. Padlock and `ok` means sections 3 to 7 work.

## 8. CI/CD with GitHub Actions

The pipeline is: your existing CI workflow passes on `main`, then images are built and pushed to Docker Hub tagged with the commit SHA, then the same Ansible playbook deploys that exact SHA. Tagging by SHA is what makes rollbacks possible.

Open `.github/workflows/ci.yml` and check its `name:` field. The deploy workflow below waits for a workflow called `CI`; change the name in `workflows: ["CI"]` if yours differs.

`.github/workflows/deploy.yml`:

```yaml
name: Deploy

on:
  workflow_run:
    workflows: ["CI"]
    types: [completed]
    branches: [main]
  workflow_dispatch:
    inputs:
      image_tag:
        description: "Existing image tag (commit SHA) to deploy, for example to roll back"
        required: true

concurrency:
  group: deploy-prod
  cancel-in-progress: false

env:
  TAG: ${{ inputs.image_tag || github.event.workflow_run.head_sha }}

jobs:
  build-push:
    if: github.event_name == 'workflow_run' && github.event.workflow_run.conclusion == 'success'
    runs-on: ubuntu-latest
    strategy:
      matrix:
        svc: [user, product, cart, order, payment, notification]
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ github.event.workflow_run.head_sha }}
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with:
          username: ${{ secrets.DOCKERHUB_USERNAME }}
          password: ${{ secrets.DOCKERHUB_TOKEN }}
      - uses: docker/build-push-action@v6
        with:
          context: .
          file: services/${{ matrix.svc }}-service/Dockerfile
          platforms: linux/amd64
          push: true
          tags: |
            ${{ secrets.DOCKERHUB_USERNAME }}/ecom-${{ matrix.svc }}-service:${{ env.TAG }}
            ${{ secrets.DOCKERHUB_USERNAME }}/ecom-${{ matrix.svc }}-service:latest
          cache-from: type=gha,scope=${{ matrix.svc }}
          cache-to: type=gha,mode=max,scope=${{ matrix.svc }}

  deploy:
    needs: build-push
    if: >-
      always() &&
      ((github.event_name == 'workflow_run' && needs.build-push.result == 'success') ||
       github.event_name == 'workflow_dispatch')
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ github.event.workflow_run.head_sha || github.sha }}

      - name: Install Ansible
        run: pipx install ansible-core

      - name: Prepare SSH
        env:
          SSH_PRIVATE_KEY: ${{ secrets.SSH_PRIVATE_KEY }}
          SERVER_HOST: ${{ secrets.SERVER_HOST }}
        run: |
          install -m 700 -d ~/.ssh
          echo "$SSH_PRIVATE_KEY" > ~/.ssh/ecom
          chmod 600 ~/.ssh/ecom
          ssh-keyscan -H "$SERVER_HOST" >> ~/.ssh/known_hosts

      - name: Run the playbook
        working-directory: deploy/ansible
        env:
          SERVER_HOST: ${{ secrets.SERVER_HOST }}
          IMAGE_TAG: ${{ env.TAG }}
          DOCKERHUB_USERNAME: ${{ secrets.DOCKERHUB_USERNAME }}
          DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}
          DOMAIN: ${{ secrets.DOMAIN }}
          LETSENCRYPT_EMAIL: ${{ secrets.LETSENCRYPT_EMAIL }}
          JWT_SECRET: ${{ secrets.JWT_SECRET }}
          USER_DB_PASSWORD: ${{ secrets.USER_DB_PASSWORD }}
          PRODUCT_DB_PASSWORD: ${{ secrets.PRODUCT_DB_PASSWORD }}
          ORDER_DB_PASSWORD: ${{ secrets.ORDER_DB_PASSWORD }}
          PAYMENT_DB_PASSWORD: ${{ secrets.PAYMENT_DB_PASSWORD }}
          SAFEPAY_API_KEY: ${{ secrets.SAFEPAY_API_KEY }}
          SAFEPAY_MERCHANT_SECRET: ${{ secrets.SAFEPAY_MERCHANT_SECRET }}
          SAFEPAY_WEBHOOK_SECRET: ${{ secrets.SAFEPAY_WEBHOOK_SECRET }}
          RESEND_API_KEY: ${{ secrets.RESEND_API_KEY }}
          RESEND_FROM: ${{ secrets.RESEND_FROM }}
          EMAIL_MOCK: ${{ secrets.EMAIL_MOCK }}
        run: |
          echo "[app]" > inventory.ini
          echo "ecom ansible_host=$SERVER_HOST ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/ecom" >> inventory.ini
          ansible-playbook -i inventory.ini playbook.yml

      - name: Smoke test
        env:
          DOMAIN: ${{ secrets.DOMAIN }}
        run: curl -fsS --retry 10 --retry-delay 6 --retry-connrefused "https://$DOMAIN/healthz"
```

Add these as **repository secrets** (Settings, Secrets and variables, Actions): `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`, `SSH_PRIVATE_KEY` (contents of `~/.ssh/ecom`), `SERVER_HOST` (the Elastic IP), `DOMAIN`, `LETSENCRYPT_EMAIL`, `JWT_SECRET`, `USER_DB_PASSWORD`, `PRODUCT_DB_PASSWORD`, `ORDER_DB_PASSWORD`, `PAYMENT_DB_PASSWORD`, `SAFEPAY_API_KEY`, `SAFEPAY_MERCHANT_SECRET`, `SAFEPAY_WEBHOOK_SECRET`, `RESEND_API_KEY`, `RESEND_FROM`, `EMAIL_MOCK`.

Things to know:

- **SSH from GitHub runners:** their IP addresses change, so a security group limited to your own IP blocks the deploy. For this project, set `ssh_cidr` to `0.0.0.0/0` before enabling CI (the key-only login on AWS images keeps this tolerable for a learning server), and tighten it in your hardening project, for example with SSM or a self-hosted runner.
- **`workflow_run` quirk:** it only triggers from the workflow file on the default branch, so merge `deploy.yml` into `main` before testing it.
- **Rollback:** go to Actions, Deploy, Run workflow, and enter an older commit SHA. The images for it are still on Docker Hub. Database migrations are forward-only, so keep migrations backwards compatible if you want rollbacks to be safe.
- **`host key`:** `ssh-keyscan` trusts whatever answers on first contact. That is acceptable here and something to tighten later.

## 9. Verify and operate

Run these checks after the first successful deploy:

```bash
ssh -i ~/.ssh/ecom ubuntu@<server-ip>
cd /opt/ecom
docker compose ps
curl -i https://your-domain/healthz
curl -i https://your-domain/api/products
curl -i -X POST https://your-domain/webhooks/safepay
```

- **Webhook reachability:** the POST should return 4xx from the payment service. 404 or 502 means routing is broken.
- **Register the webhook** in your Safepay sandbox dashboard as `https://your-domain/webhooks/safepay`, and confirm `PUBLIC_BASE_URL` is `https://your-domain` (the compose file derives it from `DOMAIN`).
- **Do not run `e2e/seed.sh` on the server.** It creates known test accounts with the password `secret123`. Register your own admin user through the API instead.
- **End-to-end test:** create a product as admin, add it to a cart, place an order, pay in the Safepay sandbox, and confirm the redirect lands on `/api/orders/payment-result/<id>/success`.
- **Follow one request across services:** `docker compose logs | grep <request-id>` using the `X-Request-Id` from a response, as your README describes.
- **Resources:** `docker stats --no-stream`, `free -h`, `df -h`, `docker system df`.
- **Reboot test:** `sudo reboot`, wait two minutes, and confirm the site is back without you touching anything. That proves the restart policy and Docker-at-boot work.
- **Crash test:** `docker compose kill order-service` and watch it come back. Then stop `order-db` and see how order-service behaves.

**Backups and restore.** A backup you have never restored is not a backup, so test it once:

```bash
cd /opt/ecom
./backup.sh
ls backups
docker compose exec -T order-db createdb -U order_svc orders_restore_test
gunzip -c backups/orders-<timestamp>.sql.gz | docker compose exec -T order-db psql -U order_svc -d orders_restore_test
docker compose exec -T order-db psql -U order_svc -d orders_restore_test -c "select count(*) from orders"
docker compose exec -T order-db dropdb -U order_svc orders_restore_test
```

These backups live on the same disk as the data, which protects against mistakes but not against losing the server. Copying them to S3 is a good follow-up.

## 10. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Nginx exits with "host not found in upstream" | A service container does not exist or keeps crashing | `docker compose ps` and `logs <service>`; fix that service, then `docker compose up -d` |
| 502 Bad Gateway | Service crashed or the port in `routes.conf` is wrong | Check logs and the port numbers against the table in section 4 |
| A service restarts in a loop with a database auth error | Postgres only reads its password on the first start. Changing the variable later does nothing | Change the password inside the database, or `docker compose down -v` (this deletes the data) |
| Certbot fails | DNS does not point to the Elastic IP, port 80 is blocked, or you hit the rate limit | `dig +short your-domain`, check the security group, retry with `--staging` |
| Safepay webhook rejected | Wrong `SAFEPAY_WEBHOOK_SECRET` (it differs from the merchant secret), or the body was modified | Re-check the secret; never add body rewriting in Nginx |
| Post-checkout page has the wrong host | `PUBLIC_BASE_URL` is not `https://your-domain` | Fix `DOMAIN` and redeploy |
| `exec format error` in a container | Image built for the wrong CPU architecture | Build with `--platform linux/amd64` |
| apt lock error in Ansible | `cloud-init` still running | The playbook already waits; re-run it |
| Disk full | Images, logs or volumes | `docker system df`, `docker image prune`, check log rotation, enlarge the volume |
| Containers killed under load | Out of memory | `docker stats`, `dmesg` for OOM kills; keep 4 GB RAM or add swap |
| Docker Hub rate limit on pull | Anonymous pulls | The playbook logs in with your token; confirm the token is valid |
| Deploy workflow never starts | The `name:` in `ci.yml` does not match `workflows: ["CI"]`, or `deploy.yml` is not on `main` | Fix the name and merge to `main` |
| SSH timeout in GitHub Actions | The security group only allows your IP | See the note in section 8 |

## 11. Definition of done

You have finished the project when all of these are true:

- [ ] `docker compose up -d` locally runs the full stack from images only, and data survives restarts.
- [ ] `terraform apply` creates the server and `terraform destroy` removes it.
- [ ] `ansible-playbook` on a fresh server produces a working deployment with no manual steps.
- [ ] A push to `main` runs tests, builds and pushes images, deploys, and passes the smoke test.
- [ ] You have rolled back to an older commit SHA at least once.
- [ ] The site is reachable on your domain over HTTPS, and `http://` redirects to `https://`.
- [ ] Only ports 80 and 443 are published by containers, and the databases are unreachable from outside.
- [ ] The Safepay sandbox webhook reaches `/webhooks/safepay` and a test order completes.
- [ ] A backup has been restored successfully into a scratch database.
- [ ] No secret, key or state file is committed to Git.

**Write a deployment section in your README** with the architecture diagram from section 0, the list of required secrets (names only), the commands to deploy and roll back, and the cost and teardown notes. Reviewers on roadmap.sh will look for it.

**After this project:** the server hardening project, moving backups to S3, pushing images to ECR, and adding monitoring with Prometheus and Grafana. Then you are ready for the Movie Reservation System, with this deployment pipeline already waiting for it.
