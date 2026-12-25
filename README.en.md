<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="88" alt="Jiyibi icon">
</p>

# Jiyibi · 记一笔

[中文](README.md) · **English**

**Capture your days. See your growth.**

Jiyibi keeps a spending journal and a personal diary in one place. Record what you bought and what it cost, then leave a few words about the day. When you look back, there is a little life alongside the numbers.

It is a native SwiftUI iPhone app. Your local ledger and diary work without an account. Connect your own services when you want AI features, syncing, or cloud storage for photos.

## Everyday use

- **Capture an expense while it is fresh.** Type it, speak it, or use an iOS Shortcut to read a bill screenshot. A valid result from AI or an existing rule is saved directly, followed by a local notification. Failed parsing can be handled manually.
- **Keep the small moments.** Write, record a voice note, or add photos to your diary. Turn the day's fragments into a daily draft when you want a more complete account.
- **See where the money went.** Budgets, custom billing periods, statistics, recurring entries, templates, and statement imports are included. You can also ask AI questions based on a ledger snapshot.
- **Make categories your own.** Pick breakfast, lunch, or dinner under a parent category; choose a parent and icon for new categories. Manual corrections take priority as local rules, and you can disable or delete those rules.

Screenshots processed in saver mode or by the local OCR fallback go through confirmation first. A failed save keeps the original image, and retries retain the same transaction identity.

## Download and install

[Releases](https://github.com/sevenand888/Jiyibi/releases) contains the open-source IPA, Linux server binaries, and checksums. The IPA is unsigned and needs to be signed before installation. The app interface is currently in Chinese.

The app supports **iOS 17 and later**. On iOS 26 it uses Apple's native glass materials, with compatible materials on older systems. Building it yourself requires macOS, **Xcode 26 or later, and the iOS 26 SDK**:

```sh
xcodebuild -resolvePackageDependencies -project Bookkeeping.xcodeproj -scheme Bookkeeping
xcodebuild build -project Bookkeeping.xcodeproj -scheme Bookkeeping \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

For a device build, select your own development team and unique bundle ID. Update the URL name and background task identifier in `App/Info.plist` to match. The public project's example identity is `org.jiyibi.app`.

## AI, voice, and screenshots

Enter your provider's URL, API key, and model in Settings. DeepSeek, Qwen, and custom compatible endpoints are supported. Chat and voice can use separate providers; a self-hosted new-api instance is not required.

Custom voice supports standard `multipart /audio/transcriptions` and `/chat/completions` endpoints that accept `input_audio`. Audio is transcribed before the text goes to the chat model. The provider, model, and audio format must match. A short synthetic-audio test must pass before a configuration can be enabled, and changes require a new test. Saver mode retains Apple's on-device speech recognition where the device and permissions support it.

For screenshot capture, combine **Take Screenshot** with Jiyibi's **截图记账** action in the Shortcuts app. You can also build a signed shortcut from the template:

```sh
bash scripts/sign_shortcut.sh org.jiyibi.app YOURTEAMID
```

Replace the bundle ID and team ID with your own signing identity, then build the app. The generated `App/Jiyibi.shortcut` stays local. The project bundles it only when it exists, and Settings provides an import action.

## Do I need a server?

Local use needs none. For syncing, you can connect the ledger to [ezBookkeeping](https://github.com/mayswind/ezbookkeeping) and the diary to the Go service in this repository. Each connection has its own settings.

From the repository root, create the server configuration:

```sh
cp server/diary/.env.example server/diary/.env
```

Set a long, random `DIARY_TOKEN` in `.env`, then start the service:

```sh
docker compose -f server/diary/docker-compose.yml up -d --build
docker compose -f server/diary/docker-compose.yml ps
```

The default port is bound to `127.0.0.1:18082`. Data and backups use separate Docker volumes. Set up an HTTPS endpoint your iPhone can reach, then enter its URL and the same token in the app. AI and OSS configuration can remain empty for basic diary syncing. See the [server guide](server/diary/README.en.md) for configuration, binary usage, and backup recovery.

## Where does my data go?

Your local ledger and diary live on your phone. AI requests go to the provider you configure. Photo OSS, ledger sync, and diary sync have separate connection settings.

In this version, enabling diary sync also uploads recent daily income and expense summaries, plus up to 500 recent transactions including merchant names and notes. Financial questions send a separate ledger snapshot. Choose a server you trust with this data.

The server's read-only OSS client is shared by Xiaoer and iRecorder imports, financial questions, and weekly reports. There are no separate permission switches for those purposes yet. Use a dedicated bucket or directory that all of them may read. Amounts are calculated from the ledger; external material supplies context.

## Contributing

App code is in `App/`, tests in `Tests/`, and the server in `server/diary/`. Swift dependencies are pinned in the project's `Package.resolved`; the server requires Go 1.27.

```sh
bash scripts/check.sh ios
bash scripts/check.sh go
```

iOS tests need an available iPhone simulator; the script prefers one that is already booted. Go checks cover formatting, `go vet`, and `go test`, plus generated-code consistency when sqlc is installed. Skipped checks are reported in the output.

Found a problem? Open an [issue](https://github.com/sevenand888/Jiyibi/issues) with the steps, OS version, and app version. Remove private transactions, diary entries, and credentials from logs or screenshots before attaching them.

## License

[AGPL-3.0-only](LICENSE): free and open source, including commercial use under its terms. For different terms or closed-source integration, see [commercial licensing](COMMERCIAL.en.md). Third-party components retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.md).

## Star history

<a href="https://www.star-history.com/#sevenand888/Jiyibi&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=sevenand888/Jiyibi&amp;type=Date&amp;theme=dark">
    <img alt="Jiyibi GitHub star history" src="https://api.star-history.com/svg?repos=sevenand888/Jiyibi&amp;type=Date">
  </picture>
</a>
