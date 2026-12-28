# What every configuration has in common. sshd keeps the first value that it reads, so a configuration sets what is
# different before it includes this file.
HostKey /etc/ssh/host_key
AuthorizedKeysFile /etc/ssh/authorized_keys
PermitRootLogin no
UseDNS no
# Every test connection comes from the address of the proxy, and the health check never authenticates.
PerSourcePenalties no
# A single number would leave the start of the random drops at 10.
MaxStartups 1000:30:1000

PubkeyAuthentication yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
AllowTcpForwarding yes
