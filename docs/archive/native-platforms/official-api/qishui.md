# 汽水音乐接口

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

## 源码

| 文件 | 内容 |
| --- | --- |
| `Qishui/QishuiMusicAPI.swift` | 传输层、登录、业务接口，`QishuiError` |
| `Qishui/QishuiPlayback.swift` | 取流、签名请求（`signedPCRequest`）、分段下载 |
| `Qishui/QishuiAudio.swift` | 加密音频的解密与文件头解析 |
| `Qishui/QishuiPassportSession.swift` | 扫码登录与安全验证用的隔离 WebKit 会话 |
| `Qishui/QishuiPlaylistEdit.swift` | 歌单编辑 |
| `Qishui/QishuiListeningScenes.swift` | 听歌场景（feed 模式） |
| `Qishui/QishuiAudioSource.swift` | 作为其他平台歌曲的最后一个官方音源 |
| `Qishui/QishuiVerificationAssets/` | 安全验证页面用的本地资源（随包复制） |

协议与播放参考 libresoda、SodaM，许可证为 AGPL-3.0-or-later，见 `ThirdPartyNotices/Qishui-API.md`。

## 传输

| 主机 | 用途 |
| --- | --- |
| `https://beta-luna.douyin.com` | App 接口（`Host.app`）：发现页、网页版歌曲信息 |
| `https://api.qishui.com` | PC 接口（`Host.pc`）：登录、账号、曲库、播放 |
| `p3-luna.douyinpic.com` 等 | 图片 |

- 账号凭证以 Cookie 发送。返回的业务码不为 0 时抛出 `QishuiError.business(code)`，登录失效为 `.expiredLogin`。
- `/passport/web/` 和 `/passport/safe/pack_verify_ways_data` 不由 URLSession 直接请求，而是交给 `QishuiPassportSession`：在隔离的 WebKit 会话里加载 `api.qishui.com`，由官方页面 SDK 生成 `msToken`、`a_bogus` 后再发出。每次扫码流程使用独立的 Cookie 存储；只放行官方验证域名（`qishui.com`、`zijieapi.com` 等）。

## 签名请求（`signedPCRequest`）

播放（已登录）、feed、歌单编辑、新建歌单、搜索都需要签名：

1. 拼出 PC 客户端查询参数：`aid=386088`、`app_name=luna_pc`、`version_name=3.3.0`、`device_platform=windows` 等；`device_id` 用当前毫秒时间戳。
2. 有请求体时设置 `X-SS-STUB`（请求体 MD5 的大写十六进制）。
3. 把 `{url, method, body, headers, ts_ms}` POST 给外部签名服务，带 `Authorization: Bearer <令牌>`。`headers` 中包含账号 Cookie（匿名请求不带 Cookie）。
4. 签名服务返回 `x-helios`、`x-medusa` 请求头，以及 `msToken`、`a_bogus` 查询参数，加入原请求后发往 `api.qishui.com`。
5. 签名服务不可用或返回内容不完整时抛出 `QishuiError.signerFailed`。

> **安全提示**：签名服务地址为 `http://103.236.75.83:8899/sign`，是 SodaM 内置的公共默认服务（`QishuiPlayback.swift` 中的 `signerURL`、`signerToken`）。它使用明文 HTTP，每次签名都会把汽水账号的 Cookie 发给这台第三方服务器，链路上任何人都能看到。该问题在本次整理前就已存在。

## 接口清单

### 登录与账号

| 功能 | 路径 |
| --- | --- |
| 二维码 | `/passport/web/get_qrcode/`（经 `QishuiPassportSession`） |
| 轮询 | `/passport/web/check_qrconnect/` |
| App 扫码确认 | `/light/invoke/scan_login` |
| 安全验证 | `/passport/safe/pack_verify_ways_data/` |
| 账号资料 | `/luna/pc/me` |

### 曲库与发现

| 功能 | 路径 |
| --- | --- |
| 发现 | `/luna/discover/mix`（App）、`/luna/pc/discover`、`/luna/pc/discover/mix` |
| 排行 | `/luna/pc/charts/<id>` |
| 听歌场景 | `/luna/pc/feed/mode`、`/luna/pc/feed/song-tab`、`/luna/pc/feed/radio/tracks`（签名） |
| 专辑 | `/luna/pc/albums/<id>` |
| 歌手 | `/luna/pc/artists/<id>`、`/luna/pc/artists/<id>/<类型>` |
| 搜索 | `/luna/pc/search/<实体类型>`（签名 GET，未签名的请求会得到空响应） |
| 联想与默认词 | `/luna/pc/sug`、`/luna/suggest-words/default` |
| 评论 | `/luna/pc/comments` |
| 歌词 | 随歌曲信息返回（`track_v2` 或 `seo_track`） |

### 收藏与歌单

| 功能 | 路径 |
| --- | --- |
| 收藏列表 | `/luna/me/collection/artist`、`/luna/me/collection/mixed` |
| 收藏 / 取消 | `/luna/pc/me/collection/<类型>`、`.../<类型>/delete` |
| 最近播放（也是听歌上报） | `/luna/pc/me/recently-played-media` |
| 歌单详情 | `/luna/pc/playlist/detail`、`/luna/playlist/detail` |
| 我的歌单、新建 | `/luna/pc/me/playlist` |
| 删除、修改 | `/luna/pc/me/playlist/delete`、`/luna/pc/me/playlist/update` |
| 加歌、删歌 | `/luna/pc/me/playlist/media/append`、`/luna/pc/me/playlist/media/delete` |

## 取流

入口是 `QishuiMusicAPI.playback(trackID:quality:)`，返回 `PlaybackResource`，其 `url` 是本地已解密文件。

1. **取音频列表**：已登录时用签名 POST 请求 `/luna/pc/track_v2`；同时用网页身份请求 `/luna/pc/track_v2`，失败再用 `/luna/h5/seo_track`。两份结果合并。
2. **选音频**：按音质、码率、大小排序，去掉高于期望音质的。期望无损或以上时，先用 Range 请求读各加密文件的 `ftyp` 与 `moov`（几 KB 到约 170 KB，未加密），确认真实音质，只完整下载确实最好的一个。
3. **下载**：大文件分 4 段并发 Range 下载，不支持 Range 的 CDN 改为一次请求。
4. **解密**：密钥由 `play_auth` 解出（`QishuiAudio.key`），整份文件解密为临时目录 `Coda-Qishui-Audio` 下的 m4a，文件名是账号、歌曲、媒体路径、音质和密钥的 SHA-256。同一文件已存在时直接复用。
5. **核对**：解密后读本地文件头确认音质。

同一首歌同一音质的请求会合并；准备好的文件记住 10 分钟，最多 4 首，供预取后直接播放。

`playbackQualityOptions(trackID:unifiedNames:)` 返回音质菜单；给其他平台的歌用时音质名称与其他平台统一。

### 失败原因（`QishuiError`）

| 情况 | 说明 |
| --- | --- |
| `expiredLogin` | 登录已失效，需要用汽水 App 重新扫码 |
| `previewOnly` | 只返回试听片段 |
| `unavailable` | 没有可用的完整音频 |
| `encryptedAudio` | 密钥或加密文件无法读取 |
| `signerFailed` | 签名服务失败 |
| `business(code)` / `invalidResponse` | 接口拒绝或返回异常 |

`previewOnly` 与 `unavailable` 表示汽水已明确答复不提供完整歌曲（`invitesOtherSources`），同一首歌可以改由其他音源播放；其他错误下次可能成功。

### 作为其他平台的音源

`QishuiAudioSource` 只在有汽水账号时可用。因为要下载并解密整份文件，它最慢，所以由 `AudioSourceResolver.resolveLast` 在其他平台都失败后才调用，超时 20 秒。

## 测试

`QishuiMusicTests`、`QishuiFastLoadTests`。
