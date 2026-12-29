"""云册服务器。

实况图按两个原文件保存：静图 + 配套视频。这里不做转码，
这样 iPhone 才能用同一对文件重新合成可播放的实况图。
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
from logging.handlers import QueueHandler, QueueListener, RotatingFileHandler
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
from collections import Counter, deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager, contextmanager
from copy import copy
from datetime import datetime, timezone
from html import escape
from pathlib import Path
from weakref import WeakValueDictionary

from fastapi import FastAPI, File, Form, HTTPException, Request, Response, UploadFile
from starlette.requests import ClientDisconnect
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from pydantic import BaseModel

log = logging.getLogger("yunce")
db_lock = threading.Lock()
_upload_locks = WeakValueDictionary()
_upload_locks_guard = threading.Lock()
upload_busy: set[tuple[str, str]] = set()
conn: sqlite3.Connection | None = None
finishing: set[str] = set()
MAX_BYTES = 64 * 1024 * 1024 * 1024
COMMIT_EVERY = 4 * 1024 * 1024
UPLOAD_BATCH_BYTES = 512 * 1024
UPLOAD_BUFFER_BYTES = 8 * 1024 * 1024
UPLOAD_BUFFER_BLOCKS = 1024  # 极小网络块也要限制对象数量。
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
CREATE INDEX IF NOT EXISTS photos_user_kind_sort ON photos(user_id, kind, sort_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS photos_user_sort ON photos(user_id, sort_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS upload_devices (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    alias TEXT
);

CREATE TABLE IF NOT EXISTS photo_devices (
    photo_id TEXT NOT NULL REFERENCES photos(id) ON DELETE CASCADE,
    device_id TEXT NOT NULL REFERENCES upload_devices(id),
    PRIMARY KEY (photo_id, device_id)
);
CREATE INDEX IF NOT EXISTS photo_devices_source ON photo_devices(device_id, photo_id);
CREATE TRIGGER IF NOT EXISTS prune_upload_device AFTER DELETE ON photo_devices
WHEN NOT EXISTS (SELECT 1 FROM photo_devices WHERE device_id=old.device_id)
BEGIN DELETE FROM upload_devices WHERE id=old.device_id AND alias IS NULL; END;
"""


class UploadDevice(BaseModel):
    id: str
    name: str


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
    has_thumbnail: bool
    devices: list[UploadDevice]
    content_id: str | None
    deduped: bool = False
    latitude: float | None = None
    longitude: float | None = None


class PhotoPage(BaseModel):
    items: list[PhotoOut]
    devices: list[UploadDevice]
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


class BackgroundLogs(QueueHandler):
    """控制台或日志文件写入过慢时，上传线程不等待日志队列。"""

    def __init__(self):
        super().__init__(queue.Queue(maxsize=4096))
        self.skipped = 0

    def prepare(self, record: logging.LogRecord) -> logging.LogRecord:
        # Uvicorn 的访问日志格式器需要原始参数。异常则预先格式化，避免队列保留请求栈。
        return super().prepare(record) if record.exc_info else copy(record)

    def enqueue(self, record: logging.LogRecord) -> None:
        try:
            if self.skipped:
                record.msg = f"日志队列已满，跳过 {self.skipped} 条日志。{record.msg}"
            self.queue.put_nowait(record)
            self.skipped = 0
        except queue.Full:
            self.skipped += 1


@contextmanager
def background_logs(logger: logging.Logger, *outputs: logging.Handler):
    if not outputs:
        yield
        return
    handler = BackgroundLogs()
    listener = QueueListener(handler.queue, *outputs, respect_handler_level=True)
    original = logger.handlers
    listener.start()
    logger.handlers = [handler]
    try:
        yield
    finally:
        logger.handlers = original
        handler.queue.join()
        listener.stop()
        handler.close()


@contextmanager
def configure_logging():
    root = data_root()
    root.mkdir(parents=True, exist_ok=True)
    formatter = logging.Formatter("%(asctime)s %(message)s", datefmt="%H:%M:%S")
    file_handler = RotatingFileHandler(root / "yunce.log", maxBytes=4 * 1024 * 1024, backupCount=3, encoding="utf-8")
    file_handler.setFormatter(formatter)
    stream_handler = logging.StreamHandler()
    stream_handler.setFormatter(formatter)
    log.setLevel(logging.INFO)
    log.propagate = False
    access = logging.getLogger("uvicorn.access")
    try:
        with background_logs(log, file_handler, stream_handler), background_logs(access, *access.handlers):
            yield
    finally:
        file_handler.close()
        stream_handler.close()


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
    # 单连接的临时汇总表随写事务提交或回滚，重启时从实际记录重建。
    connection.executescript("""
        CREATE TEMP TABLE counts AS
            SELECT count(*) AS total, count(*) FILTER (WHERE kind='live') AS live,
                   count(*) FILTER (WHERE NOT EXISTS (
                       SELECT 1 FROM photo_devices WHERE photo_id=photos.id
                   )) AS unassigned
            FROM photos WHERE user_id='local';
        CREATE TEMP TRIGGER count_insert AFTER INSERT ON photos WHEN new.user_id='local'
        BEGIN UPDATE counts SET total=total+1, live=live+(new.kind='live'), unassigned=unassigned+1; END;
        CREATE TEMP TRIGGER count_assigned AFTER INSERT ON photo_devices
        WHEN NOT EXISTS (SELECT 1 FROM photo_devices WHERE photo_id=new.photo_id AND device_id<>new.device_id)
        BEGIN UPDATE counts SET unassigned=unassigned-1; END;
        -- 在关联随照片级联删除之前，区分未知来源和已有设备的照片。
        CREATE TEMP TRIGGER count_delete BEFORE DELETE ON photos WHEN old.user_id='local'
        BEGIN UPDATE counts SET total=total-1, live=live-(old.kind='live'),
            unassigned=unassigned-(NOT EXISTS (SELECT 1 FROM photo_devices WHERE photo_id=old.id)); END;
    """)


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
        return iso(parsed)
    except (ValueError, OverflowError) as error:
        raise HTTPException(400, "拍摄时间格式不正确") from error


def content_digest(kind: str, image: bytes = b"", video: bytes = b"") -> str:
    hasher = hashlib.sha256()
    hasher.update(kind.encode())
    hasher.update(b"\0")
    hasher.update(image)
    hasher.update(b"\0")
    hasher.update(video)
    return hasher.hexdigest()


def fill_missing_metadata(
    row: sqlite3.Row, taken: str | None, latitude: float | None, longitude: float | None,
) -> sqlite3.Row:
    """在调用方的事务中补齐原片信息，保留首次上传时间和已有的拍摄信息。"""
    add_time = row["taken_at"] is None and taken is not None
    add_location = row["latitude"] is None and latitude is not None
    if not add_time and not add_location:
        return row
    if add_time:
        db().execute(
            "UPDATE photos SET taken_at = ?, sort_at = ? WHERE id = ? AND taken_at IS NULL",
            (taken, taken, row["id"]),
        )
    if add_location:
        db().execute(
            "UPDATE photos SET latitude = ?, longitude = ? WHERE id = ? AND latitude IS NULL",
            (latitude, longitude, row["id"]),
        )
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


def register_device(photo_id: str, device_id: str | None, device_name: str | None) -> None:
    """只在确认原件存在的事务中关联上传设备，不影响文件去重。"""
    if device_id is None and device_name is None:
        return
    identifier = (device_id or "").strip().lower()
    name = " ".join((device_name or "").split())
    if not re.fullmatch(r"[a-z0-9_-]{8,80}", identifier) or not name or len(name) > 128 or "\x00" in name:
        raise HTTPException(400, "上传设备信息不正确")
    db().execute("""
        INSERT INTO upload_devices(id, name) VALUES (?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name WHERE name<>excluded.name
    """, (identifier, name))
    db().execute("INSERT OR IGNORE INTO photo_devices(photo_id, device_id) VALUES (?, ?)", (photo_id, identifier))


def devices_for_photos(rows: list[sqlite3.Row], choices: list[UploadDevice]) -> dict[str, list[UploadDevice]]:
    """在读取这一页的锁内批量查询，避免每张照片分别查一次。"""
    groups: dict[str, list[UploadDevice]] = {row["id"]: [] for row in rows}
    if groups:
        slots = ",".join("?" for _ in groups)
        by_id = {item.id: item for item in choices}
        for photo_id, identifier in db().execute(f"""
            SELECT photo_id, device_id FROM photo_devices
            WHERE photo_id IN ({slots}) ORDER BY photo_id, device_id
        """, tuple(groups)):
            groups[photo_id].append(by_id[identifier])
    return groups


def library_devices(unassigned: int = 0) -> list[UploadDevice]:
    rows = db().execute("""
        SELECT d.id, coalesce(d.alias, d.name) AS label FROM upload_devices d WHERE EXISTS (
            SELECT 1 FROM photo_devices pd JOIN photos p ON p.id=pd.photo_id
            WHERE pd.device_id=d.id AND p.user_id=?
        ) ORDER BY label, d.id
    """, (LOCAL_USER_ID,)).fetchall()
    names = Counter(name.casefold() for _, name in rows)
    devices = []
    for identifier, name in rows:
        # 只有同名设备需要短码。名称可变，关联和筛选始终使用完整的安装标识。
        if names[name.casefold()] > 1 or name == "未知设备":
            length = 4
            while length < len(identifier) and any(
                other != identifier and label.casefold() == name.casefold() and other.startswith(identifier[:length])
                for other, label in rows
            ):
                length += 1
            name = f"{name} · {identifier[:length].upper()}"
        devices.append(UploadDevice(id=identifier, name=name))
    if unassigned > 0:
        devices.append(UploadDevice(id="unknown", name="未知设备"))
    return devices


def photo_out(row: sqlite3.Row, deduped: bool = False, *, devices: list[UploadDevice] | None = None) -> PhotoOut:
    if devices is None:
        devices = devices_for_photos([row], library_devices())[row["id"]]
    return PhotoOut(
        id=row["id"],
        devices=devices,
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
        has_thumbnail=bool(row["thumb_path"]),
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


def spool(upload: UploadFile | None, dest: Path, hasher, label: str) -> int:
    if upload is None:
        return 0

    try:
        size = 0
        with dest.open("wb") as handle:
            while chunk := upload.file.read(1024 * 1024):
                size += len(chunk)
                if size > MAX_BYTES:
                    raise HTTPException(413, f"{label}超过 64GB，已取消")
                handle.write(chunk)
                if hasher is not None:
                    hasher.update(chunk)
        if size == 0:
            dest.unlink(missing_ok=True)
        return size
    finally:
        upload.file.close()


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
    # 每个 PUT 在接收期间占用一个写线程。独立线程池按需创建线程，低核电脑也能接收 10 路。
    with configure_logging(), ThreadPoolExecutor(max_workers=32, thread_name_prefix="yunce-upload") as writers:
        init_db()
        print_banner()
        _app.state.upload_writers = writers
        maintenance = asyncio.create_task(maintain_uploads())
        try:
            yield
        finally:
            maintenance.cancel()
            await asyncio.gather(maintenance, return_exceptions=True)
            del _app.state.upload_writers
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
    device_id: str | None = None,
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
    if device_id == "unknown":
        clauses.append("NOT EXISTS (SELECT 1 FROM photo_devices pd WHERE pd.photo_id=photos.id)")
    elif device_id:
        clauses.append("EXISTS (SELECT 1 FROM photo_devices pd WHERE pd.photo_id=photos.id AND pd.device_id=?)")
        args.append(device_id.lower())
    if cursor:
        clauses.append("(sort_at, id) < (?, ?)")
        args.extend(cursor)
    query = f"""
        SELECT * FROM photos
        WHERE {' AND '.join(clauses)}
        ORDER BY sort_at DESC, id DESC
        LIMIT ?
    """
    args.append(limit + 1)
    with db_lock:
        rows = db().execute(query, args).fetchall()
        total, live_count, unassigned = db().execute("SELECT total, live, unassigned FROM counts").fetchone()
        devices = library_devices(unassigned)
        associations = devices_for_photos(rows[:limit], devices)
    extra = len(rows) > limit
    visible = rows[:limit]
    next_before = None
    if extra and visible:
        last = visible[-1]
        next_before = f"{last['sort_at']}|{last['id']}"
    return PhotoPage(
        items=[photo_out(row, devices=associations[row["id"]]) for row in visible],
        devices=devices,
        total=total,
        live_count=live_count,
        next_before=next_before,
    )


class DeviceRename(BaseModel):
    name: str


@app.put("/v1/devices/{device_id}")
def rename_device(device_id: str, body: DeviceRename):
    name = " ".join(body.name.split())
    if len(name) > 48 or "\x00" in name or name == "未知设备":
        raise HTTPException(400, "请填写有效的设备名称，最长 48 个字")
    with db_lock, db():
        updated = db().execute("""
            UPDATE upload_devices SET alias=? WHERE id=? AND EXISTS (
                SELECT 1 FROM photo_devices pd JOIN photos p ON p.id=pd.photo_id
                WHERE pd.device_id=upload_devices.id AND p.user_id=?
            )
        """, (name or None, device_id.lower(), LOCAL_USER_ID))
        if not updated.rowcount:
            raise HTTPException(404, "找不到这台上传设备")
        unassigned = db().execute("SELECT unassigned FROM counts").fetchone()[0]
        return {"devices": library_devices(unassigned)}


class UploadSource(BaseModel):
    device_id: str | None = None
    device_name: str | None = None


class DigestQuery(UploadSource):
    sha256: str
    taken_at: str | None = None
    latitude: float | None = None
    longitude: float | None = None


@app.post("/v1/photos/digest", response_model=PhotoOut)
def find_digest(body: DigestQuery):
    digest = body.sha256.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise HTTPException(400, "指纹不正确")
    taken = parse_taken_at(body.taken_at)
    latitude, longitude = parse_coordinates(body.latitude, body.longitude)
    with db_lock, db():
        existing = db().execute(
            "SELECT * FROM photos WHERE user_id = ? AND sha256 = ?",
            (LOCAL_USER_ID, digest),
        ).fetchone()
        if existing is None or not intact(existing):
            raise HTTPException(404, "云册里还没有完整的原片")
        existing = fill_missing_metadata(existing, taken, latitude, longitude)
        register_device(existing["id"], body.device_id, body.device_name)
        return photo_out(existing, deduped=True)


class UploadOpen(BaseModel):
    id: str
    sha256: str | None = None
    image: int = 0
    video: int = 0
    thumbnail: int = 0


class UploadFinish(UploadSource):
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


def upload_lock(upload_id: str):
    # 只在查找锁时串行，文件操作只互斥同一个会话。最后一个使用者退出后自动回收。
    with _upload_locks_guard:
        lock = _upload_locks.get(upload_id)
        if lock is None:
            lock = threading.Lock()
            _upload_locks[upload_id] = lock
        return lock


def upload_active(upload_id: str) -> bool:
    # 调用方持有本会话的锁。其他会话可能同时增删记录，不能遍历整个集合。
    return upload_id in finishing or any((upload_id, role) in upload_busy for role in UPLOAD_ROLES)


def check_upload_id(value: str) -> str:
    if not UPLOAD_ID.fullmatch(value or ""):
        raise HTTPException(400, "上传编号不正确")
    # Windows 下同名目录的大小写变体必须共用同一把锁和写入状态。
    return os.path.normcase(value)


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
    # Windows 需要可写句柄执行 fsync，且必须用二进制模式保留原片末尾的 0x1A。
    fd = os.open(path, os.O_RDWR | getattr(os, "O_BINARY", 0))
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sweep_uploads() -> None:
    # 仅清理协议创建的过期临时分片，保留未知文件和活跃会话。
    cutoff = time.time() - 7 * 86400
    for folder in upload_root().iterdir():
        if not UPLOAD_ID.fullmatch(folder.name) or folder.is_symlink() or not folder.is_dir():
            continue
        try:
            upload_id = check_upload_id(folder.name)
            with upload_lock(upload_id):
                if upload_active(upload_id):
                    continue
                if (folder / "meta.json").stat().st_mtime >= cutoff:
                    continue
                if "expected" not in read_upload_meta(folder):
                    continue
                for role in UPLOAD_ROLES:
                    upload_part(folder, role).unlink(missing_ok=True)
                (folder / "meta.json").unlink()
                folder.rmdir()
        except (OSError, ValueError):
            continue


async def maintain_uploads() -> None:
    while True:
        try:
            await asyncio.to_thread(sweep_uploads)
        except OSError:
            log.exception("清理过期临时上传时出错")
        await asyncio.sleep(86400)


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
    if upload_id in finishing or (upload_id, role) in upload_busy:
        return int(meta.get("received", {}).get(role, 0))
    return align_part(folder, meta, role)


@app.post("/v1/uploads")
def open_upload(body: UploadOpen):
    upload_id = check_upload_id(body.id)
    sizes = {"image": body.image, "video": body.video, "thumbnail": body.thumbnail}
    for size in sizes.values():
        if size < 0 or size > MAX_BYTES:
            raise HTTPException(413, "文件太大")
    digest = body.sha256
    if digest is not None and not re.fullmatch("[0-9a-f]{64}", digest):
        raise HTTPException(400, "指纹不正确")
    folder = upload_root() / upload_id
    with upload_lock(upload_id):
        if upload_id in finishing:
            raise HTTPException(503, "正在保存，请稍后再试")
        if (folder / "meta.json").exists():
            meta = read_upload_meta(folder)
            expected = {role: int(meta["expected"][role]) for role in UPLOAD_ROLES}
            if expected != sizes or meta.get("sha256") != digest:
                raise HTTPException(409, "文件与已有会话不一致")
            if meta.pop("sealed", None):
                write_upload_meta(folder, meta)
            else:
                (folder / "meta.json").touch()
            received = {role: noted_length(folder, meta, upload_id, role) for role in UPLOAD_ROLES}
        else:
            folder.mkdir(parents=True, exist_ok=True)
            meta = {"sha256": digest, "expected": sizes, "received": {role: 0 for role in UPLOAD_ROLES}}
            write_upload_meta(folder, meta)
            received = {role: 0 for role in UPLOAD_ROLES}
    return {"id": body.id, "image": received["image"], "video": received["video"], "thumbnail": received["thumbnail"]}


class UploadBuffer:
    """单个请求的接收缓冲。写线程只合并已经收到的数据，不等下一块。"""

    def __init__(self):
        self._loop = asyncio.get_running_loop()
        self._available = threading.Condition()
        self._space = asyncio.Event()
        self._waiting = False
        self._closed = False
        self._blocks: deque[bytes] = deque()
        self.queued = 0
        self.waits = 0
        self.wait_seconds = 0.0
        self.wait_started = 0.0

    async def put(self, block: bytes) -> bool:
        if len(block) > UPLOAD_BATCH_BYTES:
            for start in range(0, len(block), UPLOAD_BATCH_BYTES):
                if not await self.put(block[start:start + UPLOAD_BATCH_BYTES]):
                    return False
            return True
        while True:
            with self._available:
                if self._closed:
                    return False
                if self.queued + len(block) <= UPLOAD_BUFFER_BYTES and len(self._blocks) < UPLOAD_BUFFER_BLOCKS:
                    self._blocks.append(block)
                    self.queued += len(block)
                    if len(self._blocks) == 1:
                        self._available.notify()
                    return True
                self._space.clear()
                self._waiting = True
            self.waits += 1
            self.wait_started = time.perf_counter()
            await self._space.wait()
            self.wait_seconds += time.perf_counter() - self.wait_started
            self.wait_started = 0.0

    def _wake_reader(self) -> None:
        if self._waiting:
            self._waiting = False
            self._loop.call_soon_threadsafe(self._space.set)

    def take(self) -> bytes | None:
        with self._available:
            while not self._blocks:
                if self._closed:
                    return None
                self._available.wait()
            first = self._blocks.popleft()
            if not self._blocks:
                self.queued = 0
                self._wake_reader()
                return first
            batch = [first]
            size = len(first)
            while self._blocks and size + len(self._blocks[0]) <= UPLOAD_BATCH_BYTES:
                batch.append(self._blocks.popleft())
                size += len(batch[-1])
            self.queued -= size
            # 积压时一次腾出一段空间，避免每写一小块就让接收端反复暂停、唤醒。
            if self.queued <= UPLOAD_BUFFER_BYTES // 2 and len(self._blocks) <= UPLOAD_BUFFER_BLOCKS // 2:
                self._wake_reader()
        return batch[0] if len(batch) == 1 else b"".join(batch)

    def close(self, *, discard: bool = False) -> None:
        with self._available:
            self._closed = True
            if discard:
                self._blocks.clear()
                self.queued = 0
            self._wake_reader()
            self._available.notify()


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

    key = (upload_id, role)
    short = upload_id[:8]
    started = time.perf_counter()
    log.info("上传 %s %s 到达，要从 %s 收 %s 字节", short, role, start, length)
    got = written = committed = 0
    accepted = False
    buffer = UploadBuffer()
    loop = asyncio.get_running_loop()
    ready = loop.create_future()

    def spool():
        # 从核对断点到回滚、释放占用都由同一个写线程负责。事件循环不用等锁或读写磁盘。
        nonlocal written, committed
        folder = upload_root() / upload_id
        part = upload_part(folder, role)
        lock = upload_lock(upload_id)
        with lock:
            if not (folder / "meta.json").exists():
                raise HTTPException(404, "上传会话不存在")
            meta = read_upload_meta(folder)
            if total != int(meta["expected"][role]):
                raise HTTPException(409, "总长度和会话不一致")
            have = noted_length(folder, meta, upload_id, role)
            if start + length <= have:
                return {"received": have}
            if start != have or upload_id in finishing or key in upload_busy:
                return offset_conflict(have)
            committed = have
            upload_busy.add(key)

        def checkpoint(*, verify_size: bool = False) -> None:
            nonlocal committed
            size = have + written
            with lock:
                fresh = read_upload_meta(folder)
                if fresh.get("sealed"):
                    raise UploadSealed()
                if verify_size and part.stat().st_size != size:
                    raise HTTPException(500, "写入这一段失败")
                if committed != size:
                    commit_received(folder, fresh, role, size)
                    committed = size

        verified = False
        try:
            lock_wait = time.perf_counter() - started
            if lock_wait >= 0.2:
                log.info("上传 %s %s 等待写线程和核对断点 %.1f 秒", short, role, lock_wait)
            with part.open("ab") as output:
                loop.call_soon_threadsafe(ready.set_result, None)
                while (block := buffer.take()) is not None:
                    output.write(block)
                    written += len(block)
                    if have + written - committed >= COMMIT_EVERY:
                        output.flush()
                        checkpoint()
            # 文件关闭后在写线程核对长度、更新断点，避免磁盘操作阻塞其他连接。
            if accepted and written == got:
                checkpoint(verify_size=True)
                verified = True
        finally:
            try:
                if not verified:
                    truncate_part(folder, role, committed)
            finally:
                with lock:
                    upload_busy.discard(key)
                buffer.close(discard=True)

    spool_task = loop.run_in_executor(getattr(app.state, "upload_writers", None), spool)

    last_byte_at = time.perf_counter()

    async def beat() -> None:
        previous = 0
        sampled_at = started
        while True:
            await asyncio.sleep(1)
            now = time.perf_counter()
            read = got
            rate = (read - previous) / (now - sampled_at)
            waited = buffer.wait_seconds
            if buffer.wait_started:
                waited += now - buffer.wait_started
            status = ""
            if read == previous:
                if not ready.done():
                    why = "等待写线程和核对断点"
                elif buffer.wait_started:
                    why = "等待写盘腾出缓冲空间"
                elif read >= length and written < read:
                    why = "正文已收完，还在写盘"
                elif spool_task.done():
                    why = "写入已结束，准备回复"
                else:
                    why = "网络没有新数据进来"
                status = f"，已停留 {now - last_byte_at:.1f} 秒（{why}）"
            log.info(
                "上传 %s %s 接收 %.0f B/s，已读 %s / %s，已写 %s，缓冲 %s 字节，累计等写盘 %s 次 %.0f 毫秒%s",
                short, role, rate, read, length, written, buffer.queued, buffer.waits, waited * 1000, status,
            )
            previous = read
            sampled_at = now

    beat_task = asyncio.create_task(beat())
    try:
        # 同一段重发、偏移冲突或会话异常会直接返回，不读取请求体。
        await asyncio.wait((ready, spool_task), return_when=asyncio.FIRST_COMPLETED)
        if spool_task.done():
            return spool_task.result()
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
            if not await buffer.put(block):
                break
        network_at = time.perf_counter()
        # 仅断线和超时允许保留不足声明长度的尾段，正常结束必须收足。
        accepted = got == length or timed_out or disconnected
        buffer.close()
        # 请求取消不能取消线程的任务包装，否则可能在写线程退出前释放上传会话。
        await asyncio.shield(spool_task)
        log.info(
            "上传 %s %s 正文 %s/%s 字节，接收 %.3f 秒，其中等写盘 %s 次 %.0f 毫秒，写盘收尾 %.3f 秒",
            short, role, got, length, network_at - started, buffer.waits, buffer.wait_seconds * 1000,
            time.perf_counter() - network_at,
        )
        if not accepted or written != got:
            log.info("上传 %s %s 没收全，停在 %s", short, role, committed)
            return partial_received(committed)
        final = committed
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
        log.info("上传 %s %s 回复收到 %s，总耗时 %.3f 秒", short, role, final, time.perf_counter() - started)
        return {"received": final}
    except (Exception, asyncio.CancelledError) as exc:
        buffer.close(discard=True)
        try:
            await asyncio.shield(spool_task)
        except Exception:
            # 保留触发清理的原始异常。
            pass
        if isinstance(exc, UploadSealed):
            log.info("上传 %s %s 会话已经封上，停在已写 %s / %s", short, role, written, length)
            return offset_conflict(committed)
        if isinstance(exc, (HTTPException, asyncio.CancelledError)):
            log.info("上传 %s %s 中止，已读 %s / %s，已写 %s，断点 %s", short, role, got, length, written, committed)
        else:
            log.exception("上传 %s %s 失败，已读 %s / %s，已写 %s", short, role, got, length, written)
        raise
    finally:
        beat_task.cancel()
        await asyncio.gather(beat_task, return_exceptions=True)


def intact(row: sqlite3.Row) -> bool:
    """只检查原片，不因预览缺失要求重传大文件。"""
    required = {"image": ("image",), "video": ("video",), "live": ("image", "video")}
    try:
        size = 0
        for role in required[row["kind"]]:
            length = resolve_stored(row[f"{role}_path"]).stat().st_size
            if length <= 0:
                return False
            size += length
        if row["thumb_path"]:
            try:
                size += resolve_stored(row["thumb_path"]).stat().st_size
            except (HTTPException, OSError):
                return True
        return size == row["byte_size"]
    except (HTTPException, OSError):
        return False


def remove_assets(row: sqlite3.Row) -> None:
    # 仅删除该记录的已知文件。缺失原片不应阻止清理剩余文件。
    for column in ("image_path", "video_path", "thumb_path"):
        if not row[column]:
            continue
        try:
            path = resolve_stored(row[column])
            path.unlink(missing_ok=True)
        except (HTTPException, OSError):
            continue
        try:
            path.parent.rmdir()
        except OSError:
            pass


def publish(body: UploadFinish, paths: dict[str, Path], digest: str, response: Response) -> tuple[PhotoOut, bool]:
    kind = body.kind
    image_path, video_path, thumb_path = (paths[k] for k in UPLOAD_ROLES)
    image_size, video_size, thumb_size = (paths[k].stat().st_size if paths[k].is_file() else 0 for k in UPLOAD_ROLES)
    image_name = display_name(body.image_filename)
    video_name = display_name(body.video_filename)
    if (kind == "image" and video_size) or (kind == "video" and image_size):
        raise HTTPException(400, "文件与媒体类型不一致")
    width, height = (max(0, min(n, 200_000)) for n in (body.width, body.height))
    duration = body.duration
    taken = parse_taken_at(body.taken_at)
    latitude, longitude = parse_coordinates(body.latitude, body.longitude)
    content = blank(body.content_id)
    if content:
        content = content[:128]
    photo_id = image_path.parent.name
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
    with db_lock:
        existing = db().execute("SELECT * FROM photos WHERE user_id=? AND sha256=?",
                                (LOCAL_USER_ID, digest)).fetchone()
        with db():
            if existing is None:
                columns = ", ".join(record)
                params = ", ".join(":" + key for key in record)
                db().execute(f"INSERT INTO photos ({columns}) VALUES ({params})", record)
            else:
                existing = fill_missing_metadata(existing, taken, latitude, longitude)
                if intact(existing):
                    register_device(existing["id"], body.device_id, body.device_name)
                    response.status_code = 200
                    return photo_out(existing, deduped=True), False
                # 修复缺失文件时沿用原 ID，成功提交后再清理旧路径。
                record["id"] = existing["id"]
                db().execute("""
                    UPDATE photos SET image_path=:image_path, video_path=:video_path,
                    thumb_path=:thumb_path, byte_size=:byte_size WHERE id=:id
                """, record)
            register_device(record["id"], body.device_id, body.device_name)
            row = db().execute("SELECT * FROM photos WHERE id=?", (record["id"],)).fetchone()
            result = photo_out(row, deduped=existing is not None)
    if existing is not None:
        remove_assets(existing)
    response.status_code = 201 if existing is None else 200
    return result, True


def stage_part(source: Path, dest: Path) -> None:
    # 同一文件系统用硬链接原子发布，直至数据库提交后才移除续传入口。
    try:
        os.link(source, dest)
    except OSError:
        shutil.copyfile(source, dest)
        sync_file(dest)


@app.post("/v1/uploads/{upload_id}/complete", response_model=PhotoOut)
def finish_upload(upload_id: str, body: UploadFinish, response: Response):
    upload_id = check_upload_id(upload_id)
    folder = upload_root() / upload_id
    kind = body.kind
    if kind not in {"image", "live", "video"}:
        raise HTTPException(400, "类型不正确")
    duration = body.duration
    if duration is not None and not 0 <= duration <= 24 * 3600:
        raise HTTPException(400, "时长不正确")
    parse_taken_at(body.taken_at)
    parse_coordinates(body.latitude, body.longitude)
    with upload_lock(upload_id):
        if upload_active(upload_id):
            raise HTTPException(409, "仍在处理该上传")
        if not (folder / "meta.json").exists():
            raise HTTPException(404, "上传会话不存在")
        meta = read_upload_meta(folder)
        received = {role: align_part(folder, meta, role) for role in UPLOAD_ROLES}
        if received != meta["expected"]:
            raise HTTPException(409, "还有数据没传完")
        if kind in ("image", "live") and not received["image"]:
            raise HTTPException(400, "缺少照片文件")
        if kind in ("video", "live") and not received["video"]:
            raise HTTPException(400, "缺少视频文件")
        finishing.add(upload_id)

    photo_dir = data_root() / "blobs" / LOCAL_USER_ID / str(uuid.uuid4())
    published = False
    try:
        hasher = hashlib.sha256(kind.encode())
        for role in ("image", "video"):
            hasher.update(b"\0")
            if received[role]:
                part = upload_part(folder, role)
                sync_file(part)
                hash_file(part, hasher)
        digest = hasher.hexdigest()
        if meta.get("sha256") and digest != meta["sha256"]:
            raise HTTPException(409, "原片校验失败，请重新上传")
        paths = {
            "image": photo_dir / ("image." + extension(body.image_filename, "jpg")),
            "video": photo_dir / ("video." + extension(body.video_filename, "mov")),
            "thumbnail": photo_dir / "thumb.jpg",
        }
        photo_dir.mkdir(parents=True)
        for role, dest in paths.items():
            if received[role]:
                stage_part(upload_part(folder, role), dest)
        result, published = publish(body, paths, digest, response)
        with upload_lock(upload_id):
            shutil.rmtree(folder, ignore_errors=True)
        return result
    finally:
        if not published:
            shutil.rmtree(photo_dir, ignore_errors=True)
        with upload_lock(upload_id):
            finishing.discard(upload_id)


@app.delete("/v1/uploads/{upload_id}", status_code=204)
def cancel_upload(upload_id: str):
    upload_id = check_upload_id(upload_id)
    folder = upload_root() / upload_id
    with upload_lock(upload_id):
        if upload_active(upload_id):
            raise HTTPException(409, "文件仍在写入")
        shutil.rmtree(folder, ignore_errors=True)
    return Response(status_code=204)


@app.post("/v1/photos", response_model=PhotoOut)
def create_photo(
    response: Response,
    kind: str = Form(...),
    device_id: str | None = Form(None),
    device_name: str | None = Form(None),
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
    if duration is not None and not 0 <= duration <= 24 * 3600:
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
        image_size = spool(image, image_path, hasher, "静图")
        hasher.update(b"\0")
        video_path = photo_dir / f"video.{extension(video_name, 'mov')}"
        video_size = spool(video, video_path, hasher, "视频")
        thumb_path = photo_dir / "thumb.jpg"
        spool(thumbnail, thumb_path, None, "预览")

        if kind == "live" and (image_size == 0 or video_size == 0):
            raise HTTPException(400, "实况图需要同时上传静图和配套视频")
        if kind == "image" and image_size == 0:
            raise HTTPException(400, "缺少照片文件")
        if kind == "video" and video_size == 0:
            raise HTTPException(400, "缺少视频文件")

        digest = hasher.hexdigest()
        body = UploadFinish(
            kind=kind, width=width, height=height, duration=duration, taken_at=taken,
            device_id=device_id, device_name=device_name,
            latitude=latitude, longitude=longitude, content_id=content,
            image_filename=image_name, video_filename=video_name,
            image_type=image_type, video_type=video_type,
        )
        paths = {"image": image_path, "video": video_path, "thumbnail": thumb_path}
        result, created = publish(body, paths, digest, response)
        return result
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
    row = owned_photo(photo_id)
    with db_lock:
        return photo_out(row)


def send_role(row: sqlite3.Row, role: str) -> FileResponse:
    column = {"image": "image_path", "video": "video_path", "thumbnail": "thumb_path"}[role]
    filename_column = {"image": "image_filename", "video": "video_filename", "thumbnail": None}[role]
    type_column = {"image": "image_type", "video": "video_type", "thumbnail": None}[role]
    path = resolve_stored(row[column])
    filename = "thumb.jpg"
    if filename_column:
        filename = row[filename_column] or path.name
    media = "video/quicktime" if role == "video" else "image/jpeg"
    if role == "thumbnail":
        with path.open("rb") as stream:
            head = stream.read(12)
        if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
            media, filename = "image/webp", "thumb.webp"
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
    with db_lock, db():
        row = db().execute("SELECT * FROM photos WHERE id=? AND user_id=?", (photo_id, LOCAL_USER_ID)).fetchone()
        if row is None:
            raise HTTPException(404, "找不到这张照片")
        db().execute("DELETE FROM photos WHERE id = ? AND user_id = ?", (photo_id, LOCAL_USER_ID))
    remove_assets(row)
    return Response(status_code=204)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=service_port())
