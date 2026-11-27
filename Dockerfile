# The relayer and the claim app it serves, in one image.
# librapidsnark requires >= trixie (will not link with bookworm)
#
# Usage, from the repository root:
#   docker build --build-arg ESCROW_ADDRESS=0x... --build-arg MIGRATION_LIST_URL=https://... -t relayer .
#   docker build --build-arg BUILD_PROFILE=release --build-arg ESCROW_ADDRESS=0x... \
#     --build-arg MIGRATION_LIST_URL=https://... -t relayer:release .

ARG BUILD_PROFILE=debug

FROM rust:1.99-trixie AS rust-build
ARG BUILD_PROFILE
WORKDIR /src/relayer
COPY relayer/Cargo.toml relayer/Cargo.lock ./
COPY relayer/src ./src
COPY relayer/groth16_final.vkey ./
# Cargo's dev profile outputs to target/debug, so BUILD_PROFILE doubles as the dir name
RUN if [ "$BUILD_PROFILE" = "release" ]; then \
        cargo build --release --locked; \
    else \
        cargo build --locked; \
    fi

FROM forthecommunity/flutter:3.50.0 AS flutter-build
ARG BUILD_PROFILE
ARG ESCROW_ADDRESS
ARG MIGRATION_LIST_URL
WORKDIR /src/app
COPY app/pubspec.* ./
COPY app/web ./web
COPY app/lib ./lib
# `flutter build web` has no --debug mode (only --release/--profile), so debug maps to --profile
RUN test -n "$ESCROW_ADDRESS" && test -n "$MIGRATION_LIST_URL" && \
    flutter pub get && \
    if [ "$BUILD_PROFILE" = "release" ]; then mode=--release; else mode=--profile; fi && \
    flutter build web "$mode" --dart-define=ESCROW_ADDRESS="$ESCROW_ADDRESS" \
        --dart-define=MIGRATION_LIST_URL="$MIGRATION_LIST_URL"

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
