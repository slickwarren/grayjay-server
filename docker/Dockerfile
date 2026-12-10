# syntax=docker/dockerfile:1
# Grayjay in --server mode, for a machine with no display.
# Builds without the embedded Chromium (JustCefSkipRuntimeDownload): server mode never starts it,
# so the image carries no GUI libraries at all.
#
# The build context is a patched upstream Grayjay.Desktop checkout, with its .git (for Git LFS).
# deploy.sh prepares that checkout and runs this build; by hand it would be:
#   docker build -f docker/Dockerfile -t grayjay-server <patched Grayjay.Desktop checkout>

FROM node:22-bookworm-slim AS web
WORKDIR /src/Grayjay.Desktop.Web
COPY Grayjay.Desktop.Web/package.json Grayjay.Desktop.Web/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY Grayjay.Desktop.Web/ ./
RUN npm run build

FROM mcr.microsoft.com/dotnet/sdk:8.0-bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends git git-lfs && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
# One RUN, so the layer keeps only /out: the LFS objects, NuGet packages and bin/obj trees would
# otherwise add several GB of build cache on every rebuild.
# The native libraries (libcurl-impersonate, ffmpeg) are stored in Git LFS.
RUN --mount=type=cache,target=/root/.nuget/packages \
    git config --global --add safe.directory '*' \
    && git lfs install --local \
    && git lfs pull --include "Grayjay.ClientServer/deps/linux-x64/*" \
    && dotnet publish Grayjay.Desktop.CEF/Grayjay.Desktop.CEF.csproj -r linux-x64 -c Release \
        -p:JustCefSkipRuntimeDownload=true -o /out \
    && rm -f /out/Portable \
    && chmod 755 /out/Grayjay /out/ffmpeg /out/FUTO.Updater.Client \
    && rm -rf /src
COPY --from=web /src/Grayjay.Desktop.Web/dist /out/wwwroot/web

FROM mcr.microsoft.com/dotnet/runtime-deps:8.0-bookworm-slim
RUN useradd --create-home --uid 1000 grayjay \
    && mkdir -p /data \
    && chown grayjay:grayjay /data
COPY --from=build /out /app
# The license asks that every copy carry its terms, and that a modified copy say it was modified.
COPY LICENSE.md /app/LICENSE.md
COPY <<'EOF' /app/NOTICE
This is a modified copy of Grayjay Desktop, by FUTO Holdings, Inc.
Source: https://gitlab.futo.org/videostreaming/Grayjay.Desktop

It was built with grayjay-server (https://github.com/slickwarren/grayjay-server), which applies
the patches in that repository's patches/ folder to FUTO's source. They add a token-protected
server mode that other devices on the LAN, such as a TV, can use, and make the UI work with a TV
remote. This build is not made or endorsed by FUTO.

Grayjay is licensed under the Source First License 1.1: see LICENSE.md next to this file.
EOF
ENV XDG_DATA_HOME=/data
USER grayjay
WORKDIR /data
EXPOSE 11338 11339
VOLUME /data
ENTRYPOINT ["/app/Grayjay", "--server"]
CMD ["--input-source=keyboard"]
