# scripts/ortho_files/Dockerfile — the five REAL servers of `make test-ortho-files`
# (https://github.com/cx-home/cx-private/issues/2125, DESIGN-2125 row P5), one container:
#   OpenSSH 9.6 sftp :2322 · vsftpd 3.0.5 ftp :2321 + explicit-TLS ftps :2390 · nginx 1.24 http :8480 + https :8483
#   (dav PUT / DELETE on, /srv/drop/ro/ read-only) · MinIO s3 :9300.
# MinIO + mc are built from source at a pinned commit: the vendor no longer publishes binaries or images (12-05:
# dl.min.io answers 410, the hub / quay images are gone). The TLS certificate (CN and SAN localhost, 127.0.0.1) is made
# here, at image build: no private key is kept in this repository; the driver reads the CA from the container.
# Linux servers on purpose: .github/workflows/ftps.yml records that ftps server images crash on arm64 macOS.
FROM golang:1.25 AS minio
ENV GOTOOLCHAIN=auto CGO_ENABLED=0
RUN go install github.com/minio/minio@v0.0.0-20260212201848-7aac2a2c5b7c \
 && go install github.com/minio/mc@v0.0.0-20251106162529-77f82e18b540

FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      openssh-server vsftpd nginx openssl ca-certificates curl && apt-get clean
RUN useradd -m -s /bin/bash drop && echo 'drop:pw' | chpasswd \
 && useradd -m -s /bin/bash viewer && echo 'viewer:pw' | chpasswd \
 && mkdir -p /var/run/vsftpd/empty /run/sshd /logs /certs \
 && ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/p5x_host_ed25519_key \
 && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=localhost \
      -addext subjectAltName=DNS:localhost,IP:127.0.0.1 -keyout /certs/key.pem -out /certs/cert.pem 2>/dev/null
COPY --from=minio /go/bin/minio /go/bin/mc /usr/local/bin/
COPY seed.sh start.sh /
RUN chmod +x /seed.sh /start.sh
CMD ["/start.sh"]
