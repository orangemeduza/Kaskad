services:
  app:
    image: __AWG_IMAGE__
    container_name: amneziawg-ui
    restart: unless-stopped
__PORTS_BLOCK__
    env_file:
      - ./app.env
    volumes:
      - amnezia_data:/etc/amnezia
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    devices:
      - /dev/net/tun
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1
      - net.ipv6.conf.all.disable_ipv6=0
      - net.ipv6.conf.all.forwarding=1
      - net.ipv6.conf.default.forwarding=1
    networks:
      awgnet:
__AWG_IP_BLOCK__        aliases:
          - amneziawg-ui
    logging:
      options:
        max-size: 10m
        max-file: 3
__CADDY_SERVICE_BLOCK__
volumes:
  amnezia_data:
    external: true
    name: amneziawg-ui_data
__CADDY_VOLUMES_BLOCK__
networks:
  awgnet:
    external: true
    name: kaskad_awgnet
