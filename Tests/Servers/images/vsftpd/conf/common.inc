# The settings of every vsftpd service. entrypoint.sh appends one of the .conf files here; of a setting that is in both,
# vsftpd takes the last one. It allows no space around the equals sign.
listen=YES
listen_ipv6=NO
background=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=022
pam_service_name=vsftpd
secure_chroot_dir=/var/empty
seccomp_sandbox=NO

# The output of process 1, so that the log is that of the container. A pipe cannot be locked.
xferlog_enable=YES
vsftpd_log_file=/proc/1/fd/1
no_log_lock=YES
log_ftp_protocol=YES

# Explicit TLS, version 1.2 or 1.3, required for the login and for the data.
ssl_enable=YES
ssl_sslv2=NO
ssl_sslv3=NO
ssl_tlsv1=NO
ssl_tlsv11=NO
ssl_tlsv12=YES
ssl_tlsv13=YES
ssl_ciphers=HIGH
require_ssl_reuse=YES
debug_ssl=YES
rsa_cert_file=/generated/pki/tls/localhost.pem
rsa_private_key_file=/generated/pki/tls/localhost.key

# The passive ports have proxies with the same numbers on the host.
pasv_address=127.0.0.1
