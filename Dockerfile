# syntax=docker/dockerfile:1
# vpntunnel image: one static binary on distroless, non-root. The container is
# meant to run with a read-only rootfs and `cap_drop: [ALL]`; config, tokens and
# tunnel .conf files are mounted at runtime, none is baked in.
ARG GO_VERSION=1.26

FROM golang:${GO_VERSION}-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/vpntunnel ./cmd/vpntunnel/

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/vpntunnel /vpntunnel
USER 10001:10001
ENTRYPOINT ["/vpntunnel"]
