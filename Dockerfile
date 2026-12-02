# mailmigrate runner image: imapsync + yq + gpg + runner.sh.
#
# Deliberately not built on gilleslamiral/imapsync: that image is based on
# Debian 11 (no security updates since 2026-08-31), downloads an unpinned
# imapsync with --no-check-certificate, and lacks yq and gpg.

# Pinned by digest so a rebuild only changes when we bump it (or when the
# weekly CI run picks up Debian security updates through apt-get upgrade).
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# GHCR links the package to this repository through this label.
LABEL org.opencontainers.image.source="https://github.com/jorijn-schrijvershof/mail-migrate" \
      org.opencontainers.image.description="imapsync runner for mailmigrate (YAML-driven IMAP migrations)" \
      org.opencontainers.image.licenses="MIT"

# imapsync release tag + sha256 of the `imapsync` script at that tag.
ARG IMAPSYNC_VERSION=2.314
ARG IMAPSYNC_SHA256=89faed96f7c389723ddd7e78a00421b90d5b85bf79407fcf1b11209f3d4d7416
# mikefarah/yq static binaries; checksums cross-checked against the release's
# own `checksums` file (SHA-256 column).
ARG YQ_VERSION=v4.54.3
ARG YQ_SHA256_AMD64=129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
ARG YQ_SHA256_ARM64=89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67
# Set by buildx; selects the right yq binary.
ARG TARGETARCH
# CI passes the run id here so every CI run re-executes the apt layer and
# picks up Debian security updates, while jobs within one run share cache.
ARG APT_REFRESH=none

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Perl modules: upstream's list minus what only the web UI (servimapsync:
# CGI, HTTP::Daemon, Net::Server), OAuth2 (JSON::WebToken, Crypt::OpenSSL::*,
# LWP) and binary packaging (PAR::Packer, Module::ScanDeps) need. imapsync
# only `require`s those lazily for those features. Authen::NTLM stays because
# Mail::IMAPClient needs it for NTLM logins to old Exchange sources.
# Test::MockObject/Test::Deep/Test::Pod are needed by `imapsync --tests`.
# curl is only used during the build and purged afterwards.
RUN echo "apt refresh: ${APT_REFRESH}" \
 && apt-get update \
 && apt-get -y upgrade \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      gpg \
      gpg-agent \
      libauthen-ntlm-perl \
      libdigest-hmac-perl \
      libencode-imaputf7-perl \
      libfile-copy-recursive-perl \
      libfile-tail-perl \
      libio-socket-inet6-perl \
      libio-socket-ssl-perl \
      libio-tee-perl \
      libmail-imapclient-perl \
      libproc-processtable-perl \
      libreadonly-perl \
      libregexp-common-perl \
      libsys-meminfo-perl \
      libterm-readkey-perl \
      libtest-deep-perl \
      libtest-mockobject-perl \
      libtest-pod-perl \
      libunicode-string-perl \
      procps \
 && rm -rf /var/lib/apt/lists/*

# Downloads are verified by checksum; TLS verification stays on (no -k).
RUN curl -fsSL -o /usr/local/bin/imapsync \
      "https://raw.githubusercontent.com/imapsync/imapsync/imapsync-${IMAPSYNC_VERSION}/imapsync" \
 && echo "${IMAPSYNC_SHA256}  /usr/local/bin/imapsync" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/imapsync \
 && case "${TARGETARCH}" in \
      amd64) yq_sha="${YQ_SHA256_AMD64}" ;; \
      arm64) yq_sha="${YQ_SHA256_ARM64}" ;; \
      *) echo "unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && curl -fsSL -o /usr/local/bin/yq \
      "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${TARGETARCH}" \
 && echo "${yq_sha}  /usr/local/bin/yq" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/yq \
 && apt-get purge -y --auto-remove curl \
 && rm -rf /var/lib/apt/lists/*

# Unprivileged user. The launcher normally overrides the uid/gid with
# --user so files in the migration directory belong to the operator.
RUN useradd --system --uid 10001 --user-group --home-dir /nonexistent --shell /usr/sbin/nologin mailmigrate
USER mailmigrate:mailmigrate

# Same self-test upstream runs at build time (minus --testslive, which needs
# imapsync's public test server). HOME points at a throwaway dir because
# imapsync writes its tmpdir there; the dir is removed in the same layer.
RUN export HOME=/tmp/imapsync-tests \
 && mkdir -p "$HOME" \
 && cd "$HOME" \
 && imapsync --tests > tests.log 2>&1 || { tail -n 60 tests.log; exit 1; } \
 && tail -n 3 tests.log \
 && imapsync --version \
 && yq --version \
 && gpg --version | head -n 1 \
 && rm -rf "$HOME"

COPY --chown=root:root --chmod=0755 runner/runner.sh /app/runner.sh
# No --chmod here: BuildKit would apply it to the directory as well and drop
# its search bit. git checks files out as 0644 and directories as 0755.
COPY --chown=root:root presets/ /app/presets/

# Mutable state lives only under /migration (bind mount) and /run/mm (tmpfs);
# the root filesystem can be read-only at runtime.
ENV HOME=/run/mm/home \
    GNUPGHOME=/run/mm/gnupg \
    TMPDIR=/run/mm/tmp
WORKDIR /migration
ENTRYPOINT ["/app/runner.sh"]
