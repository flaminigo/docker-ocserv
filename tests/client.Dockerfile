FROM alpine:3.25
RUN apk add --no-cache openconnect openssl gnutls-utils curl iproute2
