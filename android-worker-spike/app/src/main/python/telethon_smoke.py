from __future__ import annotations

import os
from pathlib import Path


def run(private_dir: str) -> str:
    """Import Telethon, construct a client without login, and test private storage."""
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

    return (
        "PASS: Telethon import + client construction + app-private file I/O\n"
        f"Telethon version: {telethon.__version__}\n"
        f"Python: {os.sys.version.split()[0]}\n"
        f"Storage probe: {'PASS' if verified == 'pixelforge-spike-ok' else 'FAIL'}\n"
        "Network/TLS and real Telegram transfer tests are NOT included in this smoke test."
    )
