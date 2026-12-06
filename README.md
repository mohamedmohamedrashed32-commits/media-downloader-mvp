# Media Downloader MVP v2
Starter source project — **not a compiled APK**.

## Backend Setup
See `backend/README.md`. Make sure **ffmpeg** and **ffprobe** are installed on the server (`PATH`), as `audio_only` extraction and format merging depend on them.

## Mobile Setup
```bash
cd mobile
flutter create . --platforms android
flutter pub get
flutter run
```

For production / physical device builds, pass your HTTPS API base URL:
```bash
flutter build apk --dart-define=API_BASE_URL=https://api.yourdomain.com
```
`AndroidManifest.xml` and `network_security_config.xml` are pre-configured with `INTERNET`, `POST_NOTIFICATIONS`, `FOREGROUND_SERVICE`, `SEND`/`SEND_MULTIPLE` share filters, and cleartext HTTP restricted to local dev hosts (`10.0.2.2`, `localhost`, `127.0.0.1`).
