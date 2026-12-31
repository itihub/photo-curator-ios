# 照片整理 · Photo Curator iOS

原生 iPhone 客户端，最低 iOS 17，使用 SwiftUI、PhotoKit、URLSession 和系统钥匙串。连接持续上传协议版本 4 的 Photo Curator Server 的 `/api/v1` 接口。手机无需安装 Pythonista，也无需在 Windows 上安装 Xcode。

升级时请在原手机使用同一签名团队与应用标识覆盖安装，保留钥匙串中的设备标识和密钥。连接时通过 `GET /system/info` 核对协议。旧 App 无法配合新版服务端工作。

异常列表标注电脑是否留有副本。默认保留 7 天、合计最多 5 GiB，达到上限时可提前回收。原执行完成后重试可选「优先复用电脑保留的原件」。仅同模式的 Stage 1 异常可尝试复用，未命中的照片按缺失清单重新上传。快速降级会从手机重新取图。诊断副本可能包含定位和音频，请保护电脑上的 `data/failed` 目录。

## 在 Windows 上首次构建

1. 在 GitHub 新建空的私有仓库，例如 `photo-curator-ios`，不预建 README 或许可证。也可以通过 GitHub Desktop 将本目录作为独立仓库发布。**仓库根目录要直接包含 `.github/workflows/ios.yml`、`project.yml` 和 `Package.swift`**。若下载了源码 ZIP，应先解压并进入内层项目目录。
2. 在本目录打开 PowerShell，替换远程地址中的账号名。只提交本项目，勿提交服务端目录、真实 API Key 或签名文件。

   ```powershell
   git init -b main
   git add .
   git status --short
   git commit -m "Add Photo Curator iOS app"
   git remote add origin https://github.com/YOUR_ACCOUNT/photo-curator-ios.git
   git push -u origin main
   ```

3. 在 GitHub 的 **Actions → Build Photo Curator** 打开这次执行。推送到 main、发起 PR 或手动选择 `unsigned` 都会在 `macos-15` 上运行 `swift test`，通过 XcodeGen 生成 Xcode 工程，再用 iPhoneOS SDK 编译 Release 应用。首次运行可能需要启用 Actions，私有仓库的 macOS 运行时间会消耗 GitHub 额度。
4. 从本次执行页面下方 **Artifacts** 下载 `PhotoCurator-unsigned` 并解压，得到 `PhotoCurator-unsigned.ipa`。构建产物保留 14 天。

**未签名 IPA 无法直接安装到 iPhone。** 没有付费开发者账号时，可以在 Windows 上通过支持本机 Apple ID 签名的工具（例如 [AltStore Classic](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)）对未签名包进行个人签名和安装。个人免费签名通常需要每 7 天刷新，并受设备和应用数量限制。请在手机提示时开启开发者模式。不要把 Apple ID 密码交给 GitHub Actions。重新签名时保持签名身份和 App ID 一致，否则可能无法读取原钥匙串。

### 锁屏实时活动和灵动岛

未签名 IPA 默认包含 `ProgressExtension.appex`，重签时需要保留扩展，并为主 App 和扩展分别签名。只需要主 App 时，设置仓库 Actions 变量 `IOS_WITH_WIDGET` 为 `no`，再运行构建即可。此时即使打开实时活动开关，也不会创建系统活动。

实时活动只能在前台发起，需要系统允许。灵动岛还要求硬件支持。锁屏仅显示当前阶段与进度百分比，不展示任务名称、相簿名或照片标识。App 被挂起时进度可能停留在最后一次更新，长时间未刷新会显示过期提示。

## 可选的 Ad Hoc 签名

适用于 Apple Developer Program 成员及已登记的测试 iPhone。需要 Apple Distribution 证书（含私钥的 .p12）、密码以及与 Bundle ID、证书和设备 UDID 匹配的 Ad Hoc 描述文件。该流程不上传到 App Store 或 TestFlight。

在仓库 **Settings → Secrets and variables → Actions → Variables** 添加两个变量。

| 变量 | 内容 |
| --- | --- |
| `IOS_BUNDLE_ID` | 开发者后台登记的显式 App ID，例如 `com.yourname.PhotoCurator` |
| `IOS_TEAM_ID` | Apple 团队的 10 位标识 |

在仓库 **Settings → Environments** 新建 `ios-signing`，建议仅允许默认分支部署并设置人工审核。将以下内容放入该环境的 **Environment secrets**。

| Secret | 内容 |
| --- | --- |
| `IOS_P12_BASE64` | 含证书和私钥的 P12 二进制文件的 Base64 |
| `IOS_P12_PASSWORD` | 导出 P12 时使用的非空密码 |
| `IOS_PROFILE_BASE64` | Ad Hoc 的 .mobileprovision 文件的 Base64 |
| `IOS_WIDGET_PROFILE_BASE64` | 可选。扩展专用的 Ad Hoc 描述文件的 Base64，缺省时签名步骤只构建主 App |

签名包需要实时活动时，为同一个开发团队注册第二个显式 App ID，在主 App 的 Bundle ID 后附加 `.Progress`，例如 `com.yourname.PhotoCurator.Progress`。使用同一张分发证书，并将主 App 支持的全部测试设备加入扩展的描述文件。使用与主 App 相同的 Base64 转换方法填写可选 Secret。仓库变量 `IOS_WITH_WIDGET=no` 也会禁用签名包中的扩展。

在可信电脑上分别运行下面的 PowerShell 命令，每执行一条就粘贴到相应 Secret。证书文件应置于项目以外。Base64 属于编码，仍需保密。

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("D:\Signing\distribution.p12")) | Set-Clipboard
[Convert]::ToBase64String([IO.File]::ReadAllBytes("D:\Signing\PhotoCurator.mobileprovision")) | Set-Clipboard
```

进入 **Actions → Build Photo Curator → Run workflow**，选择仓库默认分支和 `ad-hoc`。普通构建成功后，独立的签名任务才会读取凭据，校验描述文件、创建临时钥匙串、归档、导出并检查签名。下载 `PhotoCurator-AdHoc` 中的 IPA，使用支持 Ad Hoc 分发的设备管理工具安装到登记的设备。签名产物保留 7 天，内含签名和设备描述信息，注意仓库和下载权限。

## 首次连接与任务恢复

旧服务器离线时，直接点首页「设置连接」或底部「设置」，无需等待启动检查结束。换地址时需重新输入 API Key，原设备 UUID 可保留。点击「测试连接并保存」后，协议检查和任务列表请求各有 6 秒超时，均不自动重试。测试失败、点「取消测试」或离开设置页都会保留原有连接。正在上传或同步相簿时可先编辑地址，暂停上传或等待同步结束后再保存。回到首页可下拉重新检查连接。

1. 启动 Windows 上的服务端，确保手机和电脑处于可互访的可信局域网，端口允许局域网访问。在 App 设置中填写电脑地址，例如 `http://192.168.1.10:8000`，不带 API 路径。输入服务端 API Key，允许本地网络访问，点「测试连接并保存」。HTTP 会明文传输密钥、照片和元数据，请勿将服务暴露在公网。
2. App 首次运行生成独立设备 UUID，无法直接读取 Pythonista 的钥匙串。如果要在**同一部 iPhone、同一照片库**续用原任务，在 Pythonista 的「设备标识与恢复」复制原 UUID，在 Swift App 的设置中打开「恢复原设备标识」并填写。服务端查到对应任务后才保存该标识。不要同时用两个客户端执行同一任务。更换设备、图库或签名身份后，照片和相簿的本机标识不保证可用。
3. 首次建议用「手动选图」和「快速分析」测试一张截图及两张普通照片。请授予照片读写权限。选用有限访问时只能读取获准的照片，创建或回读相簿可能受限，建议使用完全访问。全图库扫描包含可见图片和连拍成员，排除隐藏照片和独立视频。
4. 任务可独立创建，模式和批次大小创建后固定。已有任务可以继续、查看执行历史、完成后增量扫描或重新全量分析。相簿按任务隔离，只添加照片关联，不删除原片或移除原相簿成员。

| 模式 | 上传内容 | 每次请求 |
| --- | --- | --- |
| 快速分析 | 最长边 1024 像素的 JPEG 缩略图 | 默认 8 张，可调为 1 至 20 张 |
| 高清复核 | 静态原件，实况照片只取主图 | 1 张 |
| 实况复核 | 普通原图，实况照片上传主图和配对 MOV | 1 张 |

服务端收齐一批后才解码原图、提取 MOV 关键帧。上传回执表示收件成功，后续发现的损坏素材会列入执行详情的异常列表。电脑暂存原件至批次发布，分析失败时保留原件供重试。三种模式的截图均只传缩略图。原图可能包含定位信息，实况视频可能含声音。当前服务端接受 JPEG、PNG 和 HEIC/HEIF 原图，最多 32 MiB、6400 万像素，视频最多 64 MiB、6 秒。遇到 RAW、裁剪后尺寸不符或超限素材，可从执行详情选择快速重试。iCloud 原件可能需要等待下载。

## 首页和我的任务

首页展示当前上传任务、速度、暂停与继续、本机队列。我的任务按执行展示上传、分析、同步三段进度。点开任务可进入历史记录、批次和产出相簿。普通保留照片从批次网格查看。

相簿按任务汇总最新成功结果，封面、网格和详情预览均来自本机图库。相簿仅有原来的截图、模糊与闭眼、杂物和连拍备选。已发布但尚未同步的结果也可以查看。评分、语义分类和理由、实况选帧记录由服务端按照片返回。截图跳过视觉及语义分析。

## 扫描、队列与恢复

开发版与同目录下新版服务端配套使用。两端采用新数据库结构，直接使用新库，不会迁移或删除已有数据库。

在设置中点「查找局域网服务器」浏览 `_photocurator._tcp` 广播，点选后只会解析 IPv4，需核对地址并确认，再测试连接。广播无法证明电脑身份。换地址时需输入密钥。

- 新建任务或继续已有任务时加入本机队列。首页可以继续添加、查看和移出排队项，当前任务上传结束后自动执行下一项。同一个任务同时仅排队一次。暂停、重启或网络连接异常后，可在首页点「继续队列」。移出排队项不影响服务端历史。
- 首次扫描每页提交最多 1000 条照片元数据。服务端接收末页时自动封存并分批，每批上限由服务端配置，默认 500 张。最后一批按实际张数处理。已封存的执行不需要重新选图。重启时本机队列能复用已确认的手选 ID，尚未封存且已移出队列的手选任务需要重新选择。
- 建立清单时先在本机按页读取元数据计算快照指纹，随后分页面提交。未封存时恢复会再读取本机元数据，若指纹和数量一致，从服务端 received 的位置续传。若末页回执丢失，可安全重发该页，恢复已封存的执行时直接核对上传状态。快照变化仅替换未封存的清单，保留原执行 ID。校验期间不下载或上传原片。
- 服务端收齐清单后自动允许上传，App 无需单独发起封存请求。空增量在创建执行或重建草稿时直接完成，无需上传空页或照片。App 读取 upload_status、analysis_status、sync_status 独立展示进度。上传阶段以服务端 COMPLETED 为准，结束后无需发送完成通知。相簿尚未同步时，分析和后续上传仍能继续。
- 完全授权的全图库任务按执行记录保存 PhotoKit 变更令牌。仅在整次执行同步成功且没有异常照片后推进。变更历史不可用、权限有限、候选超过 1 万项、恢复时缺少令牌或存在异常时，下一次按全量元数据重新核对。没有变更时允许提交空增量。手选任务始终按本次选择核对，手机上删除照片不会删除服务端记录。
- 按执行查询缺失页，每次最多 100 个 ID。请求超时先核对入库结果，再补传缺失照片。分析积压或暂存空间暂时不足时，等待电脑恢复接收。若返回 507，请先处理电脑上的失败批次或调高原件暂存额度，再继续原任务。
- 前台轮询 `GET /runs/active`，仅接收当前设备未完成执行的摘要。首次加载、发现新任务或执行完成时再刷新任务列表。批次详情的「处理记录」可查看阶段、重试与迁移事件。
- 结果就绪后按系统相簿 ID 操作，每次写入最多 100 张，完成回读才发送 ACK。电脑发布一批后即可继续分析下一批。App 在前台独立同步，失败时在任务详情重试。跨批连拍使用同一次执行中已发布的保留照片。
- 无法读取的单张素材或服务端明确标记的媒体错误可单独登记。整组超限或含损坏文件时，按半拆分定位异常。协议、权限和空间错误以及持续断网会暂停任务，避免误判整批。后续上传出错时，已就绪的前序批次仍会完成同步。已隔离的照片不计入成功数。任务详情和执行历史可查看原因，选择单张、多张或全部重试，也可以改为快速分析，或继续保留为已跳过。每次重试保留独立执行记录。

## 性能与后台

设置 → 性能与后台提供以下起始值。真机上的合适参数取决于设备、iCloud 原件位置、无线网络及电脑解码能力。

| 模式 | 并发读取 | 并发上传 | 预加载张数 | 每次上传 |
| --- | ---: | ---: | ---: | ---: |
| 快速分析 | 4 | 2 | 32 | 8 |
| 高清复核 | 2 | 2 | 4 | 1 |
| 实况复核 | 1 | 1 | 2 | 1 |

读取、上传都设为 1 即串行。预加载限制同时准备的分组数，至少保留 1 组，最多 8 组。快速分析还利用 PhotoKit 缓存预热。首页显示本机各阶段耗时、有效上传速度和按秒采样的内存峰值。上传速度按本轮上传成功素材字节除以传输阶段用时计算，包含导出等待。

- 服务端连接默认禁用蜂窝。iCloud 原件下载遵循 iOS 的网络设置。网络异常时等待连接恢复并有限退避重试，默认 3 次。丢失上传或 ACK 回执时先查询服务端。达到重试上限后，队列保留等待继续。
- 后台上传、系统安排后台处理和本地通知均默认关闭。开启后台上传仅适用于信任且不重定向的服务器，后台 URLSession 可能自动跟随跳转。系统负责已提交的文件，不能保证强制退出后继续上传。重新打开时继续队列会先等待系统仍在处理的请求，再核对缺失 ID。
- 前台扫描会临时防止自动锁屏。后台处理使用 BGProcessingTask，需完全照片权限，只接续已封存任务。调度时机、时长和锁屏期间可访问的资源均由 iOS 决定。系统不保证扫描能在后台完成，遇到需要确认的操作时请返回前台。
- 服务器保留任务、执行、分析结果和同步状态。当前地址、API Key 和设备标识保存在本机钥匙串。仅开启后台处理后允许首次解锁后的锁屏期间读取连接配置。SwiftData 保存排队意图、手选 ID、变更令牌、后台请求文件名与重试次数。临时文件在请求结束后清理，后台传输目录排除在备份外。
- 包含扩展且系统允许实时活动时，锁屏和支持灵动岛的机型可显示阶段及百分比。系统挂起时进度可能滞后。锁屏不会展示照片 ID、任务名或相簿名。

## 代码与验证

| 位置 | 说明 |
| --- | --- |
| `App/PhotoCuratorApp.swift`、`App/TaskViews.swift` | 首页、任务表单、设置、历史和批次进度 |
| `App/AppModel.swift`、`App/Keychain.swift` | 状态管理、暂停、锁屏和连接设置 |
| `App/PhotoLibrary.swift`、`PhotoReader.swift`、`PhotoChanges.swift` | 图库枚举、异步读取、变更令牌、相簿回读 |
| `App/LocalStore.swift`、`BackgroundTransfers.swift`、`BackgroundCoordinator.swift` | SwiftData、后台传输、系统调度及本地通知 |
| `Widget/`、`Shared/`、`App/LiveProgress.swift` | 锁屏实时活动和灵动岛 |
| `Core/UploadScheduler.swift`、`ScanQueue.swift`、`RetryPolicy.swift` | 有限并发、异常隔离、队列恢复、幂等和重试 |
| `Core/ManifestSnapshot.swift` | 分页计算快照指纹，核对恢复位置 |
| `Core/Workflow.swift` | 清单分页、持续上传和独立同步确认 |
| `Core/Protocol.swift`、`Core/Client.swift`、`Core/Multipart.swift`、`Core/Connection.swift` | 网络契约、请求体、地址校验 |
| `Tests/` | Swift 核心单测，含临时服务端和合成截图生成的响应样本 |
| `project.yml`、`scripts/`、`.github/workflows/ios.yml` | 工程生成、编译、签名和归档 |

在 Mac 上可运行 `swift test`、`bash scripts/generate.sh`、`bash scripts/unsigned.sh`。Xcode 工程由配置生成，持久修改请编辑 `project.yml`。Windows 可以直接编辑源码并推送，构建结果以 Actions 日志为准。

真机验收建议依次验证局域网授权、手选与全图库、实况配对资源、暂停后恢复、相簿回读、增量去重。在服务端设置每批 100 张后上传 101 张图，应得到 100 张和 1 张两个批次。重复增量扫描且照片无变化时应无素材上传。还应测试照片不可用、关闭 Wi-Fi、批次 ACK 前退出、后台唤醒、通知关闭及相簿重命名。
