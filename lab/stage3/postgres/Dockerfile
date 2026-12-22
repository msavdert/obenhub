# Stage 3 node image: the stage 2 base image plus the PGDG patroni package.
# Patroni is MIT licensed (ADR 0004). The package version is pinned.
FROM postgres:18.7-trixie@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328

# renovate: datasource=deb depName=patroni
ARG PATRONI_VERSION=5.0.0-1.pgdg13+1

# python3-etcd (python-etcd, MIT) is one of the package's alternative
# dependencies, not a hard one, and patroni/dcs/etcd3.py still needs it in 5.0.0
# (through dcs/etcd.py, "import etcd"; observed on 4.1.5: without it Patroni
# offers only consul and kubernetes). Left unpinned: it is Debian's own package
# and provides only that import.
RUN apt-get update \
 && apt-get install -y --no-install-recommends "patroni=${PATRONI_VERSION}" python3-etcd \
 && rm -rf /var/lib/apt/lists/*

COPY --chmod=0755 entrypoint.sh /entrypoint.sh
COPY --chmod=0644 patroni.yml /etc/patroni/patroni.yml
COPY --chmod=0755 post-bootstrap.sh /etc/patroni/post-bootstrap.sh
ENTRYPOINT ["/entrypoint.sh"]
