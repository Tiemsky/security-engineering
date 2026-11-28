# Harness for skills/ec2-cicd host scripts: real bash/jq/GNU tools, stubbed
# docker/aws/curl/nginx/systemctl (they log every call to /work/calls.log).
FROM alpine:3.22
RUN apk add --no-cache bash jq coreutils findutils grep
COPY stubs/ /usr/local/bin/
RUN chmod 0755 /usr/local/bin/*
