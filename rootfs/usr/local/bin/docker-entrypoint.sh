#!/bin/sh
# Prepares the VPN and starts it.
# Key rule: a CA and server certificate are created only when NO key or certificate exists.
# If some exist and others are missing, stop. Never create, replace or delete keys then.
set -eu
umask 077
DIR=/etc/ocserv
CERTS=$DIR/certs
CONF=$DIR/ocserv.conf
SHARE=/usr/local/share/ocserv-docker

log() { echo "[docker-ocserv] $*"; }
die() { echo "[docker-ocserv] ERROR: $*" >&2; exit 1; }
conf_get() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"#]*[^\"#[:space:]]\).*/\1/p" "$CONF" | head -n 1; }

create_keys() {
	log "First start: creating a new CA and server certificate"
	t=$(mktemp -d "$DIR/.new-certs.XXXXXX")
	name=${SRV_CN:-vpn.example.com}
	case $name in
		*[!0-9.]*) san="dns_name = \"$name\"" ;;
		*) san="ip_address = \"$name\"" ;;
	esac
	cat > "$t/ca.tmpl" <<-EOT
	cn = "${CA_CN:-VPN CA}"
	organization = "${CA_ORG:-My VPN}"
	expiration_days = ${CA_DAYS:-3650}
	ca
	cert_signing_key
	crl_signing_key
	EOT
	cat > "$t/server.tmpl" <<-EOT
	cn = "$name"
	$san
	organization = "${SRV_ORG:-My VPN}"
	expiration_days = ${SRV_DAYS:-3650}
	signing_key
	encryption_key
	tls_www_server
	EOT
	certtool --generate-privkey --key-type=rsa --bits 3072 --outfile "$t/ca-key.pem" 2>/dev/null
	certtool --generate-self-signed --load-privkey "$t/ca-key.pem" --template "$t/ca.tmpl" --outfile "$t/ca.pem" 2>/dev/null
	certtool --generate-privkey --key-type=rsa --bits 3072 --outfile "$t/server-key.pem" 2>/dev/null
	certtool --generate-certificate --load-privkey "$t/server-key.pem" --load-ca-certificate "$t/ca.pem" \
		--load-ca-privkey "$t/ca-key.pem" --template "$t/server.tmpl" --outfile "$t/server-cert.pem" 2>/dev/null
	mkdir -p "$CERTS"
	mv "$t"/* "$CERTS"/
	rmdir "$t"
}

mkdir -p "$DIR"
existing=$(find "$DIR" \( -name '*.pem' -o -name '*.p12' -o -name '*.key' \) ! -path "$DIR/.new-certs.*" | head -n 1)
new_conf=
if [ ! -e "$CONF" ]; then
	log "No ocserv.conf found: writing the default one"
	cp "$SHARE/ocserv.conf" "$CONF"
	new_conf=1
fi

if [ -z "$existing" ]; then
	[ -n "$new_conf" ] || log "Using your ocserv.conf"
	create_keys
fi

# Every certificate file named in ocserv.conf must exist.
missing=
for option in ca-cert server-cert server-key; do
	file=$(conf_get $option)
	[ -n "$file" ] || continue
	case $file in pkcs11:*|tpmkey:*) continue ;; esac
	[ -r "$file" ] || missing="$missing $option=$file"
done
[ -z "$missing" ] || die "missing certificate files:$missing
Existing keys were found, so nothing was created or changed. Restore the missing files, or correct ocserv.conf."

# The block list named in ocserv.conf must exist, or the VPN cannot start.
crl=$(conf_get crl)
if [ -n "$crl" ] && [ ! -e "$crl" ]; then
	log "Creating an empty block list"
	vpn-user init-blocklist || die "could not create the block list $crl (it needs the CA key)"
fi

[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] || sysctl -qw net.ipv4.ip_forward=1 2>/dev/null \
	|| die "IP forwarding is off. Add: sysctls: [net.ipv4.ip_forward=1]"

add_rule() { # table chain rule...
	table=$1 chain=$2; shift 2
	iptables -t "$table" -C "$chain" "$@" 2>/dev/null || iptables -t "$table" -A "$chain" "$@" \
		|| die "cannot set firewall rules. Add: cap_add: [NET_ADMIN]"
}
add_rule nat POSTROUTING -j MASQUERADE
add_rule filter FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

if [ ! -c /dev/net/tun ]; then
	mkdir -p /dev/net
	mknod /dev/net/tun c 10 200 && chmod 600 /dev/net/tun || die "no /dev/net/tun. Add: devices: [/dev/net/tun]"
fi

exec "$@"
