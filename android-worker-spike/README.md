# PixelForge Telegram Worker — isolated Android spike

This Android sample remains isolated from the PixelForge website, Admin UI, Supabase functions, production database, and Google Drive implementation.

## Current checks

- Chaquopy 17.2.0 + Python 3.13 packaging.
- Telethon 1.46.0 import and login-free client construction.
- App-private file read/write/delete.
- HTTPS/TLS certificate verification.
- Local Telegram MTProto authorization flow scaffold:
  - API ID and API Hash entered only in this app.
  - Phone login code and optional 2-step verification entered only in this app.
  - API credentials and Telethon StringSession encrypted with AES-GCM using a non-exportable Android Keystore key.
  - No chats, dialogs, contacts, or messages are enumerated.
  - Authenticated connection test calls only `get_me()` to verify authorization.

## Build

Requires JDK 17, Android SDK Platform 36, and Gradle 8.13.

```bash
gradle -p android-worker-spike assembleDebug
```

The GitHub Actions workflow compiles the Python modules and builds the debug APK. Install on an Android 12+ arm64 device for runtime validation.

## Local setup and security

1. Create your own Telegram API application at https://my.telegram.org.
2. Enter the API ID and API Hash directly into the installed app. Never paste them into ChatGPT or commit them.
3. Enter your phone number in international format, request a code, and enter the code inside the app.
4. If Telegram asks for 2-step verification, enter the password only inside the app.
5. Confirm the authenticated MTProto test. The app should report connected/authorized without listing personal chats.
6. After authorization, optionally tap **Upload + download 32 KiB test file (Saved Messages)**. This explicitly sends a temporary generated probe to your own Saved Messages, downloads it, verifies SHA-256, and attempts to delete that test message. It does not touch existing chats/files.
7. Use **Disconnect & clear saved secrets** to disconnect and delete encrypted credentials/session from this app.

OTP and 2-step passwords are not saved. The Telegram session and API credentials are encrypted in app-private preferences using an Android Keystore AES-GCM key. Android backup is disabled for this sample.

## Explicit limitations

- The login flow has been validated on the user's Android device; real file transfer remains pending until the user runs the new transfer test on-device.
- The user-triggered transfer test sends one generated 32 KiB probe to the authenticated account's Saved Messages, downloads that exact message, checks byte count and SHA-256, then attempts to delete the test message. It does not enumerate dialogs or inspect existing messages/files.
- The current Python authorization module keeps the in-progress login client and phone-code hash in process memory; a process death during login requires requesting a fresh code.
- Foreground service, screen-off execution, OEM battery behavior, job queue, and broad Android 12+ compatibility remain untested.
- The sample is not production-ready and does not contain production storage integration.
