# The runner image of scripts/ci-replay.sh: the pinned act image plus what GitHub's hosted runner has and this image lacks,
# each found by a real replay of the `repo` job. It is built on the user's machine, never pushed.
FROM ghcr.io/catthehacker/ubuntu:act-24.04-20261208@sha256:b61957198ea993423a935a2014dae245f26deaa90cc60834baab074910e8a006

# PyYAML for the system Python, Ubuntu's own jq 1.7 (the act image replaces it with 1.6, hence --reinstall; the build stops
# if it is not 1.7), column (bsdextrautils), ss (iproute2, which the `live` job calls) and a UTF-8 locale. The packages are not pinned by version, as GitHub's are not.
# hadolint ignore=DL3008
RUN apt-get update -q \
    && apt-get install -y -q --no-install-recommends --reinstall python3-yaml jq libjq1 bsdextrautils iproute2 locales \
    && locale-gen en_US.UTF-8 \
    && case "$(jq --version)" in jq-1.7*) ;; *) echo "jq is not 1.7" >&2; exit 1 ;; esac \
    && rm -rf /var/lib/apt/lists/*

# GitHub's user: group and user runner, both 1001, a home, sudo without a password. act runs as root by default; as root
# the tests that check a refusal for root fail and others skip themselves, so a green run would have checked less than GitHub.
RUN groupadd --gid 1001 runner \
    && useradd --uid 1001 --gid 1001 --create-home --shell /bin/bash runner \
    && echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner \
    && chmod 0440 /etc/sudoers.d/runner

# en_US.UTF-8 exists, and C.UTF-8 stays the default.
ENV HOME=/home/runner USER=runner RUNNER_USER=runner LANG=C.UTF-8
# The name is the image's own user, made above.
# hadolint ignore=DL3066
USER runner
