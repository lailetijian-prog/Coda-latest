# CodaTweak overlay dylib 骨架

## 可行性结论

源码改动全在 SwiftUI 层，ObjC runtime hook 基本无从下手：

- `NowPlayingView` 是 SwiftUI `struct`，没有 ObjC 类可 hook；两行歌词
  （`PortraitTwoLineLyrics`）、封面滑动（`artworkSwipeGesture`）、非沉浸
  （`usesPortraitLyricsInterface = false`）都是视图树内部状态。
- `PlayerService` 是 `@MainActor final class`、非 `@objc`，
  `next()` / `previous()` / `lyrics` / `lyricsCursor` 对 ObjC runtime
  不可见；release IPA 还会 strip 内部 Swift 符号，靠 mangled name
  dlsym 脆弱且随作者更新失效。

改走 overlay 路线（不碰 App 内部）：

| 需求 | 可行性 | 做法 |
|---|---|---|
| 左右滑切歌 | ✅ 可行 | UIWindow 上挂不抢触摸的 pan，识别横滑后在无障碍树里找 label 为「下一首/上一首」的按钮（`PlayerBar.swift`）并 `accessibilityActivate`；用 `portraitNowPlaying` identifier 判断播放页是否打开，避免误触发。这正是上次失败点（滑不动）的解法：不 hook 手势，只旁路监听。 |
| 两行歌词 | ⚠️ 部分 | 封面页无障碍树里没有歌词文本（只有全歌词页有 `syncedLyricLine-*`）。需用 `MPNowPlayingInfoCenter` 的标题/歌手/进度去外部接口（如 LRCLIB）取 LRC 自行同步，overlay 两行 UILabel；匹配率与逐字歌词不如原生，切歌/拖进度要自己对齐。残留问题靠播放页 identifier 显隐 overlay 解决。 |
| 歌词页非全屏 | ❌ 做不到 | 沉浸模式是 SwiftUI 内部 `@State` + 自动隐藏定时器，外部无法强制保留进度条/按钮；周期性模拟点按会干扰歌词滚动，不建议。 |

## 构建

GitHub Actions（macos-26）手动触发 `.github/workflows/build-dylib.yml`，
clang 直接编 arm64 dylib（无 Xcode 工程），ad-hoc 签名，产物
`CodaTweak.dylib` 在 artifact 里下载，用 LCSign 注入原版 IPA 后重签。

## 现状

`CodaTweak.m` 已实现滑动切歌 + 两行歌词 overlay：
MPNowPlayingInfoCenter 取标题/歌手/进度，LRCLIB（`/api/search`，
按时长最接近挑选）取 syncedLyrics 解析 LRC，overlay 显示当前+下一行；
仅当播放页 identifier `portraitNowPlaying` 在无障碍树中出现时显示，
离开播放页自动隐藏防残留；overlay 不拦截触摸。取词结果按
标题|歌手缓存，无词时隐藏。
未推送、未真机验证：无障碍元素查找与 `accessibilityActivate`
对 SwiftUI 按钮的实际效果需装机确认（尤其 identifier 是否出现在元素树上）；
LRCLIB 中文曲库覆盖不如原生歌词，匹配不到时不显示。

注：`~/workspace/coda-tweak/` 是之前的旧工程，本骨架放在
`~/workspace/coda-tweak-overlay/`，两者不要混。


## 2026-12-22 extraction work (branch: `dylib-player-enhancements`)

Baseline: the user's 2026-12-18 IPA build, source commit
`81342c2c95eea80b11fef1abc74fc19c154944a8`.

First safety correction: the global pan recognizer no longer treats the
upper 55% of the screen as the artwork. It now requires the gesture to end
inside the SwiftUI accessibility element `portraitLargeArtwork`, then
activates the existing previous/next transport accessibility action. If that
element is absent, the tweak does nothing rather than hijacking gestures on
other player controls.

Important remaining engineering gap: this correction does **not** yet make
the artwork smaller or provide the native two-line lyric view. The IPA's
SwiftUI source shows that the native lyric pair reads
`PlayerService.shared.lyricsCursor` and exposes a combined accessibility
label, while the app's player service and lyric cursor are Swift-only types.
The current ObjC overlay's LRCLIB lookup is not equivalent to native lyrics.
Do not describe the current dylib as feature-complete until the cover
replacement/layout and native lyric synchronization are implemented and
tested on-device.


Build note: CoreGraphics is explicitly linked for CGRect hit-testing symbols.

Packaging workflow now emits CodaTweak-arm64.zip with the loader filter and usage note.
