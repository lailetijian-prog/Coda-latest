CodaTweak arm64 injection payload
Target bundle: wow.caicai.coda
Minimum iOS: 16.0

Files:
- CodaTweak.dylib
- CodaTweak.plist (Substrate/ElleKit bundle filter)

This is not an IPA or a standalone installable app. It must be injected into a
compatible re-signed Coda IPA or loaded by a compatible jailbreak injection
environment. The ad-hoc signature produced by GitHub Actions is not a device
installation signature.

Implemented:
- artwork-area horizontal gesture detection and transport activation
- two-line synced-LRC overlay sourced from LRCLIB

Not implemented:
- native SwiftUI cover resizing/re-layout
- direct access to Coda's native lyric cursor
