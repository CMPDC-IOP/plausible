# we can not use the pre-built tar because the distribution is
# platform specific, it makes sense to build it in the docker


#### Node
FROM node:24.22.1-alpine3.23@sha256:0468540aa58203ff9e40c2aab3907c52644ab818af6176b1c70a026137dc92a2 AS nodejs

#### Builder
FROM dockerproxy.net/hexpm/elixir:1.20.5-erlang-28.5.0.9-alpine-3.23.8@sha256:f8135756df111f345f47349ff9396aa9d9a8819d34c5d7e03861a969702fa11e AS buildcontainer

ARG MIX_ENV=ce

# preparation
ENV MIX_ENV=$MIX_ENV
ENV NODE_ENV=production
ENV NODE_OPTIONS=--openssl-legacy-provider

# custom ERL_FLAGS are passed for (public) multi-platform builds
# to fix qemu segfault, more info: https://github.com/erlang/otp/pull/6340
ARG ERL_FLAGS
ENV ERL_FLAGS=$ERL_FLAGS

RUN mkdir /app
WORKDIR /app

# install build dependencies
RUN apk add --no-cache git python3 ca-certificates wget gnupg make gcc libc-dev brotli

# nodejs and npm come from the node image, apk can not pin a nodejs version reliably
COPY --from=nodejs /usr/local/bin/node /usr/local/bin/node
COPY --from=nodejs /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
  ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

COPY mix.exs ./
COPY mix.lock ./
COPY config ./config
RUN --mount=type=cache,target=/root/.cache \
  export HEX_HTTP_CONCURRENCY=1 HEX_HTTP_TIMEOUT=120 && \
  mix local.hex --force && \
  mix local.rebar --force && \
  for attempt in 1 2 3; do mix deps.get --only ${MIX_ENV} && break; test "$attempt" -lt 3 || exit 1; sleep 2; done && \
  for attempt in 1 2 3; do mix deps.compile && break; test "$attempt" -lt 3 || exit 1; sleep 2; done

# Coremail (mail.cstnet.cn) answers `AUTH LOGIN` with a lowercase `username:`
# challenge and Mua matches that base64 string verbatim, so accept any 334
# reply. The assertion fails the build if the upstream source stops matching.
RUN python3 - <<'PY'
from pathlib import Path

path = Path("/app/deps/mua/lib/mua.ex")
source = path.read_text()
old = 'with {:ok, [334, "334 VXNlcm5hbWU6\\r\\n"]} <- request(socket, "AUTH LOGIN\\r\\n", timeout),'
new = 'with {:ok, [334, _challenge]} <- request(socket, "AUTH LOGIN\\r\\n", timeout),'
assert source.count(old) == 1, "mua AUTH LOGIN challenge patch no longer applies"
path.write_text(source.replace(old, new))
PY
RUN mix deps.compile mua --force

# The Tailwind binary is downloaded on the host (see AGENTS.md) because the build
# network cannot reach its release host. The checksum pins the file, but the
# binary version must also match `config :tailwind, version:` in config/config.exs.
COPY --chmod=755 build-assets/tailwind-linux-x64-musl /app/_build/tailwind-linux-x64-musl
RUN echo "a8a1926a2951a5da0684c568d612bc0a590600334d3a85d0e63ea90ac7ced2e5  /app/_build/tailwind-linux-x64-musl" | sha256sum -c -

COPY assets/package.json assets/package-lock.json ./assets/
COPY tracker/package.json tracker/package-lock.json ./tracker/

RUN npm install --prefix ./assets && \
  npm install --include=optional --prefix ./tracker

COPY assets ./assets
COPY tracker ./tracker
COPY priv ./priv
COPY lib ./lib
COPY extra ./extra

RUN gzip -t priv/geodb/dbip-country.mmdb.gz && \
  npm run deploy --prefix ./tracker && \
  for attempt in 1 2 3; do mix assets.deploy && break; test "$attempt" -lt 3 || exit 1; sleep 2; done && \
  mix phx.digest priv/static && \
  mix sentry.package_source_code

WORKDIR /app
COPY rel rel
RUN mix release plausible

# Main Docker Image
FROM alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
LABEL maintainer="plausible.io <hello@plausible.io>"

ENV LANG=C.UTF-8
ARG MIX_ENV=ce
ENV MIX_ENV=$MIX_ENV

RUN adduser -S -H -u 999 -G nogroup plausible

RUN apk upgrade --no-cache
RUN apk add --no-cache openssl ncurses libstdc++ libgcc ca-certificates \
  && if [ "$MIX_ENV" = "ce" ]; then apk add --no-cache certbot; fi

COPY --from=buildcontainer --chmod=555 /app/_build/${MIX_ENV}/rel/plausible /app
COPY --chmod=755 ./rel/docker-entrypoint.sh /entrypoint.sh

# we need to allow "others" access to app folder, because
# docker container can be started with arbitrary uid
RUN mkdir -p /var/lib/plausible && chmod ugo+rw -R /var/lib/plausible

USER 999
WORKDIR /app
ENV LISTEN_IP=0.0.0.0
ENTRYPOINT ["/entrypoint.sh"]
EXPOSE 8000
ENV DEFAULT_DATA_DIR=/var/lib/plausible
VOLUME /var/lib/plausible
CMD ["run"]

# Release metadata changes every build; keep it after all filesystem layers.
ARG BUILD_METADATA={}
ENV BUILD_METADATA=$BUILD_METADATA
