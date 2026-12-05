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
- A user-started foreground-service lifecycle spike is now present. It displays a persistent "Server Ready" notification and intentionally performs no Supabase polling, queue claim, or Telegram transfer.
- Screen-off persistence, notification permission behavior, Android 15 dataSync timeout handling on a physical device, OEM battery behavior, and broad Android 12+ compatibility remain untested.
- The service uses Android's `dataSync` foreground-service type. On Android 15 / target API 35+, the system enforces a shared six-hour-per-24-hour budget and invokes the timeout callback; this spike stops instead of attempting a restart.
- The sample is not production-ready and does not contain production storage integration.


## Stable APK updates (required before distributing another build)

GitHub-hosted debug keystores are not persistent between workflow runners. Therefore, APKs built with the old workflow may have different signing certificates. Android only accepts an in-place update when the application ID and signing certificate match and the incoming version code is not lower. Uninstalling an app removes its app-private encrypted Telegram session and Android Keystore material.

The CI workflow now requires one long-lived signing keystore and monotonically increasing GitHub Actions run numbers. Configure these four **repository Actions secrets** before running the workflow:

- `ANDROID_KEYSTORE_BASE64`: Base64-encoded contents of the long-lived JKS file.
- `ANDROID_KEYSTORE_PASSWORD`: keystore password.
- `ANDROID_KEY_ALIAS`: key alias.
- `ANDROID_KEY_PASSWORD`: key password.

Generate the keystore once on a trusted computer (keep a secure offline backup; never commit or send the JKS/passwords in chat):

```powershell
keytool -genkeypair -v -keystore pixelforge-release.jks -alias pixelforge -keyalg RSA -keysize 4096 -validity 10000
[Convert]::ToBase64String([IO.File]::ReadAllBytes("$PWD/pixelforge-release.jks")) | Set-Content -NoNewline pixelforge-release.base64
```

Open the repository on GitHub: **Settings → Secrets and variables → Actions → New repository secret**. Add the four names above. For `ANDROID_KEYSTORE_BASE64`, paste the full contents of `pixelforge-release.base64`; enter the corresponding values for the other three secrets. Keep both the JKS and its passwords private and backed up.

The workflow decodes the keystore only in the temporary GitHub runner, signs the APK with it, verifies the APK signature, and uses `GITHUB_RUN_NUMBER` as the increasing Android `versionCode`. If any signing secret is missing, the build fails instead of silently producing an APK that cannot update the prior stable-signed install.

**One-time migration caveat:** the APKs produced before this persistent key was configured were signed by ephemeral runner debug keys. The new permanent key cannot update those old installs. The first install of the stable-signed APK will therefore require uninstalling the old spike app once, which clears its old local Telegram session; sign in again once after installing the stable-signed APK. After that, keep the app installed and install later APKs as updates—do not uninstall or clear app data.

Local CI-equivalent builds must set `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and `ANDROID_KEY_PASSWORD` in the environment before running `assembleDebug`.
