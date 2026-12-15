"""云册服务器冒烟测试。在 server 目录运行：python smoke_test.py"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

JPEG = base64.b64decode(
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
)


def remove_tree(path: str) -> None:
    for _ in range(12):
        try:
            shutil.rmtree(path)
            return
        except OSError:
            time.sleep(0.2)


def check_upload_resume(client, yunce) -> None:
    from starlette.requests import Request

    # 模拟同一 PUT 传到一半后既不发数据、也不断开，断点不在 4 MiB 边界。
    prefix = b"video-prefix" * 8192
    body = prefix + bytes(range(256)) * 24576
    session = "resume-test"
    spec = {"id": session, "video": len(body)}
    path = f"/v1/uploads/{session}/video"
    assert client.post("/v1/uploads", json=spec).json()["video"] == 0

    async def interrupted_request(start, end, *, disconnect):
        async def messages():
            yield {"type": "http.request", "body": body[start:end], "more_body": True}
            if disconnect:
                yield {"type": "http.disconnect"}
            else:
                await asyncio.Event().wait()

        headers = [(b"content-range", f"bytes {start}-{len(body)-1}/{len(body)}".encode())]
        request = Request({"type": "http", "headers": headers}, receive=messages().__anext__)
        return await asyncio.wait_for(yunce.append_upload(session, "video", request), timeout=5)

    with patch.object(yunce, "UPLOAD_IDLE_SECONDS", 0.1):
        timeout = asyncio.run(interrupted_request(0, len(prefix), disconnect=False))
    assert timeout.status_code == 408 and timeout.headers["connection"] == "close"
    assert json.loads(timeout.body)["received"] == len(prefix)
    assert (session, "video") not in yunce.upload_busy

    offset = client.post("/v1/uploads", json=spec).json()["video"]
    assert offset == len(prefix)
    second = offset + 12345
    asyncio.run(interrupted_request(offset, second, disconnect=True))
    assert (session, "video") not in yunce.upload_busy
    offset = client.post("/v1/uploads", json=spec).json()["video"]
    assert offset == second
    headers = {"Content-Range": f"bytes {offset}-{len(body)-1}/{len(body)}"}
    result = client.put(path, content=body[offset:], headers=headers)
    assert result.status_code == 200 and result.json()["received"] == len(body)
    done = client.post(f"/v1/uploads/{session}/complete", json={"kind": "video", "video_filename": "test.mov"})
    assert done.status_code == 201, done.text
    photo_id = done.json()["id"]
    assert client.get(f"/v1/photos/{photo_id}/video").content == body
    assert client.delete(f"/v1/photos/{photo_id}").status_code == 204


def main() -> None:
    assert JPEG.startswith(b"\xff\xd8")
    temp = tempfile.mkdtemp(prefix="yunce-test-")
    os.environ["YUNCE_DATA"] = temp
    os.environ["YUNCE_QUIET"] = "1"
    os.chdir(ROOT)
    import app as yunce
    from fastapi.testclient import TestClient

    try:
        with TestClient(yunce.app) as client:
            health = client.get("/v1/health")
            assert health.status_code == 200 and health.json()["ok"] is True
            assert health.json()["service"] == "yunce"
            connect = client.get("/v1/connect")
            assert connect.status_code == 200, connect.text
            connect_body = connect.json()
            assert connect_body["service"] == "yunce"
            assert isinstance(connect_body["urls"], list)
            assert all(not url.startswith("http://127.") for url in connect_body["urls"])
            page = client.get("/")
            assert page.status_code == 200 and "二维码" in page.text and "<svg" in page.text
            for url in connect_body["urls"]:
                assert url in page.text

            open_library = client.get("/v1/photos")
            assert open_library.status_code == 200 and open_library.json()["total"] == 0

            image = client.post(
                "/v1/photos",
                data={
                    "kind": "image",
                    "width": "12",
                    "height": "8",
                    "image_filename": "../../evil.jpg",
                    "image_type": "image/jpeg",
                },
                files={
                    "image": ("evil.jpg", JPEG, "image/jpeg"),
                    "thumbnail": ("thumb.jpg", JPEG, "image/jpeg"),
                },
            )
            assert image.status_code == 201, image.text
            image_id = image.json()["id"]
            assert image.json()["image_filename"] == "evil.jpg"
            assert image.json()["deduped"] is False
            assert image.json()["latitude"] is None
            assert image.json()["longitude"] is None
            assert not (Path(temp) / "evil.jpg").exists()

            known = yunce.content_digest("image", JPEG)
            found = client.post("/v1/photos/digest", json={"sha256": known})
            assert found.status_code == 200, found.text
            assert found.json()["deduped"] is True
            assert found.json()["id"] == image_id
            missing = client.post("/v1/photos/digest", json={"sha256": "a" * 64})
            assert missing.status_code == 404, missing.text
            bad = client.post("/v1/photos/digest", json={"sha256": "nope"})
            assert bad.status_code == 400, bad.text

            again = client.post(
                "/v1/photos",
                data={"kind": "image", "width": "12", "height": "8", "image_filename": "evil.jpg"},
                files={"image": ("evil.jpg", JPEG, "image/jpeg")},
            )
            assert again.status_code == 200, again.text
            assert again.json()["deduped"] is True
            assert again.json()["id"] == image_id

            located = client.post(
                "/v1/photos",
                data={
                    "kind": "image",
                    "width": "12",
                    "height": "8",
                    "image_filename": "evil.jpg",
                    "latitude": "31.2304",
                    "longitude": "121.4737",
                },
                files={"image": ("evil.jpg", JPEG, "image/jpeg")},
            )
            assert located.status_code == 200, located.text
            assert located.json()["deduped"] is True
            assert located.json()["id"] == image_id
            assert abs(located.json()["latitude"] - 31.2304) < 1e-6
            assert abs(located.json()["longitude"] - 121.4737) < 1e-6

            missing_longitude = client.post(
                "/v1/photos",
                data={"kind": "image", "latitude": "31.2", "image_filename": "half.jpg"},
                files={"image": ("half.jpg", JPEG, "image/jpeg")},
            )
            assert missing_longitude.status_code == 400, missing_longitude.text

            out_of_range = client.post(
                "/v1/photos",
                data={
                    "kind": "image",
                    "latitude": "100",
                    "longitude": "10",
                    "image_filename": "bad.jpg",
                },
                files={"image": ("bad.jpg", JPEG, "image/jpeg")},
            )
            assert out_of_range.status_code == 400, out_of_range.text

            missing_video = client.post(
                "/v1/photos",
                data={"kind": "live", "image_filename": "IMG.HEIC"},
                files={"image": ("IMG.HEIC", b"still-bytes", "image/heic")},
            )
            assert missing_video.status_code == 400

            live = client.post(
                "/v1/photos",
                data={
                    "kind": "live",
                    "width": "4032",
                    "height": "3024",
                    "duration": "2.8",
                    "taken_at": "2026-05-01T08:09:10Z",
                    "content_id": "LIVE-CONTENT-ID",
                    "image_filename": "IMG_0001.HEIC",
                    "video_filename": "IMG_0001.MOV",
                    "image_type": "image/heic",
                    "video_type": "video/quicktime",
                },
                files={
                    "image": ("IMG_0001.HEIC", b"heic-bytes-original", "image/heic"),
                    "video": ("IMG_0001.MOV", b"mov-bytes-original", "video/quicktime"),
                    "thumbnail": ("thumb.jpg", JPEG, "image/jpeg"),
                },
            )
            assert live.status_code == 201, live.text
            live_body = live.json()
            assert live_body["kind"] == "live"
            assert live_body["has_image"] and live_body["has_video"]
            assert live_body["content_id"] == "LIVE-CONTENT-ID"
            live_id = live_body["id"]

            still = client.get(f"/v1/photos/{live_id}/image")
            movie = client.get(f"/v1/photos/{live_id}/video")
            assert still.status_code == 200 and still.content == b"heic-bytes-original"
            assert movie.status_code == 200 and movie.content == b"mov-bytes-original"
            assert "IMG_0001.HEIC" in still.headers.get("content-disposition", "")

            listed = client.get("/v1/photos")
            assert listed.status_code == 200
            body = listed.json()
            assert body["total"] == 2
            assert body["live_count"] == 1
            stored = next(item for item in body["items"] if item["id"] == image_id)
            assert abs(stored["latitude"] - 31.2304) < 1e-6
            assert abs(stored["longitude"] - 121.4737) < 1e-6
            assert [item["kind"] for item in body["items"]] == ["image", "live"]

            only_live = client.get("/v1/photos?kind=live")
            assert [item["id"] for item in only_live.json()["items"]] == [live_id]

            page1 = client.get("/v1/photos?limit=1").json()
            assert len(page1["items"]) == 1 and page1["next_before"]
            page2 = client.get("/v1/photos", params={"limit": 1, "before": page1["next_before"]}).json()
            assert len(page2["items"]) == 1
            assert page2["items"][0]["id"] != page1["items"][0]["id"]
            assert page2["next_before"] is None

            removed = client.delete(f"/v1/photos/{live_id}")
            assert removed.status_code == 204
            assert client.get(f"/v1/photos/{live_id}/image").status_code == 404
            assert client.get("/v1/photos").json()["live_count"] == 0

            check_upload_resume(client, yunce)
            blobs = Path(temp) / "blobs"
            for path in blobs.rglob("*"):
                assert path.resolve().is_relative_to((Path(temp) / "blobs").resolve())
    finally:
        yunce.close_db()
        remove_tree(temp)
    print("云册服务器测试通过")


if __name__ == "__main__":
    main()
