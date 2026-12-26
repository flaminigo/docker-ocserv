# syntax=docker/dockerfile:1
ARG ALPINE_VERSION=3.25

FROM alpine:${ALPINE_VERSION} AS build
ARG OCSERV_VERSION=1.6.1
ARG OCSERV_SHA256=a4d9952852e6db7b2607af9187d34ce5559a4bf21873826a876a1c71ba6fa2af
# Release key named on https://www.infradead.org/ocserv/download.html (96865171)
ARG OCSERV_SIGNER=1F42418905D8206AA754CCDC29EE58B996865171
RUN apk add --no-cache build-base curl gnupg gperf gnutls-dev libev-dev libnl3-dev \
      libseccomp-dev linux-headers lz4-dev meson nettle-dev pkgconf protobuf-c-dev \
      readline-dev talloc-dev xz
COPY keys/ocserv-release.asc /tmp/ocserv-release.asc
WORKDIR /src
RUN set -eux; \
    f="ocserv-${OCSERV_VERSION}.tar.xz"; \
    for base in https://www.infradead.org/ocserv/download ftp://ftp.infradead.org/pub/ocserv; do \
      if curl -fsSL --retry 2 --connect-timeout 20 -o "$f" "$base/$f" \
        && curl -fsSL --retry 2 --connect-timeout 20 -o "$f.sig" "$base/$f.sig"; then break; fi; \
    done; \
    echo "${OCSERV_SHA256}  $f" | sha256sum -c -; \
    gpg --batch --homedir "$(mktemp -d)" --dearmor -o /tmp/release.gpg /tmp/ocserv-release.asc; \
    timeout 60 gpgv --keyring /tmp/release.gpg --status-fd 1 "$f.sig" "$f" > /tmp/verify.log; \
    grep "^\[GNUPG:\] VALIDSIG .*${OCSERV_SIGNER}" /tmp/verify.log; \
    tar -xf "$f" --strip-components=1
RUN set -eux; \
    meson setup build --prefix=/usr --sysconfdir=/etc --buildtype=release \
      -Dtests=false -Dpam=disabled -Dradius=disabled -Dgssapi=disabled -Dliboath=disabled \
      -Dmaxmind=disabled -Dsystemd=disabled -Dutmp=disabled -Dlibwrap=disabled \
      -Dassume-glibc=false -Dlocal-protobuf=false -Dlibnl=enabled -Dlz4=enabled -Dseccomp=enabled \
      -Danyconnect-compat=enabled -Dpager=; \
    ninja -C build -j 2; \
    DESTDIR=/out ninja -C build install; \
    rm -rf /out/usr/share/man /out/usr/share/doc

FROM alpine:${ALPINE_VERSION}
LABEL org.opencontainers.image.title="docker-ocserv" \
      org.opencontainers.image.description="OpenConnect / Cisco AnyConnect VPN server with certificate login" \
      org.opencontainers.image.source="https://github.com/flaminigo/docker-ocserv"
RUN apk add --no-cache gnutls gnutls-utils iptables libev libnl3 libseccomp lz4-libs nettle \
      openssl protobuf-c readline talloc
COPY --from=build /out/ /
COPY rootfs/ /
RUN chmod 755 /usr/local/bin/docker-entrypoint.sh /usr/local/bin/vpn-user && ocserv --version
EXPOSE 443/tcp 443/udp
VOLUME /etc/ocserv
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s CMD occtl show status >/dev/null 2>&1 || exit 1
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["ocserv", "-c", "/etc/ocserv/ocserv.conf", "-f"]
