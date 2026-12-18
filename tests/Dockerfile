FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
 && apt-get install --yes --no-install-recommends \
    bash \
    coreutils \
    expect \
    grep \
    openssh-client \
    openssh-server \
    sqlite3 \
    tmux

COPY zig-out/bin/recall /usr/local/bin/recall
COPY zig-out/bin/recall-daemon /usr/local/bin/recall-daemon
COPY zig-out/bin/recall-hotkey /usr/local/bin/recall-hotkey
COPY tests/hosts.drop-b.json /etc/recall/hosts.drop-b.json
COPY tests/hosts.initial.json /etc/recall/hosts.initial.json
COPY tests/attach.expect /etc/recall/attach.expect
COPY --chmod=755 tests/fake-docker /usr/local/bin/docker
COPY --chmod=755 tests/run.sh /usr/local/bin/recall-e2e

ENTRYPOINT ["/usr/local/bin/recall-e2e"]
