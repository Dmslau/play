# macOS 输出设备与 AirPlay

## 为什么 `AVRoutePickerView` 在 macOS 上是死的

`RoutePickerButton` 原本在两个平台都用 `AVRoutePickerView`。这个视图路由的是
**AVFoundation 的播放对象**（`AVPlayer` / `AVSampleBufferAudioRenderer`）。
双轨引擎（`AudioPlaybackEngine`，两条基于 `AVAudioEngine` 的 `AudioPlaybackDeck`）落地之后，进程里已经没有
AVPlayer 了 —— 于是当时在 macOS 上点开这个按钮、选中 AirPlay 音箱，什么也不会发生。

iOS 不同：那里的路由是 `AVAudioSession` 的事，而 `AVAudioEngine` 正是通过
session 渲染的，所以系统 picker 仍然有效 —— iOS 保留原实现。

## macOS 的做法

CoreAudio 设备层：

- 枚举 `kAudioHardwarePropertyDevices`，保留有输出通道的设备
  （`AudioOutputDevices.current()`）。
- 系统暴露出来的 AirPlay 接收端在这个列表里就是一台普通设备，
  `kAudioDevicePropertyTransportType` 为 `kAudioDeviceTransportTypeAirPlay`
  （'airp'），在选择器里单独归入最后的 “AirPlay” 分组。
- 选中后由 `AudioOutputDevices.setDefaultDevice(_:)` 直接更改**系统输出设备**，
  与控制中心一致，其他应用的声音也会一起切换。

**这里不做 AirPlay 发现。** CoreAudio 只在 macOS 自己把接收端具体化之后
（用户在"声音"设置 / 控制中心里选过，或系统另行暴露）才发布这台设备。
撰写本文时开发机上的输出设备是 `OF27UT Pro`（`hdmi`）、`External Headphones`
与 `Mac mini Speakers`（均为 `bltn`），没有任何 `airp` 设备 —— 因为当时没有
选过 AirPlay 接收端。

## 选择器（`OutputDevicePicker`）

按钮点开的是仿控制中心“声音”模块的 popover，而不是 `Menu`：菜单放不下
空 AirPlay 分组的说明，也画不了图标圆底；播放栏里
的音量 popover 已证明 popover 在这里没有焦点/关闭问题。结构：

- **此 Mac**（内建扬声器、耳机孔 —— 靠输出 data source 'hdpn' 区分）、
  **外接设备**（有线在前、蓝牙在后，第二行是类型：USB / HDMI / 蓝牙…）、
  **虚拟设备**（仅在存在时）、**AirPlay**（始终存在；为空时给出一行说明：
  需先在控制中心或“声音”设置里选一次）；
- 底部 **声音设置…**，打开
  `x-apple.systempreferences:com.apple.Sound-Settings.extension`
  （即 `Sound.appex` 的 bundle ID），失败时退回旧 prefPane ID，再退回系统设置本身。

只列真正能选的设备：有输出通道、未隐藏、且 `DeviceCanBeDefaultDevice`
（输出域）不为假 —— 与“声音”设置的列表口径一致（`isOfferable`）。
打开时刷新一次设备与系统输出，之后由 CoreAudio 监听保持实时，勾选的始终是
系统当前的输出设备。按钮显示该设备的图标与名称，VoiceOver 读出同一名称。

## 切换设备时发生了什么

每条轨的输出单元是 `kAudioUnitSubType_DefaultOutput`，它自己跟随系统输出：无论在
Coda、控制中心里切换，还是设备断开，都由系统搬移声音，实测间断约 0.3 秒。Coda 不
保存所选设备，也不重启输出，因此没有防抖或回落逻辑。

切换后输出单元的缓冲会缩小到刚好够用，而变速节点每次拉取的帧数多于硬件请求的
帧数，所以引擎输入必须写入独立缓冲（`AudioRendererContext.inputAudioBufferList`），
不能借用硬件的缓冲，否则会写越界，在 macOS 27 上释放时闪退。

## 已知问题：AirPlay 延迟与 seam 感知时刻（v1 不补偿）

AirPlay 设备有很大的输出缓冲（典型 ~2 秒）。播放位置的计算读的是 player node
的时钟，位于该缓冲的**上游**，所以：

- 过渡点在**流里**的位置仍然正确，衔接本身不会错位、不会双响；
- 但听众听到的整体被延后，**用户感知到的 seam 时刻会偏移一个 AirPlay 延迟**；
- 进度显示报的是流的时刻，不是空气里的时刻。

v1 不做补偿：补偿需要把输出延迟接进位置数学，而这个延迟随设备与网络变化，
估错会让本地播放也一起错位。先记录，不猜。
