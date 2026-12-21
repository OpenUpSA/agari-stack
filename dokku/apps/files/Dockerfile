# MinIO. Same image as charts/minio; its Bitnami entrypoint is bypassed there too.
FROM docker.io/bitnamilegacy/minio:2025.5.24-debian-12-r5
USER 1001
ENTRYPOINT []
CMD ["/opt/bitnami/minio/bin/minio", "server", "/data", "--console-address", "127.0.0.1:9001"]
