<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="88" alt="记一笔图标">
</p>

# 记一笔 · Jiyibi

**中文** · [English](README.en.md)

**记下日常，看见成长。**

记一笔把账本和日记放在一起。买了什么、花了多少，顺手留下一句当时发生的事。以后翻回来，数字旁边还有生活。

这是一个原生 SwiftUI iPhone App。本地账本和日记打开就能用，不用注册账号；需要 AI、同步或照片云存储时，再接入自己的服务。

## 平时怎么用

- **随手记账。** 手动填、说一句话，或用快捷指令识别账单截图。AI 或已有规则识别成功后直接入账，并发一条本地通知；解析失败可以手动处理。
- **把零碎的一天留下来。** 日记可以写文字、录语音、加照片，再把当天的片段整理成一篇稿子。
- **想看清开销时，有账本可翻。** 预算、自定义账期、收支统计、固定收支、模板和账单导入都在。也可以向 AI 提问，按账本快照查一查。
- **分类按自己的习惯来。** 餐饮下面可以再选早、中、晚餐，新增分类可以选归属和图标。手动纠正会形成优先使用的本地规则，规则也能停用或删除。

省钱模式和本地 OCR 兜底识别出的截图会先让你确认。保存失败会保留原图，同一任务重试沿用原交易身份。

## 下载与安装

[Releases](https://github.com/sevenand888/Jiyibi/releases) 提供开源版 IPA、Linux 服务端程序和文件校验值。IPA 未签名，需要用自己的签名方式安装。

App 支持 **iOS 17 及以上**。iOS 26 使用 Apple 官方玻璃效果，旧系统使用兼容材质。自行构建需要 macOS、**Xcode 26 或更新版本和 iOS 26 SDK**：

```sh
xcodebuild -resolvePackageDependencies -project Bookkeeping.xcodeproj -scheme Bookkeeping
xcodebuild build -project Bookkeeping.xcodeproj -scheme Bookkeeping \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

真机签名时选择自己的开发团队和唯一 Bundle ID，并同步调整 `App/Info.plist` 中的 URL 名称与后台任务标识；工程的示例身份是 `org.jiyibi.app`。

## AI、语音和截图

在设置里填入服务地址、API Key 和模型。App 支持 DeepSeek、千问及自定义兼容接口，聊天和语音可以使用不同的服务，不要求自建 new-api。

自定义语音可选标准 `multipart /audio/transcriptions`，或接受 `input_audio` 的 `/chat/completions`。录音先转成文字，再交给聊天模型处理。所选服务、模型和音频格式需要匹配，配置通过短合成音频测试后才能启用；改配置后要重新测试。省钱模式保留 Apple 设备端识别，是否可用取决于设备和授权。

截图记账在「快捷指令」中组合「截屏」与记一笔的「截图记账」操作即可。想把自己的快捷指令打包进 App，也可以用模板：

```sh
bash scripts/sign_shortcut.sh org.jiyibi.app YOURTEAMID
```

把 Bundle ID 和 Team ID 换成自己的签名信息，再构建 App。生成的 `App/Jiyibi.shortcut` 只留在本地；文件存在时工程才会打包它，设置页提供导入入口。

## 要不要部署服务端

本地使用不需要。想同步时，账本可以接 [ezBookkeeping](https://github.com/mayswind/ezbookkeeping)，日记可以接仓库里的 Go 服务，两边分别设置。

在仓库根目录创建服务配置：

```sh
cp server/diary/.env.example server/diary/.env
```

编辑 `.env`，设置一个足够长的随机 `DIARY_TOKEN`，然后启动：

```sh
docker compose -f server/diary/docker-compose.yml up -d --build
docker compose -f server/diary/docker-compose.yml ps
```

默认端口只绑定 `127.0.0.1:18082`，数据和备份各用一个 Docker 卷。给 iPhone 配好可访问的 HTTPS 入口后，在 App 中填写服务地址和同一令牌。模型与 OSS 都可留空，基础日记同步照常运行。[服务端说明](server/diary/README.md) 介绍了配置、二进制运行和备份恢复。

## 数据放在哪里

本地账本和日记保存在手机上。使用 AI 时，请求内容会发给你配置的模型服务；照片 OSS、账本同步和日记同步分别设置。

当前版本启用日记同步后，也会上传近期的日收支汇总，以及最多 500 笔包含商户和备注的近期交易明细。问账会另外发送本次账本快照，因此请连接自己信任的服务。

服务端的只读资料 OSS 由小耳、iRecorder 导入、问账和周报共用，目前没有按用途拆开的授权开关。请使用这些功能都可读取的专用桶或目录。金额统计来自账本，外部资料用于补充上下文。

## 参与开发

代码在 `App/`、`Tests/` 和 `server/diary/`。Swift 依赖由工程的 `Package.resolved` 锁定，服务端需要 Go 1.27。

```sh
bash scripts/check.sh ios
bash scripts/check.sh go
```

iOS 测试需要可用的 iPhone 模拟器，脚本优先选择已启动设备。Go 检查包含格式、`go vet`、`go test`，装有 sqlc 时还会检查生成代码。缺少工具而跳过的检查会在输出中标明。

遇到问题可以提 [Issue](https://github.com/sevenand888/Jiyibi/issues)。描述操作步骤、系统和 App 版本就很有帮助；日志或截图请先去掉账单、日记和密钥等私人内容。

## 许可

[AGPL-3.0-only](LICENSE)，免费开源，允许商业使用。希望采用其他授权条件或闭源集成，请看 [商业授权](COMMERCIAL.md)。第三方组件保留各自许可，见 [第三方声明](THIRD_PARTY_NOTICES.md)。

## Star 趋势

<a href="https://www.star-history.com/#sevenand888/Jiyibi&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=sevenand888/Jiyibi&amp;type=Date&amp;theme=dark">
    <img alt="记一笔的 GitHub Star 历史" src="https://api.star-history.com/svg?repos=sevenand888/Jiyibi&amp;type=Date">
  </picture>
</a>
