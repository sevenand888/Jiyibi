FROM golang:1.27.5-alpine AS builder

WORKDIR /src
RUN apk add --no-cache ca-certificates tzdata

COPY go.mod go.sum* ./
RUN go mod download

COPY cmd ./cmd
COPY internal ./internal

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/diary ./cmd/diary

FROM alpine:3.25

RUN apk add --no-cache ca-certificates tzdata && \
    addgroup -g 1000 -S diary && adduser -u 1000 -S -G diary diary && \
    mkdir -p /data /backups && chown -R diary:diary /data /backups

ENV TZ=Asia/Shanghai
WORKDIR /app
COPY --from=builder /out/diary /app/diary

USER diary
EXPOSE 18082

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["/app/diary", "-healthcheck"]

ENTRYPOINT ["/app/diary"]
