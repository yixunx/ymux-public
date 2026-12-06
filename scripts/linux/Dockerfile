# The Linux test image for YmuxCore (scripts/linux-test.sh): the official Swift image
# plus what YmuxCore's tests need. Keep SWIFT_IMAGE on the toolchain the Mac build uses.
ARG SWIFT_IMAGE=swift:6.4.2-jammy
FROM ${SWIFT_IMAGE}
# CSQLite links the system SQLite; the review tests read a
# database with the sqlite3 tool, the terminal launcher tests run /bin/zsh as the
# login shell, as on macOS, and the Codex-like WebSocket fixtures are Python.
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev pkg-config sqlite3 zsh python3 && rm -rf /var/lib/apt/lists/*
ENV SHELL=/bin/zsh
