# 记一笔 · Jiyibi

**Capture your days. See your growth.**
记下日常，看见成长。

原生 SwiftUI iOS 记账与日记 App，把日常收支、生活片段、照片和每日整理放在一起。面向单人使用，本地优先，无需注册项目账户。

- 账本支持预算、自定义账期、收支统计、账单导入、固定收支和模板。
- 截图经 AI 或用户规则识别出有效账单后直接入账，并发送本地成功通知；同一任务重试保持交易身份。省钱模式和本地 OCR 兜底进入人工确认，解析或保存失败可人工处理和重试。
- 支持文字、语音、图片输入、日记片段与整理稿、照片和周分析。AI 问账使用账本快照辅助查询。
- 分层分类可自定义归属与图标；人工纠正、商户规则和成功截图可形成本地分类学习，支持管理和停用规则。
- 可选连接 ezBookkeeping 同步账本，连接 Go diary 服务同步日记；两条链路独立配置。Go 服务使用 SQLite 和 Bearer Token 认证。

## 构建 iOS App

构建需要 macOS、Xcode 26 或更新版本以及 iOS 26 SDK。App 最低部署版本为 iOS 17；iOS 26 的玻璃效果在较早系统上使用兼容显示。打开 `Bookkeeping.xcodeproj`，选择 `Bookkeeping` scheme 并解析工程锁定的 Swift Package 依赖。

```sh
xcodebuild -resolvePackageDependencies -project Bookkeeping.xcodeproj -scheme Bookkeeping
xcodebuild build -project Bookkeeping.xcodeproj -scheme Bookkeeping -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
bash scripts/check.sh ios
```

模拟器测试需要可用的 iPhone 模拟器；检查脚本优先使用已启动设备，也可通过 `SIM_DESTINATION` 指定目标。真机安装时，在 Xcode 中选择自己的开发团队与唯一 Bundle ID，并同步修改 `App/Info.plist` 的 URL 名称与后台任务标识。公开工程的示例身份为 `org.jiyibi.app`。

首次运行后可直接使用本地账本与日记。账本服务器、日记服务器与照片 OSS 默认留空，在设置中按需配置。

## AI 与语音

App 可以直连 DeepSeek、Qwen 或自定义兼容服务，分别配置地址、API Key 和模型。自定义语音支持标准 `multipart /audio/transcriptions` 和支持 `input_audio` 的 `/chat/completions`；转写后的文本再交给聊天模型处理，语音服务与聊天服务可以独立配置。省钱模式可使用获授权且设备支持的 Apple 设备端识别。

自定义语音配置须通过设置页的短合成音频测试后才能启用；修改端点、模型、协议或凭据后需重新测试。所选模型必须支持相应音频协议。可直接使用第三方兼容服务，无需自建 new-api。

## 截图快捷指令

在快捷指令 App 中添加「截屏」和记一笔的「截图记账」操作。也可以使用模板生成自己的签名快捷指令：

```sh
bash scripts/sign_shortcut.sh org.jiyibi.app YOURTEAMID
```

将命令中的 Bundle ID 和 Team ID 替换为自己的签名身份，再构建 App。工程会在存在 `App/Jiyibi.shortcut` 时打包该本地文件；设置页提供导入入口。生成文件保留在本地。

## 日记服务

Go 服务是独立进程，无需 ezBookkeeping、模型或 OSS 即可提供基础日记同步。容器方式需要 Docker Compose：

```sh
cp server/diary/.env.example server/diary/.env
```

编辑 `server/diary/.env`，设置自己的随机 `DIARY_TOKEN`，然后启动：

```sh
docker compose -f server/diary/docker-compose.yml up -d --build
docker compose -f server/diary/docker-compose.yml ps
```

默认仅绑定本机 `127.0.0.1:18082`，数据和备份分别保存在独立 Docker 卷。让 iPhone 连接时，为服务配置可访问的 HTTPS 入口，在 App 中填写地址和同一令牌。服务接口以 `/diary` 为前缀。备份与恢复说明见 [服务说明](server/diary/README.md)。

模型和只读资料 OSS 均为可选项，在 `.env` 中配置。照片 OSS 在 App 中单独配置。启用日记同步后，请求会附带近期日汇总和最多 500 笔近期账单明细，包含商户和备注；问账另发送本次账本快照。开启前应选择自己信任的服务。

服务端配置资料 OSS 后，小耳与 iRecorder 导入、财务问账和周报会共享同一个只读资料读取器及其桶和目录权限；当前尚无各用途独立授权开关。金额统计以账本数据为依据，外部资料用于补充上下文。请将允许这些用途共同读取的资料放入部署专用桶或限定目录。

## 检查

```sh
bash scripts/check.sh go
bash scripts/check.sh ios
```

Go 需要 1.27，检查包括格式、`go vet` 和 `go test`，安装 sqlc 时还检查生成代码一致性。iOS 使用 Swift Testing 与 Xcode 模拟器；自定义语音协议测试使用合成音频和 HTTP 替身。脚本明确报告缺少工具时跳过的检查。

## 许可

项目代码以 [AGPL-3.0-only](LICENSE) 免费开源，允许商业使用。需要不同授权条件或闭源集成时，参见 [商业授权](COMMERCIAL.md)。第三方组件和素材遵循各自许可证，参见第三方声明与 `App/CategoryComponentLicenses.txt`。
