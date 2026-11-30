import asyncio
import logging

import httpx

from bot.config import Settings
from bot.endpoint import build_vpn_url_from_conf, rewrite_conf
from bot.traffic import client_is_online, format_peer_traffic

log = logging.getLogger(__name__)


class PanelError(Exception):
    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.status = status


class PanelClient:
    def __init__(self, settings: Settings):
        self._server_id = settings.server_id
        self._allowed_ips = settings.allowed_ips
        self._client_endpoint = settings.client_endpoint
        self._http = httpx.AsyncClient(
            base_url=settings.panel_url,
            auth=(settings.panel_user, settings.panel_password),
            timeout=httpx.Timeout(30.0),
            verify=settings.panel_ssl_verify,
        )

    async def aclose(self) -> None:
        await self._http.aclose()

    async def list_clients(self) -> list[dict]:
        payload = await self._request("GET", f"/api/servers/{self._server_id}/clients")
        if not isinstance(payload, list):
            raise PanelError("Панель вернула неожиданный список клиентов")
        clients = []
        for item in payload:
            if not isinstance(item, dict) or "id" not in item:
                continue
            clients.append(
                {
                    "id": str(item["id"]),
                    "name": str(item.get("name") or item["id"]),
                    "status": str(item.get("status") or "active"),
                }
            )
        clients.sort(key=lambda client: client["name"].casefold())
        return clients

    async def get_clients_traffic(self) -> tuple[dict[str, dict], bool]:
        nested = await self._fetch_traffic_nested()
        if nested is not None:
            return nested, True

        try:
            payload = await self._request(
                "GET",
                f"/api/servers/{self._server_id}/traffic",
            )
        except PanelError as exc:
            if exc.status == 404:
                return {}, False
            raise
        if not isinstance(payload, dict) or payload.get("error"):
            return {}, False
        traffic = {
            str(client_id): item
            for client_id, item in payload.items()
            if isinstance(item, dict)
        }
        return traffic, True

    async def _fetch_traffic_nested(self) -> dict[str, dict] | None:
        try:
            payload = await self._request("GET", "/api/traffic")
        except PanelError as exc:
            if exc.status == 404:
                return None
            raise
        if not isinstance(payload, dict):
            return None
        by_server = payload.get("client_traffic")
        if not isinstance(by_server, dict):
            return None
        server_traffic = by_server.get(self._server_id)
        if server_traffic is None:
            server_traffic = by_server.get(str(self._server_id))
        if not isinstance(server_traffic, dict):
            return {}
        return {
            str(client_id): item
            for client_id, item in server_traffic.items()
            if isinstance(item, dict)
        }

    async def list_clients_with_traffic(
        self,
    ) -> tuple[list[dict], int, bool]:
        clients, (traffic, traffic_available) = await asyncio.gather(
            self.list_clients(),
            self.get_clients_traffic(),
        )
        online_count = 0
        enriched: list[dict] = []
        for client in clients:
            if not traffic_available:
                peer = None
                traffic_human = "?"
                online = False
            else:
                peer = traffic.get(client["id"])
                traffic_human = format_peer_traffic(peer)
                online = client_is_online(peer, client["status"])
            if online:
                online_count += 1
            enriched.append(
                {
                    **client,
                    "traffic_human": traffic_human,
                    "is_online": online,
                }
            )
        return enriched, online_count, traffic_available

    async def count_online_clients(self) -> tuple[int, bool]:
        clients, (traffic, traffic_available) = await asyncio.gather(
            self.list_clients(),
            self.get_clients_traffic(),
        )
        if not traffic_available:
            return 0, False
        online_count = 0
        for client in clients:
            peer = traffic.get(client["id"])
            if client_is_online(peer, client["status"]):
                online_count += 1
        return online_count, True

    async def create_client(self, name: str) -> dict:
        payload = await self._request(
            "POST",
            f"/api/servers/{self._server_id}/clients",
            json={
                "name": name,
                "allowed_ips": self._allowed_ips,
                "apply_i_settings": False,
            },
        )
        if not isinstance(payload, dict):
            raise PanelError("Панель не вернула созданного клиента")
        client = payload.get("client")
        if not isinstance(client, dict) or "id" not in client:
            raise PanelError("Панель не вернула созданного клиента")
        return {
            "id": str(client["id"]),
            "name": str(client.get("name") or name),
        }

    async def delete_client(self, client_id: str) -> None:
        await self._request(
            "DELETE",
            f"/api/servers/{self._server_id}/clients/{client_id}",
        )

    async def get_configs(self, client_id: str) -> dict[str, str]:
        payload = await self._request(
            "GET",
            f"/api/servers/{self._server_id}/clients/{client_id}/config-both",
        )
        if not isinstance(payload, dict):
            raise PanelError("Панель не вернула конфиг")
        clean = payload.get("clean_config")
        full = payload.get("full_config")
        if not isinstance(clean, str) or not isinstance(full, str) or not clean.strip():
            raise PanelError("Панель не вернула конфиг")
        return {
            "name": str(payload.get("client_name") or client_id),
            "clean": rewrite_conf(clean, self._client_endpoint),
            "full": rewrite_conf(full, self._client_endpoint),
        }

    def get_vpn_url(self, full_config: str, *, client_name: str) -> str:
        return build_vpn_url_from_conf(full_config, description=client_name)

    async def _request(self, method: str, path: str, json: dict | None = None):
        try:
            response = await self._http.request(method, path, json=json)
        except httpx.HTTPError as exc:
            log.warning("panel transport error on %s %s: %s", method, path, type(exc).__name__)
            raise PanelError("Не удалось связаться с панелью") from exc

        if response.status_code < 400:
            if response.status_code == 204 or not response.content:
                return None
            try:
                return response.json()
            except ValueError:
                return None

        log.warning("panel %s %s -> %s", method, path, response.status_code)
        if response.status_code in {401, 403}:
            raise PanelError("Панель отклонила логин или пароль", response.status_code)
        if response.status_code == 404:
            if method == "POST":
                raise PanelError(
                    "Не удалось создать клиента: сервер не найден или в подсети нет свободных IP",
                    response.status_code,
                )
            raise PanelError("Сервер или клиент не найдены на панели", response.status_code)
        raise PanelError(f"Панель ответила ошибкой {response.status_code}", response.status_code)
