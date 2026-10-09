# syntax=docker/dockerfile:1
FROM dart:stable AS build

WORKDIR /app
COPY pubspec.* ./
RUN --mount=type=secret,id=gh_token \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://x-access-token:$(cat /run/secrets/gh_token)@github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="https://github.com/" \
    dart pub get

COPY . .
RUN dart build cli --target bin/server.dart -o output

FROM scratch
COPY --from=build /runtime/ /
COPY --from=build /app/output/bundle/ /app/

EXPOSE 8080
CMD ["/app/bin/server"]
