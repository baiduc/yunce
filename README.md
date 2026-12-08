# 云册

iPhone 上的相册云盘。照片、视频和实况图都上传到你自己的电脑；实况图取回来之后仍然能按住播放，保存回系统相册后也还是实况图。

## 实况图怎么保存

一张实况图不是一张静图，而是一对原文件：

1. 静图（HEIC 或 JPEG）
2. 配套视频（MOV，里面有声音，并带有和静图相同的 content identifier）

云册从系统相册用 `PHAssetResource` 把这两个文件原样导出，服务器只负责存放，不做转码。看的时候，App 用 `PHLivePhoto` 把它们合成回去，所以可以按住播放。保存到相册时，静图和配套视频一起写入，照片 App 会重新认成实况图。

请用真机验证。模拟器里的样张通常没有真实的实况原片。

## 启动服务器

在这台 Windows 电脑上，用 cmd：

```bat
cd /d C:\Users\MYH\Documents\YunCe\server
run.cmd
```

终端会提示在电脑浏览器打开 `http://127.0.0.1:8787`。页面上有一个二维码，用 iPhone 里的云册扫它。手机和电脑连同一个 Wi-Fi。如果系统询问防火墙，允许 Python 访问专用网络。

电脑上如果有多个地址（比如 Wi-Fi 和一个虚拟网卡），二维码里会全部带上。手机逐个试，用第一个能连上的。不用登录。同一 Wi-Fi 里的人都能打开这本相册，所以不要把服务暴露到公网。

数据放在 `server/data/`：照片记录和原文件。删掉这个目录就会清空云册。

换端口：

```bat
cd /d C:\Users\MYH\Documents\YunCe\server
set PORT=8790
run.cmd
```

## 没有 Mac 时安装到 iPhone

iPhone App 只能在 macOS 上编译。没有 Mac 时，用 GitHub 提供的云端 Mac 编出一个安装包，再在这台 Windows 上装进手机。实况图的读取和写回仍然走系统相册接口，这条路径不会把它变成普通照片。

手机系统需要 iOS 17 或更高。源码可以放到 GitHub；照片在 `server/data/`，这个目录不会进仓库。

1. 把本文件夹做成一个 GitHub 仓库并推上去。
2. 打开仓库的 Actions，选择 **Build iOS IPA**，点 **Run workflow**。
3. 编译完成后，在这次运行的 Artifacts 里下载 `YunCe-unsigned-ipa`，解压得到 `YunCe-unsigned.ipa`。
4. 在 Windows 安装 [Sideloadly](https://sideloadly.io/) 和苹果的「Apple 设备」应用（或 iTunes），用数据线连接 iPhone，并在手机上点信任这台电脑。
5. 把 ipa 拖进 Sideloadly，填你的 Apple ID，开始安装。
6. 若手机提示开发者模式：到「设置 → 隐私与安全性 → 开发者模式」打开，按提示重启。
7. 安装后到「设置 → 通用 → VPN 与设备管理」信任刚才的开发者证书，再打开云册。

免费 Apple ID 签出的 App 大约 7 天后会打不开。再用 Sideloadly 装一次即可，云端照片还在电脑上。付费的 Apple Developer 账号（每年 99 美元）可以让同一次安装保持更久。

上传过程中请先留在云册里。大批照片切到后台后，系统可能中断还没传完的那一张，失败的可以点重试。

第一次云端编译如果失败，把 Actions 日志发出来即可。这台 Windows 电脑没有 iOS 编译器，没法提前在本地编一遍。

## 如果身边有 Mac

用 Xcode 15 或更新版本打开 `ios/YunCe.xcodeproj`。在 Signing & Capabilities 里选择你的 Apple ID，连上 iPhone 后直接运行。然后按上面的方式上传一张实况图，在 App 里按住播放，再保存回系统相册，确认「照片」里有实况标记。

## 接口

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| GET | `/` | 给手机扫的二维码页面 |
| GET | `/v1/connect` | 二维码里的地址列表 |
| GET | `/v1/health` | 手机用来确认这个地址通不通 |
| GET | `/v1/photos` | 相册，可用 `kind=live` 和 `before` 分页 |
| POST | `/v1/photos` | 上传。实况图必须同时带 `image` 和 `video` |
| GET | `/v1/photos/{id}/image` | 下载静图原文件 |
| GET | `/v1/photos/{id}/video` | 下载配套视频或普通视频 |
| GET | `/v1/photos/{id}/thumbnail` | 网格预览 |
| DELETE | `/v1/photos/{id}` | 从云册删除 |

重复上传同一对原文件时，服务器不会存第二份。

这是给自己用的服务。它适合放在家里的局域网。不要直接暴露到公网；如果要在外面访问，再放到带 HTTPS 的私有网络后面。
