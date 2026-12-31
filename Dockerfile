# syntax=docker/dockerfile:1

FROM rust:1.100.1-alpine AS build
RUN apk add --no-cache musl-dev
WORKDIR /src

COPY Cargo.toml Cargo.lock ./
# Bagimliliklari kaynak kod degismeden onbellege al.
RUN mkdir src \
    && printf 'fn main() {}\n' > src/main.rs \
    && cargo build --release --locked \
    && rm -rf src

COPY src ./src
RUN touch src/main.rs && cargo build --release --locked

# docker:cli icinde docker + compose eklentisi hazir.
FROM docker:29.10.2-cli
ARG INFISICAL_VERSION=0.46.5

RUN apk add --no-cache bash curl ca-certificates \
    && curl -1sLf https://artifacts-cli.infisical.com/setup.apk.sh | sh \
    && apk add --no-cache "infisical=${INFISICAL_VERSION}"

COPY --from=build /src/target/release/deploy-agent /usr/local/bin/deploy-agent

LABEL org.opencontainers.image.source="https://github.com/theunal/infisical-deploy-webhook"
LABEL org.opencontainers.image.title="infisical-deploy-webhook"

# Calisma zamanı ayarlari (secret, port, yol vb.) imaja gomulmez; disaridan verilir.
ENTRYPOINT ["deploy-agent"]
