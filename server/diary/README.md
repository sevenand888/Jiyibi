# 日记服务

**中文** · [English](README.en.md)

这个 Go 服务给记一笔提供日记同步，也可以按需生成周报、回答账本问题、导入小耳和 iRecorder 资料。数据保存在 SQLite 中，服务通过 Bearer Token 认证，适合单人部署。

只想同步日记的话，配置 `DIARY_TOKEN` 就能开始。模型、OSS 和 ezBookkeeping 都不必先准备好。

## Docker Compose

从仓库根目录执行：

```sh
cp server/diary/.env.example server/diary/.env
```

在 `.env` 中填好随机的 `DIARY_TOKEN`，再启动：

```sh
docker compose -f server/diary/docker-compose.yml up -d --build
docker compose -f server/diary/docker-compose.yml ps
```

默认只向本机开放 `127.0.0.1:18082`，数据与备份分别存入 Docker 卷。App 使用 `/diary` 接口前缀；让手机连接时，还需要可访问的 HTTPS 入口。

## 直接运行二进制

[Releases](https://github.com/sevenand888/Jiyibi/releases) 提供 Linux amd64 和 arm64 程序，下载适合服务器架构的压缩包，解压后进入目录。也可以在源码的 `server/diary/` 下用 Go 1.27 构建：

```sh
go build -trimpath -o diary ./cmd/diary
```

以下示例在当前目录存数据。先把 `change-me` 换成你自己的长随机令牌：

```sh
mkdir -p data backups
DIARY_TOKEN=change-me \
  DIARY_LISTEN=127.0.0.1:18082 \
  DIARY_DB_PATH=./data/diary.sqlite \
  DIARY_BACKUP_DIR=./backups \
  ./diary
```

二进制读取进程环境变量，不会自动加载 `.env`。长期运行时，把这些配置交给已有的进程管理工具。未指定路径时，默认数据库为 `/data/diary.sqlite`、备份目录为 `/backups`，监听 `0.0.0.0:18082`。

## 接入模型和资料

常用配置见 [.env.example](.env.example)。`AI_PROVIDER` 可选 `deepseek` 或 `qwen`，地址、Key 和模型由你提供。服务端与 App 的模型配置互相独立。

配置完整的 `XIAOER_OSS_*` 后，服务才会启用资料导入和只读资料工具。桶由部署配置固定，`XIAOER_OSS_PREFIX` 限定允许读取的目录。支持 JSON、JSONL、Markdown、TXT 和 CSV，读取受路径与流量预算限制。iRecorder 使用 `iRecorder/` 目录，部署前缀需要包含它。App 的照片 OSS 另行配置。

小耳和 iRecorder 导入、问账、周报目前共享这个只读客户端及桶和目录权限，没有各用途独立授权开关。请把这些功能都能读取的资料放进专用范围。金额统计使用账本数据，资料提供额外上下文。

## 备份与恢复

服务每天生成压缩的 SQLite 快照，默认保留 7 份。Compose 部署可这样查看：

```sh
docker compose -f server/diary/docker-compose.yml exec diary ls -lh /backups
```

恢复前停止服务，完整保留当前数据库和对应的 WAL/SHM 文件。先在独立目录或卷中解压备份、确认数据库可读，再替换正式的 `diary.sqlite`。原数据库的 WAL/SHM 不能与恢复的快照混用；容器内文件需要归 UID/GID `1000:1000` 所有。启动后核对健康状态与记录，确认无误后再继续写入。

## 修改代码

在 `server/diary/` 下运行 `go vet ./...`、`go test ./...` 和 `go test -race ./...`。仓库根目录也有 `bash scripts/check.sh go`。

查询在 `internal/store/queries/`，迁移在 `internal/store/migrations/`。修改查询后用 sqlc 生成 `internal/store/sqlcgen/`，再检查 `sqlc diff`。数据库迁移追加新编号，保留既有迁移及旧数据接管方式。
