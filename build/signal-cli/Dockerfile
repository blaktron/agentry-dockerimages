# signal-cli, from the project's pinned release, as a daemon image.
#
#   upstream   github.com/AsamK/signal-cli
#   commit     source.env beside this file (the build context is that commit)
#   licence    GPL-3.0-only (its libsignal is AGPL-3.0)
#
# The binary is the release's Linux GraalVM build, downloaded by SHA-256
# (ADD --checksum refuses any other bytes). It is the project's own build of
# the commit in source.env; it is not rebuilt here. The commit is the build
# context, so the image carries the corresponding source of signal-cli itself
# under /usr/src/signal-cli.
#
#   /usr/local/bin/signal-cli     the native binary (needs only glibc and zlib)
#   /var/lib/signal-cli           its --config directory, a volume: the linked
#                                 account's keys and message store. Only this
#                                 image's one program writes it.
#   /run/signal-cli               a volume for the JSON-RPC socket
#   /usr/share/licenses/signal-cli
#                                 LICENSE (GPL-3.0), and SOURCE, the written
#                                 offer of the source of signal-cli and of
#                                 libsignal at the version the build links
#   /usr/src/signal-cli           the source of the pinned commit
#
# It runs as uid 10001 (signal-cli), never root, and starts the JSON-RPC
# daemon on a Unix socket, with received messages kept off its standard
# output (message text would otherwise reach the container log). The binary is
# PID 1 and shuts down cleanly on SIGTERM. The shutdown that follows an end of
# input on `jsonRpc` mode is a fatal error in the native build, so the
# daemon, which waits for a signal, is the mode this image starts.
#
# No `# syntax=` line: the Dockerfile frontend built into BuildKit reads this,
# so no frontend image is pulled from a floating tag.

ARG DEBIAN_IMAGE=debian:trixie-slim

FROM ${DEBIAN_IMAGE} AS release
# The release and the SHA-256 of its Linux native tarball (the SHA-256 the
# release page lists, taken from a download whose signature was checked
# against source.env's SIGNER_FINGERPRINT). Move both together with source.env.
ARG SIGNAL_CLI_VERSION=0.14.11
ARG SIGNAL_CLI_SHA256=ec27e647a24fc308fa538bdedc5e47bb3029d4736993f3a067e5ffa3b834310a
ADD --checksum=sha256:${SIGNAL_CLI_SHA256} https://github.com/AsamK/signal-cli/releases/download/v${SIGNAL_CLI_VERSION}/signal-cli-${SIGNAL_CLI_VERSION}-Linux-native.tar.gz /signal-cli.tar.gz
RUN set -eu; \
	mkdir /out; \
	tar -xzf /signal-cli.tar.gz -C /out --no-same-owner --no-same-permissions; \
	[ "$(find /out -type f | wc -l)" = 1 ] && [ -f /out/signal-cli ]; \
	chmod 0755 /out/signal-cli; \
	[ "$(/out/signal-cli --version)" = "signal-cli ${SIGNAL_CLI_VERSION}" ]

FROM ${DEBIAN_IMAGE}
ARG GIT_TAG
ARG GIT_COMMIT
RUN set -eu; \
	groupadd --system --gid 10001 signal-cli; \
	useradd --system --uid 10001 --gid 10001 --no-create-home \
		--home-dir /var/lib/signal-cli --shell /usr/sbin/nologin signal-cli; \
	install -d -o 10001 -g 10001 -m 0700 /var/lib/signal-cli /run/signal-cli; \
	find / -xdev -type f -perm /6000 -exec chmod ug-s {} +
COPY --from=release /out/signal-cli /usr/local/bin/signal-cli
COPY --exclude=.git . /usr/src/signal-cli
RUN set -eu; \
	d=/usr/share/licenses/signal-cli; \
	mkdir -p "$d"; \
	cp /usr/src/signal-cli/LICENSE "$d/LICENSE"; \
	libsignal=$(cat /usr/src/signal-cli/libsignal-version); \
	{ \
		echo "signal-cli ${GIT_TAG}, GPL-3.0-only."; \
		echo; \
		echo "The source of signal-cli at the commit this binary is the release of:"; \
		echo "  /usr/src/signal-cli in this image"; \
		echo "  https://github.com/AsamK/signal-cli/tree/${GIT_COMMIT}"; \
		echo; \
		echo "The binary links libsignal ${libsignal}, AGPL-3.0, whose source is:"; \
		echo "  https://github.com/signalapp/libsignal/tree/v${libsignal}"; \
		echo "and the libraries listed in /usr/src/signal-cli/build.gradle.kts and"; \
		echo "/usr/src/signal-cli/gradle/libs.versions.toml, at those versions, from"; \
		echo "their own projects."; \
		echo; \
		echo "A copy of the corresponding source of any of these is sent on request"; \
		echo "to anyone who has the image: open an issue at"; \
		echo "https://github.com/blaktron/agentry-dockerimages."; \
	} >"$d/SOURCE"; \
	[ -s "$d/LICENSE" ] && [ -s "$d/SOURCE" ]
USER signal-cli
WORKDIR /var/lib/signal-cli
VOLUME ["/var/lib/signal-cli", "/run/signal-cli"]
ENTRYPOINT ["/usr/local/bin/signal-cli", "--config=/var/lib/signal-cli"]
CMD ["daemon", "--socket=/run/signal-cli/socket", "--no-receive-stdout"]

LABEL org.opencontainers.image.title="signal-cli (built by Agentry)" \
	org.opencontainers.image.source="https://github.com/AsamK/signal-cli" \
	org.opencontainers.image.licenses="GPL-3.0-only" \
	org.opencontainers.image.description="signal-cli, the release's native build at a pinned commit, serving its JSON-RPC interface on a Unix socket, for the Signal messenger"
