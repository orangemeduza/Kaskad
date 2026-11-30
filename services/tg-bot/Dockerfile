FROM python:3.12-slim

WORKDIR /app

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DEFAULT_TIMEOUT=300

RUN apt-get update \
    && apt-get install -y --no-install-recommends libsodium23 fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir --retries 5 -r requirements.txt

COPY bot ./bot

# Контейнер работает от root (по умолчанию), чтобы иметь доступ к чтению
# файлов конфигураций WireGuard (права 0600 root:root) из тома /amnezia-data:ro
CMD ["python", "-m", "bot"]
