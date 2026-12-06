# Backend Setup

## Prerequisites
- Python 3.11+
- **ffmpeg** and **ffprobe** installed and available in `PATH` (required for `audio_only=true` audio extraction and video/audio stream merging).

## Run
```bash
pip install -r requirements.txt
uvicorn main:app --host 0.0.0.0 --port 8000
```

Swagger UI: `/docs`.
Endpoints:
- `POST /info`
- `POST /batch/info` (max 30 URLs, concurrent with bounded timeout)
- `GET /download?url=...&format_id=...&audio_only=false` (supports `Accept-Ranges` / `206 Partial Content`)

## Configuration (Environment Variables)
- `MAX_DOWNLOAD_SIZE_MB` (default: `1024`)
- `RANGE_CACHE_TTL` (default: `120` seconds)
- `MAX_RANGE_CACHE_MB` (default: `500`)
- `MAX_RANGE_CACHE_ENTRIES` (default: `10`)
- `RATE_LIMIT_MAX` (default: `60` requests per `RATE_LIMIT_WINDOW` seconds)
- `ALLOW_LOCAL_URLS` (default: `0`; set `1` only for local dev testing)

Before production deployment, put behind HTTPS, configure rate limits/auth, and monitor disk limits.
