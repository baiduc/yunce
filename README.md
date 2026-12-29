# 云册

手机上的相册云盘。照片、视频和实况图都上传到你自己的电脑；实况图取回来之后仍然能按住播放。iPhone 保存回系统相册后还是实况图，Android 保存成系统相册能按住播放的动态照片。

## 按上传设备查看

在总览的「上传设备」菜单选择手机，例如「iPhone 11」或「HUAWEI 15 Pro」。还能叠加「实况」「照片」「视频」筛选，选择「全部设备」即可取消设备限制。详情页的「信息」会列出上传过这张照片的设备。

云册按上传时使用的手机归类。每次安装会生成一个随机标识，同名机型同时出现时会显示短码。若系统只提供型号代码，可到「设置 → 上传设备」修改显示名称，清空后保存可恢复默认名称。名称保存在这台云册服务器上。重装或清除应用数据后，手机可能会显示为新设备。

同一份原件由多台手机上传时，只存一份，在各台手机的分类下都能找到。删除会从所有分类中移除这份原件。旧版上传的内容先归入「未知设备」，用新版从手机重新选择上传，命中已有原件后会补录这台上传设备。使用前请更新并重启电脑端云册，再更新手机端。

## 在总览批量下载和删除

轻点照片、视频或实况图可以预览，长按一项进入多选。再点其他项目可勾选或取消勾选，点顶部「取消」退出。还有下一页时，「全选已加载」只选择当前分类里已经加载的项目。之后加载或上传的内容不会自动选中。

点底部「下载」可将所选项目保存到手机相册。点「删除」会先提示数量，确认后只删除云册里的文件，手机相册中的原件会保留。云端删除无法撤销。

操作期间可以点「停止后续」，云册会处理完当前项再停止。失败和未处理的项目会保留选中，方便重试。

## 选择手机里的照片和视频

点右上角「＋」打开手机相册。允许访问全部照片和视频后，可以直接浏览整个相册。如果只授权了部分项目，选择页就只显示这些项目，也可以从这里跳转到系统设置修改权限。

缩略图左下角会标出「实况」或「视频」，勾选后仍然可见。普通照片没有角标。

轻点可单选。长按一项并拖动可连续选择，从已选项开始拖动可连续取消。往回拖会恢复原来的勾选状态，拖到上、下边缘可跨屏选择。

在「设置 → 手机相册」里可以开启「打开云册时预读相册」。默认关闭。开启后，云册会在打开或回到前台时提前读取已授权项目的标识和类型，列表只保留在手机内存中。点「上传」后，选中的项目才会加入上传队列。

安卓上传时优先使用手机相册记录的拍摄时间，其次读取照片或视频的内嵌时间。没有这些信息的截图会按手机本地时区解析文件名中的完整日期和时间，例如 `Screenshot_20240229_080530.png`。文件名里也找不到时间时，依次使用原文件修改时间、手机相册入库时间，最后才使用上传时间。

如果以前上传的照片缺少拍摄时间，更新电脑端服务并重启，再用新版安卓客户端选择同一份手机原件上传。云册会在核对原件时补齐缺失时间并调整排序，不会重复存一份，也不会覆盖已有拍摄时间。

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

照片记录和原文件保存在 `server/data/`。删掉这个目录就会清空云册。

- 原片按上传时的字节归档，播放器可以直接分段读取。实况图按静图和配套视频组成的一对文件去重。新上传的预览使用较小的 WebP 或 JPEG，已有照片不批量转换。
- `uploads/` 存放临时分片。服务启动时及之后每天清理超过 7 天未活动的上传会话，保留正在写入和确认的任务。已归档原片不参与清理。服务日志单份 4 MiB，最多另留 3 份历史日志。
- 新版手机上传时会绑定文件指纹，服务端在确认时核验原片。建议先升级服务器再更新手机。旧版客户端未提供指纹时仍可上传，但无法核对手机预期的指纹。
- 打开预览或左右翻页时，手机会在后台预加载前后各一项。照片和实况图会下载原图并生成预览，视频和实况配套视频会预取开头 1 MiB，不会自动播放相邻视频。
- 手机缓存命中时可复用已下载的图片和视频区间。Android 播放分片缓存上限为 1 GiB，已保存的完整文件另计。在设置中清除缓存或系统回收缓存后会重新下载。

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

锁屏或切换应用后，iOS 可以在后台继续发送已交给系统的文件。其余照片的导出和下一批上传由系统安排，可能有延迟。手动从多任务界面划掉云册会中止系统传输，重新打开后恢复队列。

第一次云端编译如果失败，把 Actions 日志发出来即可。这台 Windows 电脑没有 iOS 编译器，没法提前在本地编一遍。

## 安装到 Android

用 Android Studio 打开 `android/`，连上手机后直接运行。手机系统需要 Android 8 或更高。手机和电脑连同一个 Wi-Fi，扫电脑页面上的同一个二维码。

上传时，安卓会启动前台服务。锁屏或切换应用后可继续上传，系统回收进程或后台运行时间用完时，重新打开云册可恢复队列。

安卓上传动态照片时会拆出静图和内嵌视频。在云册里按住画面即可播放。对带有 `LIVE_` 尾标的华为动态照片，云册会检查视频轨道和文件边界，去掉视频后的防抖数据与尾标。若检测到这个尾标但找不到完整视频，上传任务会提示错误。旧版已上传为普通照片的项目，需要用新版重新选择手机里的动态照片原件上传。

单张保存和批量下载都会把每张实况图写成一张 [Android 动态照片](https://developer.android.com/media/platform/motion-photo-format)，文件名以 `MP.jpg` 结尾。来自 iPhone 的 HEIC 静图会转换成 JPEG，MOV 视频会封装为 MP4，兼容的视频轨直接复制，LPCM 等音轨转换为 AAC。合成失败时会提示错误，照片和视频不会分开写入手机相册。云端原件保持不变。系统相册需要支持动态照片才能播放。

Android 动态照片保存到 iPhone 时，会尝试用临时副本补充实况配对信息。iPhone 无法合成时会尝试分别保存静图和视频，并提示结果。

命令行编译调试包：

```bat
cd /d C:\Users\MYH\Documents\YunCe\android
gradlew.bat assembleDebug
```

需要本机有 JDK 17 和 Android SDK。编译产物在 `android/app/build/outputs/apk/debug/app-debug.apk`。

## 断点续传

在「设置 → 上传」中可以选择同时上传 1 到 10 路。默认 5 路，更新后保留之前手动设置的路数。文件传完就释放上传名额，等待电脑确认的任务单独排队。例如设为 10 路时，即使还有 6 项正在确认，仍可同时上传 10 项。

设置 3 路及以上时，如果部分任务反复停顿而其他任务仍在传，云册会等当前文件自然传完，再少启动一路，最低降到 2 路。传输平稳后逐步恢复。这个调整只对本批任务生效，不会改写设置。上传列表底部的日志会记录调整。

在上传列表点“全部暂停”，正在传输的文件会停下，新加入的任务也会等待。切回前台、网络恢复或重启应用后仍会保持暂停，直到点“全部继续”。已交给服务器确认的文件可能在暂停期间完成保存。

两个手机端都在本机按服务器地址保存队列和上传会话。每次续传前，会先核对电脑收到的文件和字节数，再补传缺少的内容。“正在确认”不占用上传名额。失败项可手动重试。重新扫码会清空原服务器的上传队列。

## 如果身边有 Mac

用 Xcode 15 或更新版本打开 `ios/YunCe.xcodeproj`。在 Signing & Capabilities 里选择你的 Apple ID，连上 iPhone 后直接运行。然后按上面的方式上传一张实况图，在 App 里按住播放，再保存回系统相册，确认「照片」里有实况标记。

## 目录

仓库分三块：`server/` 是跑在电脑上的相册服务，`ios/` 是 iPhone App，`android/` 是 Android App。照片不进仓库，只出现在运行后的 `server/data/`。

```
YunCe/
├── README.md
├── .gitignore
├── .github/workflows/ios-ipa.yml
├── server/
│   ├── app.py
│   ├── requirements.txt
│   ├── run.cmd
│   ├── run.ps1
│   ├── run.sh
│   ├── smoke_test.py
│   └── data/                         运行后生成，已在 .gitignore 里
│       ├── yunce.db
│       └── blobs/local/{照片 id}/
│           ├── image.*
│           ├── video.*
│           └── thumb.jpg
├── ios/
│   ├── YunCe.xcodeproj/
│   └── YunCe/
│       ├── YunCeApp.swift
│       ├── RootView.swift
│       ├── AppModel.swift
│       ├── UploadQueueStore.swift
│       ├── APIClient.swift
│       ├── Models.swift
│       ├── PhotoArchive.swift
│       ├── AuthView.swift
│       ├── LibraryView.swift
│       ├── PhotoDetailView.swift
│       ├── LivePhotoView.swift
│       ├── UploadQueueView.swift
│       ├── SettingsView.swift
│       ├── Theme.swift
│       ├── Info.plist
│       └── Assets.xcassets/
└── android/
    ├── settings.gradle.kts
    ├── build.gradle.kts
    └── app/src/main/java/com/yunce/photo/
        ├── YunCeApp.kt
        ├── MainActivity.kt
        ├── model/
        ├── net/
        ├── media/
        └── ui/
```

### 仓库根目录

| 文件 | 作用 |
| --- | --- |
| `README.md` | 这份说明 |
| `.gitignore` | 排除 Python 虚拟环境、`server/data/`、编译缓存和 Xcode 用户数据 |
| `.github/workflows/ios-ipa.yml` | 在 GitHub 的云端 Mac 上编出未签名的 `YunCe-unsigned.ipa`，供没有 Mac 时用 Sideloadly 安装 |

### 服务器 `server/`

| 文件 | 作用 |
| --- | --- |
| `app.py` | 相册服务。提供二维码页和 `/v1` 接口，把原文件写入磁盘，用 SQLite 记下每张照片。不做转码 |
| `requirements.txt` | Python 依赖：FastAPI、uvicorn、上传解析、HTTP 测试客户端、二维码 |
| `run.cmd` | Windows 命令行启动。没有虚拟环境时会创建，装好依赖再运行 `app.py` |
| `run.ps1` | 同上，给 PowerShell 用 |
| `run.sh` | 同上，给 macOS 和 Linux 用 |
| `smoke_test.py` | 在临时目录里把健康检查、二维码页、上传和列表走一遍。在 `server/` 下执行 `python smoke_test.py` |
| `data/yunce.db` | 照片记录。删掉整个 `data/` 就清空云册 |
| `data/blobs/local/{id}/` | 这一张的原文件。`image.*` 是静图，`video.*` 是配套视频或普通视频，`thumb.jpg` 是网格预览 |

### iPhone App `ios/`

用 Xcode 打开 `ios/YunCe.xcodeproj`。`project.pbxproj` 列出源文件和编译设置，`xcshareddata/xcschemes/YunCe.xcscheme` 是运行方案。

| 文件 | 作用 |
| --- | --- |
| `YunCeApp.swift` | App 入口。创建 `AppModel`，并接上后台上传会话，避免切到后台时系统把还没传完的任务丢掉 |
| `RootView.swift` | 按阶段切换界面：启动、扫码连接、相册。`BootView` 是启动时的「云册」画面 |
| `AppModel.swift` | 整本相册的状态：已连接的电脑、照片列表、上传队列、缩略图，以及保存回系统相册 |
| `UploadQueueStore.swift` | 按服务器保存和恢复上传队列及会话 |
| `APIClient.swift` | 和电脑通信。探测二维码里的地址、拉列表、上传、下载。已看过的原文件缓存在手机本地 |
| `Models.swift` | 照片类型（静图、实况图、视频）、云端记录、分页、上传任务，以及服务器地址的解析 |
| `PhotoArchive.swift` | 和系统相册打交道。上传时用 `PHAssetResource` 原样导出静图和配套视频；保存时再成对写回。同时读出拍摄位置 |
| `AuthView.swift` | 连接电脑的界面。`ConnectView` 说明怎么扫码，`QRScanner` 打开相机读电脑页面上的二维码 |
| `LibraryView.swift` | 相册网格。可按全部、实况、照片、视频筛选，并从系统相册挑出要上传的内容 |
| `PhotoDetailView.swift` | 单张查看。可以看信息、删除，或保存回系统相册 |
| `LivePhotoView.swift` | 播放。实况图按住时用 `PHLivePhoto` 合成；普通照片和视频走各自的视图 |
| `UploadQueueView.swift` | 上传进度、失败后的重试，以及这次上传的记录 |
| `SettingsView.swift` | 当前电脑地址、同时上传几张、清掉手机上的缓存 |
| `Theme.swift` | 颜色、实况标记和按钮样式 |
| `Info.plist` | 显示名「云册」。向系统说明为何要读相册、写回相册、用相机扫码，以及访问局域网 |
| `Assets.xcassets/` | 图标、强调色、启动背景色 |

### Android App `android/`

用 Android Studio 打开 `android/`。包名 `com.yunce.photo`，界面和上传队列跟 iPhone 版对齐，走同一套 `/v1` 接口。

| 位置 | 作用 |
| --- | --- |
| `YunCeApp.kt` | 入口。创建 `AppModel`，上传时用前台服务保住进程 |
| `MainActivity.kt` | 唯一界面入口，按阶段切换启动、扫码、相册 |
| `model/AppModel.kt` | 连接的电脑、照片列表、上传队列、缩略图、保存回相册 |
| `model/UploadParallelism.kt` | 根据上传进度调整后续任务的并发路数 |
| `model/UploadStore.kt`、`model/UploadNetwork.kt` | 保存上传队列，网络恢复后唤醒续传 |
| `model/Models.kt` | 照片类型、分页、地址解析、文案格式 |
| `net/ApiClient.kt` | 探测地址、拉列表、按指纹核对、上传和下载 |
| `media/PhotoArchive.kt` | 从系统相册读原文件，写回相册 |
| `media/MotionPhoto.kt` | 拆开动态照片，以及保存时嵌回 JPEG |
| `ui/` | 连接、相册、详情、上传队列、设置 |

## 接口

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| GET | `/` | 给手机扫的二维码页面 |
| GET | `/v1/connect` | 二维码里的地址列表 |
| GET | `/v1/health` | 手机用来确认这个地址通不通 |
| GET | `/v1/photos` | 相册，可组合 `kind`、`device_id` 和 `before` 分页，`device_id=unknown` 选择没有设备记录的项目 |
| PUT | `/v1/devices/{id}` | 设置上传设备显示名称，发送 `{"name":""}` 恢复默认机型名称 |
| POST | `/v1/photos/digest` | 核对原片指纹及磁盘文件状态 |
| POST | `/v1/uploads` | 创建或恢复会话，提交各文件长度和可选的 `sha256` |
| PUT | `/v1/uploads/{id}/{role}` | 使用 `Content-Range` 从服务端认可的偏移继续写入 |
| POST | `/v1/uploads/{id}/complete` | 核验并保存原片 |
| DELETE | `/v1/uploads/{id}` | 取消未完成的会话 |
| POST | `/v1/photos` | 上传。实况图必须同时带 `image` 和 `video` |
| GET | `/v1/photos/{id}/image` | 下载静图原文件 |
| GET | `/v1/photos/{id}/video` | 下载配套视频或普通视频 |
| GET | `/v1/photos/{id}/thumbnail` | 网格预览 |
| DELETE | `/v1/photos/{id}` | 从云册删除 |

重复上传同一对原文件时，服务器不会存第二份。

这是给自己用的服务。它适合放在家里的局域网。不要直接暴露到公网；如果要在外面访问，再放到带 HTTPS 的私有网络后面。
