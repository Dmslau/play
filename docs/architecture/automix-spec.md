# AutoMix 实现说明

[返回架构说明](README.md)

更新：2026-12-12。0.1.6 起 AutoMix 整体换为 MeloX 方案（改编自 `8dc1142`，GPL-3.0-only，见 [ThirdPartyNotices/MeloX.md](../../ThirdPartyNotices/MeloX.md)），Mac 与 iOS / iPadOS 共用。此前自研 vDSP 分析引擎的设计稿见 git 历史。

## 组成

| 文件（`Sources/Coda/Core/Player/AutoMix/`） | 作用 |
| --- | --- |
| `AudioPlaybackEngine.swift` | 两端共用的播放引擎：两条 `AudioPlaybackDeck`，当前轨对外回调，备用轨只向过渡控制器汇报 |
| `AutoMixDeckTransitionController.swift` | 过渡执行：装载备用轨、淡化、低频交换、速度匹配、在过渡中点交接 |
| `AutoMixPlaybackCoordinator.swift` | 决定何时准备下一首，取得音源与分析结果，处理取消 |
| `AutoMixAudioAnalyzer.swift`、`BeatNetFeatureExtractor.swift` | 在设备上分析节拍、小节、能量与频谱（BeatNet Core ML 模型，见 [BeatNet.md](../../ThirdPartyNotices/BeatNet.md)）；分析结果只缓存在内存里 |
| `AutoMixTransitionPlanner.swift` 及各 `Scorer` / `SignalMetrics` | 联合选择前后两首的衔接位置，生成过渡方案 |
| `AutoMixFadeEnvelope.swift`、`AutoMixEqualizerEnvelope.swift`、`AutoMixTempoEnvelope.swift` | 音量、均衡与速度曲线 |
| `AutoMixPreferences.swift` | 用户选项与默认值；总开关是 `SettingsManager.automixEnabled` |

下一首的取流走播放器同一套解析（`PlaybackSourceResolver`），本地下载、缓存与边播边缓存照常使用。交接后队列、播放上报、歌词与正在播放信息由 `PlayerService` 接管。Mac 上每条轨都遵循所选输出设备（见 [automix-airplay.md](automix-airplay.md)）。

## 选项

在「设置 › AutoMix」，可一键恢复默认。

| 选项 | 取值 | 默认 |
| --- | --- | --- |
| 模式 | 智能混音、固定交叉淡化 | 智能混音 |
| 过渡长度 | 4、8、16 小节 | 8 |
| 提前结束 | 播放到结尾、提前 2 / 4 / 8 小节 | 4 |
| 固定过渡时长 | 3–20 秒 | 8 秒 |
| 提前准备时间 | 30–180 秒 | 90 秒 |
| 淡化曲线 | 等功率、平滑、线性 | 等功率 |
| 速度匹配与最大调整幅度 | 开关、百分比 | 开，5% |
| 跳过安静的开头 | 开关 | 开 |
| 分析在线歌曲 | 开关 | 开 |
| 最低分析置信度 | — | 0.42 |
| 分析失败时 | 固定交叉淡化、短交叉淡化（3 秒）、普通切歌 | 固定交叉淡化 |

过渡期间进度条下方的音质标签换成「混音中」，显示过渡进度。

## 测试

`AutoMixPreferencesTests`、`Tests/StreamingPlaybackTests/DeckTests.swift`；流式播放与双轨的主机测试用 `bash Scripts/test-streaming-playback.sh`。听感需在真机确认。
