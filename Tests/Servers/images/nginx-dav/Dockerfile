# nginx with dav-ext of the WebDAV test service; its configuration is config/nginx. The image has perl and htpasswd.
FROM dgraziotin/nginx-webdav-nononsense:1.31.11@sha256:8eb499e7a3fe0f3e5b8b859c6a553f133443da61bf04361162d1bb0cc4af8860
# The workers' account, uid 1000 like the owner of the seed tree, and the login directory.
RUN useradd --uid 1000 --user-group --no-create-home cfmtest && mkdir -p /home/test && chown 1000:1000 /home/test
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
# In place of the /init of the image.
ENTRYPOINT ["entrypoint.sh"]
