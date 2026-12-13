# 统一音质名称与码率显示

[返回架构说明](README.md)

更新：2026-12-12。期望音质与换源时的满足标准见[播放链路](playback-pipeline.md#期望音质)。

## 档位名称

同一档音质在所有平台、播放页标签、音源优选与下载列表中只用一个名称（`AudioQuality.displayName`）：

| `AudioQuality` | 名称 | 通常对应 |
| --- | --- | --- |
| `standard` | 标准 | 128 kbps 有损 |
| `higher` | 较高 | 192 kbps 有损 |
| `exhigh` | 极高 | 320 kbps 有损 |
| `lossless` | 无损 | 16 bit FLAC |
| `hires` | Hi-Res | 24 bit 及以上 |
| `jyeffect` | 高清臻音 | 网易云特有 |
| `sky` | 全景声 | 多声道混音，单独的开关「优先全景声」 |
| `jymaster` | 母带 | 母带 |

平台自有的名称指的是另一种产品时，写在括号里（`brandName`），例如「母带（蝰蛇超清）」「全景声（蝰蛇全景声）」。平台描述设置 `namesOwnQualityTiers` 时使用平台自己的档位名。

内部保留原请求键（`rawValue`），兼容已保存的偏好与缓存。插件在 `playback.audio@1` 中按这些 id 声明和返回音质。

## 码率

码率只用于展示，不决定档位：不能因为码率高就把无损升级为 Hi-Res。

- 优先使用平台或插件直接给出的码率。
- 没有时用同一档位的文件大小与时长估算（`bytes × 8 ÷ 秒`），显示“约”。不使用另一档位的大小或时长。
- 两者都没有时只显示名称，不显示零码率或编造的固定值。
- 数值最多保留一位小数，删除末尾 `.0`：`935088 bps` 显示 `935.1 kbps`，`128001 bps` 显示 `128 kbps`。

格式为「名称 · 320 kbps」，估算值为「名称 · 约937.7 kbps」（`AudioQualityOption.unifiedTitle`，见 `Core/Models/Models.swift`）。

服务端降级后按实际返回的档位显示，而不是所选偏好。详情页当前音质标识只显示档位文字，码率出现在展开后的列表中。

## 偏好

期望音质按网络分两条（Wi-Fi / 蜂窝，Mac 为常规网络 / 个人热点与低数据模式），档位为标准、较高、极高、无损、Hi-Res、母带、最高。「最高」是独立保存的持久偏好（`settings.alwaysHighestAudioQuality`），当前歌曲只能播放低档时仍保留，并随偏好同步。下载另有自己的音质选项，可跟随播放音质。

## 验证

```sh
swift test --filter 'UnifiedAudioQuality|MusicProviderTests'
```
