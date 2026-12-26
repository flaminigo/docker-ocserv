#!/bin/bash
# End-to-end tests with throwaway keys. Needs Docker. Usage: tests/run.sh [image]
# Uses its own containers, network and volumes, all named ocst-*, and removes them afterwards.
set -u
cd "$(dirname "$0")/.." || exit 1
D=${DOCKER:-docker}; IMG=${1:-docker-ocserv:1.6.1}; CLI=ocst-client; NET=ocst-net; PW=test-password
pass=0; fail=0; work=$(mktemp -d)
ok() { pass=$((pass+1)); echo "ok    $1"; }
no() { fail=$((fail+1)); echo "FAIL  $1"; }
check() { local d=$1; shift; if "$@" >"$work/out" 2>&1; then ok "$d"; else no "$d"; tail -n 5 "$work/out" | sed 's/^/      /'; fi; }
denied() { # server p12: passes only if a healthy server was reached and said no
	if login $1 "$2"; then no "$3"; elif ! $D exec $1 occtl show status >/dev/null 2>&1; then no "$3 (server is down)"
	elif ! grep -qi 'connected to' "$work/login"; then no "$3 (server was not reached)"; tail -n 4 "$work/login" | sed 's/^/      /'
	else ok "$3"; fi; }
must_run() { up $1 && return; echo "$1 did not start:"; $D logs --tail 15 $1 2>&1; exit 1; }
refuse() { local d=$1; shift; if "$@" >"$work/out" 2>&1; then no "$d"; else ok "$d"; fi; }
cleanup() { $D rm -f $($D ps -aq --filter name=^ocst-) >/dev/null 2>&1; $D volume rm ocst-a ocst-b ocst-c ocst-d >/dev/null 2>&1; $D network rm $NET >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
server() { local n=$1 v=$2; shift 2; $D run -d --name $n --network $NET --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=1 --security-opt no-new-privileges -e SRV_CN=$n -v $v:/etc/ocserv "$@" $IMG >/dev/null; }
up() { local _; for _ in $(seq 1 40); do $D exec $1 occtl show status >/dev/null 2>&1 && return 0; [ "$($D inspect -f '{{.State.Running}}' $1)" = true ] || return 1; sleep 1; done; return 1; }
vu() { local n=$1; shift; $D exec -e VPN_P12_PASSWORD=$PW -e VPN_YES=1 $n vpn-user "$@"; }
get() { $D exec $1 cat /etc/ocserv/certs/$2 > "$work/$3"; chmod 644 "$work/$3"; }
pin() { $D exec $1 cat /etc/ocserv/certs/server-cert.pem | openssl x509 -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256 -binary | base64; }
login() { # server p12: succeeds only if the server grants a session
	$D run --rm --network $NET -v "$work:/k:ro" $CLI sh -c "timeout 25 openconnect --authenticate --non-inter --useragent='AnyConnect Linux_64 4.10.08029' ${2:+-c /k/$2 --key-password=$PW} --servercert pin-sha256:$(pin $1) https://$1 </dev/null" 2>&1 | tee "$work/login" | grep -q '^COOKIE=.'; }
keys() { $D exec $1 sh -c "cd /etc/ocserv && find . -name '*.pem' ! -name crl.pem ! -path './blocklist/*' -o -name '*.p12' | sort | xargs sha256sum"; }

$D build -q -t $CLI -f tests/client.Dockerfile tests >/dev/null || exit 1
$D network create $NET >/dev/null || exit 1

echo "# New installation"
server ocst-a ocst-a; must_run ocst-a; check "starts from an empty volume" up ocst-a
check "adds a user" vu ocst-a add alice; check "adds a second user" vu ocst-a add bob
refuse "refuses to add the same user twice" vu ocst-a add alice
refuse "refuses an unsafe name" vu ocst-a add '../x'
get ocst-a user-alice/user-alice.p12 alice.p12; get ocst-a user-bob/user-bob.p12 bob.p12
check "alice logs in with her certificate" login ocst-a alice.p12
denied ocst-a "" "no certificate is refused"
refuse "a password login is refused" bash -c "echo test | $D run --rm -i --network $NET $CLI timeout 20 openconnect --authenticate -u test --passwd-on-stdin --servercert pin-sha256:$(pin ocst-a) https://ocst-a | grep '^COOKIE=.'"
server ocst-b ocst-b; up ocst-b; vu ocst-b add alice >/dev/null; get ocst-b user-alice/user-alice.p12 other.p12
denied ocst-a other.p12 "a certificate from another CA is refused"

echo "# A real session"
$D run -d --name ocst-session --network $NET --cap-add NET_ADMIN --device /dev/net/tun -v "$work:/k:ro" $CLI openconnect --non-inter -c /k/alice.p12 --key-password=$PW --servercert pin-sha256:$(pin ocst-a) https://ocst-a >/dev/null
for _ in $(seq 1 20); do $D exec ocst-session ip addr show tun0 2>/dev/null | grep -q 'inet ' && break; sleep 1; done
check "the tunnel gets an address" bash -c "$D exec ocst-session ip addr show tun0 | grep 'inet 192.168.99.'"
check "traffic passes through the VPN" $D exec ocst-session ping -c 2 -W 3 192.168.99.1
check "the internet works through the VPN" $D exec ocst-session curl -sfm 20 -o /dev/null https://1.1.1.1/
check "UDP (DTLS) is in use" bash -c "$D logs ocst-session 2>&1 | grep -i 'Established DTLS'"

echo "# Managing users"
check "pauses alice" vu ocst-a pause alice; sleep 6
refuse "her open session ends" bash -c "$D exec ocst-a occtl show users | grep alice"
denied ocst-a alice.p12 "alice is refused while paused"
check "bob is unaffected" login ocst-a bob.p12
check "resumes alice" vu ocst-a resume alice; check "alice logs in with the same file" login ocst-a alice.p12
check "renews alice" vu ocst-a renew alice; get ocst-a user-alice/user-alice.p12 alice2.p12
check "her new certificate works" login ocst-a alice2.p12; check "her old one still works" login ocst-a alice.p12
check "retires the old one" vu ocst-a retire alice
denied ocst-a alice.p12 "the old certificate is refused"; check "the new one still works" login ocst-a alice2.p12
check "revokes bob" vu ocst-a revoke bob; denied ocst-a bob.p12 "bob is refused"
refuse "a revoked user cannot be resumed" vu ocst-a resume bob
check "exports alice again" vu ocst-a export alice; get ocst-a user-alice/user-alice.p12 alice3.p12; check "the exported file works" login ocst-a alice3.p12
check "list shows the right status" bash -c "$D exec ocst-a vpn-user list | tee /dev/stderr | awk '\$1==\"alice\"&&\$2==\"active\"{a=1} \$1==\"bob\"&&\$2==\"revoked\"{b=1} END{exit !(a&&b)}'"
$D restart -t 5 ocst-a >/dev/null; up ocst-a; denied ocst-a bob.p12 "bob is still refused after a restart"

echo "# An older installation: keys made by the original script, no block list"
$D run --rm --entrypoint sh -v ocst-c:/etc/ocserv -v "$PWD/tests/old-add_cert.sh:/old.sh:ro" $IMG -c '
	set -e; mkdir -p /etc/ocserv/certs; cd /etc/ocserv/certs
	sed -e "/^crl/d" /usr/local/share/ocserv-docker/ocserv.conf > ../ocserv.conf
	certtool --generate-privkey --outfile ca-key.pem
	printf "cn = \"VPN CA\"\norganization = \"Big Corp\"\nserial = 1\nexpiration_days = 9999\nca\nsigning_key\ncert_signing_key\ncrl_signing_key\n" > ca.tmpl
	certtool --generate-self-signed --load-privkey ca-key.pem --template ca.tmpl --outfile ca.pem
	certtool --generate-privkey --outfile server-key.pem
	printf "cn = \"ocst-c\"\nexpiration_days = 9999\nsigning_key\nencryption_key\ntls_www_server\n" > server.tmpl
	certtool --generate-certificate --load-privkey server-key.pem --load-ca-certificate ca.pem --load-ca-privkey ca-key.pem --template server.tmpl --outfile server-cert.pem
	apk add -q bash; for u in carol dave erin; do bash /old.sh $u test-password; done; rm -f /etc/ocserv/crl.pem' >"$work/legacy" 2>&1 || { no "could not make old-style keys"; tail -5 "$work/legacy"; }
server ocst-c ocst-c; must_run ocst-c; check "starts with the old keys" up ocst-c; keys ocst-c > "$work/before"
for u in carol dave erin; do get ocst-c user-$u/user-$u.p12 $u.p12; done
check "an old key logs in" login ocst-c carol.p12
refuse "pause explains that blocking is off" vu ocst-c pause carol
check "turns on the block list" vu ocst-c enable-blocklist; $D restart -t 5 ocst-c >/dev/null; check "restarts with it" up ocst-c
check "everyone still gets in: carol" login ocst-c carol.p12; check "everyone still gets in: dave" login ocst-c dave.p12
check "pauses an old-style user" vu ocst-c pause carol; denied ocst-c carol.p12 "carol is refused"
  login ocst-c dave.p12 && login ocst-c erin.p12 && ok "dave and erin log in" || no "dave and erin log in"
check "resumes carol" vu ocst-c resume carol; check "carol logs in again" login ocst-c carol.p12
keys ocst-c > "$work/after"; check "no key file changed" cmp "$work/before" "$work/after"

echo "# A second server sharing the CA"
$D run --rm --entrypoint sh -v ocst-c:/from:ro -v ocst-d:/to $IMG -c 'cp -a /from/. /to/ && rm /to/certs/ca-key.pem' 
server ocst-d ocst-d; must_run ocst-d; check "runs without the CA key" up ocst-d; check "dave logs in there" login ocst-d dave.p12
vu ocst-c pause dave >/dev/null
check "accepts the block list" bash -c "$D exec ocst-c vpn-user export-blocklist | $D exec -i ocst-d vpn-user import-blocklist \$($D exec ocst-c vpn-user blocked-users)"
denied ocst-d dave.p12 "dave is refused there too"; check "erin still gets in there" login ocst-d erin.p12
refuse "a block list from another CA is rejected" bash -c "$D exec ocst-a vpn-user export-blocklist | $D exec -i ocst-d vpn-user import-blocklist"
refuse "it cannot add users without the CA key" vu ocst-d add mallory
printf 'unreachable ocserv -p 1 nobody@127.0.0.1\n' > "$work/peers"
refuse "the helper reports a server it cannot reach" env VPN_CONTAINER=ocst-c DOCKER="$D" VPN_PEERS="$work/peers" ./vpn-user sync

mkdir "$work/bin"; printf '#!/bin/bash\nexec bash -c "${@: -1}"\n' > "$work/bin/ssh"; chmod 755 "$work/bin/ssh"   # stands in for ssh
printf 'second ocst-d admin@second\n' > "$work/peers"
check "the helper resumes dave on both servers" env PATH="$work/bin:$PATH" REMOTE_DOCKER="$D" VPN_CONTAINER=ocst-c DOCKER="$D" VPN_PEERS="$work/peers" ./vpn-user resume dave
check "dave gets in on the first" login ocst-c dave.p12; check "dave gets in on the second" login ocst-d dave.p12
check "the helper pauses erin on both servers" env PATH="$work/bin:$PATH" REMOTE_DOCKER="$D" VPN_CONTAINER=ocst-c DOCKER="$D" VPN_PEERS="$work/peers" ./vpn-user pause erin
denied ocst-c erin.p12 "erin is refused on the first"; denied ocst-d erin.p12 "erin is refused on the second"

echo "# Keys are never replaced"
keys ocst-c > "$work/before"; $D stop -t 5 ocst-c >/dev/null
$D run --rm --entrypoint mv -v ocst-c:/etc/ocserv $IMG /etc/ocserv/certs/server-cert.pem /etc/ocserv/server-cert.saved
$D start ocst-c >/dev/null; sleep 4
refuse "stops when a certificate is missing" bash -c "[ \"\$($D inspect -f '{{.State.Running}}' ocst-c)\" = true ]"
$D run --rm --entrypoint mv -v ocst-c:/etc/ocserv $IMG /etc/ocserv/server-cert.saved /etc/ocserv/certs/server-cert.pem
$D start ocst-c >/dev/null; up ocst-c; keys ocst-c > "$work/after"; check "and leaves every key as it was" cmp "$work/before" "$work/after"

echo; echo "$pass passed, $fail failed"; [ $fail -eq 0 ]
