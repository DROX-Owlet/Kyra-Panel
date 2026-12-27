#!/usr/bin/env bash
# Kyra installer: Pterodactyl panel + Wings (kyra-daemon) + Kyra UI. Fresh Ubuntu 22.04/24.04, run as root.
SRC="$(cd "$(dirname "$0")" && pwd)"; S=/var/lib/kyra-install; LOG=/var/log/kyra-install.log; P=/var/www/pterodactyl
export DEBIAN_FRONTEND=noninteractive COMPOSER_ALLOW_SUPERUSER=1
C='\033[38;5;141m'; G='\033[32m'; R='\033[31m'; N='\033[0m'
die(){ echo -e "${R}✗ $*${N}"; exit 1; }
echo -e "$C"; cat <<'ART'
  _  ____   _______      _
 | |/ /\ \ / /  __ \    / \
 | ' /  \ V /| |__) |  / _ \
 | . \   | | |  _  /  / ___ \
 |_|\_\  |_| |_| \_\ /_/   \_\   panel + kyra-daemon
ART
echo -e "$N"
[ "$EUID" = 0 ] || die "Run with sudo"
. /etc/os-release; [[ "$ID $VERSION_ID" =~ ^ubuntu\ (22|24)\.04$ ]] || die "Needs Ubuntu 22.04 or 24.04"
[ "$(systemd-detect-virt)" != openvz ] || die "OpenVZ cannot run Docker properly"
mkdir -p $S; chmod 700 $S
if [ ! -f $S/conf ]; then
  [ ! -e $P ] || die "$P already exists; use a fresh server"
  read -rp "This changes nginx, database and Docker. Fresh server? (yes): " OK; [ "$OK" = yes ] || exit 0
  read -rp "Panel domain (panel.example.com): " FQDN
  read -rp "Kyra domain  (kyra.example.com): " KFQDN
  read -rp "Your email: " EMAIL
  read -rp "Use Cloudflare Tunnel? (y/N): " T; TUNNEL=0; NHOST="$FQDN"
  if [[ $T = [yY] ]]; then TUNNEL=1; read -rp "Node domain (node.example.com): " NHOST
    [[ $NHOST =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Bad domain"; fi
  for v in "$FQDN" "$KFQDN"; do [[ $v =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Bad domain: $v"; done
  [[ $EMAIL =~ ^[^[:space:]\']+@[^[:space:]\']+$ ]] || die "Bad email"
  printf 'FQDN=%q\nKFQDN=%q\nEMAIL=%q\nDBPASS=%q\n' "$FQDN" "$KFQDN" "$EMAIL" "$(openssl rand -hex 24)" > $S/conf
  printf 'TUNNEL=%q\nNHOST=%q\n' "$TUNNEL" "$NHOST" >> $S/conf
fi
. $S/conf; TUNNEL=${TUNNEL:-0}; NHOST=${NHOST:-$FQDN}
if [ $TUNNEL = 1 ] && [ ! -f $S/tunnel ]; then
  echo -e "${C}Cloudflare > Tunnels: create a tunnel and add these public hostnames:
  $FQDN  -> http://localhost:80
  $KFQDN -> http://localhost:6767
  $NHOST -> http://localhost:8080${N}"
  read -rsp "Tunnel token (the long eyJ... text): " TOKEN; echo
fi
tunnel(){
  curl -fsSL -o /tmp/cf.deb "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$(dpkg --print-architecture).deb"
  dpkg -i /tmp/cf.deb
  systemctl is-active --quiet cloudflared || cloudflared service install "$TOKEN"
}

fix(){ dpkg --configure -a; apt-get -f install -y; apt-get update; } >>$LOG 2>&1
step(){ # name function: skips finished steps, retries 3 times
  [ -f "$S/$2" ] && { echo -e "${G}✓ $1 (done earlier)${N}"; return; }
  for try in 1 2 3; do
    echo -e "${C}▶ $1 (try $try)${N}"
    ( set -eo pipefail; "$2" ) >>$LOG 2>&1
    if [ $? = 0 ]; then touch "$S/$2"; echo -e "${G}✓ $1${N}"; return; fi
    fix; sleep 5
  done
  tail -n 25 $LOG; die "$1 failed. Fix the error above and run again; it resumes here."
}
latest(){ curl -fsSL "https://api.github.com/repos/pterodactyl/$1/releases?per_page=30" | grep -oP '"tag_name":\s*"\Kv1\.[0-9]+\.[0-9]+(?=")' | sort -V | tail -1; }

deps(){
  apt-get update
  if [ "$VERSION_ID" = 22.04 ]; then
    apt-get install -y software-properties-common
    LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php
    apt-get update
  fi
  apt-get install -y curl tar unzip git openssl cron nginx mariadb-server redis-server certbot python3-certbot-nginx php8.3-{cli,fpm,gd,mysql,mbstring,bcmath,xml,curl,zip}
  command -v composer || curl -fsSL https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer
  command -v docker || curl -fsSL https://get.docker.com | sh
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
  systemctl enable --now mariadb redis-server docker php8.3-fpm nginx cron
}
certs(){ [ $TUNNEL = 1 ] && return 0; for d in "$FQDN" "$KFQDN"; do certbot certonly --nginx -d "$d" -m "$EMAIL" --agree-tos -n; done; }
panel(){
  mariadb <<SQL
CREATE DATABASE IF NOT EXISTS panel;
CREATE USER IF NOT EXISTS 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '$DBPASS';
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1';
SQL
  V=$(latest panel); mkdir -p $P; cd $P
  curl -fsSL "https://github.com/pterodactyl/panel/releases/download/$V/panel.tar.gz" | tar -xz
  chmod -R 755 storage/* bootstrap/cache/
  [ -f .env ] || cp .env.example .env
  composer install --no-dev --optimize-autoloader -n
  grep -q '^APP_KEY=base64' .env || php artisan key:generate --force
  php artisan p:environment:setup -n --author="$EMAIL" --url="https://$FQDN" --timezone=UTC --cache=redis --session=redis --queue=redis --redis-host=127.0.0.1 --redis-pass=null --redis-port=6379 --settings-ui=true --telemetry=false
  php artisan p:environment:database -n --host=127.0.0.1 --port=3306 --database=panel --username=pterodactyl --password="$DBPASS"
  php artisan migrate --seed --force
  chown -R www-data:www-data $P
}
web(){
  cat > /etc/nginx/sites-available/kyra.conf <<NG
server { listen 80; server_name $FQDN $KFQDN; return 301 https://\$host\$request_uri; }
server {
  listen 443 ssl; server_name $FQDN; root $P/public; index index.php; client_max_body_size 100m;
  ssl_certificate /etc/letsencrypt/live/$FQDN/fullchain.pem; ssl_certificate_key /etc/letsencrypt/live/$FQDN/privkey.pem;
  location / { try_files \$uri \$uri/ /index.php?\$query_string; }
  location ~ \.php\$ { include snippets/fastcgi-php.conf; fastcgi_pass unix:/run/php/php8.3-fpm.sock; fastcgi_param PHP_VALUE "upload_max_filesize=100M \n post_max_size=100M"; fastcgi_param HTTP_PROXY ""; }
  location ~ /\.ht { deny all; }
}
server {
  listen 443 ssl; server_name $KFQDN;
  ssl_certificate /etc/letsencrypt/live/$KFQDN/fullchain.pem; ssl_certificate_key /etc/letsencrypt/live/$KFQDN/privkey.pem;
  location / { proxy_pass http://127.0.0.1:6767; proxy_set_header Host \$host; proxy_set_header X-Forwarded-For \$remote_addr; }
}
NG
  if [ $TUNNEL = 1 ]; then
    cat > /etc/nginx/sites-available/kyra.conf <<NG
server {
  listen 127.0.0.1:80; server_name $FQDN; root $P/public; index index.php; client_max_body_size 100m;
  location / { try_files \$uri \$uri/ /index.php?\$query_string; }
  location ~ \.php\$ { include snippets/fastcgi-php.conf; fastcgi_pass unix:/run/php/php8.3-fpm.sock; fastcgi_param HTTPS on; fastcgi_param HTTP_PROXY ""; }
  location ~ /\.ht { deny all; }
}
NG
    sed -i '/^TRUSTED_PROXIES=/d' $P/.env; echo 'TRUSTED_PROXIES=127.0.0.1' >> $P/.env
  fi
  ln -sf /etc/nginx/sites-available/kyra.conf /etc/nginx/sites-enabled/kyra.conf
  rm -f /etc/nginx/sites-enabled/default
  nginx -t; systemctl reload nginx
  echo "* * * * * php $P/artisan schedule:run >> /dev/null 2>&1" | crontab -u www-data -
  cat > /etc/systemd/system/pteroq.service <<U
[Unit]
After=redis-server.service
[Service]
User=www-data
Restart=always
ExecStart=/usr/bin/php $P/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
[Install]
WantedBy=multi-user.target
U
  systemctl daemon-reload; systemctl enable --now pteroq
}
daemon(){
  cd $P
  [ -f $S/loc ] || php artisan p:location:make -n --short=kyra --long=Kyra | grep -oiP 'id of \K[0-9]+' > $S/loc
  MEM=$(( $(free -m | awk '/Mem:/{print $2}') - 1500 )); DISK=$(( $(df -m --output=avail / | tail -1) - 5000 ))
  [ -s $S/node ] || php artisan p:node:make -n --name=kyra-daemon --description=Kyra --locationId="$(cat $S/loc)" --fqdn="$NHOST" --public=1 --scheme=https --proxy=$TUNNEL --maintenance=0 --maxMemory=$MEM --overallocateMemory=0 --maxDisk=$DISK --overallocateDisk=0 --uploadSize=100 --daemonListeningPort=$([ $TUNNEL = 1 ] && echo 443 || echo 8080) --daemonSFTPPort=2022 --daemonBase=/var/lib/pterodactyl/volumes | grep -oiP 'id of \K[0-9]+' > $S/node
  mkdir -p /etc/pterodactyl
  php artisan p:node:configuration "$(cat $S/node)" > /etc/pterodactyl/config.yml
  chmod 600 /etc/pterodactyl/config.yml
  if [ $TUNNEL = 1 ]; then
    sed -i 's/^  port: 443$/  port: 8080/; s/^  host: 0\.0\.0\.0$/  host: 127.0.0.1/' /etc/pterodactyl/config.yml
    echo 'ignore_panel_config_updates: true' >> /etc/pterodactyl/config.yml
  fi
  ARCH=$(dpkg --print-architecture)
  curl -fsSL -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/download/$(latest wings)/wings_linux_$ARCH"
  chmod +x /usr/local/bin/wings
  cat > /etc/systemd/system/wings.service <<U
[Unit]
Description=kyra-daemon
After=docker.service
Requires=docker.service
[Service]
WorkingDirectory=/etc/pterodactyl
ExecStart=/usr/local/bin/wings
Restart=on-failure
LimitNOFILE=4096
[Install]
WantedBy=multi-user.target
U
  systemctl daemon-reload; systemctl enable --now wings; sleep 5; systemctl is-active wings
}
kyra(){
  id kyra || useradd -r -s /usr/sbin/nologin kyra
  mkdir -p /opt/kyra; cp -r "$SRC/app/." /opt/kyra/
  cd /opt/kyra; npm install --omit=dev
  chown -R kyra:kyra /opt/kyra
  cat > /etc/systemd/system/kyra.service <<U
[Service]
User=kyra
WorkingDirectory=/opt/kyra
ExecStart=/usr/bin/node --env-file=.env server.js
Restart=on-failure
[Install]
WantedBy=multi-user.target
U
  systemctl daemon-reload
}
step "Dependencies" deps
[ $TUNNEL = 1 ] && step "Cloudflare Tunnel" tunnel
step "SSL certificates" certs
step "Panel" panel
step "Web server and queue" web
step "kyra-daemon" daemon
step "Kyra UI" kyra

if [ ! -f $S/admin ]; then
  echo -e "${C}Create your admin account (password: 8+, mixed case, a number)${N}"
  until php $P/artisan p:user:make --email="$EMAIL" --username=owner --name-first=Kyra --name-last=Owner --admin=1; do echo "Try again"; done
  touch $S/admin
fi
echo -e "${C}Login at https://$FQDN and create:\n 1) Application API key (Admin > Application API)\n 2) Client key (Account > API Credentials)${N}"
check(){ curl -fsS -o /dev/null -H "Authorization: Bearer $1" -H 'Accept: application/json' "https://$FQDN/api/$2"; }
until read -rsp "Application key (ptla_): " AK; echo; check "$AK" "application/servers"; do echo "Key rejected"; done
until read -rsp "Client key (ptlc_): " CK; echo; check "$CK" "client"; do echo "Key rejected"; done
until read -rsp "Kyra password (12+, no quotes): " KP; echo; [[ ${#KP} -ge 12 && $KP != *[\'\"]* && $KP != change-this* ]]; do :; done
( umask 077; printf "PANEL_URL=https://%s\nCLIENT_KEY=%s\nAPP_KEY=%s\nOWNER_PASSWORD='%s'\nPORT=6767\nHTTPS=1\nTUNNEL=%s\nLOCAL_NODE=%s\n" "$FQDN" "$CK" "$AK" "$KP" "$TUNNEL" "$NHOST" > /opt/kyra/.env )
chown kyra:kyra /opt/kyra/.env
systemctl enable kyra; systemctl restart kyra; sleep 3
systemctl is-active --quiet kyra || die "Kyra did not start: journalctl -u kyra"
echo -e "${G}★ Done! Kyra: https://$KFQDN${N}"
