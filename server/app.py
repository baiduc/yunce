"""云册服务器。

实况图按两个原文件保存：静图 + 配套视频。这里不做转码，
这样 iPhone 才能用同一对文件重新合成可播放的实况图。
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import math
import os
import queue
import re
import shutil
import socket
import sqlite3
import sys
import threading
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from html import escape
from pathlib import Path

from fastapi import FastAPI, File, Form, HTTPException, Request, Response, UploadFile
from starlette.requests import ClientDisconnect
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from pydantic import BaseModel

log = logging.getLogger("yunce")
db_lock = threading.Lock()
upload_lock = threading.Lock()
upload_busy: set[tuple[str, str]] = set()
conn: sqlite3.Connection | None = None
MAX_BYTES = 4 * 1024 * 1024 * 1024
COMMIT_EVERY = 4 * 1024 * 1024
UPLOAD_IDLE_SECONDS = 30
UPLOAD_ROLES = ("image", "video", "thumbnail")
UPLOAD_ID = re.compile(r"^[A-Za-z0-9-]{8,80}$")
CONTENT_RANGE = re.compile(r"^bytes (\d+)-(\d+)/(\d+)$")
LOCAL_USER_ID = "local"

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY,
    email TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    password_hash TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS photos (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    width INTEGER NOT NULL DEFAULT 0,
    height INTEGER NOT NULL DEFAULT 0,
    duration REAL,
    taken_at TEXT,
    created_at TEXT NOT NULL,
    sort_at TEXT NOT NULL,
    byte_size INTEGER NOT NULL,
    sha256 TEXT NOT NULL,
    content_id TEXT,
    image_path TEXT,
    video_path TEXT,
    thumb_path TEXT,
    image_filename TEXT,
    video_filename TEXT,
    image_type TEXT,
    video_type TEXT,
    latitude REAL,
    longitude REAL
);

CREATE UNIQUE INDEX IF NOT EXISTS photos_user_sha ON photos(user_id, sha256);
CREATE INDEX IF NOT EXISTS photos_user_sort ON photos(user_id, sort_at DESC, id DESC);
"""


class PhotoOut(BaseModel):
    id: str
    kind: str
    width: int
    height: int
    duration: float | None
    taken_at: str | None
    created_at: str
    byte_size: int
    image_filename: str | None
    video_filename: str | None
    image_type: str | None
    video_type: str | None
    has_image: bool
    has_video: bool
    content_id: str | None
    deduped: bool = False
    latitude: float | None = None
    longitude: float | None = None


class PhotoPage(BaseModel):
    items: list[PhotoOut]
    total: int
    live_count: int
    next_before: str | None


class ClientLogLine(BaseModel):
    time: str = ""
    message: str = ""


class ClientLogBatch(BaseModel):
    platform: str
    lines: list[ClientLogLine]


def data_root() -> Path:
    return Path(os.environ.get("YUNCE_DATA", Path(__file__).resolve().parent / "data"))


def configure_logging() -> None:
    if getattr(configure_logging, "ready", False):
        return
    configure_logging.ready = True
    root = data_root()
    root.mkdir(parents=True, exist_ok=True)
    formatter = logging.Formatter("%(asctime)s %(message)s", datefmt="%H:%M:%S")
    file_handler = logging.FileHandler(root / "yunce.log", encoding="utf-8")
    file_handler.setFormatter(formatter)
    stream_handler = logging.StreamHandler()
    stream_handler.setFormatter(formatter)
    log.setLevel(logging.INFO)
    log.handlers.clear()
    log.addHandler(file_handler)
    log.addHandler(stream_handler)
    log.propagate = False


configure_logging()


def service_port() -> int:
    raw = os.environ.get("PORT", "8787")
    try:
        port = int(raw)
    except ValueError:
        port = 8787
    return port


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def now() -> str:
    return iso(datetime.now(timezone.utc))


def client_clock(value: str) -> str:
    text = (value or "").strip()
    parsed_text = text[:-1] + "+00:00" if text.endswith("Z") else text
    try:
        parsed = datetime.fromisoformat(parsed_text)
    except ValueError:
        return text[:32] or "--:--:--"
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone().strftime("%H:%M:%S")


def db() -> sqlite3.Connection:
    if conn is None:
        raise RuntimeError("database is not ready")
    return conn


def init_db() -> None:
    global conn
    root = data_root()
    (root / "blobs").mkdir(parents=True, exist_ok=True)
    connection = sqlite3.connect(root / "yunce.db", check_same_thread=False)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA foreign_keys = ON")
    connection.execute("PRAGMA journal_mode = WAL")
    connection.execute("PRAGMA busy_timeout = 5000")
    connection.executescript(SCHEMA)
    connection.commit()
    conn = connection
    ensure_columns()
    ensure_local_user()


def ensure_columns() -> None:
    names = {row[1] for row in db().execute("PRAGMA table_info(photos)")}
    with db_lock:
        if "latitude" not in names:
            db().execute("ALTER TABLE photos ADD COLUMN latitude REAL")
        if "longitude" not in names:
            db().execute("ALTER TABLE photos ADD COLUMN longitude REAL")
        db().commit()


def close_db() -> None:
    global conn
    if conn is not None:
        conn.close()
        conn = None


def display_name(filename: str | None) -> str | None:
    if not filename:
        return None
    name = Path(filename).name.replace("\x00", "").strip()
    if name in {"", ".", ".."}:
        return None
    return name[:180]


def extension(filename: str | None, default: str) -> str:
    if not filename:
        return default
    ext = Path(filename).suffix.lower().lstrip(".")
    if not re.fullmatch(r"[a-z0-9]{1,8}", ext or ""):
        return default
    return ext


def clean_media_type(value: str | None, default: str) -> str:
    if not value:
        return default
    value = value.split(";", 1)[0].strip().lower()
    if not re.fullmatch(r"[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+", value):
        return default
    return value[:80]


def blank(value: str | None) -> str | None:
    if value is None:
        return None
    text = value.strip()
    return text or None


def parse_taken_at(value: str | None) -> str | None:
    text = blank(value)
    if text is None:
        return None
    try:
        if text.endswith("Z"):
            parsed = datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        else:
            parsed = datetime.fromisoformat(text)
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
    except ValueError as error:
        raise HTTPException(400, "拍摄时间格式不正确") from error
    return iso(parsed)


def content_digest(kind: str, image: bytes = b"", video: bytes = b"") -> str:
    hasher = hashlib.sha256()
    hasher.update(kind.encode())
    hasher.update(b"\0")
    hasher.update(image)
    hasher.update(b"\0")
    hasher.update(video)
    return hasher.hexdigest()


def remember_coordinates(row: sqlite3.Row | None, latitude: float | None, longitude: float | None):
    if row is None or row["latitude"] is not None or latitude is None:
        return row
    db().execute(
        "UPDATE photos SET latitude = ?, longitude = ? WHERE id = ?",
        (latitude, longitude, row["id"]),
    )
    db().commit()
    return db().execute("SELECT * FROM photos WHERE id = ?", (row["id"],)).fetchone()


def parse_coordinates(
    latitude: float | None, longitude: float | None
) -> tuple[float | None, float | None]:
    if latitude is None and longitude is None:
        return None, None
    if latitude is None or longitude is None:
        raise HTTPException(400, "定位需要同时提供纬度和经度")
    if not (
        math.isfinite(latitude)
        and math.isfinite(longitude)
        and -90 <= latitude <= 90
        and -180 <= longitude <= 180
    ):
        raise HTTPException(400, "定位坐标不正确")
    return latitude, longitude


def photo_out(row: sqlite3.Row, deduped: bool = False) -> PhotoOut:
    return PhotoOut(
        id=row["id"],
        kind=row["kind"],
        width=row["width"],
        height=row["height"],
        duration=row["duration"],
        taken_at=row["taken_at"],
        created_at=row["created_at"],
        byte_size=row["byte_size"],
        image_filename=row["image_filename"],
        video_filename=row["video_filename"],
        image_type=row["image_type"],
        video_type=row["video_type"],
        has_image=bool(row["image_path"]),
        has_video=bool(row["video_path"]),
        content_id=row["content_id"],
        deduped=deduped,
        latitude=row["latitude"],
        longitude=row["longitude"],
    )


def relative_path(path: Path) -> str:
    return path.relative_to(data_root()).as_posix()


def resolve_stored(relative: str | None) -> Path:
    if not relative:
        raise HTTPException(404, "没有这个文件")
    root = data_root().resolve()
    path = (root / relative).resolve()
    if path != root and root not in path.parents:
        raise HTTPException(400, "文件路径不正确")
    if not path.is_file():
        raise HTTPException(404, "文件不在服务器上")
    return path


def ensure_local_user() -> None:
    """局域网里只有这一本相册。以前用账号上传的照片归到这里。"""
    with db_lock:
        existing = db().execute("SELECT id FROM users WHERE id = ?", (LOCAL_USER_ID,)).fetchone()
        if existing is None:
            db().execute(
                "INSERT INTO users (id, email, name, password_hash, created_at) VALUES (?, ?, ?, ?, ?)",
                (LOCAL_USER_ID, "local@yunce", "云册", "none", now()),
            )
        others = db().execute(
            "SELECT id, sha256, image_path, video_path, thumb_path FROM photos WHERE user_id != ?",
            (LOCAL_USER_ID,),
        ).fetchall()
        for row in others:
            clash = db().execute(
                "SELECT id FROM photos WHERE user_id = ? AND sha256 = ?",
                (LOCAL_USER_ID, row["sha256"]),
            ).fetchone()
            if clash is not None:
                db().execute("DELETE FROM photos WHERE id = ?", (row["id"],))
                continue
            db().execute("UPDATE photos SET user_id = ? WHERE id = ?", (LOCAL_USER_ID, row["id"]))
        db().commit()


async def spool(upload: UploadFile | None, dest: Path, hasher, label: str) -> int:
    if upload is None:
        return 0
    size = 0
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
        with dest.open("wb") as handle:
            while True:
                chunk = await upload.read(1024 * 1024)
                if not chunk:
                    break
                size += len(chunk)
                if size > MAX_BYTES:
                    raise HTTPException(413, f"{label}超过 4GB，已取消")
                handle.write(chunk)
                if hasher is not None:
                    hasher.update(chunk)
    finally:
        await upload.close()
    if size == 0:
        dest.unlink(missing_ok=True)
        return 0
    return size


def usable_ipv4(ip: str) -> bool:
    parts = ip.split(".")
    if len(parts) != 4:
        return False
    try:
        nums = [int(part) for part in parts]
    except ValueError:
        return False
    if any(num < 0 or num > 255 for num in nums):
        return False
    if nums[0] in {0, 127}:
        return False
    if nums[0] == 169 and nums[1] == 254:
        return False
    return True


def preferred_ipv4() -> str | None:
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.connect(("8.8.8.8", 80))
        ip = probe.getsockname()[0]
        probe.close()
    except OSError:
        return None
    return ip if usable_ipv4(ip) else None


def windows_ipv4s() -> set[str]:
    import ctypes
    from ctypes import wintypes

    class SOCKADDR_IN(ctypes.Structure):
        _fields_ = [
            ("sin_family", wintypes.USHORT),
            ("sin_port", wintypes.USHORT),
            ("sin_addr", wintypes.BYTE * 4),
            ("sin_zero", ctypes.c_char * 8),
        ]

    class SOCKET_ADDRESS(ctypes.Structure):
        _fields_ = [("lpSockaddr", ctypes.c_void_p), ("iSockaddrLength", ctypes.c_int)]

    class IP_ADAPTER_UNICAST_ADDRESS(ctypes.Structure):
        pass

    IP_ADAPTER_UNICAST_ADDRESS._fields_ = [
        ("Length", wintypes.ULONG),
        ("Flags", wintypes.DWORD),
        ("Next", ctypes.POINTER(IP_ADAPTER_UNICAST_ADDRESS)),
        ("Address", SOCKET_ADDRESS),
    ]

    class IP_ADAPTER_ADDRESSES(ctypes.Structure):
        pass

    IP_ADAPTER_ADDRESSES._fields_ = [
        ("Length", wintypes.ULONG),
        ("IfIndex", wintypes.DWORD),
        ("Next", ctypes.POINTER(IP_ADAPTER_ADDRESSES)),
        ("AdapterName", ctypes.c_void_p),
        ("FirstUnicastAddress", ctypes.POINTER(IP_ADAPTER_UNICAST_ADDRESS)),
    ]

    af_inet = 2
    flags = 0x0002 | 0x0004 | 0x0008
    size = wintypes.ULONG(16_000)
    buffer = ctypes.create_string_buffer(size.value)
    get_addresses = ctypes.windll.iphlpapi.GetAdaptersAddresses
    adapter_type = ctypes.POINTER(IP_ADAPTER_ADDRESSES)
    get_addresses.argtypes = [
        wintypes.ULONG,
        wintypes.ULONG,
        ctypes.c_void_p,
        adapter_type,
        ctypes.POINTER(wintypes.ULONG),
    ]
    get_addresses.restype = wintypes.ULONG
    ret = get_addresses(af_inet, flags, None, ctypes.cast(buffer, adapter_type), ctypes.byref(size))
    if ret == 111:
        buffer = ctypes.create_string_buffer(size.value)
        ret = get_addresses(af_inet, flags, None, ctypes.cast(buffer, adapter_type), ctypes.byref(size))
    if ret != 0:
        return set()
    found: set[str] = set()
    adapter = ctypes.cast(buffer, adapter_type)
    while adapter:
        uni = adapter.contents.FirstUnicastAddress
        while uni:
            sockaddr = uni.contents.Address.lpSockaddr
            if sockaddr:
                family = ctypes.cast(sockaddr, ctypes.POINTER(wintypes.USHORT)).contents.value
                if family == af_inet:
                    raw = ctypes.cast(sockaddr, ctypes.POINTER(SOCKADDR_IN)).contents.sin_addr
                    found.add(".".join(str(byte) for byte in raw))
            uni = uni.contents.Next
        adapter = adapter.contents.Next
    return found


def ipv4_addresses() -> list[str]:
    found: set[str] = set()
    preferred = preferred_ipv4()
    if preferred:
        found.add(preferred)
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            found.add(info[4][0])
    except OSError:
        pass
    if sys.platform == "win32":
        try:
            found.update(windows_ipv4s())
        except (OSError, AttributeError):
            pass
    usable = [ip for ip in found if usable_ipv4(ip)]
    # 虚拟网卡（如 VMware 的 192.168.67.1）和电脑上网用的网卡不在同一网段，
    # 手机扫到之后会一直连这个到不了的地址。只保留和默认路由同一网段的地址。
    if preferred:
        prefix = preferred.split(".")[:3]
        on_lan = [ip for ip in usable if ip.split(".")[:3] == prefix]
        if on_lan:
            usable = on_lan

    def rank(ip: str) -> tuple[int, str]:
        first, second, *_ = (int(part) for part in ip.split("."))
        if first == 192 and second == 168:
            group = 0
        elif first == 10:
            group = 1
        elif first == 172 and 16 <= second <= 31:
            group = 2
        else:
            group = 3
        return (group, ip)

    ordered = [preferred] if preferred in usable else []
    ordered.extend(sorted((ip for ip in usable if ip not in ordered), key=rank))
    return ordered


def lan_urls(port: int) -> list[str]:
    return [f"http://{ip}:{port}" for ip in ipv4_addresses()]


def public_urls() -> list[str]:
    raw = os.environ.get("YUNCE_PUBLIC_URL", "").strip()
    if not raw:
        return []
    if "://" not in raw:
        raw = "http://" + raw
    return [raw.rstrip("/")]


def connect_payload() -> dict:
    urls = lan_urls(service_port())
    for url in public_urls():
        if url not in urls:
            urls.append(url)
    return {"service": "yunce", "urls": urls}


def print_banner() -> None:
    if os.environ.get("YUNCE_QUIET") == "1":
        return
    urls = connect_payload()["urls"]
    lines = "\n".join(f"  {url}" for url in urls) or "  （没有发现可用地址）"
    print(
        "\n云册服务器已启动\n"
        "在电脑浏览器打开 http://127.0.0.1:"
        f"{service_port()} ，用手机里的云册扫描页面上的二维码。\n"
        "局域网和公网都可以。二维码里有下面这些地址，手机会用第一个能连上的：\n"
        f"{lines}\n"
        "云服务器请设置 YUNCE_PUBLIC_URL，例如 http://公网IP:8787，并放行这个端口。\n"
        "如果 Windows 弹出防火墙提示，请允许访问。\n",
        flush=True,
    )


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except (AttributeError, OSError):
        pass
    init_db()
    print_banner()
    yield
    close_db()


app = FastAPI(title="云册", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.exception_handler(RequestValidationError)
async def invalid_request(_request, _exc: RequestValidationError):
    return JSONResponse(status_code=400, content={"detail": "请求内容不正确"})


@app.get("/", response_class=HTMLResponse)
def index():
    import segno

    payload = connect_payload()
    urls = payload["urls"]
    qr = segno.make(json.dumps(payload, separators=(",", ":")), error="m")
    svg = qr.svg_inline(scale=7, border=2, dark="#12110f", light="#ffffff")
    if urls:
        items = "".join(f"<li><code>{escape(url)}</code></li>" for url in urls)
        hint = "局域网和公网都可以。有多个地址时，手机会用第一个能连上的。"
    else:
        items = "<li>没有发现可用地址。请确认这台机器已联网，或设置 YUNCE_PUBLIC_URL。</li>"
        hint = "设置好地址后刷新这个页面。"
    page = f"""<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>云册</title>
<body style="margin:0;background:#12110f;color:#f4f1e8;font:16px/1.6 -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif">
<main style="max-width:640px;margin:0 auto;padding:48px 24px">
  <p style="letter-spacing:.2em;color:#ff6b3d;font-size:13px">YUNCE</p>
  <h1 style="font-weight:560;font-size:40px;margin:8px 0 12px">用手机扫描二维码</h1>
  <p style="color:#b7b1a6">打开 iPhone 上的云册，对准下面的二维码。{hint}</p>
  <div style="background:#fff;display:inline-block;padding:16px;border-radius:16px;margin:12px 0">{svg}</div>
  <ul style="padding-left:18px">{items}</ul>
</main>
</body>
</html>"""
    return HTMLResponse(page)


@app.get("/favicon.ico", include_in_schema=False)
def favicon():
    return Response(status_code=204)


@app.post("/v1/logs", status_code=204)
def submit_client_logs(body: ClientLogBatch):
    platform = body.platform.strip().lower()
    if platform not in {"ios", "android"}:
        raise HTTPException(400, "来源不正确")
    rows: list[str] = []
    for line in body.lines[:800]:
        message = " ".join((line.message or "").split())
        if not message:
            continue
        rows.append(f"{client_clock(line.time)}  {message[:1000]}")
    if not rows:
        raise HTTPException(400, "没有日志")
    folder = data_root() / "phone-logs"
    folder.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    path = folder / f"{stamp}-{platform}.log"
    if path.exists():
        path = folder / f"{stamp}-{datetime.now().microsecond // 1000:03d}-{platform}.log"
    path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    label = "iOS" if platform == "ios" else "安卓"
    log.info("收到 %s 日志 %s 行，记在 phone-logs/%s", label, len(rows), path.name)
    for row in rows:
        log.info("手机 %s", row)
    return Response(status_code=204)


@app.get("/v1/health")
def health():
    return {"ok": True, "service": "yunce"}


@app.get("/v1/connect")
def connect():
    return connect_payload()


@app.get("/v1/photos", response_model=PhotoPage)
def list_photos(
    kind: str | None = None,
    before: str | None = None,
    limit: int = 40,
):
    if kind not in {None, "", "image", "live", "video"}:
        raise HTTPException(400, "分类不正确")
    if limit < 1 or limit > 100:
        raise HTTPException(400, "分页数量不正确")
    cursor = None
    if before:
        if "|" not in before:
            raise HTTPException(400, "分页参数不正确")
        sort_at, photo_id = before.split("|", 1)
        if not sort_at or not photo_id:
            raise HTTPException(400, "分页参数不正确")
        cursor = (sort_at, photo_id)

    clauses = ["user_id = ?"]
    args: list[object] = [LOCAL_USER_ID]
    if kind:
        clauses.append("kind = ?")
        args.append(kind)
    if cursor:
        clauses.append("(sort_at < ? OR (sort_at = ? AND id < ?))")
        args.extend([cursor[0], cursor[0], cursor[1]])
    query = f"""
        SELECT * FROM photos
        WHERE {' AND '.join(clauses)}
        ORDER BY sort_at DESC, id DESC
        LIMIT ?
    """
    args.append(limit + 1)
    with db_lock:
        rows = db().execute(query, args).fetchall()
        total = db().execute("SELECT COUNT(*) AS n FROM photos WHERE user_id = ?", (LOCAL_USER_ID,)).fetchone()["n"]
        live_count = db().execute(
            "SELECT COUNT(*) AS n FROM photos WHERE user_id = ? AND kind = 'live'",
            (LOCAL_USER_ID,),
        ).fetchone()["n"]
    extra = len(rows) > limit
    visible = rows[:limit]
    next_before = None
    if extra and visible:
        last = visible[-1]
        next_before = f"{last['sort_at']}|{last['id']}"
    return PhotoPage(
        items=[photo_out(row) for row in visible],
        total=total,
        live_count=live_count,
        next_before=next_before,
    )


class DigestQuery(BaseModel):
    sha256: str
    latitude: float | None = None
    longitude: float | None = None


@app.post("/v1/photos/digest", response_model=PhotoOut)
def find_digest(body: DigestQuery):
    digest = body.sha256.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise HTTPException(400, "指纹不正确")
    latitude, longitude = parse_coordinates(body.latitude, body.longitude)
    with db_lock:
        existing = db().execute(
            "SELECT * FROM photos WHERE user_id = ? AND sha256 = ?",
            (LOCAL_USER_ID, digest),
        ).fetchone()
        if existing is None:
            raise HTTPException(404, "云册里还没有这份文件")
        existing = remember_coordinates(existing, latitude, longitude)
    return photo_out(existing, deduped=True)


class UploadOpen(BaseModel):
    id: str
    image: int = 0
    video: int = 0
    thumbnail: int = 0


class UploadFinish(BaseModel):
    kind: str
    width: int = 0
    height: int = 0
    duration: float | None = None
    taken_at: str | None = None
    latitude: float | None = None
    longitude: float | None = None
    content_id: str | None = None
    image_filename: str | None = None
    video_filename: str | None = None
    image_type: str | None = None
    video_type: str | None = None


def upload_root() -> Path:
    root = data_root() / "uploads"
    root.mkdir(parents=True, exist_ok=True)
    return root


def check_upload_id(value: str) -> str:
    if not UPLOAD_ID.fullmatch(value or ""):
        raise HTTPException(400, "上传编号不正确")
    return value


def read_upload_meta(folder: Path) -> dict:
    return json.loads((folder / "meta.json").read_text(encoding="utf-8"))


def write_upload_meta(folder: Path, meta: dict) -> None:
    temporary = folder / "meta.json.tmp"
    temporary.write_text(json.dumps(meta), encoding="utf-8")
    os.replace(temporary, folder / "meta.json")


def upload_part(folder: Path, role: str) -> Path:
    return folder / f"{role}.part"


def align_part(folder: Path, meta: dict, role: str) -> int:
    """已提交的长度写在 meta 里。文件比它长，说明上次追加没记完，截回去。"""
    path = upload_part(folder, role)
    have = int(meta.get("received", {}).get(role, 0))
    if path.exists():
        size = path.stat().st_size
        if size > have:
            with path.open("r+b") as handle:
                handle.truncate(have)
        elif size < have:
            have = size
            meta.setdefault("received", {})[role] = size
            write_upload_meta(folder, meta)
    elif have:
        have = 0
        meta.setdefault("received", {})[role] = 0
        write_upload_meta(folder, meta)
    return have


def hash_file(path: Path, hasher) -> None:
    with path.open("rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                break
            hasher.update(block)


def offset_conflict(received: int) -> JSONResponse:
    return JSONResponse({"received": received, "detail": "偏移对不上"}, status_code=409)


def partial_received(received: int) -> JSONResponse:
    return JSONResponse({"received": received, "detail": "还有数据没传完"}, status_code=409)


class UploadSealed(Exception):
    pass


def sync_file(path: Path) -> None:
    # 只读句柄在 Windows 上不能 fsync，会报 Bad file descriptor。
    fd = os.open(path, os.O_RDWR)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def unseal_upload(folder: Path) -> None:
    meta_path = folder / "meta.json"
    if not meta_path.exists():
        return
    with upload_lock:
        if not meta_path.exists():
            return
        meta = read_upload_meta(folder)
        if not meta.get("sealed"):
            return
        meta.pop("sealed", None)
        write_upload_meta(folder, meta)


def log_step(upload_id: str, label: str, action) -> None:
    started = time.perf_counter()
    action()
    log.info("上传 %s %s %.1f 秒", upload_id[:8], label, time.perf_counter() - started)


def commit_received(folder: Path, meta: dict, role: str, size: int) -> None:
    meta.setdefault("received", {})[role] = size
    write_upload_meta(folder, meta)


def truncate_part(folder: Path, role: str, size: int) -> None:
    path = upload_part(folder, role)
    if not path.exists():
        return
    if path.stat().st_size != size:
        with path.open("r+b") as handle:
            handle.truncate(size)


def noted_length(folder: Path, meta: dict, upload_id: str, role: str) -> int:
    if (upload_id, role) in upload_busy:
        return int(meta.get("received", {}).get(role, 0))
    return align_part(folder, meta, role)


@app.post("/v1/uploads")
def open_upload(body: UploadOpen):
    upload_id = check_upload_id(body.id)
    sizes = {"image": body.image, "video": body.video, "thumbnail": body.thumbnail}
    for size in sizes.values():
        if size < 0 or size > MAX_BYTES:
            raise HTTPException(413, "文件太大")
    folder = upload_root() / upload_id
    with upload_lock:
        if (folder / "meta.json").exists():
            meta = read_upload_meta(folder)
            expected = {role: int(meta["expected"][role]) for role in UPLOAD_ROLES}
            if expected != sizes:
                raise HTTPException(409, "长度和已有会话不一致")
            received = {role: noted_length(folder, meta, upload_id, role) for role in UPLOAD_ROLES}
        else:
            folder.mkdir(parents=True, exist_ok=True)
            meta = {"expected": sizes, "received": {role: 0 for role in UPLOAD_ROLES}}
            write_upload_meta(folder, meta)
            received = {role: 0 for role in UPLOAD_ROLES}
    return {"id": upload_id, "image": received["image"], "video": received["video"], "thumbnail": received["thumbnail"]}


@app.put("/v1/uploads/{upload_id}/{role}")
async def append_upload(upload_id: str, role: str, request: Request):
    upload_id = check_upload_id(upload_id)
    if role not in UPLOAD_ROLES:
        raise HTTPException(404, "没有这个文件")
    header = request.headers.get("content-range", "").strip()
    match = CONTENT_RANGE.fullmatch(header)
    if match is None:
        raise HTTPException(400, "缺少分段范围")
    start = int(match.group(1))
    end = int(match.group(2))
    total = int(match.group(3))
    if start < 0 or end < start or total <= 0 or end >= total:
        raise HTTPException(400, "分段范围不正确")
    length = end - start + 1
    if length > MAX_BYTES or total > MAX_BYTES:
        raise HTTPException(413, "文件太大")

    folder = upload_root() / upload_id
    key = (upload_id, role)
    short = upload_id[:8]
    started = time.perf_counter()
    log.info("上传 %s %s 到达，要从 %s 收 %s 字节", short, role, start, length)
    lock_started = time.perf_counter()
    with upload_lock:
        if not (folder / "meta.json").exists():
            raise HTTPException(404, "上传会话不存在")
        meta = read_upload_meta(folder)
        expected = int(meta["expected"][role])
        if total != expected:
            raise HTTPException(409, "总长度和会话不一致")
        have = noted_length(folder, meta, upload_id, role)
        if start + length <= have:
            return {"received": have}
        if start != have or meta.get("sealed") or key in upload_busy:
            return offset_conflict(have)
        upload_busy.add(key)
        committed = have
    lock_wait = time.perf_counter() - lock_started
    if lock_wait >= 0.2:
        log.info("上传 %s %s 等锁 %.1f 秒", short, role, lock_wait)

    part = upload_part(folder, role)
    got = 0
    committed_ref = [committed]
    written_ref = [0]
    block_queue: queue.Queue[bytes | None] = queue.Queue(maxsize=128)
    writer_done = threading.Event()
    cancel_write = threading.Event()

    def spool() -> None:
        local_committed = have
        written = 0
        try:
            with part.open("ab") as output:
                while not cancel_write.is_set():
                    try:
                        block = block_queue.get(timeout=0.2)
                    except queue.Empty:
                        continue
                    if block is None:
                        output.flush()
                        break
                    output.write(block)
                    written += len(block)
                    written_ref[0] = written
                    if have + written - local_committed >= COMMIT_EVERY:
                        output.flush()
                        new_size = have + written
                        with upload_lock:
                            fresh = read_upload_meta(folder)
                            if fresh.get("sealed"):
                                raise UploadSealed()
                            commit_received(folder, fresh, role, new_size)
                        local_committed = new_size
                        committed_ref[0] = local_committed
            committed_ref[0] = local_committed
            written_ref[0] = written
        except UploadSealed:
            raise
        except Exception:
            log.exception("上传 %s %s 写盘失败，已写 %s / %s", short, role, written, length)
            raise
        finally:
            writer_done.set()

    spool_task = asyncio.create_task(asyncio.to_thread(spool))
    spool_stopped = False

    async def stop_spool() -> None:
        nonlocal spool_stopped
        if spool_stopped:
            return
        spool_stopped = True
        cancel_write.set()
        if not writer_done.is_set():
            def signal() -> None:
                while not writer_done.is_set():
                    try:
                        block_queue.put(None, timeout=0.2)
                        return
                    except queue.Full:
                        continue

            try:
                await asyncio.shield(asyncio.to_thread(signal))
            except Exception:
                log.exception("结束上传写入时出错")
        try:
            await asyncio.shield(spool_task)
        except Exception:
            pass

    disk_wait_logged = False
    last_byte_at = time.perf_counter()

    async def push(item: bytes | None) -> bool:
        nonlocal disk_wait_logged
        waited = False
        while not writer_done.is_set():
            try:
                block_queue.put_nowait(item)
            except queue.Full:
                waited = True
                if not disk_wait_logged:
                    disk_wait_logged = True
                    log.info(
                        "上传 %s %s 卡住：磁盘还没写完，队列满了 %s 块，网络先停住。已读 %s / %s，已写 %s",
                        short,
                        role,
                        block_queue.maxsize,
                        got,
                        length,
                        written_ref[0],
                    )
                await asyncio.sleep(0.05)
                continue
            if waited and disk_wait_logged:
                log.info(
                    "上传 %s %s 写盘追上了，继续收。已读 %s / %s，已写 %s",
                    short,
                    role,
                    got,
                    length,
                    written_ref[0],
                )
                disk_wait_logged = False
            return True
        return False

    beat_stop = asyncio.Event()

    async def beat() -> None:
        previous = 0
        sampled_at = started
        while True:
            try:
                await asyncio.wait_for(beat_stop.wait(), timeout=1)
                return
            except asyncio.TimeoutError:
                pass
            now = time.perf_counter()
            read = got
            written = written_ref[0]
            queued = block_queue.qsize()
            idle = now - last_byte_at
            rate = (read - previous) / (now - sampled_at)
            if read == previous:
                if read >= length and written < read:
                    why = "正文已收完，还在写盘"
                elif queued >= max(block_queue.maxsize - 1, 1):
                    why = "队列满了，卡在写盘"
                elif writer_done.is_set():
                    why = "写入已结束，准备回复"
                else:
                    why = "网络没有新数据进来"
                log.info(
                    "上传 %s %s 接收 0 B/s，进度停住 %.1f 秒：已读 %s / %s，已写 %s，队列 %s 块（%s）",
                    short,
                    role,
                    idle,
                    read,
                    length,
                    written,
                    queued,
                    why,
                )
            else:
                log.info(
                    "上传 %s %s 接收 %.0f B/s：已读 %s / %s，已写 %s，队列 %s 块",
                    short,
                    role,
                    rate,
                    read,
                    length,
                    written,
                    queued,
                )
            previous = read
            sampled_at = now

    beat_task = asyncio.create_task(beat())
    try:
        # 只给等待下一批数据计时，持续有数据的大文件不受总时长限制。
        stream = request.stream()
        timed_out = False
        disconnected = False
        while True:
            try:
                block = await asyncio.wait_for(anext(stream), timeout=UPLOAD_IDLE_SECONDS)
            except StopAsyncIteration:
                break
            except asyncio.TimeoutError:
                timed_out = True
                break
            except ClientDisconnect:
                disconnected = True
                break
            if not block:
                continue
            if got + len(block) > length:
                raise HTTPException(400, "分段长度对不上")
            got += len(block)
            last_byte_at = time.perf_counter()
            if not await push(block):
                log.info(
                    "上传 %s %s 写盘提前结束，网络读到 %s / %s，已写 %s",
                    short,
                    role,
                    got,
                    length,
                    written_ref[0],
                )
                break
        network_at = time.perf_counter()
        if not writer_done.is_set():
            await push(None)
        await spool_task
        log.info(
            "上传 %s %s 正文 %s/%s 字节，网络读完 %.1f 秒，写盘收尾 %.1f 秒",
            short,
            role,
            got,
            length,
            network_at - started,
            time.perf_counter() - network_at,
        )
        # 正常结束必须收足声明长度。超时和断开时也保留已核对的前缀，避免反复从 0 重传。
        if written_ref[0] != got or (got != length and not (timed_out or disconnected)):
            await stop_spool()
            with upload_lock:
                truncate_part(folder, role, committed_ref[0])
            log.info("上传 %s %s 没收全，停在 %s", short, role, committed_ref[0])
            return partial_received(committed_ref[0])
        final = have + got
        with upload_lock:
            fresh = read_upload_meta(folder)
            if fresh.get("sealed"):
                truncate_part(folder, role, committed_ref[0])
                return offset_conflict(committed_ref[0])
            output_size = part.stat().st_size
            if output_size != final:
                truncate_part(folder, role, committed_ref[0])
                raise HTTPException(500, "写入这一段失败")
            commit_received(folder, fresh, role, final)
        if disconnected:
            log.info("上传 %s %s 手机断开，已读 %s / %s，断点 %s", short, role, got, length, final)
            return partial_received(final)
        if timed_out:
            # 已接收的前缀已核对并提交；未读完正文的连接不能复用。
            log.info("上传 %s %s 连续 %s 秒未收到数据，断点 %s", short, role, UPLOAD_IDLE_SECONDS, final)
            return JSONResponse(
                {"received": final, "detail": "接收超时，可以断点续传"},
                status_code=408,
                headers={"Connection": "close"},
            )
        log.info("上传 %s %s 回复收到 %s，总耗时 %.1f 秒", short, role, final, time.perf_counter() - started)
        return {"received": final}
    except UploadSealed:
        log.info("上传 %s %s 会话已经封上，停在已写 %s / %s", short, role, written_ref[0], length)
        await stop_spool()
        with upload_lock:
            truncate_part(folder, role, committed_ref[0])
        return offset_conflict(committed_ref[0])
    except HTTPException:
        log.info("上传 %s %s 拒绝继续，已读 %s / %s，已写 %s", short, role, got, length, written_ref[0])
        await stop_spool()
        with upload_lock:
            truncate_part(folder, role, committed_ref[0])
        raise
    except Exception:
        log.exception("上传 %s %s 失败，已读 %s / %s，已写 %s", short, role, got, length, written_ref[0])
        await stop_spool()
        with upload_lock:
            truncate_part(folder, role, committed_ref[0])
        raise
    finally:
        beat_stop.set()
        try:
            await stop_spool()
        finally:
            with upload_lock:
                upload_busy.discard(key)


@app.post("/v1/uploads/{upload_id}/complete", response_model=PhotoOut)
def finish_upload(upload_id: str, body: UploadFinish, response: Response):
    upload_id = check_upload_id(upload_id)
    folder = upload_root() / upload_id
    kind = body.kind
    if kind not in {"image", "live", "video"}:
        raise HTTPException(400, "类型不正确")
    width = max(0, min(body.width, 200_000))
    height = max(0, min(body.height, 200_000))
    duration = body.duration
    if duration is not None and (duration < 0 or duration > 24 * 3600):
        raise HTTPException(400, "时长不正确")
    with upload_lock:
        if not (folder / "meta.json").exists():
            raise HTTPException(404, "上传会话不存在")
        meta = read_upload_meta(folder)
        received = {role: noted_length(folder, meta, upload_id, role) for role in UPLOAD_ROLES}
        expected = {role: int(meta["expected"][role]) for role in UPLOAD_ROLES}
        if received != expected:
            raise HTTPException(409, "还有数据没传完")
        meta["sealed"] = True
        write_upload_meta(folder, meta)
    log.info("上传 %s 开始确认", upload_id[:8])
    confirm_started = time.perf_counter()

    taken = parse_taken_at(body.taken_at)
    latitude, longitude = parse_coordinates(body.latitude, body.longitude)
    content = blank(body.content_id)
    if content:
        content = content[:128]
    image_name = display_name(body.image_filename)
    video_name = display_name(body.video_filename)
    image_size = received["image"]
    video_size = received["video"]
    thumb_size = received["thumbnail"]

    photo_id = str(uuid.uuid4())
    photo_dir = data_root() / "blobs" / LOCAL_USER_ID / photo_id
    photo_dir.mkdir(parents=True, exist_ok=True)
    created = False
    try:
        hasher = hashlib.sha256()
        hasher.update(kind.encode())
        hasher.update(b"\0")
        image_path = photo_dir / f"image.{extension(image_name, 'jpg')}"
        if image_size:
            log_step(upload_id, "照片落盘", lambda: sync_file(upload_part(folder, "image")))
            log_step(upload_id, "照片校验", lambda: hash_file(upload_part(folder, "image"), hasher))
            log_step(upload_id, "照片保存", lambda: shutil.copyfile(upload_part(folder, "image"), image_path))
        hasher.update(b"\0")
        video_path = photo_dir / f"video.{extension(video_name, 'mov')}"
        if video_size:
            log_step(upload_id, "视频落盘", lambda: sync_file(upload_part(folder, "video")))
            log_step(upload_id, "视频校验", lambda: hash_file(upload_part(folder, "video"), hasher))
            log_step(upload_id, "视频保存", lambda: shutil.copyfile(upload_part(folder, "video"), video_path))
        thumb_path = photo_dir / "thumb.jpg"
        if thumb_size:
            log_step(upload_id, "预览落盘", lambda: sync_file(upload_part(folder, "thumbnail")))
            log_step(upload_id, "预览保存", lambda: shutil.copyfile(upload_part(folder, "thumbnail"), thumb_path))

        if kind == "live" and (image_size == 0 or video_size == 0):
            raise HTTPException(400, "实况图需要同时上传静图和配套视频")
        if kind == "image" and image_size == 0:
            raise HTTPException(400, "缺少照片文件")
        if kind == "video" and video_size == 0:
            raise HTTPException(400, "缺少视频文件")

        digest = hasher.hexdigest()
        created_at = now()
        sort_at = taken or created_at
        record = {
            "id": photo_id,
            "user_id": LOCAL_USER_ID,
            "kind": kind,
            "width": width,
            "height": height,
            "duration": duration,
            "taken_at": taken,
            "created_at": created_at,
            "sort_at": sort_at,
            "byte_size": image_size + video_size + thumb_size,
            "sha256": digest,
            "content_id": content,
            "image_path": relative_path(image_path) if image_size else None,
            "video_path": relative_path(video_path) if video_size else None,
            "thumb_path": relative_path(thumb_path) if thumb_size else None,
            "image_filename": image_name,
            "video_filename": video_name,
            "image_type": clean_media_type(body.image_type, "image/jpeg") if image_size else None,
            "video_type": clean_media_type(body.video_type, "video/quicktime") if video_size else None,
            "latitude": latitude,
            "longitude": longitude,
        }
        try:
            with db_lock:
                db().execute(
                    """
                    INSERT INTO photos (
                        id, user_id, kind, width, height, duration, taken_at, created_at, sort_at,
                        byte_size, sha256, content_id, image_path, video_path, thumb_path,
                        image_filename, video_filename, image_type, video_type, latitude, longitude
                    ) VALUES (
                        :id, :user_id, :kind, :width, :height, :duration, :taken_at, :created_at, :sort_at,
                        :byte_size, :sha256, :content_id, :image_path, :video_path, :thumb_path,
                        :image_filename, :video_filename, :image_type, :video_type, :latitude, :longitude
                    )
                    """,
                    record,
                )
                db().commit()
            created = True
            shutil.rmtree(folder, ignore_errors=True)
            response.status_code = 201
            log.info("上传 %s 确认完成，用了 %.1f 秒", upload_id[:8], time.perf_counter() - confirm_started)
            return PhotoOut(
                id=photo_id,
                kind=kind,
                width=width,
                height=height,
                duration=duration,
                taken_at=taken,
                created_at=created_at,
                byte_size=record["byte_size"],
                image_filename=image_name,
                video_filename=video_name,
                image_type=record["image_type"],
                video_type=record["video_type"],
                has_image=image_size > 0,
                has_video=video_size > 0,
                content_id=content,
                latitude=latitude,
                longitude=longitude,
                deduped=False,
            )
        except sqlite3.IntegrityError:
            with db_lock:
                db().rollback()
                existing = db().execute(
                    "SELECT * FROM photos WHERE user_id = ? AND sha256 = ?",
                    (LOCAL_USER_ID, digest),
                ).fetchone()
                existing = remember_coordinates(existing, latitude, longitude)
            if existing is None:
                raise
            created = True
            shutil.rmtree(folder, ignore_errors=True)
            response.status_code = 200
            log.info("上传 %s 确认时发现已有原片，用了 %.1f 秒", upload_id[:8], time.perf_counter() - confirm_started)
            return photo_out(existing, deduped=True)
    except HTTPException:
        if not created:
            unseal_upload(folder)
        raise
    except Exception as error:
        log.exception("upload failed")
        if not created:
            unseal_upload(folder)
        raise HTTPException(500, "保存照片时出错") from error
    finally:
        if not created:
            shutil.rmtree(photo_dir, ignore_errors=True)


@app.delete("/v1/uploads/{upload_id}", status_code=204)
def cancel_upload(upload_id: str):
    upload_id = check_upload_id(upload_id)
    folder = upload_root() / upload_id
    with upload_lock:
        shutil.rmtree(folder, ignore_errors=True)
    return Response(status_code=204)


@app.post("/v1/photos", response_model=PhotoOut)
async def create_photo(
    response: Response,
    kind: str = Form(...),
    width: int = Form(0),
    height: int = Form(0),
    duration: float | None = Form(None),
    taken_at: str | None = Form(None),
    latitude: float | None = Form(None),
    longitude: float | None = Form(None),
    content_id: str | None = Form(None),
    image_filename: str | None = Form(None),
    video_filename: str | None = Form(None),
    image_type: str | None = Form(None),
    video_type: str | None = Form(None),
    image: UploadFile | None = File(None),
    video: UploadFile | None = File(None),
    thumbnail: UploadFile | None = File(None),
):
    if kind not in {"image", "live", "video"}:
        raise HTTPException(400, "类型不正确")
    width = max(0, min(width, 200_000))
    height = max(0, min(height, 200_000))
    if duration is not None and (duration < 0 or duration > 24 * 3600):
        raise HTTPException(400, "时长不正确")
    taken = parse_taken_at(taken_at)
    latitude, longitude = parse_coordinates(latitude, longitude)
    content = blank(content_id)
    if content:
        content = content[:128]
    image_name = display_name(image_filename)
    video_name = display_name(video_filename)

    photo_id = str(uuid.uuid4())
    photo_dir = data_root() / "blobs" / LOCAL_USER_ID / photo_id
    photo_dir.mkdir(parents=True, exist_ok=True)
    created = False
    try:
        hasher = hashlib.sha256()
        hasher.update(kind.encode())
        hasher.update(b"\0")
        image_path = photo_dir / f"image.{extension(image_name, 'jpg')}"
        image_size = await spool(image, image_path, hasher, "静图")
        hasher.update(b"\0")
        video_path = photo_dir / f"video.{extension(video_name, 'mov')}"
        video_size = await spool(video, video_path, hasher, "视频")
        thumb_path = photo_dir / "thumb.jpg"
        thumb_size = await spool(thumbnail, thumb_path, None, "预览")

        if kind == "live" and (image_size == 0 or video_size == 0):
            raise HTTPException(400, "实况图需要同时上传静图和配套视频")
        if kind == "image" and image_size == 0:
            raise HTTPException(400, "缺少照片文件")
        if kind == "video" and video_size == 0:
            raise HTTPException(400, "缺少视频文件")

        digest = hasher.hexdigest()
        created_at = now()
        sort_at = taken or created_at
        record = {
            "id": photo_id,
            "user_id": LOCAL_USER_ID,
            "kind": kind,
            "width": width,
            "height": height,
            "duration": duration,
            "taken_at": taken,
            "created_at": created_at,
            "sort_at": sort_at,
            "byte_size": image_size + video_size + thumb_size,
            "sha256": digest,
            "content_id": content,
            "image_path": relative_path(image_path) if image_size else None,
            "video_path": relative_path(video_path) if video_size else None,
            "thumb_path": relative_path(thumb_path) if thumb_size else None,
            "image_filename": image_name,
            "video_filename": video_name,
            "image_type": clean_media_type(image_type, "image/jpeg") if image_size else None,
            "video_type": clean_media_type(video_type, "video/quicktime") if video_size else None,
            "latitude": latitude,
            "longitude": longitude,
        }
        try:
            with db_lock:
                db().execute(
                    """
                    INSERT INTO photos (
                        id, user_id, kind, width, height, duration, taken_at, created_at, sort_at,
                        byte_size, sha256, content_id, image_path, video_path, thumb_path,
                        image_filename, video_filename, image_type, video_type, latitude, longitude
                    ) VALUES (
                        :id, :user_id, :kind, :width, :height, :duration, :taken_at, :created_at, :sort_at,
                        :byte_size, :sha256, :content_id, :image_path, :video_path, :thumb_path,
                        :image_filename, :video_filename, :image_type, :video_type, :latitude, :longitude
                    )
                    """,
                    record,
                )
                db().commit()
            created = True
            response.status_code = 201
            return PhotoOut(
                id=photo_id,
                kind=kind,
                width=width,
                height=height,
                duration=duration,
                taken_at=taken,
                created_at=created_at,
                byte_size=record["byte_size"],
                image_filename=image_name,
                video_filename=video_name,
                image_type=record["image_type"],
                video_type=record["video_type"],
                has_image=image_size > 0,
                has_video=video_size > 0,
                content_id=content,
                latitude=latitude,
                longitude=longitude,
                deduped=False,
            )
        except sqlite3.IntegrityError:
            with db_lock:
                db().rollback()
                existing = db().execute(
                    "SELECT * FROM photos WHERE user_id = ? AND sha256 = ?",
                    (LOCAL_USER_ID, digest),
                ).fetchone()
                existing = remember_coordinates(existing, latitude, longitude)
            if existing is None:
                raise
            response.status_code = 200
            return photo_out(existing, deduped=True)
    except HTTPException:
        raise
    except Exception as error:
        log.exception("upload failed")
        raise HTTPException(500, "保存照片时出错") from error
    finally:
        if not created:
            shutil.rmtree(photo_dir, ignore_errors=True)


def owned_photo(photo_id: str) -> sqlite3.Row:
    with db_lock:
        row = db().execute(
            "SELECT * FROM photos WHERE id = ? AND user_id = ?",
            (photo_id, LOCAL_USER_ID),
        ).fetchone()
    if row is None:
        raise HTTPException(404, "找不到这张照片")
    return row


@app.get("/v1/photos/{photo_id}", response_model=PhotoOut)
def get_photo(photo_id: str):
    return photo_out(owned_photo(photo_id))


def send_role(row: sqlite3.Row, role: str) -> FileResponse:
    column = {"image": "image_path", "video": "video_path", "thumbnail": "thumb_path"}[role]
    filename_column = {"image": "image_filename", "video": "video_filename", "thumbnail": None}[role]
    type_column = {"image": "image_type", "video": "video_type", "thumbnail": None}[role]
    path = resolve_stored(row[column])
    filename = "thumb.jpg"
    if filename_column:
        filename = row[filename_column] or path.name
    media = "video/quicktime" if role == "video" else "image/jpeg"
    if type_column and row[type_column]:
        media = row[type_column]
    return FileResponse(
        path,
        media_type=media,
        filename=filename,
        content_disposition_type="inline",
        headers={"Accept-Ranges": "bytes"},
    )


@app.get("/v1/photos/{photo_id}/image")
def get_image(photo_id: str):
    row = owned_photo(photo_id)
    if not row["image_path"]:
        raise HTTPException(404, "没有静图")
    return send_role(row, "image")


@app.get("/v1/photos/{photo_id}/video")
def get_video(photo_id: str):
    row = owned_photo(photo_id)
    if not row["video_path"]:
        raise HTTPException(404, "没有视频")
    return send_role(row, "video")


@app.get("/v1/photos/{photo_id}/thumbnail")
def get_thumbnail(photo_id: str):
    row = owned_photo(photo_id)
    if not row["thumb_path"]:
        raise HTTPException(404, "没有预览")
    return send_role(row, "thumbnail")


@app.delete("/v1/photos/{photo_id}", status_code=204)
def delete_photo(photo_id: str):
    row = owned_photo(photo_id)
    directory = None
    for key in ("image_path", "video_path", "thumb_path"):
        if row[key]:
            directory = resolve_stored(row[key]).parent
            break
    if directory is not None and directory.exists():
        shutil.rmtree(directory)
    with db_lock:
        db().execute("DELETE FROM photos WHERE id = ? AND user_id = ?", (photo_id, LOCAL_USER_ID))
        db().commit()
    return Response(status_code=204)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=service_port())
