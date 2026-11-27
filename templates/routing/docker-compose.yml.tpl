services:
  sui:
    image: __SUI_IMAGE__
    container_name: kaskad-sui
    hostname: kaskad-sui
    restart: unless-stopped
    tty: true
__PORTS_BLOCK__
    volumes:
      - sui_db:/app/db
      - sui_cert:/app/cert
    cap_add:
      - NET_ADMIN
      - NET_RAW
    devices:
      - /dev/net/tun:/dev/net/tun
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1
      - net.ipv4.conf.all.rp_filter=0
      - net.ipv4.conf.default.rp_filter=0
      - net.ipv4.conf.all.send_redirects=0
      - net.ipv4.conf.default.send_redirects=0
      - net.ipv6.conf.all.disable_ipv6=0
      - net.ipv6.conf.all.forwarding=1
    entrypoint:
      - /bin/sh
      - -c
      - |
        ip rule del pref 100 2>/dev/null || true
        ip rule del pref 101 2>/dev/null || true
        ip rule add pref 100 sport 2095 lookup main 2>/dev/null || true
        ip rule add pref 101 sport 2096 lookup main 2>/dev/null || true
        if [ -x ./entrypoint.sh ]; then exec ./entrypoint.sh; else exec ./sui; fi
    networks:
      awgnet:
__SUI_IP_BLOCK__        aliases:
          - kaskad-sui
    logging:
      options:
        max-size: 10m
        max-file: 3

volumes:
  sui_db:
    external: true
    name: kaskad_sui_db
  sui_cert:
    external: true
    name: kaskad_sui_cert

networks:
  awgnet:
    external: true
    name: kaskad_awgnet
