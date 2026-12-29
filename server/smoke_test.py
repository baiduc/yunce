"""云册服务器冒烟测试。在 server 目录运行：python smoke_test.py"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import sys
import tempfile
import threading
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
    digest = yunce.content_digest("video", video=body)
    spec = {"id": session, "video": len(body), "sha256": digest}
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
    # 后台请求只发送一段。模拟系统重发同一段，以及应用重开后重新查询断点。
    end = second + 1024 * 1024
    headers = {"Content-Range": f"bytes {second}-{end - 1}/{len(body)}"}
    for _ in range(2):
        part = client.put(path, content=body[second:end], headers=headers)
        assert part.status_code == 200 and part.json()["received"] == end
    offset = client.post("/v1/uploads", json=spec).json()["video"]
    assert offset == end
    headers = {"Content-Range": f"bytes {offset}-{len(body)-1}/{len(body)}"}
    result = client.put(path, content=body[offset:], headers=headers)
    assert result.status_code == 200 and result.json()["received"] == len(body)
    done = client.post(f"/v1/uploads/{session}/complete", json={"kind": "video", "video_filename": "test.mov"})
    assert done.status_code == 201, done.text
    photo_id = done.json()["id"]
    # 确认响应丢失后，可仅凭本机队列保存的指纹找到已归档文件。
    saved = client.post("/v1/photos/digest", json={"sha256": digest})
    assert saved.status_code == 200 and saved.json()["id"] == photo_id and saved.json()["deduped"]
    assert client.get(f"/v1/photos/{photo_id}/video").content == body
    assert client.delete(f"/v1/photos/{photo_id}").status_code == 204


def check_upload_logging(client, yunce) -> None:
    # 模拟控制台卡在第一行。上传必须能先收到成功响应，退出时日志仍要完整。
    entered = threading.Event()
    release = threading.Event()
    lines = []

    class SlowConsole(logging.Handler):
        def emit(self, record):
            entered.set()
            if not release.wait(5):
                lines.append("超时")
            lines.append(record.getMessage())

    session = "slow-log"
    assert client.post("/v1/uploads", json={"id": session, "video": 3}).is_success
    with yunce.background_logs(yunce.log, SlowConsole()):
        try:
            yunce.log.info("模拟控制台繁忙")
            assert entered.wait(5)
            response = client.put(f"/v1/uploads/{session}/video", content=b"abc",
                                  headers={"Content-Range": "bytes 0-2/3"})
            assert response.is_success and response.json()["received"] == 3
            assert not lines
        finally:
            release.set()
    assert any(session in line and "回复收到" in line for line in lines)
    assert client.delete(f"/v1/uploads/{session}").status_code == 204


def check_upload_buffer(client, yunce) -> None:
    from starlette.requests import Request

    session, prefix = "buffer-test", b"committed-prefix"
    limit, batch, chunk = yunce.UPLOAD_BUFFER_BYTES, yunce.UPLOAD_BATCH_BYTES, 64 * 1024
    body = b"".join(bytes([i % 256]) * chunk for i in range((limit + 2 * batch) // chunk)) + b"end"
    total = len(prefix) + len(body)
    spec = {"id": session, "video": total}
    part = yunce.upload_root() / session / "video.part"
    assert client.post("/v1/uploads", json=spec).is_success
    assert client.put(f"/v1/uploads/{session}/video", content=prefix,
                      headers={"Content-Range": f"bytes 0-{len(prefix)-1}/{total}"}).is_success

    async def attempt(action):
        buffer = yunce.UploadBuffer()
        release = threading.Event()
        writes = []
        sent = 0
        original_open = Path.open

        def slow_open(path, mode="r", *args, **kwargs):
            handle = original_open(path, mode, *args, **kwargs)
            if path == part and mode == "ab":
                write = handle.write

                def slow_write(data):
                    writes.append(len(data))
                    if len(writes) == 1:
                        assert release.wait(5)
                        if action == "error":
                            write(data[:13])
                            raise OSError("模拟写盘失败")
                    return write(data)

                handle.write = slow_write
            return handle

        async def receive():
            nonlocal sent
            block = body[sent:sent + chunk]
            sent += len(block)
            return {"type": "http.request", "body": block, "more_body": sent < len(body)}

        headers = [(b"content-range", f"bytes {len(prefix)}-{total-1}/{total}".encode())]
        request = Request({"type": "http", "headers": headers}, receive=receive)
        with (patch.object(Path, "open", slow_open),
              patch.object(yunce, "UploadBuffer", return_value=buffer),
              patch.object(yunce.log, "exception") as log_error):
            task = asyncio.create_task(yunce.append_upload(session, "video", request))
            try:
                # 首次写入尚未结束时，除缓冲区外最多还有一个写入批次和一个刚读的网络块。
                while not writes or not buffer.waits:
                    assert not task.done()
                    await asyncio.sleep(0)
                assert buffer.queued <= limit
                assert limit < sent <= limit + batch + chunk < len(body)
                if action == "cancel":
                    task.cancel()
                    await asyncio.sleep(0)
                    assert not task.done() and (session, "video") in yunce.upload_busy
            finally:
                release.set()
            result, = await asyncio.gather(task, return_exceptions=True)
        assert (session, "video") not in yunce.upload_busy
        if action == "error":
            assert isinstance(result, OSError) and str(result) == "模拟写盘失败"
            log_error.assert_called_once()
        elif action == "cancel":
            assert isinstance(result, asyncio.CancelledError)
        else:
            assert result == {"received": total}
            assert chunk < max(writes) <= batch and sum(writes) == len(body)

    for action in ("error", "cancel", "resume"):
        assert client.post("/v1/uploads", json=spec).json()["video"] == len(prefix)
        asyncio.run(asyncio.wait_for(attempt(action), timeout=10))
        assert part.read_bytes() == (prefix + body if action == "resume" else prefix)
    assert client.delete(f"/v1/uploads/{session}").status_code == 204


def check_parallel_uploads(client, yunce) -> None:
    from starlette.requests import Request

    slow, other = "parallel-slow", "parallel-fast"
    spec = {"id": slow, "video": 3, "image": 3}
    assert client.post("/v1/uploads", json=spec).is_success
    assert client.post("/v1/uploads", json={"id": other, "video": 3}).is_success

    async def send(session, role, entered=None, release=None):
        async def receive():
            if entered:
                entered.set()
                await release.wait()
            return {"type": "http.request", "body": b"abc", "more_body": False}

        request = Request({"type": "http", "headers": [(b"content-range", b"bytes 0-2/3")]}, receive=receive)
        return await yunce.append_upload(session, role, request)

    async def exercise():
        # 一个会话卡在读取元数据时，另一个会话要能独立完成，事件循环也要能处理取消。
        entered, release = threading.Event(), threading.Event()
        original = yunce.read_upload_meta

        def stalled_read(folder):
            if folder.name == slow:
                entered.set()
                assert release.wait(5)
            return original(folder)

        with patch.object(yunce, "read_upload_meta", stalled_read):
            task = asyncio.create_task(send(slow, "video"))
            try:
                assert await asyncio.to_thread(entered.wait, 3)
                assert await asyncio.wait_for(send(other, "video"), 3) == {"received": 3}
                task.cancel()
                await asyncio.sleep(0)
                assert not task.done()
            finally:
                release.set()
            result, = await asyncio.gather(task, return_exceptions=True)
            assert isinstance(result, asyncio.CancelledError)
        assert (slow, "video") not in yunce.upload_busy
        assert client.post("/v1/uploads", json=spec).json()["video"] == 0

        # 同一实况图的静图和视频可以并行，但相同角色不能同时写入，不能在写入时删除或归档。
        gate = asyncio.Event()
        writing = [asyncio.Event(), asyncio.Event()]
        tasks = [asyncio.create_task(send(slow, role, event, gate))
                 for role, event in zip(("image", "video"), writing)]
        try:
            await asyncio.gather(*(event.wait() for event in writing))
            duplicate = await send(slow, "video")
            assert duplicate.status_code == 409 and json.loads(duplicate.body)["received"] == 0
            assert client.delete(f"/v1/uploads/{slow}").status_code == 409
            assert client.post(f"/v1/uploads/{slow}/complete", json={"kind": "live"}).status_code == 409
        finally:
            gate.set()
        assert await asyncio.gather(*tasks) == [{"received": 3}] * 2

        # 小型电脑默认线程池可能只有 5 个工作线程。十路发送要能同时开始收取正文。
        asyncio.get_running_loop().set_default_executor(ThreadPoolExecutor(max_workers=5))
        sessions = [f"ten-streams-{i}" for i in range(10)]
        for session in sessions:
            assert client.post("/v1/uploads", json={"id": session, "video": 3}).is_success
        gate = asyncio.Event()
        writing = [asyncio.Event() for _ in sessions]
        tasks = [asyncio.create_task(send(session, "video", event, gate))
                 for session, event in zip(sessions, writing)]
        try:
            await asyncio.wait_for(asyncio.gather(*(event.wait() for event in writing)), 4)
            assert all((session, "video") in yunce.upload_busy for session in sessions)
        finally:
            gate.set()
        assert await asyncio.gather(*tasks) == [{"received": 3}] * 10
        for session in sessions:
            assert client.delete(f"/v1/uploads/{session}").status_code == 204

    asyncio.run(asyncio.wait_for(exercise(), 12))
    offsets = client.post("/v1/uploads", json=spec).json()
    assert offsets["video"] == offsets["image"] == 3
    for session in (slow, other):
        assert client.delete(f"/v1/uploads/{session}").status_code == 204


def check_taken_at(client, yunce) -> None:
    def upload(data, **fields):
        return client.post("/v1/photos", data={"kind": "image", **fields},
                           files={"image": ("screen.png", data, "image/png")})

    screenshot = b"screen-no-exif"
    original = upload(screenshot).json()
    known = upload(b"dated", taken_at="2015-02-03T10:00:00+08:00").json()
    assert original["taken_at"] is None
    assert known["taken_at"] == "2015-02-03T02:00:00Z"
    before = client.get("/v1/photos").json()
    assert [p["id"] for p in before["items"]] == [original["id"], known["id"]]

    def lookup(**fields):
        return client.post("/v1/photos/digest", json={
            "sha256": yunce.content_digest("image", screenshot), **fields,
        })

    local = "2014-01-02T03:04:05+08:00"
    canonical = "2014-01-01T19:04:05Z"
    assert lookup(taken_at="bad", latitude=31, longitude=120).status_code == 400
    assert lookup(taken_at="0001-01-01T00:00:00+08:00").status_code == 400
    assert lookup(taken_at=local, longitude=120).status_code == 400
    assert upload(screenshot, taken_at="bad", latitude=31, longitude=120).status_code == 400
    assert client.get("/v1/photos").json() == before

    # 仅核对指纹就能修正旧截图的排序，不重复保存，也不改动首次上传时间。
    fixed = lookup(taken_at=local, latitude=31, longitude=120)
    assert fixed.status_code == 200
    expected = dict(original, taken_at=canonical, latitude=31, longitude=120, deduped=True)
    assert fixed.json() == expected
    assert lookup(taken_at="2016-01-01T00:00:00Z", latitude=10, longitude=20).json() == expected
    assert upload(screenshot, taken_at="2017-01-01T00:00:00Z").json() == expected
    after = client.get("/v1/photos").json()
    assert after["total"] == 2
    assert [p["id"] for p in after["items"]] == [known["id"], original["id"]]
    assert after["items"][1]["taken_at"] == canonical
    assert yunce.owned_photo(original["id"])["sort_at"] == canonical

    # 旧版 multipart 重传也能在已有定位的情况下补齐时间。
    other = upload(b"multipart", latitude=1, longitude=2).json()
    again = upload(b"multipart", taken_at=local, latitude=3, longitude=4)
    assert again.status_code == 200 and again.json() == dict(other, taken_at=canonical, deduped=True)
    for photo in (original, known, other):
        assert client.delete("/v1/photos/" + photo["id"]).status_code == 204
    assert client.get("/v1/photos").json()["total"] == 0


def check_upload_devices(client, yunce) -> None:
    huawei = {"id": "aaaa1111-1111-4111-8111-111111111111", "name": "HUAWEI 15 Pro"}
    iphone = {"id": "bbbb2222-2222-4222-8222-222222222222", "name": "iPhone 11"}
    unknown = {"id": "unknown", "name": "未知设备"}

    def source(device):
        return {"device_id": device["id"], "device_name": device["name"]} if device else {}

    def image(data, day, device=None, status=201):
        response = client.post("/v1/photos", data={
            "kind": "image", "taken_at": f"2022-01-0{day}T12:00:00Z", **source(device),
        }, files={"image": ("photo.jpg", data, "image/jpeg")})
        assert response.status_code == status, response.text
        return response.json()

    def page(device=None, **params):
        if device:
            params["device_id"] = device["id"]
        response = client.get("/v1/photos", params=params)
        assert response.status_code == 200, response.text
        return response.json()

    before = page()
    assert before["total"] == 0 and before["devices"] == []
    legacy = image(b"old-client", 1)
    shared = image(b"same-photo", 4, huawei)
    other = image(b"iphone-only", 3, iphone)
    assert legacy["devices"] == [] and shared["devices"] == [huawei]
    assert page(unknown)["items"] == [legacy]
    assert sorted(page(huawei)["devices"], key=lambda d: d["id"]) == [huawei, iphone, unknown]

    # 未知设备只是筛选项。非法设备信息不应留下新照片或部分更新已有照片。
    snapshot = page()
    assert client.put("/v1/devices/unknown", json={"name": "我的手机"}).status_code in (400, 404, 422)
    assert client.put("/v1/devices/" + iphone["id"], json={"name": "长" * 49}).status_code in (400, 422)
    assert client.post("/v1/photos", data={"kind": "image", **source(unknown)},
                       files={"image": ("invalid.jpg", b"invalid", "image/jpeg")}).status_code == 400
    assert client.post("/v1/photos/digest", json={
        "sha256": yunce.content_digest("image", b"old-client"), "device_id": huawei["id"],
        "latitude": 31.2, "longitude": 120.3,
    }).status_code == 400
    assert page() == snapshot

    # 分片上传的实况图在确认时绑定设备，静图和视频属于同一项。
    parts = {"image": b"still", "video": b"movie"}
    session = "device-live"
    assert client.post("/v1/uploads", json={"id": session, "image": 5, "video": 5}).is_success
    for role, data in parts.items():
        assert client.put(f"/v1/uploads/{session}/{role}", content=data,
                          headers={"Content-Range": "bytes 0-4/5"}).is_success
    response = client.post(f"/v1/uploads/{session}/complete", json={
        "kind": "live", "taken_at": "2022-01-02T12:00:00Z", **source(huawei),
    })
    assert response.status_code == 201, response.text
    live = response.json()
    assert live["devices"] == [huawei] and page(huawei, kind="live")["items"] == [live]
    assert page(iphone, kind="live")["items"] == []

    # 另一台设备命中指纹时只增加关联，重试及旧客户端再次上传均不应移除原关联。
    query = {"sha256": yunce.content_digest("image", b"same-photo"), **source(iphone)}
    for _ in range(2):
        match = client.post("/v1/photos/digest", json=query).json()
        assert match["deduped"] and match["id"] == shared["id"]
        assert sorted(match["devices"], key=lambda d: d["id"]) == [huawei, iphone]
    assert image(b"same-photo", 4, status=200) == match
    assert client.get("/v1/photos/" + shared["id"]).json()["devices"] == match["devices"]
    assert [item["id"] for item in page(iphone)["items"]] == [shared["id"], other["id"]]

    # 旧图补录来源后离开未知分类。设备、媒体类型和游标一起筛选时，仍报告全库总数。
    recovered = image(b"old-client", 1, huawei, status=200)
    assert recovered["id"] == legacy["id"] and recovered["devices"] == [huawei]
    assert page(unknown)["items"] == []
    first = page(huawei, kind="image", limit=1)
    assert first["total"] == 4 and first["live_count"] == 1
    assert sorted(first["devices"], key=lambda d: d["id"]) == [huawei, iphone]
    assert first["items"] == [dict(match, deduped=False)] and first["next_before"]
    second = page(huawei, kind="image", limit=1, before=first["next_before"])
    assert second["items"] == [dict(recovered, deduped=False)] and second["next_before"] is None

    # 只有重名设备需要短编号，单张详情和筛选页也应按全库设备区分。
    vivo = {"id": "cccc3333-3333-4333-8333-333333333333", "name": "vivo 19"}
    twin = {"id": "dddd4444-4444-4444-8444-444444444444", "name": "vivo 19"}
    original = image(b"vivo-first", 5, vivo)
    assert original["devices"] == [vivo]
    another = image(b"vivo-second", 6, twin)
    numbered = [dict(vivo, name="vivo 19 · CCCC"), dict(twin, name="vivo 19 · DDDD")]

    def check_names(expected):
        for device, photo in zip(expected, (original, another)):
            filtered = page(device)
            assert sorted(filtered["devices"], key=lambda d: d["id"]) == [huawei, iphone, *expected]
            assert [item["id"] for item in filtered["items"]] == [photo["id"]]
            assert filtered["items"][0]["devices"] == [device]
            assert client.get("/v1/photos/" + photo["id"]).json()["devices"] == [device]

    def rename(name, expected):
        result = client.put("/v1/devices/" + vivo["id"], json={"name": name})
        assert result.status_code == 200, result.text
        assert sorted(result.json()["devices"], key=lambda d: d["id"]) == [huawei, iphone, *expected]
        check_names(expected)

    check_names(numbered)
    named = dict(vivo, name="我的手机")
    rename(named["name"], [named, twin])
    # 上传沿用原机型名，服务器保留别名。清空后恢复默认名和重名编号。
    assert image(b"vivo-first", 5, vivo, status=200)["devices"] == [named]
    retry = {"sha256": yunce.content_digest("image", b"vivo-first"), **source(vivo)}
    assert client.post("/v1/photos/digest", json=retry).json()["devices"] == [named]
    check_names([named, twin])
    rename("   ", numbered)
    assert client.delete("/v1/photos/" + another["id"]).status_code == 204
    assert page(vivo)["items"] == [original]
    assert client.delete("/v1/photos/" + original["id"]).status_code == 204

    for photo in (other, shared):
        assert client.delete("/v1/photos/" + photo["id"]).status_code == 204
    assert page()["devices"] == [huawei]
    for photo in (legacy, live):
        assert client.delete("/v1/photos/" + photo["id"]).status_code == 204
    assert page() == before


def check_storage(client, yunce, root: Path) -> None:
    def send(session, role, data, start=0, total=None):
        length = total or len(data)
        return client.put(
            f"/v1/uploads/{session}/{role}", content=data,
            headers={"Content-Range": f"bytes {start}-{start + len(data) - 1}/{length}"},
        )

    def begin(session, parts, digest):
        spec = {"id": session, "sha256": digest, **{k: len(v) for k, v in parts.items()}}
        result = client.post("/v1/uploads", json=spec)
        assert result.status_code == 200, result.text
        for role, part in parts.items():
            assert send(session, role, part).status_code == 200

    def finish(session, **fields):
        return client.post(f"/v1/uploads/{session}/complete", json={
            "kind": "live", "image_filename": "thumbnail.jpg", "video_filename": "recording.mp4",
            "video_type": "video/mp4", **fields,
        })

    image = b"original" * 4096
    # Windows 在文本读写模式下打开文件可能截掉末尾的 0x1A，归档和修复都要保留它。
    video = bytes(range(256)) * 4200 + b"\x1a"
    thumb = b"RIFF0000WEBP-preview"
    parts = {"image": image, "video": video, "thumbnail": thumb}
    digest = yunce.content_digest("live", image, video)
    base = client.get("/v1/photos").json()
    blobs = root / "blobs" / "local"
    existing = set(blobs.iterdir())

    # 同长度内容变更必须拒绝恢复；校验失败不得出现归档记录。
    begin("bad-content", parts, "0" * 64)
    assert finish("bad-content").status_code == 409
    assert client.get("/v1/photos").json()["total"] == base["total"]
    assert set(blobs.iterdir()) == existing
    assert client.delete("/v1/uploads/bad-content").status_code == 204
    spec = {"id": "same-size", "video": 8, "sha256": yunce.content_digest("video", video=b"AAAABBBB")}
    assert client.post("/v1/uploads", json=spec).status_code == 200
    assert send("same-size", "video", b"AAAA", total=8).status_code == 200
    other = dict(spec, sha256=yunce.content_digest("video", video=b"CCCCDDDD"))
    assert client.post("/v1/uploads", json=other).status_code == 409
    assert client.post("/v1/uploads", json=spec).json()["video"] == 4
    assert client.delete("/v1/uploads/same-size").status_code == 204

    # 并发确认只留下完整的一份原片。
    begin("parallel-a", parts, digest)
    begin("parallel-b", parts, digest)
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(finish, ("parallel-a", "parallel-b")))
    assert sorted(r.status_code for r in results) == [200, 201]
    assert {r.json()["deduped"] for r in results} == {True, False}
    assert len(set(blobs.iterdir()) - existing) == 1
    photo = results[0].json()
    assert photo["id"] == results[1].json()["id"] and photo["has_thumbnail"]
    endpoint = "/v1/photos/" + photo["id"]
    assert client.get(endpoint + "/image").content == image
    preview = client.get(endpoint + "/thumbnail")
    assert preview.content == thumb and preview.headers["content-type"] == "image/webp"
    for offset in (0, 1024 * 1024):
        r = client.get(endpoint + "/video", headers={"Range": f"bytes={offset}-{offset + 1048575}"})
        assert r.status_code == 206
        assert r.content == video[offset:offset + 1048576]
        assert r.headers["content-range"] == f"bytes {offset}-{offset+len(r.content)-1}/{len(video)}"

    # 分片上传的重复确认同样补齐时间。原片丢失后再修复，已有时间仍应保留。
    taken = "2013-05-07T01:02:03Z"
    begin("dated-copy", parts, digest)
    dated = finish("dated-copy", taken_at=taken)
    assert dated.status_code == 200 and dated.json() == dict(photo, taken_at=taken, deduped=True)
    movie = root / yunce.owned_photo(photo["id"])["video_path"]
    movie.unlink()
    assert client.post("/v1/photos/digest", json={"sha256": digest}).status_code == 404
    begin("fix-movie", parts, digest)
    with patch.object(yunce.os, "link", side_effect=OSError("no hard links")):
        fixed = finish("fix-movie", taken_at="2017-05-07T01:02:03Z")
    assert fixed.status_code == 200 and fixed.json() == dated.json()
    assert client.get(endpoint + "/video").content == video
    after = client.get("/v1/photos").json()
    assert after["total"] == base["total"] + 1 and after["live_count"] == base["live_count"] + 1
    assert len(set(blobs.iterdir()) - existing) == 1
    assert client.delete(endpoint).status_code == 204
    assert set(blobs.iterdir()) == existing
    assert client.get("/v1/photos").json() == base

    # 旧版 multipart 接口和没有预览的小图。
    def small(**fields):
        return client.post("/v1/photos", data={"kind": "image", **fields},
                           files={"image": ("thumbnail.jpg", image, "image/jpeg")})
    original = small().json()
    assert original["has_thumbnail"] is False
    url = "/v1/photos/" + original["id"]
    path = root / yunce.owned_photo(original["id"])["image_path"]
    path.write_bytes(b"cut")
    assert small(taken_at=taken).json() == dict(original, taken_at=taken, deduped=True)
    assert client.get(url + "/image").content == image
    (root / yunce.owned_photo(original["id"])["image_path"]).unlink()
    assert client.delete(url).status_code == 204

    # 过期清理跳过活跃的、刚续传的和正在确认的任务。
    for name in ("expired-test", "writing-test", "finishing-test", "recent-test"):
        assert client.post("/v1/uploads", json=dict(spec, id=name)).is_success
        path = root / "uploads" / name / "meta.json"
        os.utime(path, (1, 1))
    client.post("/v1/uploads", json=dict(spec, id="recent-test"))
    yunce.upload_busy.add(("writing-test", "video"))
    yunce.finishing.add("finishing-test")
    try:
        yunce.sweep_uploads()
        assert not (root / "uploads" / "expired-test").exists()
        for name in ("writing-test", "finishing-test", "recent-test"):
            assert (root / "uploads" / name / "meta.json").is_file()
    finally:
        yunce.upload_busy.discard(("writing-test", "video"))
        yunce.finishing.discard("finishing-test")


def check_pagination(client, yunce) -> None:
    # 秒级时间相同的记录跨越多个页面，验证复合游标和统计触发器。
    before = client.get("/v1/photos").json()
    with yunce.db_lock, yunce.db():
        yunce.db().executemany("""
            INSERT INTO photos(id,user_id,kind,created_at,sort_at,byte_size,sha256)
            VALUES (?, 'local', 'video', '2020-01-01T00:00:00Z', '2020-01-01T00:00:00Z', 1, ?)
        """, [(f"page-{i:04d}", f"page-{i}") for i in range(211)])
    seen = []
    params = {"kind": "video", "limit": 40}
    while True:
        page = client.get("/v1/photos", params=params).json()
        assert page["total"] == before["total"] + 211 and page["live_count"] == before["live_count"]
        seen.extend(item["id"] for item in page["items"])
        if not page["next_before"]:
            break
        params["before"] = page["next_before"]
    assert seen == [f"page-{i:04d}" for i in reversed(range(211))]
    # 总览批量删除整个已加载页后，即使游标对应的记录也被删掉，下一页仍应连续。
    first = client.get("/v1/photos", params={"kind": "video", "limit": 40}).json()
    for item in first["items"]:
        assert client.delete(f"/v1/photos/{item['id']}").status_code == 204
    more = client.get("/v1/photos", params={"kind": "video", "limit": 40, "before": first["next_before"]}).json()
    assert [item["id"] for item in more["items"]] == seen[40:80]
    assert more["total"] == first["total"] - 40 and more["live_count"] == first["live_count"]
    with yunce.db_lock, yunce.db():
        yunce.db().execute("DELETE FROM photos WHERE id LIKE 'page-%'")
    assert client.get("/v1/photos").json() == before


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
            check_taken_at(client, yunce)
            check_upload_devices(client, yunce)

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
            check_upload_logging(client, yunce)
            check_upload_buffer(client, yunce)
            check_parallel_uploads(client, yunce)
            check_storage(client, yunce, Path(temp))
            check_pagination(client, yunce)
            blobs = Path(temp) / "blobs"
            for path in blobs.rglob("*"):
                assert path.resolve().is_relative_to((Path(temp) / "blobs").resolve())
    finally:
        yunce.close_db()
        logging.shutdown()
        remove_tree(temp)
    print("云册服务器测试通过")


if __name__ == "__main__":
    main()
