"""On-device Telethon authorization and MTProto connectivity spike.

Secrets are passed in from the Android Keystore-backed UI and are never logged.
This module intentionally exposes no chat/dialog enumeration or file operations.
"""
from __future__ import annotations

import asyncio
import json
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
    return _LOOP.run_until_complete(asyncio.wait_for(coro, timeout=30))


def _result(**values: Any) -> str:
    return json.dumps(values, separators=(",", ":"))


def connect(api_id: str, api_hash: str, session_string: str = "") -> str:
    """Connect to Telegram using credentials supplied locally by the Android app."""
    global _CLIENT, _API_ID, _API_HASH
    try:
        parsed_id = int(api_id)
        if parsed_id <= 0 or len(api_hash) != 32:
            return _result(ok=False, code="INVALID_CREDENTIAL_FORMAT")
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
            connection_retries=1,
            request_retries=1,
            timeout=15,
        )
        _run(_CLIENT.connect())
        authorized = bool(_run(_CLIENT.is_user_authorized()))
        return _result(ok=True, connected=bool(_CLIENT.is_connected()), authorized=authorized)
    except Exception as exc:
        _CLIENT = None
        return _result(ok=False, code=type(exc).__name__)


def request_code(phone: str) -> str:
    """Request Telegram's login code; never return or log the code/hash."""
    global _PHONE, _PHONE_CODE_HASH
    if _CLIENT is None or not _CLIENT.is_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        sent = _run(_CLIENT.send_code_request(phone))
        _PHONE = phone
        _PHONE_CODE_HASH = sent.phone_code_hash
        return _result(ok=True, code_type=type(sent).__name__)
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def verify_code(code: str) -> str:
    """Verify a code entered locally; return session material only to the app bridge."""
    if _CLIENT is None or not _CLIENT.is_connected() or not _PHONE or not _PHONE_CODE_HASH:
        return _result(ok=False, code="LOGIN_NOT_INITIALIZED")
    try:
        _run(_CLIENT.sign_in(phone=_PHONE, code=code, phone_code_hash=_PHONE_CODE_HASH))
        return _result(ok=True, authorized=True, session=_CLIENT.session.save())
    except errors.SessionPasswordNeededError:
        return _result(ok=True, requires_2fa=True)
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def verify_2fa(password: str) -> str:
    """Verify account 2FA locally; do not log or persist the password."""
    if _CLIENT is None or not _CLIENT.is_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        _run(_CLIENT.sign_in(password=password))
        return _result(ok=True, authorized=True, session=_CLIENT.session.save())
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def test_authorized_connection() -> str:
    """Confirm authenticated MTProto access without listing chats or personal data."""
    if _CLIENT is None or not _CLIENT.is_connected():
        return _result(ok=False, code="NOT_CONNECTED")
    try:
        user = _run(_CLIENT.get_me())
        if user is None:
            return _result(ok=False, code="AUTHORIZATION_MISSING")
        return _result(ok=True, connected=True, authorized=True, mtproto="PASS")
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)


def disconnect() -> str:
    """Disconnect the client; caller separately clears the encrypted saved session."""
    global _CLIENT, _PHONE, _PHONE_CODE_HASH
    try:
        if _CLIENT is not None:
            _run(_CLIENT.disconnect())
        _CLIENT = None
        _PHONE = None
        _PHONE_CODE_HASH = None
        return _result(ok=True)
    except Exception as exc:
        return _result(ok=False, code=type(exc).__name__)
