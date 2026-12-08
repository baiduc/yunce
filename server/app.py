"""云册服务器。

实况图按两个原文件保存：静图 + 配套视频。这里不做转码，
这样 iPhone 才能用同一对文件重新合成可播放的实况图。
"""

from __future__ import annotations

import hashlib
import hmac
import logging
import os
import re
import secrets
import shutil
import socket
import sqlite3
import sys
import threading
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from html import escape
from pathlib import Path

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Response, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from pydantic import BaseModel

log = logging.getLogger("yunce")
db_lock = threading.Lock()
conn: sqlite3.Connection | None = None
dummy_password_hash = ""
MAX_BYTES = 4 * 1024 * 1024 * 1024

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
    video_type TEXT
);

CREATE UNIQUE INDEX IF NOT EXISTS photos_user_sha ON photos(user_id, sha256);
CREATE INDEX IF NOT EXISTS photos_user_sort ON photos(user_id, sort_at DESC, id DESC);
"""


class AccountOut(BaseModel):
    id: str
    email: str
    name: str


class AuthOut(BaseModel):
    token: str
    account: AccountOut


class RegisterIn(BaseModel):
    email: str
    password: str
    name: str = ""


class LoginIn(BaseModel):
    email: str
    password: str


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


class PhotoPage(BaseModel):
    items: list[PhotoOut]
    total: int
    live_count: int
    next_before: str | None


def data_root() -> Path:
    return Path(os.environ.get("YUNCE_DATA", Path(__file__).resolve().parent / "data"))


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


def hash_password(password: str) -> str:
    salt = secrets.token_hex(16)
    iterations = 200_000
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt.encode(), iterations)
    return f"pbkdf2_sha256${iterations}${salt}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    try:
        _algo, iterations, salt, expected = stored.split("$", 3)
        digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt.encode(), int(iterations))
        return hmac.compare_digest(digest.hex(), expected)
    except (ValueError, TypeError):
        return False


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def db() -> sqlite3.Connection:
    if conn is None:
        raise RuntimeError("database is not ready")
    return conn


def init_db() -> None:
    global conn, dummy_password_hash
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
    dummy_password_hash = hash_password("yunce-placeholder")


def close_db() -> None:
    global conn
    if conn is not None:
        conn.close()
        conn = None


def normalize_email(email: str) -> str:
    return email.strip().lower()


def validate_email(email: str) -> str:
    cleaned = normalize_email(email)
    if "@" not in cleaned or cleaned.startswith("@") or cleaned.endswith("@") or len(cleaned) > 200:
        raise HTTPException(400, "邮箱格式不正确")
    return cleaned


def validate_password(password: str) -> None:
    if len(password) < 6 or len(password) > 200:
        raise HTTPException(400, "密码至少 6 位")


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


def current_user(authorization: str | None = Header(default=None)) -> dict:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(401, "请先登录")
    token = authorization.split(" ", 1)[1].strip()
    if not token:
        raise HTTPException(401, "请先登录")
    with db_lock:
        row = db().execute(
            """
            SELECT users.id, users.email, users.name
            FROM sessions
            JOIN users ON users.id = sessions.user_id
            WHERE sessions.token_hash = ?
            """,
            (hash_token(token),),
        ).fetchone()
    if row is None:
        raise HTTPException(401, "登录已失效，请重新登录")
    return {"id": row["id"], "email": row["email"], "name": row["name"]}


def issue_token(user_id: str) -> str:
    token = secrets.token_urlsafe(32)
    with db_lock:
        db().execute(
            "INSERT INTO sessions (token_hash, user_id, created_at) VALUES (?, ?, ?)",
            (hash_token(token), user_id, now()),
        )
        db().commit()
    return token


def account_from(user: dict) -> AccountOut:
    return AccountOut(id=user["id"], email=user["email"], name=user["name"])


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


def lan_urls(port: int) -> list[str]:
    found: set[str] = set()
    try:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.connect(("8.8.8.8", 80))
        found.add(probe.getsockname()[0])
        probe.close()
    except OSError:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            found.add(info[4][0])
    except OSError:
        pass
    addresses = sorted(ip for ip in found if ip and not ip.startswith("127."))
    if not addresses:
        addresses = ["这台电脑的局域网IP"]
    return [f"http://{ip}:{port}" for ip in addresses]


def print_banner() -> None:
    if os.environ.get("YUNCE_QUIET") == "1":
        return
    port = service_port()
    lines = "\n".join(f"  {url}" for url in lan_urls(port))
    print(
        "\n云册服务器已启动\n"
        "在 iPhone 的云册里填写下面的地址：\n"
        f"{lines}\n"
        "手机和电脑要在同一个 Wi-Fi。不要填 localhost。\n"
        "如果 Windows 弹出防火墙提示，请允许专用网络访问。\n",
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
    port = service_port()
    items = "".join(f"<li><code>{escape(url)}</code></li>" for url in lan_urls(port))
    page = f"""<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>云册</title>
<body style="margin:0;background:#12110f;color:#f4f1e8;font:16px/1.6 -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif">
<main style="max-width:640px;margin:0 auto;padding:64px 24px">
  <p style="letter-spacing:.2em;color:#ff6b3d;font-size:13px">YUNCE</p>
  <h1 style="font-weight:560;font-size:44px;margin:8px 0 12px">云册服务器正在运行</h1>
  <p style="color:#b7b1a6">在 iPhone 上打开云册，把服务器地址填成下面任意一条。手机和电脑需要在同一个 Wi-Fi，不要使用 localhost。</p>
  <ul style="padding-left:18px">{items}</ul>
</main>
</body>
</html>"""
    return HTMLResponse(page)


@app.get("/favicon.ico", include_in_schema=False)
def favicon():
    return Response(status_code=204)


@app.get("/v1/health")
def health():
    return {"ok": True, "service": "yunce"}


@app.post("/v1/auth/register", response_model=AuthOut)
def register(body: RegisterIn):
    email = validate_email(body.email)
    validate_password(body.password)
    name = body.name.strip()[:40] or email.split("@", 1)[0][:40] or "云册用户"
    user_id = str(uuid.uuid4())
    created = now()
    try:
        with db_lock:
            db().execute(
                "INSERT INTO users (id, email, name, password_hash, created_at) VALUES (?, ?, ?, ?, ?)",
                (user_id, email, name, hash_password(body.password), created),
            )
            db().commit()
    except sqlite3.IntegrityError as error:
        raise HTTPException(400, "这个邮箱已经注册") from error
    token = issue_token(user_id)
    return AuthOut(token=token, account=AccountOut(id=user_id, email=email, name=name))


@app.post("/v1/auth/login", response_model=AuthOut)
def login(body: LoginIn):
    email = validate_email(body.email)
    validate_password(body.password)
    with db_lock:
        row = db().execute("SELECT * FROM users WHERE email = ?", (email,)).fetchone()
    stored = row["password_hash"] if row is not None else dummy_password_hash
    if row is None or not verify_password(body.password, stored):
        raise HTTPException(401, "邮箱或密码不对")
    token = issue_token(row["id"])
    return AuthOut(token=token, account=AccountOut(id=row["id"], email=row["email"], name=row["name"]))


@app.get("/v1/me", response_model=AccountOut)
def me(user: dict = Depends(current_user)):
    return account_from(user)


@app.get("/v1/photos", response_model=PhotoPage)
def list_photos(
    kind: str | None = None,
    before: str | None = None,
    limit: int = 40,
    user: dict = Depends(current_user),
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
    args: list[object] = [user["id"]]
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
        total = db().execute("SELECT COUNT(*) AS n FROM photos WHERE user_id = ?", (user["id"],)).fetchone()["n"]
        live_count = db().execute(
            "SELECT COUNT(*) AS n FROM photos WHERE user_id = ? AND kind = 'live'",
            (user["id"],),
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


@app.post("/v1/photos", response_model=PhotoOut)
async def create_photo(
    response: Response,
    kind: str = Form(...),
    width: int = Form(0),
    height: int = Form(0),
    duration: float | None = Form(None),
    taken_at: str | None = Form(None),
    content_id: str | None = Form(None),
    image_filename: str | None = Form(None),
    video_filename: str | None = Form(None),
    image_type: str | None = Form(None),
    video_type: str | None = Form(None),
    image: UploadFile | None = File(None),
    video: UploadFile | None = File(None),
    thumbnail: UploadFile | None = File(None),
    user: dict = Depends(current_user),
):
    if kind not in {"image", "live", "video"}:
        raise HTTPException(400, "类型不正确")
    width = max(0, min(width, 200_000))
    height = max(0, min(height, 200_000))
    if duration is not None and (duration < 0 or duration > 24 * 3600):
        raise HTTPException(400, "时长不正确")
    taken = parse_taken_at(taken_at)
    content = blank(content_id)
    if content:
        content = content[:128]
    image_name = display_name(image_filename)
    video_name = display_name(video_filename)

    photo_id = str(uuid.uuid4())
    photo_dir = data_root() / "blobs" / user["id"] / photo_id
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
            "user_id": user["id"],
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
        }
        try:
            with db_lock:
                db().execute(
                    """
                    INSERT INTO photos (
                        id, user_id, kind, width, height, duration, taken_at, created_at, sort_at,
                        byte_size, sha256, content_id, image_path, video_path, thumb_path,
                        image_filename, video_filename, image_type, video_type
                    ) VALUES (
                        :id, :user_id, :kind, :width, :height, :duration, :taken_at, :created_at, :sort_at,
                        :byte_size, :sha256, :content_id, :image_path, :video_path, :thumb_path,
                        :image_filename, :video_filename, :image_type, :video_type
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
                deduped=False,
            )
        except sqlite3.IntegrityError:
            with db_lock:
                db().rollback()
                existing = db().execute(
                    "SELECT * FROM photos WHERE user_id = ? AND sha256 = ?",
                    (user["id"], digest),
                ).fetchone()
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


def owned_photo(photo_id: str, user_id: str) -> sqlite3.Row:
    with db_lock:
        row = db().execute(
            "SELECT * FROM photos WHERE id = ? AND user_id = ?",
            (photo_id, user_id),
        ).fetchone()
    if row is None:
        raise HTTPException(404, "找不到这张照片")
    return row


@app.get("/v1/photos/{photo_id}", response_model=PhotoOut)
def get_photo(photo_id: str, user: dict = Depends(current_user)):
    return photo_out(owned_photo(photo_id, user["id"]))


def send_role(row: sqlite3.Row, role: str) -> FileResponse:
    column = {"image": "image_path", "video": "video_path", "thumbnail": "thumb_path"}[role]
    filename_column = {"image": "image_filename", "video": "video_filename", "thumbnail": None}[role]
    type_column = {"image": "image_type", "video": "video_type", "thumbnail": None}[role]
    path = resolve_stored(row[column])
    filename = "thumb.jpg"
    if filename_column:
        filename = row[filename_column] or path.name
    media = "image/jpeg"
    if type_column and row[type_column]:
        media = row[type_column]
    return FileResponse(path, media_type=media, filename=filename, content_disposition_type="inline")


@app.get("/v1/photos/{photo_id}/image")
def get_image(photo_id: str, user: dict = Depends(current_user)):
    row = owned_photo(photo_id, user["id"])
    if not row["image_path"]:
        raise HTTPException(404, "没有静图")
    return send_role(row, "image")


@app.get("/v1/photos/{photo_id}/video")
def get_video(photo_id: str, user: dict = Depends(current_user)):
    row = owned_photo(photo_id, user["id"])
    if not row["video_path"]:
        raise HTTPException(404, "没有视频")
    return send_role(row, "video")


@app.get("/v1/photos/{photo_id}/thumbnail")
def get_thumbnail(photo_id: str, user: dict = Depends(current_user)):
    row = owned_photo(photo_id, user["id"])
    if not row["thumb_path"]:
        raise HTTPException(404, "没有预览")
    return send_role(row, "thumbnail")


@app.delete("/v1/photos/{photo_id}", status_code=204)
def delete_photo(photo_id: str, user: dict = Depends(current_user)):
    row = owned_photo(photo_id, user["id"])
    directory = None
    for key in ("image_path", "video_path", "thumb_path"):
        if row[key]:
            directory = resolve_stored(row[key]).parent
            break
    if directory is not None and directory.exists():
        shutil.rmtree(directory)
    with db_lock:
        db().execute("DELETE FROM photos WHERE id = ? AND user_id = ?", (photo_id, user["id"]))
        db().commit()
    return Response(status_code=204)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=service_port())
