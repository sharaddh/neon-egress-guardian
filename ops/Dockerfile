FROM postgres:18.7-alpine

# Fail the build if the pg_dump client is not the expected major. The backup
# tooling requires client major >= source major (Neon currently runs PG 17-18).
RUN set -eux; \
      dump_version="$(pg_dump --version | awk '{print $NF}')"; \
      [ "${dump_version%%.*}" = "18" ]

RUN apk add --no-cache \
      bash \
      age \
      rclone \
      jq \
      curl \
      redis \
      util-linux \
      tzdata \
      ca-certificates

ENV TZ=UTC
ENV PGCONNECT_TIMEOUT=30
# Keep tmp/state inside the container; rotation state is mirrored to R2.
ENV WORK_DIR=/work

WORKDIR /work

COPY --chown=postgres:postgres backup /opt/backup
COPY --chown=postgres:postgres ops /opt/ops

RUN chmod +x /opt/backup/*.sh /opt/ops/*.sh 2>/dev/null || true \
 && mkdir -p /work/tmp /work/state /work/keys \
 && chown -R postgres:postgres /work /opt/backup /opt/ops

USER postgres

# Render cron jobs run the image entrypoint once per schedule and expect it to
# exit. --live is correct for production; use the scripts directly for dry runs.
ENTRYPOINT ["/opt/ops/egress-watch.sh", "--live"]
