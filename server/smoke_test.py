"""云册服务器冒烟测试。在 server 目录运行：python smoke_test.py"""

from __future__ import annotations

import base64
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path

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
            page = client.get("/")
            assert page.status_code == 200 and "云册" in page.text

            denied = client.get("/v1/photos")
            assert denied.status_code == 401

            short = client.post("/v1/auth/register", json={"email": "a@b.com", "password": "123", "name": "甲"})
            assert short.status_code == 400

            first = client.post(
                "/v1/auth/register",
                json={"email": "A@Example.com", "password": "secret1", "name": "甲"},
            )
            assert first.status_code == 200, first.text
            token = first.json()["token"]
            assert first.json()["account"]["email"] == "a@example.com"
            headers = {"Authorization": f"Bearer {token}"}

            duplicate = client.post(
                "/v1/auth/register",
                json={"email": "a@example.com", "password": "secret1", "name": "甲"},
            )
            assert duplicate.status_code == 400

            bad_login = client.post("/v1/auth/login", json={"email": "a@example.com", "password": "nope!!"})
            assert bad_login.status_code == 401

            me = client.get("/v1/me", headers=headers)
            assert me.json()["name"] == "甲"

            image = client.post(
                "/v1/photos",
                headers=headers,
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
            assert not (Path(temp) / "evil.jpg").exists()

            again = client.post(
                "/v1/photos",
                headers=headers,
                data={"kind": "image", "width": "12", "height": "8", "image_filename": "evil.jpg"},
                files={"image": ("evil.jpg", JPEG, "image/jpeg")},
            )
            assert again.status_code == 200, again.text
            assert again.json()["deduped"] is True
            assert again.json()["id"] == image_id

            missing_video = client.post(
                "/v1/photos",
                headers=headers,
                data={"kind": "live", "image_filename": "IMG.HEIC"},
                files={"image": ("IMG.HEIC", b"still-bytes", "image/heic")},
            )
            assert missing_video.status_code == 400

            live = client.post(
                "/v1/photos",
                headers=headers,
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

            still = client.get(f"/v1/photos/{live_id}/image", headers=headers)
            movie = client.get(f"/v1/photos/{live_id}/video", headers=headers)
            assert still.status_code == 200 and still.content == b"heic-bytes-original"
            assert movie.status_code == 200 and movie.content == b"mov-bytes-original"
            assert "IMG_0001.HEIC" in still.headers.get("content-disposition", "")

            listed = client.get("/v1/photos", headers=headers)
            assert listed.status_code == 200
            body = listed.json()
            assert body["total"] == 2
            assert body["live_count"] == 1
            assert [item["kind"] for item in body["items"]] == ["image", "live"]

            only_live = client.get("/v1/photos?kind=live", headers=headers)
            assert [item["id"] for item in only_live.json()["items"]] == [live_id]

            page1 = client.get("/v1/photos?limit=1", headers=headers).json()
            assert len(page1["items"]) == 1 and page1["next_before"]
            page2 = client.get("/v1/photos", headers=headers, params={"limit": 1, "before": page1["next_before"]}).json()
            assert len(page2["items"]) == 1
            assert page2["items"][0]["id"] != page1["items"][0]["id"]
            assert page2["next_before"] is None

            other = client.post(
                "/v1/auth/register",
                json={"email": "b@example.com", "password": "secret2", "name": "乙"},
            )
            other_headers = {"Authorization": f"Bearer {other.json()['token']}"}
            hidden = client.get(f"/v1/photos/{live_id}/video", headers=other_headers)
            assert hidden.status_code == 404
            assert client.get("/v1/photos", headers=other_headers).json()["total"] == 0

            removed = client.delete(f"/v1/photos/{live_id}", headers=headers)
            assert removed.status_code == 204
            assert client.get(f"/v1/photos/{live_id}/image", headers=headers).status_code == 404
            assert client.get("/v1/photos", headers=headers).json()["live_count"] == 0

            blobs = Path(temp) / "blobs"
            for path in blobs.rglob("*"):
                assert path.resolve().is_relative_to((Path(temp) / "blobs").resolve())
    finally:
        yunce.close_db()
        remove_tree(temp)
    print("云册服务器测试通过")


if __name__ == "__main__":
    main()
