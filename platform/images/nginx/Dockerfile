# The platform's own nginx, for tenants to run as it is or to build on (docs/platform/kyverno.md). Runs without root.
FROM public.ecr.aws/nginx/nginx-unprivileged:1.31-alpine@sha256:91ef99031c8597c197829080207d8c44cf057ec0f9bbd3b1bfe5824281b4900c
# Its answers and error pages don't say which version it is. To say it again, set server_tokens in a server block: twice at this level is an error.
RUN echo 'server_tokens off;' >/etc/nginx/conf.d/00-no-version.conf
