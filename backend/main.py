from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import StreamingResponse, Response
from pydantic import BaseModel, HttpUrl
from typing import Dict, List, Optional, Tuple
from urllib.parse import quote, urljoin, urlparse
from collections import defaultdict, deque
import asyncio
import hashlib
import ipaddress
import os
import re
import shutil
import socket
import tempfile
import time
import urllib.error
import urllib.request
import yt_dlp

app = FastAPI(title="Media Downloader MVP API", version="0.3.1")

AUDIO_EXTS = {"mp3", "m4a", "aac", "ogg", "opus", "flac", "wav"}
VIDEO_EXTS = {"mp4", "mkv", "webm", "mov", "avi", "flv", "ts", "3gp"}
ALLOWED_EXTS = (".m4a", ".mp3", ".ogg", ".opus", ".aac", ".flac", ".wav", ".mp4", ".mkv", ".webm", ".mov")

RATE_LIMIT_MAX = int(os.environ.get("RATE_LIMIT_MAX", "60"))
RATE_LIMIT_WINDOW = int(os.environ.get("RATE_LIMIT_WINDOW", "60"))
RANGE_CACHE_TTL = int(os.environ.get("RANGE_CACHE_TTL", "120"))
MAX_RANGE_CACHE_ENTRIES = int(os.environ.get("MAX_RANGE_CACHE_ENTRIES", "10"))
MAX_RANGE_CACHE_BYTES = int(os.environ.get("MAX_RANGE_CACHE_MB", "500")) * 1024 * 1024
MAX_DOWNLOAD_SIZE_BYTES = int(os.environ.get("MAX_DOWNLOAD_SIZE_MB", "1024")) * 1024 * 1024
EXTRACT_TIMEOUT = int(os.environ.get("EXTRACT_TIMEOUT", "120"))
BATCH_ITEM_TIMEOUT = int(os.environ.get("BATCH_ITEM_TIMEOUT", "30"))
BATCH_TOTAL_TIMEOUT = int(os.environ.get("BATCH_TOTAL_TIMEOUT", "240"))
BATCH_CONCURRENCY = int(os.environ.get("BATCH_CONCURRENCY", "5"))
DOWNLOAD_TIMEOUT = int(os.environ.get("DOWNLOAD_TIMEOUT", "300"))

_rate_buckets: Dict[str, deque] = defaultdict(deque)
# key -> (tmpdir, filepath, filename, file_size, created_at)
_range_cache: Dict[str, Tuple[str, str, str, int, float]] = {}
_range_locks: Dict[str, asyncio.Lock] = {}


class InfoRequest(BaseModel):
    url: HttpUrl


class BatchRequest(BaseModel):
    urls: List[HttpUrl]


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_no_redirect_opener = urllib.request.build_opener(_NoRedirectHandler)


def safe_name(s: Optional[str]) -> str:
    return re.sub(r'[\\/:*?"<>|\r\n]+', "_", s or "media")[:140].strip() or "media"


def build_content_disposition(filename: str) -> str:
    base, ext = os.path.splitext(filename)
    ascii_base = base.encode("ascii", "ignore").decode("ascii").strip() or "download"
    ascii_name = f"{ascii_base}{ext}".replace('"', "_")
    utf8_name = quote(filename, safe="")
    return f'attachment; filename="{ascii_name}"; filename*=UTF-8\'\'{utf8_name}'


def check_rate_limit(request: Request) -> None:
    if RATE_LIMIT_MAX <= 0:
        return
    client_ip = request.client.host if request.client else "unknown"
    now = time.monotonic()
    bucket = _rate_buckets[client_ip]
    while bucket and now - bucket[0] > RATE_LIMIT_WINDOW:
        bucket.popleft()
    if len(bucket) >= RATE_LIMIT_MAX:
        raise HTTPException(429, "Too many requests. Please slow down and try again.")
    bucket.append(now)


def _is_disallowed_ip(ip_str: str) -> bool:
    ip = ipaddress.ip_address(ip_str)
    return (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    )


def validate_public_url(url_str: str) -> str:
    parsed = urlparse(url_str)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise HTTPException(422, "Invalid URL: only http and https URLs are supported")

    if os.environ.get("ALLOW_LOCAL_URLS") == "1":
        return url_str

    host = parsed.hostname.lower().rstrip(".")
    if host in ("localhost", "ip6-localhost", "ip6-loopback") or host.endswith(".local"):
        raise HTTPException(422, "Unsupported URL: local or private network hosts are not allowed")

    try:
        if _is_disallowed_ip(host):
            raise HTTPException(422, "Unsupported URL: private or loopback IP addresses are not allowed")
    except ValueError:
        try:
            infos = socket.getaddrinfo(
                host,
                parsed.port or (443 if parsed.scheme == "https" else 80),
                type=socket.SOCK_STREAM,
            )
        except socket.gaierror:
            raise HTTPException(422, f"Could not resolve host: {host}")
        for info in infos:
            ip_str = info[4][0]
            if _is_disallowed_ip(ip_str):
                raise HTTPException(422, "Unsupported URL: host resolves to a private or loopback IP")

    return url_str


def resolve_safe_url(url_str: str, max_hops: int = 5) -> str:
    current = validate_public_url(url_str)
    if os.environ.get("ALLOW_LOCAL_URLS") == "1":
        return current

    for _ in range(max_hops):
        req = urllib.request.Request(current, method="HEAD", headers={"User-Agent": "Mozilla/5.0"})
        try:
            with _no_redirect_opener.open(req, timeout=8) as resp:
                return current
        except urllib.error.HTTPError as e:
            if e.code in (301, 302, 303, 307, 308):
                loc = e.headers.get("Location")
                if not loc:
                    return current
                next_url = urljoin(current, loc)
                current = validate_public_url(next_url)
                continue
            # Non-redirect HTTP error (e.g., 405 Method Not Allowed on HEAD): let yt-dlp handle it
            return current
        except Exception:
            # Network/TLS quirk on preflight HEAD: let yt-dlp attempt the already-validated URL
            return current
    raise HTTPException(422, "Too many redirects")


def _cleanup_expired_cache() -> None:
    now = time.monotonic()
    expired_keys = [k for k, v in _range_cache.items() if now - v[4] > RANGE_CACHE_TTL]
    for k in expired_keys:
        entry = _range_cache.pop(k, None)
        if entry:
            shutil.rmtree(entry[0], ignore_errors=True)
        lock = _range_locks.get(k)
        if lock is not None and not lock.locked():
            _range_locks.pop(k, None)


def _evict_range_cache_if_needed(incoming_size: int) -> None:
    # Evict oldest entries until entry count and total bytes stay within configured limits
    while _range_cache:
        total_bytes = sum(v[3] for v in _range_cache.values())
        if len(_range_cache) < MAX_RANGE_CACHE_ENTRIES and (total_bytes + incoming_size) <= MAX_RANGE_CACHE_BYTES:
            break
        oldest_key = min(_range_cache.keys(), key=lambda k: _range_cache[k][4])
        entry = _range_cache.pop(oldest_key, None)
        if entry:
            shutil.rmtree(entry[0], ignore_errors=True)
        lock = _range_locks.get(oldest_key)
        if lock is not None and not lock.locked():
            _range_locks.pop(oldest_key, None)


def _resolution_label(f: dict, video: bool, audio: bool) -> str:
    if f.get("resolution"):
        return str(f["resolution"])
    if f.get("height"):
        return f"{f['height']}p"
    if audio and not video:
        return "Audio only"
    if video and not audio:
        return "Video"
    return "Video & Audio"


# YouTube client override (no cookies). Set YT_PLAYER_CLIENTS="" to disable.
_YT_CLIENTS = os.environ.get("YT_PLAYER_CLIENTS", "mweb,web_embedded,web_safari,tv_embedded")
YT_EXTRACTOR_ARGS = (
    {"youtube": {"player_client": [c.strip() for c in _YT_CLIENTS.split(",") if c.strip()]}}
    if _YT_CLIENTS.strip() else {}
)


def extract_info(url: str) -> dict:
    safe_url = resolve_safe_url(url)
    try:
        with yt_dlp.YoutubeDL({
            "quiet": True,
            "no_warnings": True,
            "skip_download": True,
            "noplaylist": True,
            "socket_timeout": 30,
            "extractor_args": YT_EXTRACTOR_ARGS,
        }) as ydl:
            info = ydl.extract_info(safe_url, download=False)
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(422, f"Extractor failed: {str(e)[:400]}")

    if not info:
        raise HTTPException(422, "No media information found")

    raw_formats = info.get("formats")
    if not raw_formats and info.get("url"):
        raw_formats = [info]
    raw_formats = raw_formats or []

    formats = []
    seen_ids = set()
    for f in raw_formats:
        ext = (f.get("ext") or "").lower()
        note = f.get("format_note") or ""
        protocol = (f.get("protocol") or "").lower()

        if ext == "mhtml" or protocol == "mhtml" or "storyboard" in note.lower():
            continue

        vc = (f.get("vcodec") or "").strip()
        ac = (f.get("acodec") or "").strip()
        video = vc.lower() not in ("", "none")
        audio = ac.lower() not in ("", "none")

        if not video and not audio:
            if ext in AUDIO_EXTS:
                audio = True
            elif ext in VIDEO_EXTS:
                video = True

        if not (video or audio):
            continue

        fmt_id = str(f.get("format_id") or "best")
        if fmt_id in seen_ids:
            continue
        seen_ids.add(fmt_id)

        formats.append({
            "format_id": fmt_id,
            "ext": ext or "unknown",
            "resolution": _resolution_label(f, video, audio),
            "height": f.get("height"),
            "filesize": f.get("filesize") or f.get("filesize_approx"),
            "has_video": video,
            "has_audio": audio,
            "vcodec": vc or None,
            "acodec": ac or None,
            "note": note,
        })

    return {
        "title": info.get("title") or "Untitled media",
        "duration": info.get("duration"),
        "thumbnail": info.get("thumbnail"),
        "webpage_url": info.get("webpage_url") or safe_url,
        "extractor": info.get("extractor_key") or info.get("extractor"),
        "formats": formats,
    }


def _download_to_tmpdir(url: str, format_id: str, audio_only: bool, tmpdir: str) -> Tuple[str, str, int]:
    outtmpl = os.path.join(tmpdir, "%(id)s_%(format_id)s.%(ext)s")
    if audio_only:
        if not (shutil.which("ffmpeg") and shutil.which("ffprobe")):
            raise HTTPException(503, "ffmpeg and ffprobe are required on the server for audio_only extraction")
        fmt = f"{format_id}/bestaudio/best" if format_id != "best" else "bestaudio/best"
        opts = {
            "quiet": True,
            "no_warnings": True,
            "noplaylist": True,
            "socket_timeout": 30,
            "extractor_args": YT_EXTRACTOR_ARGS,
            "max_filesize": MAX_DOWNLOAD_SIZE_BYTES,
            "format": fmt,
            "outtmpl": outtmpl,
            "postprocessors": [{
                "key": "FFmpegExtractAudio",
                "preferredcodec": "m4a",
                "preferredquality": "192",
            }],
        }
    else:
        fmt = format_id if format_id != "best" else "bestvideo+bestaudio/best"
        opts = {
            "quiet": True,
            "no_warnings": True,
            "noplaylist": True,
            "socket_timeout": 30,
            "extractor_args": YT_EXTRACTOR_ARGS,
            "max_filesize": MAX_DOWNLOAD_SIZE_BYTES,
            "format": fmt,
            "outtmpl": outtmpl,
            "merge_output_format": "mp4",
        }

    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(url, download=True)
        if not info:
            raise HTTPException(422, "Download failed: no media info returned")
        path = ydl.prepare_filename(info)
        base = os.path.splitext(path)[0]
        if audio_only and os.path.exists(base + ".m4a"):
            path = base + ".m4a"
        elif not audio_only and os.path.exists(base + ".mp4"):
            path = base + ".mp4"
        elif not os.path.exists(path):
            for ext in ALLOWED_EXTS:
                if os.path.exists(base + ext):
                    path = base + ext
                    break
        if not os.path.exists(path):
            candidates = [
                os.path.join(tmpdir, name)
                for name in os.listdir(tmpdir)
                if os.path.isfile(os.path.join(tmpdir, name))
                and not name.endswith((".part", ".ytdl", ".temp"))
            ]
            if candidates:
                preferred = [c for c in candidates if c.endswith((".m4a", ".mp4"))]
                path = max(preferred or candidates, key=os.path.getsize)

    if not os.path.exists(path):
        raise HTTPException(500, "Downloaded file was not found")

    file_size = os.path.getsize(path)
    if file_size > MAX_DOWNLOAD_SIZE_BYTES:
        raise HTTPException(413, f"File exceeds maximum allowed size ({MAX_DOWNLOAD_SIZE_BYTES // (1024 * 1024)} MB)")

    ext = os.path.splitext(path)[1] or (".m4a" if audio_only else ".mp4")
    filename = safe_name(info.get("title", "download")) + ext
    return path, filename, file_size


def _parse_range_header(range_header: str, file_size: int) -> Tuple[int, int]:
    match = re.match(r"^bytes=(\d*)-(\d*)$", range_header.strip())
    if not match:
        raise HTTPException(416, "Invalid Range header")
    start_s, end_s = match.groups()
    if not start_s and not end_s:
        raise HTTPException(416, "Invalid Range header")

    if start_s and end_s:
        start, end = int(start_s), int(end_s)
    elif start_s:
        start = int(start_s)
        end = file_size - 1
    else:
        suffix = int(end_s)
        if suffix <= 0:
            raise HTTPException(416, "Invalid Range suffix")
        start = max(0, file_size - suffix)
        end = file_size - 1

    if start >= file_size or end < start:
        raise HTTPException(416, f"Range Not Satisfiable (size={file_size})")
    end = min(end, file_size - 1)
    return start, end


@app.get("/")
def root():
    return {"status": "ok", "service": "Media Downloader MVP", "docs": "/docs"}


@app.post("/info")
async def info(req: InfoRequest, request: Request):
    check_rate_limit(request)
    _cleanup_expired_cache()
    try:
        return await asyncio.wait_for(asyncio.to_thread(extract_info, str(req.url)), timeout=EXTRACT_TIMEOUT)
    except asyncio.TimeoutError:
        raise HTTPException(504, "Media info extraction timed out")


@app.post("/batch/info")
async def batch_info(req: BatchRequest, request: Request):
    check_rate_limit(request)
    _cleanup_expired_cache()
    if not req.urls or len(req.urls) > 30:
        raise HTTPException(400, "Provide between 1 and 30 URLs")

    sem = asyncio.Semaphore(max(1, BATCH_CONCURRENCY))

    async def process_one(url_str: str) -> dict:
        async with sem:
            try:
                data = await asyncio.wait_for(asyncio.to_thread(extract_info, url_str), timeout=BATCH_ITEM_TIMEOUT)
                return {"url": url_str, "ok": True, "data": data}
            except asyncio.TimeoutError:
                return {"url": url_str, "ok": False, "error": "Extraction timed out"}
            except HTTPException as e:
                return {"url": url_str, "ok": False, "error": e.detail}

    tasks = [asyncio.create_task(process_one(str(u))) for u in req.urls]
    try:
        items = await asyncio.wait_for(asyncio.gather(*tasks), timeout=BATCH_TOTAL_TIMEOUT)
    except asyncio.TimeoutError:
        for t in tasks:
            t.cancel()
        raise HTTPException(504, "Batch analysis timed out")

    return {"items": items}


@app.get("/download")
async def download(request: Request, url: str, format_id: str = "best", audio_only: bool = False):
    check_rate_limit(request)
    _cleanup_expired_cache()
    safe_url = await asyncio.to_thread(resolve_safe_url, url)

    range_header = request.headers.get("range")
    cache_key = hashlib.sha256(f"{safe_url}|{format_id}|{audio_only}".encode("utf-8")).hexdigest()

    if not range_header:
        tmpdir = tempfile.mkdtemp(prefix="media_dl_")
        try:
            path, filename, file_size = await asyncio.wait_for(
                asyncio.to_thread(_download_to_tmpdir, safe_url, format_id, audio_only, tmpdir),
                timeout=DOWNLOAD_TIMEOUT,
            )
        except asyncio.TimeoutError:
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise HTTPException(504, "Download timed out")
        except HTTPException:
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise
        except Exception as e:
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise HTTPException(422, f"Download failed: {str(e)[:400]}")

        def stream_full():
            try:
                with open(path, "rb") as f:
                    while chunk := f.read(1024 * 1024):
                        yield chunk
            finally:
                shutil.rmtree(tmpdir, ignore_errors=True)

        return StreamingResponse(
            stream_full(),
            media_type="application/octet-stream",
            headers={
                "Content-Disposition": build_content_disposition(filename),
                "Accept-Ranges": "bytes",
                "Content-Length": str(file_size),
            },
        )

    lock = _range_locks.setdefault(cache_key, asyncio.Lock())
    async with lock:
        cached = _range_cache.get(cache_key)
        if cached and os.path.exists(cached[1]):
            tmpdir, path, filename, file_size, _ = cached
        else:
            tmpdir = tempfile.mkdtemp(prefix="media_dl_")
            try:
                path, filename, file_size = await asyncio.wait_for(
                    asyncio.to_thread(_download_to_tmpdir, safe_url, format_id, audio_only, tmpdir),
                    timeout=DOWNLOAD_TIMEOUT,
                )
                _evict_range_cache_if_needed(file_size)
                _range_cache[cache_key] = (tmpdir, path, filename, file_size, time.monotonic())
            except asyncio.TimeoutError:
                shutil.rmtree(tmpdir, ignore_errors=True)
                raise HTTPException(504, "Download timed out")
            except HTTPException:
                shutil.rmtree(tmpdir, ignore_errors=True)
                raise
            except Exception as e:
                shutil.rmtree(tmpdir, ignore_errors=True)
                raise HTTPException(422, f"Download failed: {str(e)[:400]}")

    try:
        start, end = _parse_range_header(range_header, file_size)
    except HTTPException as e:
        return Response(status_code=416, headers={"Content-Range": f"bytes */{file_size}"}, content=str(e.detail))

    length = end - start + 1
    is_final_chunk = (end == file_size - 1)

    def stream_range():
        try:
            with open(path, "rb") as f:
                f.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = f.read(min(1024 * 1024, remaining))
                    if not chunk:
                        break
                    remaining -= len(chunk)
                    yield chunk
        finally:
            if is_final_chunk:
                _range_cache.pop(cache_key, None)
                lock_ref = _range_locks.get(cache_key)
                if lock_ref is not None and not lock_ref.locked():
                    _range_locks.pop(cache_key, None)
                shutil.rmtree(tmpdir, ignore_errors=True)

    return StreamingResponse(
        stream_range(),
        status_code=206,
        media_type="application/octet-stream",
        headers={
            "Content-Disposition": build_content_disposition(filename),
            "Accept-Ranges": "bytes",
            "Content-Range": f"bytes {start}-{end}/{file_size}",
            "Content-Length": str(length),
        },
    )
