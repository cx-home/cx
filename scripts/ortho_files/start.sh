#!/bin/bash
# scripts/ortho_files/start.sh — seeds + the five servers of `make test-ortho-files` (https://github.com/cx-home/cx-private/issues/2125 P5X);
# /srv/drop/ro is a read-only mount (docker --tmpfs …:ro). FTPS_REQUIRE_REUSE sets vsftpd require_ssl_reuse (the driver passes YES, vsftpd's default, unless told NO).
set -u
seed() { sh /seed.sh "$1"; }
# sftp + ftp + ftps tree
mkdir -p /srv/drop; seed /srv/drop
chown drop:drop /srv/drop; for d in in out log tmp archive secret; do chown -R drop:drop /srv/drop/$d; done
chown root:root /srv/drop/secret/keys.txt; chmod 600 /srv/drop/secret/keys.txt
# http + https tree (URL path /srv/drop/... under root /srv/web)
W=/srv/web/srv/drop; mkdir -p $W /srv/web/.tmp; seed $W; mkdir -p $W/ro; printf 'kept\n' > $W/ro/kept.csv
chown -R www-data:www-data /srv/web; chown root:root $W/secret/keys.txt; chmod 600 $W/secret/keys.txt
# sshd
cat > /etc/ssh/sshd_p5x <<'E2'
Port 2322
ListenAddress 0.0.0.0
HostKey /etc/ssh/p5x_host_ed25519_key
PasswordAuthentication yes
KbdInteractiveAuthentication no
UsePAM yes
PermitRootLogin no
Subsystem sftp internal-sftp -l VERBOSE
LogLevel VERBOSE
E2
/usr/sbin/sshd -f /etc/ssh/sshd_p5x -E /logs/sshd.log || echo "START FAILED sshd"
# vsftpd x2
mkdir -p /etc/vsftpd_user_conf; echo 'write_enable=NO' > /etc/vsftpd_user_conf/viewer
common='listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=022
pasv_enable=YES
pasv_address=127.0.0.1
secure_chroot_dir=/var/run/vsftpd/empty
pam_service_name=vsftpd
seccomp_sandbox=NO
background=YES
log_ftp_protocol=YES
xferlog_enable=YES
user_config_dir=/etc/vsftpd_user_conf'
{ printf '%s\n' "$common"; echo 'listen_port=2321'; echo 'pasv_min_port=31200'; echo 'pasv_max_port=31209'; echo 'vsftpd_log_file=/logs/vsftpd-ftp.log'; } > /etc/vsftpd-ftp.conf
{ printf '%s\n' "$common"; echo 'listen_port=2390'; echo 'pasv_min_port=31210'; echo 'pasv_max_port=31219'; echo 'vsftpd_log_file=/logs/vsftpd-ftps.log'
  printf 'ssl_enable=YES\nallow_anon_ssl=NO\nforce_local_data_ssl=YES\nforce_local_logins_ssl=YES\nssl_tlsv1=NO\nssl_sslv2=NO\nssl_sslv3=NO\nssl_ciphers=HIGH\ndebug_ssl=YES\nrsa_cert_file=/certs/cert.pem\nrsa_private_key_file=/certs/key.pem\n'
  echo "require_ssl_reuse=${FTPS_REQUIRE_REUSE:-NO}"; } > /etc/vsftpd-ftps.conf
vsftpd /etc/vsftpd-ftp.conf || echo "START FAILED vsftpd-ftp"
vsftpd /etc/vsftpd-ftps.conf || echo "START FAILED vsftpd-ftps"
# nginx
cat > /etc/nginx/nginx.conf <<'E2'
user www-data;
worker_processes 1;
error_log /logs/nginx-error.log info;
pid /run/nginx.pid;
events { worker_connections 64; }
http {
  access_log /logs/nginx-access.log;
  default_type application/octet-stream;
  client_body_temp_path /srv/web/.tmp;
  client_max_body_size 64m;
  server {
    listen 8480;
    listen 8483 ssl;
    ssl_certificate /certs/cert.pem;
    ssl_certificate_key /certs/key.pem;
    root /srv/web;
    location / { dav_methods PUT DELETE; create_full_put_path on; dav_access user:rw group:r all:r; }
    location /srv/drop/ro/ { }
  }
}
E2
nginx || echo "START FAILED nginx"
# MinIO (built from source in the image: the vendor no longer publishes it)
if [ -x /usr/local/bin/minio ]; then
mkdir -p /data
MINIO_ROOT_USER=p5xadmin MINIO_ROOT_PASSWORD=p5xadminpw nohup minio server /data --address :9300 > /logs/minio.log 2>&1 &
n=0; until mc alias set m http://127.0.0.1:9300 p5xadmin p5xadminpw >/dev/null 2>&1; do n=$((n+1)); [ $n -gt 40 ] && { echo "START FAILED minio"; break; }; sleep 0.5; done
mc mb -q m/drop >/dev/null
S=/tmp/s3seed; seed $S; mkdir -p $S/ro; printf 'held\n' > $S/ro/held.csv
for f in in/orders-1.csv in/orders-2.csv in/users.cx in/blob.bin secret/keys.txt ro/held.csv; do mc cp -q $S/$f m/drop/$f >/dev/null; done
cat > /tmp/rw.json <<'E2'
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::drop","arn:aws:s3:::drop/*"]},
 {"Effect":"Deny","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::drop/secret/keys.txt"]}]}
E2
cat > /tmp/ro.json <<'E2'
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::drop","arn:aws:s3:::drop/*"]}]}
E2
mc admin policy create m p5xrw /tmp/rw.json >/dev/null; mc admin policy create m p5xro /tmp/ro.json >/dev/null
mc admin user add m AKIARW 'rw-secret/key+1' >/dev/null; mc admin user add m AKIARO 'ro-secret' >/dev/null
mc admin policy attach m p5xrw --user AKIARW >/dev/null; mc admin policy attach m p5xro --user AKIARO >/dev/null
fi
sleep 1; ps ax | grep -E '[s]shd|[v]sftpd|[n]ginx: master|[m]inio server' > /logs/up.txt; cat /logs/up.txt
echo "P5X-RIG READY"
exec sleep infinity
