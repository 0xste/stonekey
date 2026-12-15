# Read-only smart-HTTP git server for the local GitOps repo.
# The repo is the developer's working copy, mounted read-only into the KIND node
# (local/kind/mgmt.yaml extraMounts) and into this pod (hostPath). A commit is visible to Argo CD
# right away, with no push and no second copy.
FROM docker.io/library/alpine:3.24.4
RUN apk add --no-cache git git-daemon nginx fcgiwrap spawn-fcgi \
    && git config --system safe.directory '*' \
    && git config --system http.receivepack false
COPY nginx.conf /etc/nginx/http.d/default.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 8080
ENTRYPOINT ["/entrypoint.sh"]
