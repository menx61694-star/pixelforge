# PixelForge Telegram Worker — isolated Android dependency spike

This is a throwaway compatibility test only. It is intentionally isolated from the PixelForge website, Admin UI, Supabase functions, and Google Drive implementation.

## What it tests

- Chaquopy 17.2.0 + Python 3.13 packaging.
- Telethon 1.46.0 import on Android.
- Construction of a TelegramClient using an empty StringSession and dummy API values (no login or network connection).
- Read/write/delete in the app-private files directory.

It does **not** test Telegram authentication, upload/download, foreground services, screen-off execution, battery behavior, or broad Android 12+ OEM compatibility.

## Build

Requires JDK 17, Android SDK Platform 36, and Gradle 8.13.

```bash
gradle -p android-worker-spike assembleDebug
```

Install the resulting APK on an Android 12+ arm64 device. On launch, the screen displays the Python/Telethon smoke-test result.

The `x86_64` ABI is included for emulator testing. Python 3.13 is 64-bit only; 32-bit ARM is intentionally excluded.

## Security

No Telegram API ID/hash, phone number, OTP, session string, Firebase token, Supabase key, or service-role secret is stored in this spike. Do not add real credentials here.

## Acceptance

The build job passing proves APK packaging only. Runtime compatibility is accepted only after the app is installed and the on-device screen reports PASS. Network/TLS and transfer tests remain separate gates.
