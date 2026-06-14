FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
 && apt-get install -y --no-install-recommends \
    bash \
    coreutils \
    expect \
    grep \
    libsqlite3-0 \
    openssh-client \
    openssh-server \
    procps \
    sqlite3 \
    tmux

COPY zig-out/bin/recall /usr/local/bin/recall
COPY zig-out/bin/recall-daemon /usr/local/bin/recall-daemon
COPY zig-out/bin/recall-hotkey /usr/local/bin/recall-hotkey
COPY tests/hosts.drop-b.json /etc/recall/hosts.drop-b.json
COPY tests/hosts.initial.json /etc/recall/hosts.initial.json
COPY tests/fallback_attach.expect /etc/recall/fallback_attach.expect
COPY tests/managed_switch.expect /etc/recall/managed_switch.expect
COPY tests/remote_attach.expect /etc/recall/remote_attach.expect
COPY tests/restore_archived.expect /etc/recall/restore_archived.expect
COPY tests/fake-docker /usr/local/bin/docker
COPY tests/run.sh /usr/local/bin/recall-e2e

RUN chmod +x \
    /usr/local/bin/docker \
    /usr/local/bin/recall \
    /usr/local/bin/recall-daemon \
    /usr/local/bin/recall-hotkey \
    /usr/local/bin/recall-e2e \
    /etc/recall/fallback_attach.expect \
    /etc/recall/managed_switch.expect \
    /etc/recall/remote_attach.expect \
    /etc/recall/restore_archived.expect

ENTRYPOINT ["/usr/local/bin/recall-e2e"]
