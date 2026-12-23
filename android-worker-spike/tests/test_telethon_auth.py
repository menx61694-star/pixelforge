"""Unit tests for Telegram login challenge and client cleanup.

These tests use a fake Telethon module so they run without Telegram credentials,
network access, or a live Telegram account.
"""
from __future__ import annotations

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
AUTH_PATH = ROOT / "app" / "src" / "main" / "python" / "telethon_auth.py"


class SessionPasswordNeededError(Exception):
    pass


fake_telethon = types.ModuleType("telethon")
fake_telethon.TelegramClient = Mock(name="TelegramClient")
fake_telethon.errors = types.SimpleNamespace(
    SessionPasswordNeededError=SessionPasswordNeededError
)
fake_sessions = types.ModuleType("telethon.sessions")
fake_sessions.StringSession = Mock(name="StringSession")

# telethon_auth only needs these symbols at import time. The production module
# is loaded against these fakes; individual tests control all network behavior.
sys.modules["telethon"] = fake_telethon
sys.modules["telethon.sessions"] = fake_sessions

spec = importlib.util.spec_from_file_location("telethon_auth_under_test", AUTH_PATH)
auth = importlib.util.module_from_spec(spec)
assert spec and spec.loader
spec.loader.exec_module(auth)


class TelethonAuthLifecycleTests(unittest.TestCase):
    def setUp(self) -> None:
        auth._CLIENT = None
        auth._PHONE = None
        auth._PHONE_CODE_HASH = None
        auth._API_ID = None
        auth._API_HASH = None
        fake_telethon.TelegramClient.reset_mock()
        fake_sessions.StringSession.reset_mock()

    def seed_challenge(self) -> None:
        auth._PHONE = "+10000000000"
        auth._PHONE_CODE_HASH = "stale-hash"

    def test_request_code_offline_clears_previous_challenge(self) -> None:
        self.seed_challenge()
        auth._CLIENT = Mock()
        auth._CLIENT.is_connected.return_value = False

        result = auth.request_code("+10000000001")

        self.assertIn('"code":"NOT_CONNECTED"', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_failed_send_code_request_clears_challenge(self) -> None:
        self.seed_challenge()
        auth._CLIENT = Mock()
        auth._CLIENT.is_connected.return_value = True
        with patch.object(auth, "_run", side_effect=RuntimeError("network")):
            result = auth.request_code("+10000000001")

        self.assertIn('"ok":false', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_missing_new_phone_code_hash_does_not_keep_old_challenge(self) -> None:
        self.seed_challenge()
        auth._CLIENT = Mock()
        auth._CLIENT.is_connected.return_value = True
        with patch.object(auth, "_run", return_value=types.SimpleNamespace()):
            result = auth.request_code("+10000000001")

        self.assertIn('"code":"CODE_CHALLENGE_MISSING"', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_invalid_credentials_clear_old_challenge(self) -> None:
        self.seed_challenge()
        auth._CLIENT = Mock()
        auth._API_ID = 12345
        auth._API_HASH = "a" * 32

        result = auth.connect("not-an-id", "b" * 32)

        self.assertIn('"code":"INVALID_CREDENTIAL_FORMAT"', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)
        # Invalid replacement input must not tear down the existing client.
        self.assertIsNotNone(auth._CLIENT)
        auth._CLIENT.disconnect.assert_not_called()

    def test_connect_failure_clears_client_credentials_and_challenge(self) -> None:
        self.seed_challenge()
        failed_client = Mock()
        fake_telethon.TelegramClient.return_value = failed_client
        auth._API_ID = None
        with patch.object(auth, "_run", side_effect=[RuntimeError("connect"), None]):
            result = auth.connect("12345", "a" * 32)

        self.assertIn('"ok":false', result)
        self.assertIsNone(auth._CLIENT)
        self.assertIsNone(auth._API_ID)
        self.assertIsNone(auth._API_HASH)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)
        failed_client.disconnect.assert_called_once()

    def test_successful_code_verification_clears_challenge(self) -> None:
        self.seed_challenge()
        client = Mock()
        client.is_connected.return_value = True
        client.session.save.return_value = "session-value"
        auth._CLIENT = client
        with patch.object(auth, "_run", return_value=None):
            result = auth.verify_code("12345")

        self.assertIn('"authorized":true', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_two_factor_transition_clears_phone_code_challenge(self) -> None:
        self.seed_challenge()
        client = Mock()
        client.is_connected.return_value = True
        auth._CLIENT = client
        with patch.object(
            auth, "_run", side_effect=SessionPasswordNeededError()
        ):
            result = auth.verify_code("12345")

        self.assertIn('"requires_2fa":true', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_successful_two_factor_verification_clears_challenge(self) -> None:
        self.seed_challenge()
        client = Mock()
        client.is_connected.return_value = True
        client.session.save.return_value = "session-value"
        auth._CLIENT = client
        with patch.object(auth, "_run", return_value=None):
            result = auth.verify_2fa("local-test-password")

        self.assertIn('"authorized":true', result)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_disconnect_clears_references_even_if_transport_raises(self) -> None:
        self.seed_challenge()
        client = Mock()
        auth._CLIENT = client
        auth._API_ID = 12345
        auth._API_HASH = "a" * 32
        with patch.object(auth, "_run", side_effect=RuntimeError("disconnect")):
            result = auth.disconnect()

        self.assertIn('"ok":false', result)
        self.assertIsNone(auth._CLIENT)
        self.assertIsNone(auth._API_ID)
        self.assertIsNone(auth._API_HASH)
        self.assertIsNone(auth._PHONE)
        self.assertIsNone(auth._PHONE_CODE_HASH)

    def test_invalid_api_hash_length_is_rejected(self) -> None:
        result = auth.connect("12345", "too-short")
        self.assertIn('"code":"INVALID_CREDENTIAL_FORMAT"', result)
        self.assertIsNone(auth._CLIENT)

    def test_connection_status_without_client_returns_disconnected(self) -> None:
        result = auth.connection_status()
        self.assertIn('"ok":true', result)
        self.assertIn('"connected":false', result)
        self.assertIn('"authorized":false', result)

    def test_connection_status_reports_live_authorized_client_without_disconnecting(self) -> None:
        client = Mock()
        client.is_connected.return_value = True
        auth._CLIENT = client
        with patch.object(auth, "_run", return_value=True):
            result = auth.connection_status()

        self.assertIn('"ok":true', result)
        self.assertIn('"connected":true', result)
        self.assertIn('"authorized":true', result)
        client.disconnect.assert_not_called()

    def test_connect_enables_auto_reconnect_and_mobile_retries(self) -> None:
        client = Mock()
        client.is_connected.return_value = True
        fake_telethon.TelegramClient.return_value = client
        with patch.object(auth, "_run", side_effect=[None, True]):
            result = auth.connect("12345", "a" * 32, "saved-session")

        self.assertIn('"ok":true', result)
        _, kwargs = fake_telethon.TelegramClient.call_args
        self.assertTrue(kwargs["auto_reconnect"])
        self.assertGreaterEqual(kwargs["connection_retries"], 5)
        self.assertGreaterEqual(kwargs["request_retries"], 5)

    def test_authorized_connection_reconnects_after_transient_drop(self) -> None:
        client = Mock()
        client.is_connected.side_effect = [False, True]
        auth._CLIENT = client
        with patch.object(auth, "_run", side_effect=[None, object()]):
            result = auth.test_authorized_connection()

        self.assertIn('"mtproto":"PASS"', result)
        client.connect.assert_called_once()


if __name__ == "__main__":
    unittest.main()
