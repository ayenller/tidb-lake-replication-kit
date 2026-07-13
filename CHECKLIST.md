# TiDB → S3 → TiDB Lake 复制：完整操作清单

实测验证于 2026-07-13（多表配置 + 全量初始化，端到端通过）。

## 阶段 0：前置条件

- [ ] 本机已装 `aws` CLI，且凭证有效：`aws sts get-caller-identity` 能返回你的账号
- [ ] 本机已装 `lakesql`（连 TiDB Lake 用）
- [ ] 有一个 S3 桶（如 `my-cdc-bucket`），region 与 Lake 相同
- [ ] 有 TiDB Lake 的连接 DSN（host / 用户 / 密码 / warehouse）
- [ ] 上游 TiDB 集群可访问（TiDB Cloud 用 mysql-client **8.0 或 5.7** + `--ssl-mode=REQUIRED`；
      5.7 于 2026-07-13 复测可用（此前的 SNI 问题不再复现）；9.0 对默认账号仍失败（客户端已移除
      `mysql_native_password`），但把 TiDB 用户改为 `caching_sha2_password` 后可用（已实测））

## 阶段 1：创建并编辑 config.env

- [ ] `cp config.env.template config.env`
- [ ] `AWS_REGION` / `STACK_NAME` / `S3_BUCKET` / `S3_PREFIX`
- [ ] `SRC_SCHEMA` / `SRC_TABLES`：上游库名 + 要复制的表名数组（changefeed 必须覆盖所有表）
- [ ] `SRC_SQL_CLIENT`：上游 TiDB 的 mysql 命令（带 `-N -B`，供 schema 自动生成用）
- [ ] `LAKE_DATABASE` / `LAKE_WAREHOUSE` / `LOAD_SCHEDULE`（测试期建议 `1 MINUTE`）
- [ ] 表结构不用手填：`./setup.sh schema` 自动生成 `schema.d/<表>.env`
- [ ] `SQL_CLIENT`：`export LAKESQL_DSN='lake://user:pass@host:443/default?warehouse=default'; lakesql`
- [ ] `TIDB_PRINCIPAL_ROLE_ARN` / `TIDB_EXTERNAL_ID`：
  - TiDB 在你创建 Lake 后提供 → 直接填
  - 没拿到 → 保留占位符，走阶段 2 的 probe
- [ ] （可选）`SNAPSHOT_S3_URI` 等：需要全量初始化时填（每表一个子目录 `<URI>/<表>/`）
- [ ] `./setup.sh check`：全部 OK（`TIDB_*` 未填时允许 WARN），有 FAIL 必须先修

## 阶段 2：探测 Lake 身份（无 Console 渠道时）

```sh
./setup.sh probe
```

- [ ] 自动生成 External ID 并写回 config.env
- [ ] 在 Lake 建临时 probe 连接，`LIST @probe_stage` **预期失败**
- [ ] 从 AccessDenied 报错中解析出 Lake caller
      （`arn:aws:sts::<Lake账号>:assumed-role/<角色>/reqsign`）
- [ ] 自动写回 `TIDB_PRINCIPAL_ROLE_ARN="arn:aws:iam::<Lake账号>:root"`

## 阶段 3：创建跨账号 IAM 角色

```sh
./setup.sh iam
```

- [ ] CloudFormation 建栈成功
- [ ] 输出的 Role ARN 自动写回 `CROSS_ACCOUNT_ROLE_ARN`

## 阶段 4：生成并应用 Lake 侧 SQL

```sh
./setup.sh gen      # 生成 sql/01~99（开启快照时另生成 sql/init/<表>.sql）
./setup.sh apply    # 建库 + 共享connection + 每表 stage/raw表/目标表/stream/双任务（任务挂起）
./setup.sh snapshot # （可选）全量初始化：逐表执行 sql/init/<表>.sql
                    # （建库 + 建表 + COPY INTO 客户导出的存量数据，可单表手工跑）
                    # start 之前执行；未配置密钥时复用 role-based connection，需在 apply 之后
./setup.sh start    # 先 RESUME merge 任务，再 RESUME load 任务
```

- [ ] 验证跨账号通道：`LIST @<stage>` 不报 AccessDenied（空结果正常）
- [ ] `SHOW TASKS;` 每张表一对任务（load + merge）均为 Started

## 阶段 5：TiDB 侧创建 changefeed

- [ ] TiDB Cloud 控制台（或 `tiup cdc cli`）创建 changefeed：
      sink 指向 `s3://<桶>/<前缀>`，协议 **canal-json**
- [ ] 注意 TiCDC **写** S3 是独立授权，与 Lake 的读角色无关，需在 changefeed 向导中单独配置
- [ ] 确认 S3 出现 `cdc/metadata`（changefeed 存活标志）
- [ ] ⚠️ changefeed 只同步增量；存量数据由客户自行导出到 S3（推荐 Parquet，
      每张表一个子目录：`<SNAPSHOT_S3_URI>/<表>/`），再配置 `SNAPSHOT_S3_URI` 等参数、
      用 `./setup.sh snapshot` 导入（见阶段 4 的顺序要求）

## 阶段 6：端到端验证

- [ ] 上游执行测试 DML（覆盖三种事件）：
      `INSERT` 两行 → `UPDATE` 其一 → `DELETE` 另一
- [ ] 等 20~60 秒，确认 S3 出现 `CDC*.json` 数据文件
- [ ] 不想等调度：`EXECUTE TASK <load任务名>;`（只能执行根任务，merge 会自动跟）
- [ ] 检查 `raw_<表>` 事件条数与内容
- [ ] 检查目标表（与源表同名）与上游最终状态一致
- [ ] `TASK_HISTORY()` 中两任务均 SUCCEEDED

## 日常运维

```sh
./setup.sh status    # SHOW TASKS + 历史 + 行数 + 流积压
./setup.sh stop      # 先停 load 再停 merge
./setup.sh start     # 先启 merge 再启 load
```

- 清理已消费的 raw 数据：`DELETE FROM raw_<表> WHERE ts < <时间戳>;`
- 全部拆除：手动执行 `sql/99_teardown.sql`（破坏性，不自动跑）

## 增加要复制的表

1. 在 config.env 的 `SRC_TABLES` 数组里追加表名（确认 changefeed 覆盖该表）
2. `./setup.sh schema`（自动为每张表生成 `schema.d/<表>.env`）
3. `./setup.sh gen && ./setup.sh apply && ./setup.sh start`
   （IAM 角色和 connection 可复用，不用重跑 probe/iam；
   已在跑的表由 `IF NOT EXISTS` 保护，不受影响）

## 踩过的坑（脚本已内置修复，供排查参考）

| 症状 | 根因 | 修复 |
| --- | --- | --- |
| COPY 报 `Invalid NDJSON row ... meta/schema_*.json` | `PATTERN='.*\.json'` 误吞 TiCDC 的元数据文件 | `PATTERN='.*/CDC[0-9]+\.json'` |
| merge 任务从不执行、流表 Unknown table | `CREATE STREAM` 没带库名，建到了会话默认库 | stream 名加 `<库名>.` 前缀 |
| 去重选错版本（UPDATE/DELETE 被 INSERT 覆盖） | 同批 flush 的事件 `ts` 相同，排序随机 | `ORDER BY es DESC, ts DESC` |
| `EXECUTE TASK` 报 not a root task | 只能手动执行根任务 | 执行 load，merge 自动跟 |
| 建 merge 任务报 AFTER 依赖错误 | 父任务必须先 SUSPEND | 先挂起 load 再建/删依赖任务 |
