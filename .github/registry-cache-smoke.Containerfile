FROM docker.io/library/busybox:1.37 AS builder
RUN printf 'registry-cache-smoke\n' > /cache-proof
FROM scratch
COPY --from=builder /cache-proof /cache-proof
