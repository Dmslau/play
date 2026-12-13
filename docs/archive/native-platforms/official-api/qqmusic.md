# QQ 音乐接口

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

## 源码

| 文件 | 内容 |
| --- | --- |
| `QQMusic/QQMusicAPI.swift` | 全部业务接口与取流（`QQMusicAPI`，按账号实例化） |
| `QQMusic/QQMusicAuth.swift` | QQ 扫码登录、Cookie 保存、`g_tk`、凭证续期 |
| `QQMusic/QQMusicAdditionalLogin.swift` | 微信扫码登录与「QQ 音乐 App」扫码登录（MQTT over WebSocket） |
| `QQMusic/QQMusicCollectionTransport.swift` | 收藏与歌单写入用的签名请求、QIMEI 设备标识、会话失效判断 |
| `QQMusic/QQMusicPlaybackCache.swift` | 播放链路的短时缓存（vkey、CDN 节点、在途请求合并） |
| `QQMusic/QQPlaybackError.swift` | 取流失败原因 |
| `QQMusic/QQAudioSource.swift` | 作为其他平台歌曲音源的取流 |

协议参考见 `ThirdPartyNotices/QQMusicProtocolReferences.md` 与 `ThirdPartyNotices/Beans-Music.md`。

## 传输

| 地址 | 用途 |
| --- | --- |
| `POST https://u.y.qq.com/cgi-bin/musicu.fcg` | 主接口。请求体为 JSON，每个键是一次调用：`{"comm": {...}, "req_0": {"module": ..., "method": ..., "param": {...}}}`，可一次合并多个调用 |
| `https://u6.y.qq.com/cgi-bin/musics.fcg` | 带签名的同类接口，收藏与歌单写入使用 |
| `https://c.y.qq.com/...fcg` | 旧版网页接口，主要用作回退 |
| `https://api.tencentmusic.com/tme/trpc/proxy` | 申请 QIMEI 设备标识 |
| `https://y.gtimg.cn` | 封面与头像图片 |

- `comm` 里带 `uin`、`g_tk`、`ct`、`cv`、`platform`。`g_tk` 由 Cookie 中的 `qqmusic_key`（或 `qm_keyst`、`wxskey`）计算。
- 登录凭证以 Cookie 形式发送（`uin`、`qqmusic_uin`、`qm_keyst`、`qqmusic_key`）。musicu 返回 1000、104400、104401，或网页接口返回 4000 时视为登录失效（`QQMusicSessionError.expired`）。

## 登录

| 渠道 | 流程 |
| --- | --- |
| QQ 扫码 | `xui.ptlogin2.qq.com` 握手 → `ssl.ptlogin2.qq.com/ptqrshow` 取二维码 → `ptqrlogin` 轮询 → `check_sig` 拿到 `skey`、`p_skey` → `graph.qq.com/oauth2.0/authorize` 换 code → musicu `QQConnectLogin.LoginServer.QQLogin` 换 `qqmusic_key` |
| 微信扫码 | `open.weixin.qq.com/connect/qrconnect` 取二维码 → `lp.open.weixin.qq.com/connect/l/qrconnect` 轮询 → 换取 musicu 登录 |
| QQ 音乐 App 扫码 | 生成二维码后连接 `wss://mu.y.qq.com/ws/handshake`（MQTT），等待手机端确认 |

账号信息与续期：`music.UserInfo.userInfoServer.GetLoginUserInfo`、`VipLogin.VipLoginInter.vip_login_base`、`music.login.LoginServer`、`music.getSession.session`。续期只针对当前账号进行，因为其他客户端持有同一份凭证的副本，续期会让它们的登录失效。

## 业务接口（musicu 模块）

| 分类 | 模块.方法 |
| --- | --- |
| 搜索 | `music.search.SearchCgiService.DoSearchForQQMusicDesktop`、`music.smartboxCgi.SmartBoxCgi.GetSmartBoxResult`（联想）、`music.musicsearch.HotkeyService.GetHotkeyForQQMusicMobile`（热词） |
| 歌单读取 | `music.srfDissInfo.DissInfo.CgiGetDiss`、`music.musichallSong.PlayListDataServer.GetUserPlaylist`、`music.playlist.PlayListDataServer.GetPlaylistDetail`、`music.musicasset.PlaylistBaseRead.GetPlaylistByUin`、`music.musicasset.PlaylistFavRead.CgiGetPlaylistFavInfo` |
| 歌单写入 | `music.musicasset.PlaylistBaseWrite.AddPlaylist / DelPlaylist / EditPlaylist`、`music.musicasset.PlaylistDetailWrite.AddSonglist`、`music.musicasset.PlaylistFavWrite.FavPlaylist`、`music.musicasset.AlbumFavWrite.FavAlbum` |
| 排行与歌单广场 | `musicToplist.ToplistInfoServer.GetDetail`、`music.playlist.PlaylistSquare`、`music.web_category_svr.get_hot_category`、`music.playlist.PlayListCategory.get_category_content` |
| 新歌新碟 | `newsong.NewSongServer.get_new_song_info`、`newalbum.NewAlbumServer.get_new_album_info` |
| 推荐 | `music.srfDissInfo.aiDissInfo.uniform_get_Dissinfo`（每日推荐）、`music.recommend.TrackRelationServer.GetRadarSong / GetSimilarSongs / GetSongLabels / GetRelatedPlaylist`、`music.radioProxy.MbTrackRadioSvr.get_radio_track`（电台）、`music.srfDissInfo.RecommendPlaylist.GetRecommendPlaylist` |
| 歌手 | `music.musichallSinger.SingerList.GetSingerListIndex`、`music.musichallSinger.SingerInfoInter.GetSingerDetail`、`music.SimilarSingerSvr.GetSimilarSingerList`、`music.concern.RelationList.GetFollowSingerList` |
| 专辑 | `music.musichallAlbum.AlbumListServer.GetAlbumList`、`music.musichallAlbum.AlbumSongList.GetAlbumSongList` |
| 歌曲 | `music.pf_song_detail_svr.get_song_detail_yqq`、`music.musichallSong.OtherVersionServer.GetOtherVersionSongs`、`music.musicasset.SongFavRead.GetSongFansNumberById` |
| 歌词 | `music.musichallSong.PlayLyricInfo.GetPlayLyricInfo`，回退 `c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg` |
| 听歌排行 | `music.individuation.ListenReportSvr.GetRank` |
| 首页 | `music.UnifiedHomepage.UnifiedHomepageSrv.GetHomepageHeader` |
| 云盘 | `music.WeiyunMusic.WeiyunMusicRead.GetMatchAudio` |

旧版网页接口（`c.y.qq.com`）：`fcg_musiclist_getmyfav`（我喜欢）、`fcg_ucc_getcdinfo_byids_cp`（歌单详情）、`fcg_myqq_toplist`、`fcg_v8_toplist_cp`（排行）、`fcg_global_comment_h5`（评论）、`smartbox_new`（联想）、`fcg_user_created_diss`（自建歌单）、`fcg_get_profile_homepage`、`fcg_get_profile_order_asset`（收藏）。

## 取流

入口是 `QQMusicAPI.playback(songmid:mediaMid:quality:)`，返回 `(result: SongURLResult?, refusal: QQPlaybackError?)`。

1. 文件名为「音质前缀 + `songmid` + `media_mid` + 扩展名」（官方网页格式；另带几种旧格式作兼容），前缀按音质选：

   | 前缀 | 音质 | 格式 |
   | --- | --- | --- |
   | `C400` | 低码率 | m4a |
   | `M500` | 标准 128k | mp3 |
   | `M800` | 较高 / 极高 320k | mp3 |
   | `F000` | 无损 | flac |
   | `RS01` | Hi-Res | flac |

   QQ 自己的臻品母带与全景声不支持，`hires`、`sky`、`jymaster` 都按 `RS01` 请求。
2. 同一次 musicu 请求里调用 `CDN.SrfCdnDispatchServer.GetCdnDispatch` 和 `vkey.GetVkeyServer.CgiGetVkey`，得到 `purl` 与 CDN 节点。缺 `media_mid` 时先查歌曲详情；已有时详情与第一档 vkey 并行，用各档文件大小跳过明确没有文件的档位。
3. 从期望档位往下回退：期望档 → `F000` → `M800` → `M500` → `C400`。
4. 节点为接口下发的节点加上备用节点 `isure.stream.qqmusic.qq.com`、`dl.stream.qqmusic.qq.com`、`ws.stream.qqmusic.qq.com`、`streamoc.music.tc.qq.com`。域名节点一律用 HTTPS，按 IP 下发的节点只能用 HTTP。每个地址先探测再返回；`RS01`、`F000` 会读文件头核对实际音质，不符的跳过。
5. 返回结果没有回显账号时，先用只读接口确认登录状态：登录有效说明是无权限，登录失效则续期一次再请求。

`QQMusicPlaybackCache` 缓存 vkey、可用节点和「某档没有文件」的结论，并合并同一首歌同一档的并发请求，播放、音质菜单和预取共用一次请求。

其他方法：

- `qualityOptions(songmid:mediaMid:)`：音源优选的音质列表。
- `averageBitrates(songmid:)`：QQ 只给文件大小，按 `size_128mp3`、`size_320mp3`、`size_flac`、`size_hires` 除以时长估算码率，界面显示为估算值。
- `songURL(songmid:mediaMid:br:)`：按指定前缀取地址，下载使用。

### 失败原因（`QQPlaybackError`）

| 情况 | 说明 | 是否算明确答复 |
| --- | --- | --- |
| `loginExpired` | 登录已失效 | 否 |
| `loginUnrecognized` | 请求没有被识别为已登录 | 否 |
| `needsLogin` | `midurlinfo.result` 为 0 或 104003 且未登录 | 是 |
| `needsMembership` | 同上但已登录：会员、付费专辑或无版权 | 是 |
| `fileMissing` | 节点上没有该文件 | 是 |
| `refused(code)` | 其他拒绝码 | 是 |
| `http` / `invalidResponse` | 接口异常 | 否 |

只有明确答复会作为「没有音源」记入 `AudioSourceFailureMemory`；其余被当作可能的网络问题。多次尝试时 `moreTelling` 保留信息量更大的原因（登录问题 > 权限 > 拒绝 > 缺文件 > 接口异常）。

### 作为其他平台的音源

`QQAudioSource` 用歌名和歌手调用 `searchSongs` 匹配（结果缓存在 `AudioSourceMatchCache`），再走上面的 `playback`。音质标题使用估算码率。

## 测试

`QQMusicPlaybackTests`（取流、回退与错误判断）。
