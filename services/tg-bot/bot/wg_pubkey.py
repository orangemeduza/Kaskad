"""WireGuard client public key from private (X25519), without a pip cryptography wheel."""

from __future__ import annotations

import base64
import ctypes
from ctypes import c_char_p, c_int


def wg_public_key(private_b64: str) -> str:
    raw = base64.b64decode(private_b64)
    if len(raw) != 32:
        raise ValueError("invalid WireGuard private key length")

    try:
        return _scalarmult_base(raw)
    except OSError:
        return _scalarmult_base_cryptography(raw)


def _scalarmult_base(private: bytes) -> str:
    lib = _load_libsodium()
    lib.sodium_init()
    lib.crypto_scalarmult_base.argtypes = [c_char_p, c_char_p]
    lib.crypto_scalarmult_base.restype = c_int
    pub = ctypes.create_string_buffer(32)
    priv = ctypes.create_string_buffer(private)
    if lib.crypto_scalarmult_base(pub, priv) != 0:
        raise ValueError("invalid WireGuard private key")
    return base64.b64encode(pub.raw).decode("ascii")


def _load_libsodium() -> ctypes.CDLL:
    for name in ("libsodium.so.26", "libsodium.so.23", "libsodium.so.18", "libsodium"):
        try:
            return ctypes.CDLL(name)
        except OSError:
            continue
    raise OSError("libsodium shared library not found")


def _scalarmult_base_cryptography(private: bytes) -> str:
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

    key = X25519PrivateKey.from_private_bytes(private)
    return base64.b64encode(key.public_key().public_bytes_raw()).decode("ascii")
