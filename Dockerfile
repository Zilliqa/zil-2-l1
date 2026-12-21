# The relayer and the claim app it serves, in one image.
# librapidsnark requires >= trixie (will not link with bookworm)
#
# The app bundles the migration list's Merkle files, which are not committed: write them into app/merkle first:
#   zil-snapshot merkle <list.csv> app/merkle --components <components.tsv>
#
# Usage, from the repository root:
#   docker build --build-arg ESCROW_ADDRESS=0x... -t relayer .
#   docker build --build-arg BUILD_PROFILE=release --build-arg ESCROW_ADDRESS=0x... -t relayer:release .
# WALLETCONNECT_PROJECT_ID (optional, from dashboard.reown.com) offers WalletConnect next to browser wallets.

ARG BUILD_PROFILE=debug

FROM rust:1.99-trixie AS rust-build
ARG BUILD_PROFILE
WORKDIR /src/relayer
COPY relayer/Cargo.toml relayer/Cargo.lock relayer/build.rs ./
COPY relayer/src ./src
COPY relayer/groth16_final.vkey ./
# the version web3_clientVersion reports (build.rs; the build has no .git): `git describe --tags --always`
ARG GIT_VERSION=unknown
ENV GIT_VERSION=${GIT_VERSION}
# Cargo's dev profile outputs to target/debug, so BUILD_PROFILE doubles as the dir name
RUN if [ "$BUILD_PROFILE" = "release" ]; then \
        cargo build --release --locked; \
    else \
        cargo build --locked; \
    fi

# WalletConnect's provider, bundled into web/walletconnect.js
FROM node:22-trixie-slim AS walletconnect-build
WORKDIR /src/app/walletconnect
COPY app/walletconnect/package.json app/walletconnect/package-lock.json ./
RUN npm ci --ignore-scripts
COPY app/walletconnect/src ./src
RUN mkdir -p ../web && npm run build

FROM forthecommunity/flutter:3.50.0 AS flutter-build
ARG BUILD_PROFILE
ARG ESCROW_ADDRESS
ARG WALLETCONNECT_PROJECT_ID=
# the app's version, e.g. --build-arg APP_VERSION="$(git describe --tags --always --dirty)"
ARG APP_VERSION=dev
WORKDIR /src/app
COPY app/pubspec.* ./
COPY app/web ./web
COPY --from=walletconnect-build /src/app/web/walletconnect.js /src/app/web/walletconnect.js.LEGAL.txt ./web/
COPY app/lib ./lib
COPY app/merkle ./merkle
# `flutter build web` has no --debug mode (only --release/--profile), so debug maps to --profile
RUN test -n "$ESCROW_ADDRESS" && \
    test -f merkle/top.txt && test "$(ls merkle/shards/*.csv | wc -l)" = 4096 && \
    flutter pub get && \
    if [ "$BUILD_PROFILE" = "release" ]; then mode=--release; else mode=--profile; fi && \
    flutter build web "$mode" --dart-define=ESCROW_ADDRESS="$ESCROW_ADDRESS" \
        --dart-define=WALLETCONNECT_PROJECT_ID="$WALLETCONNECT_PROJECT_ID" \
        --dart-define=APP_VERSION="$APP_VERSION"

FROM debian:trixie-slim
ARG BUILD_PROFILE
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 relayer \
    && mkdir -p /srv/relayer

COPY --from=rust-build /src/relayer/target/${BUILD_PROFILE}/relayer /usr/local/bin/relayer
COPY --from=rust-build /src/relayer/target/${BUILD_PROFILE}/build/rust-rapidsnark-*/out/rapidsnark/x86_64-unknown-linux-gnu/librapidsnark.so /usr/local/lib/librapidsnark.so
RUN ldconfig

COPY --from=flutter-build /src/app/build/web /srv/relayer/web

ENV FLUTTER_HTDOCS="/srv/relayer/web"
ENV LISTEN="0.0.0.0:8080"
USER relayer
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/relayer"]
