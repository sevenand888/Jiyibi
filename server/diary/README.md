# Diary 服务

Go 1.27 单进程服务，使用 SQLite 保存日记、整理稿、报告及同步索引。必填 `DIARY_TOKEN`；模型和 OSS 留空时可以运行基础同步。服务使用统一 Bearer Token，面向单人部署。

在仓库根目录按根 README 创建 `.env` 并通过 Docker Compose 启动。原生 Go 构建可在本目录执行 `go build ./cmd/diary`，启动前通过运行环境设置 `DIARY_TOKEN`、可写的 `DIARY_DB_PATH` 和 `DIARY_BACKUP_DIR`。默认路径分别为 `/data/diary.sqlite` 与 `/backups`，默认监听 `0.0.0.0:18082`。

## 配置

`.env.example` 列出常用选项。`AI_PROVIDER` 支持 `deepseek`、`qwen`；对应 Key、Base URL 和 Model 由部署者提供。服务端与 App 的模型配置彼此独立。

`XIAOER_OSS_*` 配齐端点、部署专用桶和只读凭据才启用资料导入与只读资料工具。桶名在部署配置中固定，工具只能读取该桶；`XIAOER_OSS_PREFIX` 可进一步限定对象目录。允许的文本格式为 JSON、JSONL、Markdown、TXT、CSV，保留路径与读取预算校验。iRecorder 导入使用 `iRecorder/` 目录，启用该集成时应使部署前缀包含相应路径。App 的照片桶与这个只读资料桶独立配置。

小耳和 iRecorder 导入、财务问账与周报共享该只读资料读取器，使用同一桶和目录权限；当前尚无各用途独立授权开关。金额统计以账本数据为依据，外部资料用于补充上下文。配置时应限定所有这些用途都可读取的资料范围。

## 备份与恢复

服务每日生成 SQLite 快照并压缩到备份目录，默认保留 7 份。用以下命令查看备份文件：

```sh
docker compose -f server/diary/docker-compose.yml exec diary ls -lh /backups
```

恢复时先停止服务，保留当前数据卷的完整副本，将选定快照解压恢复为数据卷中的 `diary.sqlite`，移走旧数据库对应的 WAL/SHM 文件，确保文件归容器用户 UID/GID `1000:1000` 所有，再启动服务并检查健康状态与记录。恢复操作会替换当前服务数据，应先在独立卷演练。

## 检查

在本目录执行 `go vet ./...`、`go test ./...`，或在仓库根运行 `bash scripts/check.sh go`。查询定义位于 `internal/store/queries/`，迁移位于 `internal/store/migrations/`，生成代码位于 `internal/store/sqlcgen/`；修改查询后使用 `sqlc generate` 更新生成物。
