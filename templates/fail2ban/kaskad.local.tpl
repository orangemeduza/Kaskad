# Managed by Kaskad — правки через: kaskad fail2ban install / sync
# BEGIN KASKAD FAIL2BAN

[DEFAULT]
ignoreip = 127.0.0.1/8 ::1 @IGNOREIP@
bantime  = @BANTIME@
findtime = @FINDTIME@
maxretry = @MAXRETRY@
banaction = ufw
banaction_allports = ufw
backend = systemd

[sshd]
enabled  = true
port     = @SSH_PORTS@
filter   = sshd
maxretry = @MAXRETRY@
bantime  = @BANTIME@
findtime = @FINDTIME@

# END KASKAD FAIL2BAN