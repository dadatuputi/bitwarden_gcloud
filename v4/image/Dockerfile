FROM ghcr.io/sigstore/cosign/cosign:v3.1.7@sha256:14c59b6bf8c81a92558aef3628978860e0ca4997797cff8d1bb363d61266134d AS cosign

# 2.11.8 or later: earlier images cannot start under --cap-drop ALL.
FROM caddy:2.11-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0

ARG BWGC_VERSION=dev
LABEL org.opencontainers.image.source="https://github.com/dadatuputi/bitwarden_gcloud" \
      org.opencontainers.image.description="bitwarden_gcloud v4: Caddy front end, backup and check jobs, image verifier" \
      org.opencontainers.image.version="$BWGC_VERSION"

RUN apk upgrade --no-cache && apk add --no-cache age tar tzdata

COPY --from=cosign /ko-app/cosign /usr/local/bin/cosign
COPY Caddyfile /etc/caddy/Caddyfile
COPY bwgc /usr/local/bin/bwgc

RUN printf '%s\n' "$BWGC_VERSION" > /etc/bwgc-version \
 && mkdir -p /etc/caddy/custom \
 && DOMAIN=example.test EMAIL=internal caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

USER 1000:1000
