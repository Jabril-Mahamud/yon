# YON in a pod: `yon serve` and the deploy Jobs.
# No Docker daemon in there: builds go to buildkitd via YON_BUILDKIT.
# web/ builds into cmd/yon/internal/ui/dist, which go:embed bakes into the binary.
FROM node:25.9.0-bookworm-slim AS web
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
RUN npm ci
COPY web/ ./
RUN npm run build

FROM golang:1.26.12-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd/ cmd/
COPY --from=web /src/cmd/yon/internal/ui/dist cmd/yon/internal/ui/dist
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /yon ./cmd/yon

# Keep in step with mise.toml and railpackFrontend in cmd/yon/internal/image.go.
# Multi-arch: Railpack names amd64 x86_64 and arm64 arm64 (cloud VMs may be ARM).
FROM debian:stable-slim AS railpack
ARG TARGETARCH
ARG RAILPACK_VERSION=0.40.1
ADD https://github.com/railwayapp/railpack/releases/download/v${RAILPACK_VERSION}/railpack-v${RAILPACK_VERSION}-${TARGETARCH/amd64/x86_64}-unknown-linux-musl.tar.gz /tmp/railpack.tgz
RUN tar -xzf /tmp/railpack.tgz -C /usr/local/bin railpack

FROM debian:stable-slim
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates git openssh-client \
  && rm -rf /var/lib/apt/lists/*
COPY --from=docker:29.9.2-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker/buildx-bin:0.38.1 /buildx /usr/libexec/docker/cli-plugins/docker-buildx
COPY --from=registry.k8s.io/kubectl:v1.35.2 /bin/kubectl /usr/local/bin/kubectl
COPY --from=railpack /usr/local/bin/railpack /usr/local/bin/railpack
COPY --from=build /yon /usr/local/bin/yon
# Numeric USER, or runAsNonRoot fails (v1 gotcha 3). buildx and git write
# their state under HOME, so it has to be ours.
RUN mkdir -p /home/yon && chown 65532:65532 /home/yon
ENV HOME=/home/yon
USER 65532:65532
ENTRYPOINT ["yon"]
