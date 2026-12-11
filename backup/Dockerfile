FROM postgres:18.7-alpine

RUN set -eux; \
      dump_version="$(pg_dump --version | awk '{print $NF}')"; \
      restore_version="$(pg_restore --version | awk '{print $NF}')"; \
      [ "$dump_version" = "$restore_version" ]; \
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

WORKDIR /work

COPY --chown=postgres:postgres . /opt/backup

RUN chmod +x /opt/backup/*.sh /opt/backup/test/*.sh 2>/dev/null || true \
 && mkdir -p /work/tmp /work/state /backups /keys \
 && chown -R postgres:postgres /work /backups /keys /opt/backup

USER postgres

ENTRYPOINT ["/opt/backup/docker-entrypoint.sh"]
CMD ["backup"]
