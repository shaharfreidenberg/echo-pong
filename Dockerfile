# Build on host arch
FROM --platform=$BUILDPLATFORM golang:1.24-bookworm AS builder

# Automatic platform args
ARG TARGETOS
ARG TARGETARCH

WORKDIR /src

COPY go.mod main.go ./

# CGO off = static binary for distroless; GOOS/GOARCH enable multi-arch CI builds
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -o /out/ping-pong-game .

# Minimal non-root runtime
FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=builder /out/ping-pong-game /ping-pong-game

ENTRYPOINT ["/ping-pong-game"]
