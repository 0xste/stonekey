# AWS Emulator image. AWS publishes no prebuilt image; this follows their Dockerfile.
# Differences from it: the RPM is downloaded on the host first (the host trusts the corporate CA,
# the build VM may not) and pinned by sha256 in VERSION.lock. Telemetry is off by default.
FROM public.ecr.aws/amazonlinux/amazonlinux:2023-minimal
COPY aws-emulator.rpm /tmp/aws-emulator.rpm
RUN rpm -i /tmp/aws-emulator.rpm && rm /tmp/aws-emulator.rpm \
    && mkdir -p /home/emulator && chown 1000 /home/emulator
USER 1000
ENV HOME=/home/emulator
ENTRYPOINT ["aws-emulator", "--telemetry", "off"]
