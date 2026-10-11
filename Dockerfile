# syntax=docker/dockerfile:1
#
# Gantry server image: the shelf server plus the gantry CLI (the supervisor
# spawns `gantry run --server-mode <runId>` per run) on a runtime that can
# run git, Flutter/Dart and Node gates on Linux.
#
# Build:  docker build --secret id=gh_token,env=GH_TOKEN -t gantry .
# The token only reads the private core repo (github.com/Ohlhof-Software-ApS)
# during `dart pub get`; it never ends up in an image layer.

FROM dart:stable AS build

WORKDIR /app
COPY pubspec.* ./
RUN --mount=type=secret,id=gh_token \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://x-access-token:$(cat /run/secrets/gh_token)@github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="https://github.com/" \
    dart pub get

COPY . .
RUN dart pub get --offline \
    && mkdir -p /out \
    && dart compile exe bin/server.dart -o /out/server \
    && dart compile exe bin/gantry.dart -o /out/gantry

# Runtime: Flutter + Dart for Linux gates.
FROM ghcr.io/cirruslabs/flutter:stable

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       git procps util-linux nodejs npm ca-certificates curl jq \
    && rm -rf /var/lib/apt/lists/*

# Mounted config roots and Gantry's clones are owned by another uid.
RUN git config --system --add safe.directory '*'

# Optional: fvm for projects whose machine toolchains use `fvm dart` / `fvm flutter`.
# Gantry never inherits PATH: list the Flutter SDK bin and /root/.pub-cache/bin
# in machine.yaml `pathDirs` on the server (check `echo $PATH` inside the image).
# machine.yaml on the server uses toolchains 'flutter'/'dart' directly or via
# fvm - decided per host.
RUN dart pub global activate fvm
ENV PATH="/root/.pub-cache/bin:${PATH}"

RUN mkdir -p /srv/gantry /app/bin
COPY --from=build /out/server /app/bin/server
COPY --from=build /out/gantry /app/bin/gantry

ENV GANTRY_BIN=/app/bin/gantry
ENV GANTRY_HOME=/srv/gantry

EXPOSE 8080
CMD ["/app/bin/server"]
