# Beans-Music

> 2026-12-10 起，应用不再内置音乐平台。QQ 音乐与酷狗的接口、登录实现已移至 `coda-plugins` 仓库的插件；本仓库中仍有改编自该项目的 `ProviderModels.swift` 与 `ProviderRequestError.swift`。

Source: https://github.com/XIaodou0416/Beans-Music

Revision: `f9881318caf774129205c3160510ef0dfa318adc`

Kumone adapts QQMusicAPI.swift, KugouMusicAPI.swift, QQMusicAuth.swift,
KugouMusicAuth.swift, and their network models. Changes include symbol isolation,
macOS support, app keychain persistence, staged QR sessions, cancellation fences,
platform-aware identifiers, model conversion and account management.
QR authorization additionally uses correctly encoded form components, cookies
scoped by domain/path, quoted callback parsing and validated music-session exchange. Upstream
request logging is omitted to avoid recording credentials or response payloads.

QQ/KuGou album matching follows the search fallback in Beans/SearchView.swift.

## License

MIT License

Copyright (c) 2026 XIaodou0416

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
