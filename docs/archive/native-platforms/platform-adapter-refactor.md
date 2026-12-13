# 平台适配层重构方案

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../architecture/plugin-system.md)。

[返回架构说明](../../architecture/README.md)

状态：阶段 0–8 及第 9 节的收尾已实施（2026-12-09，分支 `refactor/platform-adapter`），结果见第 9 节。

## 1. 背景与现状

接入平台分两层，现状差异很大：

| 层 | 现状 | 评价 |
| --- | --- | --- |
| 音源层（换源取流） | `AudioSource` 协议 + 每平台 40–90 行适配器，`AudioSourceResolver` 只做调度 | 结构清楚，基本保留 |
| 平台层（目录、账号、歌单、写操作、播放地址） | 网易云实现与总入口混在 `NeteaseAPI`；其余平台集中在 1858 行的 `PlatformMusicAPI`，按 `if provider == …` 链分流 | 需要重构 |

以最近接入的波点为例：`API/Bodian/` 之外仍有 23 个文件、134 处 `.bodian` 引用，接入提交共改了 71 个文件。具体分布：

- `NeteaseAPI.swift`：69 处 `MusicProviderContext.shared.current` 判断，例如 `createPlaylist` 内有 4 条 `if current == .kugou / .qq / .qishui / .bodian`。
- `PlatformMusicAPI.swift`：大部分公开方法里都有平台分支，且存在 `createKugouPlaylist / createQQPlaylist / createQishuiPlaylist / createBodianPlaylist` 这类按平台复制的方法。
- 账号：`MusicAccountManager` 中有 4 处 `switch provider`，`AccountStore`、`PlatformLoginSheet`（11 处判断，提示文案是嵌套三元表达式）也各有分支。
- 模型：`ProviderSong` / `ProviderPlaylist` 平铺了各平台字段（`qqMid`、`kugouHash`、`kugouCreateListID`…）；`MusicServiceMapping` 把平台写成固定属性（`netease / qq / kugou / qishui / bodian`、`qqNote / kugouNote`）。
- 界面：`Features/` 下共 45 处 `== .qq / .kugou …` 判断，另有 7 处直接调用 `qqXxx / kugouXxx` 方法。

问题不只在于改动量大：多数分支是 `if` 链而不是穷尽的 `switch`，新增平台时漏改的地方编译器不会报错，只会在运行时表现为“功能不显示”或“请求发到了错误平台”。

已有的设计方向是对的，重构时保留：`MusicServiceCatalog` 能力契约、按平台哈希出的负数 ID、`MusicProviderContext` 的请求代际与 `scope`（聚合模式）、`AudioSource` 协议。

## 2. 目标与非目标

**最终形态**：Coda 只负责界面与呈现，定义一套与平台无关的呈现模型；每个平台接入后，把自己的数据映射成这套模型。界面只认识呈现模型，不认识具体平台。映射范围包括首页推荐模块、搜索、账号（资料、会员、创建与收藏的歌单、喜欢的歌曲）、最近播放、听歌排行、榜单、详情页、评论、歌词与播放地址。

**目标**

1. 新增一个平台时，只需新建平台文件夹、实现适配器并在注册表登记；其余必须改的位置（枚举、注册表）都由穷尽 `switch` 让编译器报出来。
2. 共享代码（`Shared/`、`Player/`、`Storage/`、`Features/`）中不再出现 `provider == .某平台` 判断，改为查询能力或平台描述。
3. 每个阶段都能单独编译、测试并发版，不出现长期不能合并的大分支。

**非目标（本轮不做）**

- 不改界面和交互，不改各平台接口的调用方式。
- 不重命名共用领域模型的类型名与字段（`PlaylistSummary`、`PlaylistDetailResponse` 等）。阶段 7 只把它们从 `NeteaseAPI` 命名空间移到 `Shared`，名称不变。
- 不改任何持久化或同步数据的格式。

## 3. 硬约束

| 约束 | 原因 | 保障方式 |
| --- | --- | --- |
| `Track` / `ProviderSong` 的 JSON 编码格式不变 | `PlaybackCheckpoint`、`PlaybackSession` 经 iCloud 同步，另一台设备可能还是旧版本；离线下载与本地历史也存有 `Track` | 阶段 0 加编解码金样测试，旧 JSON 能解码，新编码与旧编码逐字节一致 |
| `PlatformMusicAPI.identifier(provider:kind:value:)` 结果不变 | 队列、缓存、离线文件都以负数 ID 为键 | 金样测试固定若干输入的输出 |
| `platform-catalog.json`、`music.savedAccounts.v1` 可读 | 本地目录缓存与钥匙串中保存的账号 | 金样测试 |
| `MusicProvider` / `ProviderSongSource` 的 rawValue 不变 | 偏好、账号 ID 前缀、同步数据都在使用 | 不改 rawValue |
| 聚合模式语义不变 | `MusicProviderContext.scope` 让并发请求各自读到自己的平台 | 适配器不读 `MusicProviderContext.current`，它的平台是固定的；代际检查留在入口层 |
| 保留各平台现有的细微差异 | 例如删除歌单后只有酷狗、网易云调用 `SidebarResources.libraryChanged()`，QQ、汽水、波点不调用 | 迁移时逐项列出差异；需要统一的单独提交并注明 |

## 4. 目标结构

### 4.0 呈现模型

呈现模型是 Coda 与平台之间唯一的数据契约，放在 `Shared/Platform/Models/`：

| 领域 | 呈现模型 | 说明 |
| --- | --- | --- |
| 内容对象 | `Track`、`PlaylistSummary`、`AlbumSummary`、`ArtistSummary` | 沿用现有类型与编码格式；平台在映射时注册稳定 ID |
| 首页 | `HomeSection`：标识、标题、副标题、版式（歌曲列表 / 歌单货架 / 电台货架 / 专辑货架 / 歌手货架 / 榜单卡片 / 场景卡片 / 每日推荐卡片）、是否需要登录、内容 | 平台返回有序的分区列表，界面按版式渲染；取代现在写死在界面与 `HomeDiscoverySlot` 里的各平台模块（`forYou`、`hiddenGems`、波点的 5 个模块、汽水听歌场景等） |
| 搜索 | `SearchPage`：单曲、歌手、专辑、歌单分页结果，热搜词与输入联想 | 取代 `NeteaseAPI.SearchResult` |
| 账号 | `AccountSummary`：昵称、头像、用户 ID、会员快照（沿用 `MusicMembershipSnapshot`） | 会员查询由平台实现，界面只显示快照 |
| 音乐库 | 创建的歌单、收藏的歌单、喜欢的歌曲、收藏的专辑、关注的歌手、最近播放、听歌排行、云盘 | 每项一个平台方法，返回上面的内容对象；“我喜欢”歌单由平台标记，界面不再判断 |
| 详情 | 歌单、专辑、歌手详情与分页 | 取代 `NeteaseAPI.PlaylistDetailResponse` 等 |
| 播放相关 | 播放地址、音质选项、歌词、评论 | 沿用 `SongURLData`、`AudioQualityOption`、`LyricResponse`、`SongCommentsPage` |

平台专属但有通用价值的展示（汽水听歌场景、QQ 分类歌单）也用通用版式表达：场景卡片版式与“分类歌单”浏览页。真正只此一家、无法抽象的能力（网易云心动模式、评论写入），通过能力检查进入专属入口。

```
Core/API/
  Shared/
    Platform/
      MusicPlatform.swift          // 适配器协议与各能力子协议
      PlatformDescriptor.swift     // 名称、登录提示、首页模块、标题等静态描述
      PlatformRegistry.swift       // MusicProvider → 适配器（穷尽 switch）
      PlatformCatalogStore.swift   // 从 PlatformMusicAPI 拆出的目录缓存、ID 注册与模型转换
      MusicLibrary.swift           // 统一入口：按 ID 找归属平台、scope、代际检查
      Models/                      // 阶段 7 从 NeteaseAPI 移出的共用类型；阶段 8 的平台引用
    MusicServiceCatalog.swift      // 能力契约：由各适配器声明汇总而成
  Netease/NeteasePlatform.swift
  QQMusic/QQPlatform.swift
  Kugou/KugouPlatform.swift
  Qishui/QishuiPlatform.swift
  Bodian/BodianPlatform.swift
```

### 4.1 适配器协议

按能力拆成小协议，平台只实现自己支持的部分，不需要为不支持的方法写空实现：

```swift
@MainActor
protocol MusicPlatform: AnyObject {
    var provider: MusicProvider { get }
    var descriptor: PlatformDescriptor { get }
    /// 每项能力对应的接口说明，供能力契约与文档使用；没有的能力不出现。
    var endpoints: [MusicServiceFeature: PlatformEndpoint] { get }
    var account: any PlatformAccount { get }
}

protocol PlatformCatalogReading   { search, playlistDetail, album, artist, artistAlbums, topLists, toplistPreview, lyric, comments }
protocol PlatformRecommending     { recommendedPlaylists, recommendations(fm:), dailySongs, homeDiscovery }
protocol PlatformLibrary          { userPlaylists, favorites, like, likedAlbums, followedArtists, recentSongs, playRecords }
protocol PlatformPlaylistEditing  { createPlaylist, deletePlaylist, renamePlaylist, updateTracks, subscribePlaylist }
protocol PlatformCollecting       { setAlbumSaved, isAlbumSaved, setArtistFollowed, isArtistFollowed }
protocol PlatformCloud            { cloudSongs, upload, delete }
protocol PlatformPlayback         { songURLs, audioQualities, audioQualityOptions, reporter }
```

（以上为方法分组示意，签名沿用 `PlatformMusicAPI` 现有方法，迁移时逐个确定。）

### 4.2 能力契约与适配器保持一致

- `MusicServiceMapping` 改为每个适配器提供的 `endpoints` 字典，`qqNote / kugouNote` 并入 `PlatformEndpoint.note`。`MusicProvider.supports(_:)` 的语义不变：仍是“该平台对这项能力登记了接口”。
- 新增一致性测试：凡登记了 `.playlistCreation` 等写能力的平台，其适配器必须遵循对应子协议，反之亦然。这样能力表和实现不会再各说各话。
- `music-api-mapping.md` 与 `music-platforms.md` 的表格仍以能力契约为准，数据来源从结构体字段改为各适配器的声明。

### 4.3 平台描述

散落在 `MusicProvider` 扩展和界面里的平台常量集中到 `PlatformDescriptor`：显示名、登录提示与扫码 App 名、`homeModules`、`homeDiscoverySlots`、`dailySongsTitle`、`playlistSectionTitle`、品牌色与标识（`MusicProviderStyle`、`PlatformMark`）、是否支持歌单改名等。界面里的 `provider == .qishui ? … : …` 改为读取描述字段。

### 4.4 统一入口

`MusicLibrary` 取代 `NeteaseAPI` 现在兼任的分流职责：

```swift
static func deletePlaylist(id: Int) async throws {
    try await MusicLibrary.withOwner(of: id) { platform in
        guard let editor = platform as? PlatformPlaylistEditing else { throw MusicProviderError.unsupported }
        try await editor.deletePlaylist(id: id)
    }
}
```

`withOwner(of:)` 封装现有的 `route(for:)` + `scope` 逻辑；不带 ID 的操作用 `MusicLibrary.current`。网易云同样作为一个适配器挂在注册表里，不再是“默认分支”。

### 4.5 注册表

```swift
enum PlatformRegistry {
    static func platform(for provider: MusicProvider) -> any MusicPlatform {
        switch provider {           // 穷尽 switch：新增枚举值时编译器会指出这里
        case .netease: NeteasePlatform.shared
        case .qq: QQPlatform.shared
        case .kugou: KugouPlatform.shared
        case .qishui: QishuiPlatform.shared
        case .bodian: BodianPlatform.shared
        }
    }
}
```

## 5. 分阶段实施

每个阶段一个或几个提交，阶段结束时都要满足：`swift test` 通过；Mac 开发版部署并抽查；分支检查脚本的计数不增加。

### 阶段 0：安全网（不改行为）

- 金样测试：`identifier(provider:kind:value:)` 的固定输出；各平台 `ProviderSong` / `Track` 的旧 JSON 解码与重新编码一致；`platform-catalog.json` 与保存账号的解码。
- 分支检查脚本 `Scripts/check-platform-branches.sh`：统计平台文件夹之外 `== .qq|.kugou|.qishui|.bodian|.netease` 和 `case .bodian` 等的出现次数，与仓库中记录的基线比较，只允许减少。
- 差异清单：逐个方法记录各平台的特殊行为（是否刷新侧边栏、失败时返回空列表还是抛 `unsupported`、是否需要登录），作为后续迁移的核对表。

### 阶段 1：骨架与平台描述

- 新增协议、`PlatformDescriptor`、`PlatformRegistry`，5 个适配器先只提供描述与 `endpoints`。
- `MusicServiceCatalog` 改为汇总各适配器的 `endpoints`；`MusicProvider.name`、`homeModules` 等改为读描述。
- 影响较小，主要用于验证结构是否顺手。

### 阶段 2：账号与登录

- `PlatformAccount`：当前用户 ID、导出与导入凭证、凭证有效性检查、会员查询、扫码登录（取码 / 轮询 / 取消）。
- 迁移 `MusicAccountManager`（4 处 switch）、`AccountStore`、`PlatformLoginSheet`。
- `qqLoginDidUpdate` / `kugouLoginDidUpdate` 合并为带平台信息的单一通知（可选）。
- 手动验证：每个平台切换账号、移除账号、会员状态显示；扫码登录至少走一个平台。

### 阶段 3：写操作（试点）

分支最多、单个方法最短，适合先迁：创建、删除、改名歌单，加歌、移歌，收藏歌单、专辑，关注歌手，喜欢歌曲。

- 把 `createKugouPlaylist` 等方法移到各平台文件夹，作为适配器的实现。
- `NeteaseAPI` 中对应方法的平台分支收敛为一行，转给 `MusicLibrary`。
- 按阶段 0 的差异清单核对；侧边栏刷新若要统一由入口层负责，单独提交并说明。
- 验证：已有的写操作单元测试（`KugouPlaylistMutationTests` 等）；用真实账号做写操作前需逐项征得同意。

### 阶段 4：读取与推荐

搜索、详情、榜单、推荐、首页发现、歌词、评论、个人音乐库读取。完成后 `PlatformMusicAPI` 只剩目录缓存与模型转换，改名为 `PlatformCatalogStore`。

首页在本阶段改为数据驱动：

1. 新增 `HomeSection` 与版式枚举；每个平台实现 `homeSections()`，按自己的顺序返回分区（标题由平台给出）。
2. `AggregateHomeModel` / `HomeDiscoveryModel` 改为按分区加载与缓存，`AggregateHomeView` 按版式渲染；删除 `HomeModule`、各平台专属的 `HomeDiscoverySlot` 成员以及界面中对 `.qishui`、`.bodian` 的首页判断。
3. 每日推荐、雷达、相似推荐等“精选行”同样作为分区返回，由平台决定是否提供与标题（如波点的「潮趣日推」）。
4. 首页分区的本地缓存（如汽水场景缓存）改为按分区标识统一缓存。

- 验证：聚合模式（`AggregateModeTests`、`AggregateSearchTests`、`AggregateExploreTests`），以及 Mac 上逐平台浏览首页、搜索、歌单与专辑详情。

### 阶段 5：播放相关

- `songURLs`、音质列表、播放上报（`KugouPlaybackReporter`、`CloudHistoryReporter`、`PlaybackHistoryReporter`）挂到 `PlatformPlayback`。
- 适配器可选提供 `audioSource: (any AudioSource)?`；`AudioSourceResolver.platformSources` 改为从注册表收集，`AudioSourceID(platform:)` 的 switch 随之简化。修改前先确认 `AudioSourceID` 的 rawValue 没有写入偏好或下载记录。
- 验证：`PlaybackResolutionTests`、各平台播放测试；从播放检查点恢复队列；换源与降级。

### 阶段 6：界面清理

- `Features/` 中 45 处平台判断改为能力检查或描述字段；直接调用的 `qqSimilarArtists`、`isBodianDaily` 等改为子协议方法或描述字段。
- 平台专属页面（`QQMusicBrowseView`、汽水听歌场景）保留，由描述中的首页模块和发现分类引用。
- 涉及横向货架上方控件时，按 AGENTS.md 的 iOS 16 点击规则在 16.4 模拟器验证。

### 阶段 7：网易云去中心化

前面各阶段完成后，`NeteaseAPI` 里只剩网易云自己的实现和一行转发。本阶段把它彻底降为一个普通平台。

1. **共用类型移出命名空间**：`NeteaseAPI.SearchType`、`SearchResult`、`PlaylistDetailResponse`、`CloudResponse`、`ArtistResponse`、`ArtistAlbumsResponse`、`SongDetailResponse` 等被其他平台共用的类型（共 14 个，`Netease/` 之外引用约 45 处）移到 `Shared/Platform/Models/`。名称和 `Codable` 键不变；过渡期在 `NeteaseAPI` 内保留 `typealias`，阶段结束时删除。`HomeDiscoverySlot`（现在定义在 `NeteaseHomeDiscovery.swift`，却包含 `bodian(moduleType:)`）同样移到 `Shared`。
2. **拆分 `NeteaseAPI`**：网易云的请求与解析留在 `Netease/`（`NeteaseClient` 与按功能分开的接口文件），`NeteasePlatform` 遵循各能力子协议。只有网易云有的能力（评论写入、心动模式、雷达歌单、听歌统计、云盘上传、账号同步）放进网易云专属扩展，界面通过能力检查访问。
3. **迁移调用方**：`Netease/` 之外 43 个文件、163 处 `NeteaseAPI.xxx` 调用改为 `MusicLibrary.xxx`（跨平台能力）或 `NeteasePlatform.shared.xxx`（网易云专属能力）。按文件分批进行，每批独立提交。
4. **删除守卫**：所有请求都经 `MusicLibrary` 分发到正确的适配器后，59 处 `requireNetease()` 失去作用，随最后一批迁移一起删除；`MusicProviderContext.authenticationKey` 中对网易云的特判改为由适配器提供指纹。
5. **验证**：网易云账号的登录、同步、云盘、评论、心动模式、私人 FM 逐项抽查；切到其他平台后，确认不会再有请求落到网易云。

### 阶段 8：歌曲与歌单引用收拢

`ProviderSong` 平铺了 QQ（`qqMid`、`qqMediaMid`、`qqAlbumMID`、`qqArtistReferences`）和酷狗（`kugouHash`、`kugouAlbumAudioId`、`kugouMixSongID`、`kugouAlbumId`、`kugouQualityHashes`、`kugouCloud`）的字段，平台文件夹之外约 79 处读取；`ProviderPlaylist` 也有 `qqDirectoryID`、`isQQRadio` 和 7 个 `kugou*` 字段。

1. **内存模型**：新增 `QQTrackReference`、`KugouTrackReference`，与已有的 `QishuiTrackReference`、`BodianTrackReference` 一起归入 `enum PlatformTrackReference`。`ProviderSong` 只保存一个 `reference`，`source` 由它推导。歌单同理，新增 `PlatformPlaylistReference`。
2. **编码不变**：`ProviderSong` / `ProviderPlaylist` 手写 `Codable`，编码时写出与现在完全相同的平铺键（`qqMid`、`kugouHash`、`qishui`、`bodian`…），解码时从这些键组装引用。阶段 0 的金样测试保证新旧版本可以互读。
3. **过渡**：先加计算属性 `reference`，所有读取方改用它；然后把平铺的存储属性改为由 `reference` 计算的兼容属性；最后删除兼容属性。每一步都能单独编译。
4. **使用方**：`identityKey`、`AudioSourceQuery`、`KugouPlaybackReporter`、`CustomAudioSource`、歌词匹配（`AlternativeLyricsAPI`、`AMLLLyricsAPI`）、下载页改为读取引用；需要平台句柄的地方由适配器从引用中取出，共享代码不再认识 `qqMid`、`kugouHash` 这类字段。
5. **顺序**：本阶段与阶段 2–6 没有依赖，可以在阶段 1 之后的任意时间插入。建议放在阶段 5 之前完成，这样阶段 5 改造 `AudioSourceQuery` 时可以直接使用引用。

## 6. 完成后：新增平台清单

1. `MusicProvider`、`ProviderSongSource` 加枚举值；如果该平台也提供音源，再加 `AudioSourceID`。
2. 新建 `Core/API/<平台>/`：接口、签名、登录，以及 `<平台>Platform`（描述、`endpoints`、账号、所需能力子协议）。
3. `PlatformRegistry` 登记（编译器会提示）。
4. `PlatformTrackReference` / `PlatformPlaylistReference` 各加一个 case，并在 `ProviderSong` / `ProviderPlaylist` 的编解码中登记该平台的键（穷尽 switch 会提示）；补充标识与配色资源。
5. 测试：能力与实现一致性测试会自动覆盖新平台；补充该平台的解析测试。
6. 文档：`music-platforms.md` 能力表、`official-api/<平台>.md`。

除第 1、3、4 项的少量登记外，共享代码与界面都不需要改动。

## 7. 风险与对策

| 风险 | 对策 |
| --- | --- |
| 迁移时丢失某个平台的特殊行为 | 阶段 0 差异清单逐项核对；每阶段只迁一类能力 |
| 编码格式意外变化，导致跨设备同步失败 | 金样测试纳入 `swift test`；新旧版本互相恢复播放检查点 |
| 适配器误读当前平台，破坏聚合模式 | 适配器不读 `MusicProviderContext.current`；聚合测试在阶段 3、4 必跑 |
| 阶段 7 调用方多（163 处），迁移期间新功能还在继续写 `NeteaseAPI.xxx` | 阶段 7 开始后分支检查脚本同时统计 `Netease/` 之外的 `NeteaseAPI.` 引用，只许减少 |
| 阶段 8 改动 `ProviderSong` 存储结构 | 分三步过渡，每步都跑金样测试；发版前用旧版本读取新版本写出的检查点 |
| 与 0.1.6 开发分支冲突 | 0.1.6 发布后从 `main` 新建重构分支，每个阶段单独合并 |
| 写操作无法安全实测 | 以单元测试核对请求体与成功判定；真实账号写操作逐项征得同意 |

## 8. 工作量粗估

| 阶段 | 主要改动文件 | 规模 |
| --- | --- | --- |
| 0 | 新增测试与脚本 | 小 |
| 1 | `MusicServiceCatalog`、`MusicProvider`、5 个新适配器文件 | 小 |
| 2 | 账号 3 个文件 + 5 个适配器 | 中 |
| 3 | `PlatformMusicAPI` 写操作部分、`NeteaseAPI` 约 15 个方法 | 中 |
| 4 | `PlatformMusicAPI` 其余部分、`NeteaseAPI` 约 40 个方法 | 大 |
| 5 | 播放与音源 6–8 个文件 | 中 |
| 6 | `Features/` 约 15 个文件 | 中 |
| 7 | 43 个调用方文件、`NeteaseAPI` 拆分、14 个共用类型迁移 | 大 |
| 8 | `ProviderModels`、`PlatformMusicAPI` 及约 10 个读取方 | 中 |

全部阶段都要完成。推荐顺序：0 → 1 → 2 → 3 → 8 → 4 → 5 → 6 → 7。阶段 3 做完后先回顾协议划分；如需调整，在进入阶段 8、4 之前改好。

## 9. 实施结果（2026-12-09）

分支计数（`Scripts/platform-branch-baseline.txt`）：

| 指标 | 开始时 | 现在 |
| --- | --- | --- |
| 平台文件夹之外的平台判断 | 477 | 67 |
| 网易云之外的 `NeteaseAPI.` | 163 | 0 |
| `requireNetease()` | 59 | 10 |
| `PlatformCatalogStore`（原 `PlatformMusicAPI`）中按平台命名的方法调用 | 49 | 1 |

已落实：

- 适配器：五个平台各有 `<平台>Platform`，按能力子协议（`PlatformCapabilities.swift`）提供读取、写入、播放、音质、播放上报、云盘、探索分类、首页与搜索关键词；能力与 `endpoints` 的双向一致由 `PlatformCapabilityTests` 保证，网易云也在其中。
- 两层能力：统一入口只询问面向 Coda 模型的能力（`PlatformPlaylistPages`、`PlatformChartPages`、`PlatformStreams`、`PlatformLikes`、`PlatformSongComments` 等）。返回平台模型的适配器遵循细化协议（`PlatformPlaylistReading`、`PlatformPlayback`、`PlatformFavorites`……），由目录 `PlatformCatalogStore` 映射成 Coda 的 ID；网易云的 ID 就是 Coda 的 ID，直接作答（`NeteasePlatform+Library.swift`）。
- 呈现：Coda 定义首页模块（`HomeModule`、`HomeFeedBlock`）、探索货架（`ExploreShelf`）、搜索、详情、雷达歌单与账号统计模型（`CatalogPages.swift`），平台只做映射；界面中的平台差异改为描述字段（`PlatformDescriptor`），包括账号凭证指纹（`sessionFingerprint`）与「我喜欢的音乐」常驻（`likedSongsAlwaysAvailable`）。
- 引用：歌曲、歌单只保存一个 `PlatformTrackReference` / `PlatformPlaylistReference`，`AudioSourceQuery` 同样携带引用；持久化 JSON 不变（金样测试）。
- 统一入口：`MusicLibrary`（`MusicLibrary+Routing.swift`）先按 ID 所属平台切换，再询问当前平台的能力，没有任何平台分支；平台不提供时抛出 `unsupported`，不再把其他平台的歌曲发给网易云（修复了歌词、不感兴趣、FM 垃圾桶、心动模式缺少判断的问题）。
- 播放上报：网易云的播放记录与酷狗的上报同为 `PlatformPlayReporter`，`PlayerService` 不再区分平台。

保留：

1. 登录与账号已统一：五个平台都由 `PlatformLoginSheet` 显示二维码（网易云为 `NeteaseQRLogin`），登录后经 `MusicAccountManager.saveAndActivate` 保存并启用；`AccountStore` 只有一条启动、刷新资料库、退出与导入流程，账号资料读取（`cachedAccount` / `refreshAccount`）、续期（`prepareSession`）、注销（`revokeSession`）与导入校验（`verifiedSession`）都由 `PlatformSession` 提供。凭证指纹、账号快照、离线访客范围与后台缓存歌单由描述字段决定。
2. `NeteaseAPI` 中剩余的 `requireNetease()` 保护只给网易云自己调用的请求（账号、雷达、首页），作为防误用的兜底。
3. `PlatformMark` 按平台绘制标识，属于品牌资源。

验证：`swift test` 910 项中仅已知的 3 项 `SyncTests` 失败（偶发的 `LyricsSynchronizationTests` 有时也会失败），与重构前一致。
