# Apache httpd of the WebDAV and HTTPS test services; its configuration is config/httpd. The Debian image: with the
# Alpine one, PUT and COPY answered 500. Its perl-base is enough for the seed script and the health check.
FROM httpd:2.4.72@sha256:1d8c9f08f254f0c26dd44956602919754ee47cc82290f6ab57ea8b89ee9490fc
# The account of the workers, uid 1000 like the owner of the seed tree: without an entry, httpd stays root. Then the
# login directory, the folder that needs no authentication and that of the lock database.
RUN useradd --uid 1000 --user-group --no-create-home cfmtest && mkdir -p /home/test /srv/public /var/lock/cfm && chown 1000:1000 /home/test /var/lock/cfm
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
ENTRYPOINT ["entrypoint.sh"]
