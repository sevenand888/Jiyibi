# 记一笔双端契约样例（contracts/）

本目录存放 App（Swift Testing）与日记服务端（Go testing）共用的合成 JSON 样例，用于验证编码、解码、能力协商、严格 v2 校验和前向/后向兼容。所有字段值均为合成测试数据，不含真实账单、日记、地址或密钥。

## 通用约定

- **时间字段**：Unix 毫秒整数（`created_at`、`updated_at`、`deleted_at`、`read_at`、`tx_time`、`server_time`）。
- **金额字段**：整数分（`amount_cents`、`expense_cents`、`income_cents`、`cycle_expense_cents`、`cycle_income_cents`、`category_totals` 值）。旧字段 `budget_yuan` 保留人民币元浮点语义。
- **日期与时区**：日键使用 `YYYY-MM-DD`；账本时区通过 `ledger_timezone`（IANA 名称，如 `Asia/Shanghai`）显式传递，日期区间含首尾日，过滤上界为末日次日零点之前（半开区间）。
- **缺省 / `null` / `[]`**：
  - v1 保持历史兼容语义（缺失字段可按默认空值处理）。
  - v2 区分三者：外层显式 `null` 或必填数组缺省/`null` 视为契约违规/不可用，不得降级为空数组或零游标；仅显式 `[]` 表示合法空集合。
- **删除与回执**：软删除通过非空毫秒 `deleted_at` 表示。重复上传相同快照返回 `accepted_ids`（幂等）；同版本不同内容或服务端版本更新返回 `conflicts`。
- **能力协商**：以 `/diary/health` 返回的 `protocol_version` 与 `capabilities` 布尔位为准，禁止以服务端版本号替代功能协商。仅公布服务端支持且当前已启用的能力。
- **分页与恢复**：v2 同步的片段、整理稿、报告各自维护游标、固定上界和 `has_more`；服务端实例代次（`server_instance_id` + `recovery_generation`）变化时客户端暂停旧游标。
- **容器构建**：`server/diary/Dockerfile` 仍以 `server/diary/` 为构建上下文，不依赖本目录进入生产镜像。
