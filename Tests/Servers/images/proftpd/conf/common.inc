# What both configurations have. The files next to this one add the ports and what TLS is required for.
ServerName "CleanerFiles test"
ServerType standalone
DefaultServer on
UseIPv6 off
UseReverseDNS off
User nobody
Group nogroup
ModulePath /usr/lib/proftpd
LoadModule mod_tls.c

# The accounts of /etc/passwd and /etc/shadow.
AuthOrder mod_auth_unix.c
RequireValidShell off
AllowOverwrite on
Umask 022
WtmpLog off
<IfModule mod_delay.c>
  DelayEngine off
</IfModule>

# The passive ports of each file have proxies with the same numbers on the host.
MasqueradeAddress 127.0.0.1

# Data connections must resume the TLS session of their control connection, which is what mod_tls requires unless told
# otherwise. The certificate has an EC key.
TLSEngine on
TLSProtocol TLSv1.2 TLSv1.3
TLSECCertificateFile /generated/pki/tls/localhost.pem
TLSECCertificateKeyFile /generated/pki/tls/localhost.key
TLSVerifyClient off
