services:
  adguard:
    image: __AGH_IMAGE__
    container_name: kaskad-adguard
    hostname: kaskad-adguard
    restart: unless-stopped
__PORTS_BLOCK__
    volumes:
      - adguard_work:/opt/adguardhome/work
      - adguard_conf:/opt/adguardhome/conf
    networks:
      awgnet:
__AGH_IP_BLOCK__        aliases:
          - kaskad-adguard
    logging:
      options:
        max-size: 10m
        max-file: 3

volumes:
  adguard_work:
    external: true
    name: kaskad_adguard_work
  adguard_conf:
    external: true
    name: kaskad_adguard_conf

networks:
  awgnet:
    external: true
    name: kaskad_awgnet