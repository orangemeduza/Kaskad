services:
  amnezia-tg-bot:
    build:
      context: __BOT_BUILD_CONTEXT__
    image: kaskad/amnezia-tg-bot:local
    container_name: amnezia-tg-bot
    pid: "host"
    env_file:
      - ./.env
    restart: unless-stopped
__VOLUMES_SERVICE_BLOCK__
__NETWORKS_SERVICE_BLOCK__
__EXTRA_HOSTS_BLOCK__
    logging:
      options:
        max-size: 10m
        max-file: 3
__VOLUMES_ROOT_BLOCK__
__NETWORKS_ROOT_BLOCK__
