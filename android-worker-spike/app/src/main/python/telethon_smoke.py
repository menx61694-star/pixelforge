from __future__ import annotations

import os
from pathlib import Path
from urllib.request import urlopen


def run(private_dir: str) -> str:
    """Smoke-test Telethon, private storage, and verified HTTPS/TLS connectivity."""
    import telethon
    from telethon import TelegramClient
    from telethon.sessions import StringSession

    # Empty StringSession and dummy API values: no credentials, connection, or login.
    client = TelegramClient(
        StringSession(""),
        api_id=12345,
        api_hash="0" * 32,
    )

    target_dir = Path(private_dir)
    target_dir.mkdir(parents=True, exist_ok=True)
    probe = target_dir / "telethon-spike-probe.txt"
    probe.write_text("pixelforge-spike-ok", encoding="utf-8")
    verified = probe.read_text(encoding="utf-8")
    probe.unlink()

    storage_result = verified == "pixelforge-spike-ok"

    # urllib performs HTTPS with normal certificate verification enabled.
    # This checks HTTPS/TLS only, not Telegram MTProto connectivity.
    try:
        with urlopen("https://www.google.com/generate_204", timeout=12) as response:
            tls_result = response.status == 204
            tls_detail = f"HTTP {response.status}"
    except Exception as error:
        tls_result = False
        tls_detail = f"{type(error).__name__}: {error}"

    return (
        "Telethon import + client construction: PASS\n"
        f"Telethon version: {telethon.__version__}\n"
        f"Python: {os.sys.version.split()[0]}\n"
        f"Storage probe: {'PASS' if storage_result else 'FAIL'}\n"
        f"HTTPS/TLS certificate verification: {'PASS' if tls_result else 'FAIL'} ({tls_detail})\n"
        "Telegram login, MTProto connection, and real file transfers are NOT included."
    )
