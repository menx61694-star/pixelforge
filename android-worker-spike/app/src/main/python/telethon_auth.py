"""On-device Telethon authorization and bounded transfer test.

The transfer test sends a small generated probe only to the account's Saved Messages,
downloads that exact message, verifies SHA-256, and deletes the test message.
No dialogs, chats, contacts, or message history are enumerated.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import tempfile
from pathlib import Path
from typing import Any

from telethon import TelegramClient, errors
from telethon.sessions import StringSession

_LOOP = asyncio.new_event_loop()
_CLIENT: TelegramClient | None = None
_PHONE: str | None = None
_PHONE_CODE_HASH: str | None = None
_API_ID: int | None = None
_API_HASH: str | None = None


def _run(coro: Any) -> Any:
    return _LOOP.run_until_complete(asyncio.wait_for(coro, timeout=120))


def _result(**values: Any) -> str:
    return json.dumps(values, separators=(",", ":"))


def connect(api_id: str, api_hash: str, session_string: str = "") -> str:
    global _CLIENT, _API_ID, _API_HASH
    try:
        parsed_id = int(api_id)
    except (TypeError, ValueError):
        _clear_login_challenge()
        return _result(ok=False, code="INVALID_CREDENTIAL_FORMAT")
    if parsed_id <= 0 or not isinstance(api_hash, str) or len(api_hash) != 32:
        _clear_login_challenge()
        return _result(ok=False, code="INVALID_CREDENTIAL_FORMAT")

    try:
        if _CLIENT is not None:
            try:
                _run(_CLIENT.disconnect())
            except Exception:
                pass
        _API_ID, _API_HASH = parsed_id, api_hash
        _CLIENT = TelegramClient(
            StringSession(session_string or ""),
            _API_ID,
            _API_HASH,
            loop=_LOOP,
            connection_retries=5,
            request_retries=5,
            retry_delay=2,
            auto_reconnect=True,
            timeout=20,
        )
        _run(_CLIENT.connect())
        authorized = bool(_run(_CLIENT.is_user_authorized()))
        return _result(ok=True, connected=bool(_CLIENT.is_connected()), authorized=authorized)
    except Exception as exc:
        failed_client = _CLIENT
        _CLIENT = None
        _API_ID = None
        _API_HASH = None
        _clear_login_challenge()
        if failed_client is not None:
            try:
                _run(failed_client.disconnect())
            except Exception:
                pass
        return _result(ok=False, code=type(exc).__name__)


def connection_status() -> str:
    """Inspect existing client state without disconnecting or rebuilding it."""
    if _CLIENT is None:
        return _result(ok=True, connected=False, authorized=False)
    try:
        connected = bool(_CLIENT.is_connected())
        if not connected:
            return _result(ok=True, connected=False, authorized=False)
        authorized = bool(_run(_CLIENT.is_user_authorized()))
        return _result(ok=True, connected=True, authorized=authorized)
    except Exception as exc:
        return _result(ok=False, connected=False, authorized=False, code=type(exc).__name__)


def _ensure_connected() -> bool:
    """Reconnect the active client once after transient mobile network drops."""
    if _CLIENT is None:
        return False
    if _CLIENT.is_connected():
        return True
    try:
        _run(_CLIENT.connect())
        return bool(_CLIENT.is_connected())
    except Exception:
        return False


def request_code(phone: str) -> str:
    global _PHONE, _PHONE_CODE_HASH
    # A new challenge invalidates any previously issued phone/code-hash pair.
    _clear_login_challenge()
    if _CLIENT is None or not _CLIENT.is_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        sent = _run(_CLIENT.send_code_request(phone))
        challenge_hash = getattr(sent, "phone_code_hash", None)
        if not challenge_hash:
            return _result(ok=False, code="CODE_CHALLENGE_MISSING")
        _PHONE = phone
        _PHONE_CODE_HASH = challenge_hash
        return _result(ok=True, code_type=type(sent).__name__)
    except Exception as exc:
        _clear_login_challenge()
        return _result(ok=False, code=type(exc).__name__)


def _clear_login_challenge() -> None:
    """Release one-time login material as soon as Telegram no longer needs it."""
    global _PHONE, _PHONE_CODE_HASH
    _PHONE = None
    _PHONE_CODE_HASH = None


def verify_code(code: str) -> str:
    if _CLIENT is None or not _CLIENT.is_connected() or not _PHONE or not _PHONE_CODE_HASH:
        return _result(ok=False, code="LOGIN_NOT_INITIALIZED")
    try:
        _run(_CLIENT.sign_in(phone=_PHONE, code=code, phone_code_hash=_PHONE_CODE_HASH))
        session = _CLIENT.session.save()
        _clear_login_challenge()
        return _result(ok=True, authorized=True, session=session)
    except errors.SessionPasswordNeededError:
        _clear_login_challenge()
        return _result(ok=True, requires_2fa=True)
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def verify_2fa(password: str) -> str:
    if _CLIENT is None or not _CLIENT.is_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        _run(_CLIENT.sign_in(password=password))
        session = _CLIENT.session.save()
        _clear_login_challenge()
        return _result(ok=True, authorized=True, session=session)
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def test_authorized_connection() -> str:
    if not _ensure_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        user = _run(_CLIENT.get_me())
        if user is None:
            return _result(ok=False, code="AUTHORIZATION_MISSING")
        return _result(ok=True, connected=True, authorized=True, mtproto="PASS")
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


async def _transfer_roundtrip(private_dir: str) -> dict[str, Any]:
    if _CLIENT is None:
        return {"ok": False, "code": "NOT_AUTHORIZED"}
    if not _CLIENT.is_connected():
        try:
            await _CLIENT.connect()
        except Exception:
            return {"ok": False, "code": "NOT_CONNECTED"}
    if not _CLIENT.is_connected() or not await _CLIENT.is_user_authorized():
        return {"ok": False, "code": "NOT_AUTHORIZED"}

    root = Path(private_dir)
    root.mkdir(parents=True, exist_ok=True)
    # Fixed, small deterministic payload. It contains no personal data.
    payload = (b"PIXELFORGE_TELEGRAM_TRANSFER_PROBE_v1\n" * 1024)[:32768]
    source = root / "pixelforge-transfer-probe.bin"
    downloaded = root / "pixelforge-transfer-probe.downloaded"
    source.write_bytes(payload)
    expected_hash = hashlib.sha256(payload).hexdigest()
    sent_message = None
    try:
        sent_message = await _CLIENT.send_file(
            "me", str(source),
            caption="PixelForge transfer integrity test (temporary; auto-cleanup)",
            force_document=True,
        )
        downloaded_path = await _CLIENT.download_media(sent_message, file=str(downloaded))
        if not downloaded_path or not downloaded.exists():
            return {"ok": False, "code": "DOWNLOAD_MISSING"}
        actual_hash = hashlib.sha256(downloaded.read_bytes()).hexdigest()
        same = actual_hash == expected_hash and downloaded.stat().st_size == len(payload)
        return {
            "ok": same,
            "upload": "PASS",
            "download": "PASS",
            "integrity": "PASS" if same else "FAIL",
            "bytes": len(payload),
            "sha256": actual_hash,
        }
    finally:
        if sent_message is not None:
            try:
                await _CLIENT.delete_messages("me", sent_message.id)
            except Exception:
                pass
        for path in (source, downloaded):
            try:
                path.unlink(missing_ok=True)
            except OSError:
                pass


def test_file_transfer(private_dir: str) -> str:
    """Upload/download a 32 KiB probe through Saved Messages and verify integrity."""
    try:
        return _result(**_run(_transfer_roundtrip(private_dir)))
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def disconnect() -> str:
    global _CLIENT, _API_ID, _API_HASH
    client = _CLIENT
    _CLIENT = None
    _clear_login_challenge()
    _API_ID = None
    _API_HASH = None
    try:
        if client is not None:
            _run(client.disconnect())
        return _result(ok=True)
    except Exception as exc:
        # Drop module references even when the transport shutdown reports an error.
        return _result(ok=False, code=type(exc).__name__)
