# Diary server

[中文](README.md) · **English**

This Go service syncs Jiyibi diaries. It can also produce weekly reports, answer ledger questions, and import Xiaoer and iRecorder material. Data is stored in SQLite, with bearer-token authentication for a single-user deployment.

For basic diary sync, start with `DIARY_TOKEN`. AI, OSS, and ezBookkeeping are optional.

## Docker Compose

From the repository root:

```sh
cp server/diary/.env.example server/diary/.env
```

Set a random `DIARY_TOKEN` in `.env`, then start the service:

```sh
docker compose -f server/diary/docker-compose.yml up -d --build
docker compose -f server/diary/docker-compose.yml ps
```

The default port is exposed only on `127.0.0.1:18082`. Data and backups use separate Docker volumes. The app uses the `/diary` API prefix; it also needs a reachable HTTPS endpoint to connect from your phone.

## Run a binary

[Releases](https://github.com/sevenand888/Jiyibi/releases) includes Linux amd64 and arm64 builds. Download the archive for your server, extract it, and enter its directory. To build from source instead, run this inside `server/diary/` with Go 1.27:

```sh
go build -trimpath -o diary ./cmd/diary
```

This example keeps data in the current directory. Replace `change-me` with your own long, random token first:

```sh
mkdir -p data backups
DIARY_TOKEN=change-me \
  DIARY_LISTEN=127.0.0.1:18082 \
  DIARY_DB_PATH=./data/diary.sqlite \
  DIARY_BACKUP_DIR=./backups \
  ./diary
```

The binary reads process environment variables; it does not load `.env` itself. Configure those variables in your process manager for long-running use. Without overrides, the database is `/data/diary.sqlite`, backups go to `/backups`, and the listener binds to `0.0.0.0:18082`.

## Add AI and external material

See [.env.example](.env.example) for common settings. `AI_PROVIDER` accepts `deepseek` or `qwen`; supply the URL, key, and model. Server and app model settings are independent.

The service enables imports and read-only material tools only when all required `XIAOER_OSS_*` settings are present. Deployment configuration fixes the bucket, and `XIAOER_OSS_PREFIX` narrows the allowed directory. JSON, JSONL, Markdown, TXT, and CSV are supported, with path and byte-budget checks. iRecorder uses `iRecorder/`, which must be within the allowed deployment prefix. Photo OSS is configured separately in the app.

Xiaoer and iRecorder imports, financial questions, and weekly reports currently share this read-only client and its bucket and directory permissions. There are no separate permission switches per purpose yet. Put only material all these features may read within that scope. Amounts come from the ledger; external material adds context.

## Backup and recovery

The service creates a compressed SQLite snapshot daily and keeps seven by default. For a Compose deployment, list them with:

```sh
docker compose -f server/diary/docker-compose.yml exec diary ls -lh /backups
```

Stop the service before restoring, and preserve the current database together with its WAL/SHM files. Extract the backup into a separate directory or volume and check that it opens before replacing the active `diary.sqlite`. Do not mix the old database's WAL/SHM files with the restored snapshot. Container files need UID/GID `1000:1000`. After restarting, check health and records before resuming writes.

## Working on the server

Inside `server/diary/`, run `go vet ./...`, `go test ./...`, and `go test -race ./...`. You can also run `bash scripts/check.sh go` from the repository root.

Queries live in `internal/store/queries/`; migrations live in `internal/store/migrations/`. After changing queries, regenerate `internal/store/sqlcgen/` with sqlc and run `sqlc diff`. Append new migration numbers and preserve existing migrations and legacy-data handling.
