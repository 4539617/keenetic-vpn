# Multi-stage build for all VPN server components
#
# Targets:
#   --target api      → vpn-api      (key server)
#   --target gateway  → vpn-gateway  (packet forwarder)
#   --target vpn-core → vpn-core     (client binary, cross-compiled for MIPS/ARM)
#
# Example:
#   docker build --target api      -t vpn-api      .
#   docker build --target gateway  -t vpn-gateway  .
#   GOOS=linux GOARCH=mips docker build --target vpn-core -t vpn-core-mips .

##############################################################################
# Stage 1: build
##############################################################################
FROM golang:1.21-alpine AS builder

RUN apk add --no-cache gcc musl-dev sqlite-dev

WORKDIR /src
COPY go.mod go.sum* ./
RUN go mod download

COPY . .

# Build all binaries (static, CGO for sqlite3)
RUN CGO_ENABLED=1 GOOS=linux go build -ldflags="-s -w -linkmode external -extldflags '-static'" \
    -o /out/vpn-api      ./cmd/api      && \
    CGO_ENABLED=1 GOOS=linux go build -ldflags="-s -w -linkmode external -extldflags '-static'" \
    -o /out/vpn-gateway  ./cmd/gateway

# vpn-core: pure Go, no CGO, cross-compile for target arch
ARG GOARCH=arm64
ARG GOARM=7
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${GOARCH} GOARM=${GOARM} \
    go build -ldflags="-s -w" -o /out/vpn-core-${GOARCH} ./cmd/vpn-core

##############################################################################
# Stage 2: api server image
##############################################################################
FROM scratch AS api
COPY --from=builder /out/vpn-api /vpn-api
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
VOLUME ["/var/lib/vpn-api"]
EXPOSE 8443
ENTRYPOINT ["/vpn-api"]
CMD ["-listen", ":8443", "-db", "/var/lib/vpn-api/keys.db"]

##############################################################################
# Stage 3: gateway image
##############################################################################
FROM alpine:3.19 AS gateway
RUN apk add --no-cache iptables iproute2
COPY --from=builder /out/vpn-gateway /usr/local/bin/vpn-gateway
EXPOSE 56000/tcp
ENTRYPOINT ["/usr/local/bin/vpn-gateway"]
CMD ["-listen", ":56000", "-tun", "wdttraw0", "-tun-addr", "10.100.0.1/16"]

##############################################################################
# Stage 4: vpn-core binary only (for extraction)
##############################################################################
FROM scratch AS vpn-core
ARG GOARCH=arm64
COPY --from=builder /out/vpn-core-${GOARCH} /vpn-core
