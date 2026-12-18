# librapidsnark requires >= trixie (will not link with bookworm)
#
# Usage:
#   docker build -t relayer .
#   docker build --build-arg BUILD_PROFILE=release -t relayer:release .

ARG BUILD_PROFILE=debug

FROM rust:1.99-trixie AS rust-build
ARG BUILD_PROFILE
WORKDIR /src/relayer
COPY ./Cargo.toml ./Cargo.lock ./build.rs ./
COPY ./src ./src
COPY ./groth16_final.vkey ./
# the version web3_clientVersion reports (build.rs; the build has no .git): `git describe --tags --always`
ARG GIT_VERSION=unknown
ENV GIT_VERSION=${GIT_VERSION}
# COPY relayer/accounts.bin ./
# Cargo's dev profile outputs to target/debug, so BUILD_PROFILE doubles as the dir name
RUN if [ "$BUILD_PROFILE" = "release" ]; then \
        cargo build --release --locked; \
    else \
        cargo build --locked; \
    fi

FROM debian:trixie-slim
ARG BUILD_PROFILE
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 relayer \
    && mkdir -p /srv/relayer

COPY --from=rust-build /src/relayer/target/${BUILD_PROFILE}/relayer /usr/local/bin/relayer
COPY --from=rust-build /src/relayer/target/${BUILD_PROFILE}/build/rust-rapidsnark-*/out/rapidsnark/x86_64-unknown-linux-gnu/librapidsnark.so /usr/local/lib/librapidsnark.so
RUN ldconfig

USER relayer
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/relayer"]
