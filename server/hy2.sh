#!/usr/bin/env bash
# Hysteria2 server in one line (Ubuntu 20.04 / 22.04 / 24.04, Debian 11+), with a subscription link for any number
# of devices (Happ, VlessClient, Hiddify, sing-box, v2rayN ...).
#
#   Server abroad (the exit):          curl -fsSL https://raw.githubusercontent.com/dovletix/VlessClient/main/server/hy2.sh | bash
#   Russian server (optional relay):   curl -fsSL .../hy2.sh | bash -s relay <IP of the server abroad>
#   then once more on the one abroad:  curl -fsSL .../hy2.sh | bash -s add-relay <IP of the Russian server>
#   Remove everything:                 curl -fsSL .../hy2.sh | bash -s remove
#
# Running it again is safe: the password, the certificate and the subscription link stay the same.
# The relay only forwards UDP (Hysteria2) and TCP 80 (the subscription) to the server abroad; it decrypts nothing.
# Settings through the environment: PORT (UDP port, default 443), SNI (name in the self-signed certificate),
# IP (public address, when it cannot be detected).

set -euo pipefail

VERSION=v2.14.0
SHA_amd64=fc25edff9948708cb00a4ff01f3bccde677660aca050133bb1ad46c6860362d2
SHA_arm64=e7c52241299fe85aba11e9d36e85d8d88ddbb5799ac0e33d272219d20e313bab
SCRIPT_URL=https://raw.githubusercontent.com/dovletix/VlessClient/main/server/hy2.sh
DIR=/etc/hy2
BIN=/opt/hy2/hysteria
RELAY_NFT=/etc/hy2-relay.nft

say() { printf '\n\033[1;32m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31mОшибка: %s\033[0m\n' "$*" >&2; exit 1; }

valid_ip() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
private_ip() { [[ $1 =~ ^(10\.|127\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; }

apt_install() {
	local need=() p
	for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || need+=("$p"); done
	[ ${#need[@]} -eq 0 ] && return 0
	say "Ставлю пакеты: ${need[*]}"
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq </dev/null || true
	apt-get install -y -qq "${need[@]}" </dev/null >/dev/null
}

public_ip() {
	local ip=${IP:-}
	if [ -z "$ip" ]; then
		ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
		if [ -z "$ip" ] || private_ip "$ip"; then
			ip=$(curl -4 -fsS --max-time 10 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 10 https://ifconfig.me 2>/dev/null || true)
		fi
	fi
	valid_ip "$ip" || die "не удалось узнать внешний IP этого сервера. Запустите так: curl -fsSL $SCRIPT_URL | IP=<адрес> bash"
	echo "$ip"
}

ufw_on() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; }

port_taken() { # tcp|udp port -> true when a program other than ours listens there
	ss -Hlnp -"${1:0:1}" "sport = :$2" 2>/dev/null | grep -v hysteria | grep -q .
}

urlenc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }

need_root() {
	[ "$(id -u)" = 0 ] || die "нужны права root: выполните сначала  sudo -i  и повторите команду"
	command -v systemctl >/dev/null || die "нужен Linux с systemd (Ubuntu 20.04 / 22.04 / 24.04)"
	command -v apt-get >/dev/null || die "скрипт рассчитан на Ubuntu или Debian"
}

# ---------------------------------------------------------------- server abroad

install_server() {
	apt_install curl openssl ca-certificates python3 qrencode iproute2
	local arch sha
	case $(uname -m) in
	x86_64 | amd64) arch=amd64 sha=$SHA_amd64 ;;
	aarch64 | arm64) arch=arm64 sha=$SHA_arm64 ;;
	*) die "процессор $(uname -m) не поддерживается (нужен x86_64 или arm64)" ;;
	esac

	mkdir -p "$DIR/www" "$(dirname "$BIN")"
	chmod 755 "$DIR"
	if [ ! -x "$BIN" ] || [ "$(cat "$DIR/version" 2>/dev/null)" != "$VERSION" ]; then
		say "Скачиваю Hysteria $VERSION ($arch)"
		curl -fsSL --retry 3 -o "$BIN.new" "https://github.com/apernet/hysteria/releases/download/app/$VERSION/hysteria-linux-$arch"
		echo "$sha  $BIN.new" | sha256sum -c --quiet - || { rm -f "$BIN.new"; die "файл скачался повреждённым (контрольная сумма не совпала), запустите ещё раз"; }
		chmod 755 "$BIN.new"
		mv -f "$BIN.new" "$BIN"
		echo "$VERSION" >"$DIR/version"
	fi

	# made once, kept on every later run
	[ -s "$DIR/port" ] || echo "${PORT:-443}" >"$DIR/port"
	[ -s "$DIR/sni" ] || echo "${SNI:-www.bing.com}" >"$DIR/sni"
	(
		umask 077
		[ -s "$DIR/password" ] || head -c 18 /dev/urandom | base64 | tr '+/' 'xz' >"$DIR/password"
		[ -s "$DIR/token" ] || head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$DIR/token"
	)
	local port sni pass token
	port=$(cat "$DIR/port") sni=$(cat "$DIR/sni") pass=$(cat "$DIR/password") token=$(cat "$DIR/token")
	if [ ! -s "$DIR/cert.pem" ] || [ ! -s "$DIR/key.pem" ]; then
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
			-subj "/CN=$sni" -addext "subjectAltName=DNS:$sni" \
			-keyout "$DIR/key.pem" -out "$DIR/cert.pem" >/dev/null 2>&1 || die "не удалось создать сертификат"
	fi

	id hy2 >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin hy2
	chown root:hy2 "$DIR/key.pem" && chmod 640 "$DIR/key.pem"

	if ! systemctl is-active --quiet hy2; then
		if port_taken udp "$port"; then die "UDP-порт $port уже занят другой программой. Запустите с другим портом: curl -fsSL $SCRIPT_URL | PORT=8443 bash"; fi
		if port_taken tcp 80 || port_taken tcp "$port"; then die "TCP-порт 80 или $port занят другой программой (веб-сервер?). Нужен чистый сервер"; fi
	fi

	cat >"$DIR/config.yaml" <<EOF
listen: :$port
tls:
  cert: $DIR/cert.pem
  key: $DIR/key.pem
auth:
  type: password
  password: $pass
masquerade:
  type: file
  file:
    dir: $DIR/www
  listenHTTP: :80
  listenHTTPS: :$port
EOF
	chown root:hy2 "$DIR/config.yaml" && chmod 640 "$DIR/config.yaml"

	cat >"$DIR/www/index.html" <<'EOF'
<!doctype html><html><head><meta charset="utf-8"><title>Welcome</title></head><body><h1>It works</h1></body></html>
EOF

	# bigger UDP buffers: QUIC is much faster with them
	cat >/etc/sysctl.d/90-hy2.conf <<'EOF'
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
	sysctl -q -p /etc/sysctl.d/90-hy2.conf 2>/dev/null || true

	cat >/etc/systemd/system/hy2.service <<EOF
[Unit]
Description=Hysteria2 server (hy2.sh)
After=network-online.target
Wants=network-online.target

[Service]
User=hy2
Environment=HYSTERIA_DISABLE_UPDATE_CHECK=1
ExecStart=$BIN server -c $DIR/config.yaml
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
	if ufw_on; then
		ufw allow "$port/udp" >/dev/null
		ufw allow 80/tcp >/dev/null
		ufw allow "$port/tcp" >/dev/null
	fi
	systemctl daemon-reload
	systemctl enable hy2 >/dev/null 2>&1
	systemctl restart hy2
	sleep 2
	systemctl is-active --quiet hy2 || { journalctl -u hy2 -n 20 --no-pager; die "сервер не запустился (лог выше)"; }

	write_sub
}

# subscription: plain text, one link per line; the file name is the secret
write_sub() {
	local ip port sni pass token pin q n=0 r www="$DIR/www"
	ip=$(public_ip)
	echo "$ip" >"$DIR/ip"
	port=$(cat "$DIR/port") sni=$(cat "$DIR/sni") pass=$(cat "$DIR/password") token=$(cat "$DIR/token")
	pin=$(openssl x509 -in "$DIR/cert.pem" -outform der | sha256sum | cut -d' ' -f1)
	q="alpn=h3&fp=chrome&insecure=1&pinSHA256=$pin&security=tls&sni=$sni"
	{
		echo "hysteria2://$pass@$ip:$port?$q#$(urlenc "Hysteria2 · напрямую")"
		if [ -s "$DIR/relays" ]; then
			while read -r r; do
				[ -n "$r" ] || continue
				n=$((n + 1))
				local name="Hysteria2 · через Россию"
				if [ $n -gt 1 ]; then name="$name $n"; fi
				echo "hysteria2://$pass@$r:$port?$q#$(urlenc "$name")"
			done <"$DIR/relays"
		fi
	} >"$www/$token.tmp"
	chmod 644 "$www/$token.tmp"
	mv -f "$www/$token.tmp" "$www/$token"

	local url="http://$ip/$token"
	say "Готово. Ссылка на подписку (вставить в Happ / VlessClient, подходит для любого числа устройств):"
	printf '\n    %s\n' "$url"
	if [ -s "$DIR/relays" ]; then
		printf '\nЕсли сайт этого сервера не открывается (мобильный интернет с белыми списками), та же подписка через российский сервер:\n'
		while read -r r; do
			if [ -n "$r" ]; then printf '    http://%s/%s\n' "$r" "$token"; fi
		done <"$DIR/relays"
	fi
	if command -v qrencode >/dev/null; then
		printf '\nQR-код подписки (сканировать в Happ: + -> QR):\n'
		qrencode -t ANSIUTF8 -m 1 "$url" || true
	fi
	printf '\nЛинк не публикуйте: в нём пароль. Повторный запуск этой же команды покажет его снова.\n'
	if [ ! -s "$DIR/relays" ]; then
		printf 'Если у кого-то в городе работают только российские адреса, добавьте российский сервер-посредник:\n'
		printf '  1) на российском сервере:  curl -fsSL %s | bash -s relay %s\n' "$SCRIPT_URL" "$ip"
		printf '  2) затем здесь:            curl -fsSL %s | bash -s add-relay <IP российского>\n' "$SCRIPT_URL"
	fi
}

add_relay() {
	local r=$1
	valid_ip "$r" || die "укажите IP российского сервера: ... | bash -s add-relay 1.2.3.4"
	[ -x "$BIN" ] && [ -s "$DIR/config.yaml" ] || install_server >/dev/null
	touch "$DIR/relays"
	grep -qx "$r" "$DIR/relays" || echo "$r" >>"$DIR/relays"
	local token code
	token=$(cat "$DIR/token")
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$r/" || true)
	if [ "$code" != 200 ]; then
		warn "Внимание: российский сервер $r не пересылает запросы сюда (ответ: ${code:-нет}). Проверьте, что на нём выполнена команда relay с IP этого сервера."
	fi
	write_sub
}

# ---------------------------------------------------------------- Russian relay

install_relay() {
	local t=$1 port=${PORT:-443}
	valid_ip "$t" || die "укажите IP зарубежного сервера: ... | bash -s relay 1.2.3.4"
	apt_install nftables curl iproute2
	cat >"$RELAY_NFT" <<EOF
# made by hy2.sh: forwards Hysteria2 (UDP $port) and the subscription (TCP 80) to $t
table ip hy2relay
delete table ip hy2relay
table ip hy2relay {
	chain pre {
		type nat hook prerouting priority dstnat; policy accept;
		fib daddr type local udp dport $port dnat to $t
		fib daddr type local tcp dport 80 dnat to $t
	}
	chain post {
		type nat hook postrouting priority srcnat; policy accept;
		ip daddr $t udp dport $port masquerade
		ip daddr $t tcp dport 80 masquerade
	}
}
EOF
	cat >/etc/sysctl.d/90-hy2-relay.conf <<'EOF'
net.ipv4.ip_forward = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
	sysctl -q -p /etc/sysctl.d/90-hy2-relay.conf 2>/dev/null || sysctl -q -w net.ipv4.ip_forward=1
	cat >/etc/systemd/system/hy2-relay.service <<EOF
[Unit]
Description=Hysteria2 relay (hy2.sh)
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $RELAY_NFT
ExecStop=-/usr/sbin/nft delete table ip hy2relay

[Install]
WantedBy=multi-user.target
EOF
	if ufw_on; then
		ufw allow "$port/udp" >/dev/null
		ufw allow 80/tcp >/dev/null
		ufw route allow proto udp to "$t" port "$port" >/dev/null
		ufw route allow proto tcp to "$t" port 80 >/dev/null
	fi
	systemctl daemon-reload
	systemctl enable hy2-relay >/dev/null 2>&1
	systemctl restart hy2-relay

	local me code
	me=$(public_ip)
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$t/" || true)
	if [ "$code" = 200 ]; then
		say "Посредник готов: $me -> $t"
	else
		warn "Посредник настроен, но зарубежный сервер $t не ответил (${code:-нет ответа}). Установлен ли на нём основной скрипт?"
	fi
	printf '\nТеперь на зарубежном сервере (%s) выполните:\n\n    curl -fsSL %s | bash -s add-relay %s\n\n' "$t" "$SCRIPT_URL" "$me"
}

# ---------------------------------------------------------------- removal

remove_all() {
	systemctl disable --now hy2 >/dev/null 2>&1 || true
	systemctl disable --now hy2-relay >/dev/null 2>&1 || true
	rm -f /etc/systemd/system/hy2.service /etc/systemd/system/hy2-relay.service /etc/sysctl.d/90-hy2.conf /etc/sysctl.d/90-hy2-relay.conf "$RELAY_NFT"
	rm -rf "$DIR" "$(dirname "$BIN")"
	userdel hy2 >/dev/null 2>&1 || true
	systemctl daemon-reload
	say "Удалено."
}

main() {
	need_root
	case "${1:-}" in
	"" | install) install_server ;;
	relay) install_relay "${2:-}" ;;
	add-relay) add_relay "${2:-}" ;;
	remove | uninstall) remove_all ;;
	*) die "непонятная команда '$1'. Варианты: (без слов), relay <IP>, add-relay <IP>, remove" ;;
	esac
}

# everything sits in functions, so "curl ... | bash" reads the whole script before running anything
main "$@"
