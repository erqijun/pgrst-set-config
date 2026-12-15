# 100 并发、CPU 突刺与 RLS 策略

> 2026-12-15。本文把"已实测"和"未实测（推断）"分开写。
> **CPU 突刺的原因尚未定位。** 本文没有做过任何 CPU 测量，也没有跑过 `EXPLAIN`。
> 排查时本机 Docker 没有运行，所以还没有用相同的策略复现过。

---

## 1. 已实测

### 1.1 `auth.jwt()` 的值是每次调接口时传进来的

```
客户端  → 请求头带 Authorization: Bearer <JWT>（JWT 里含 app_metadata.tenant_id）
rest    → 校验签名，把 JWT 的 payload 写进这次请求所用连接的会话变量 request.jwt.claims
auth.jwt() → 读这个会话变量
RLS 策略 → 用其中的 tenant_id 过滤行
```

数据库里不存这个值。真实环境里 token 由 auth（GoTrue）在用户登录时签发。

证据（RDS 模拟，原生 PG 17.6 + PostgREST v14.18）：

| 请求 | 结果 |
|---|---|
| 带手铸的 `tenant_id=a` 的 JWT | 只返回 a 的行 |
| 不带 token 的 anon 请求 | 空集 |

### 1.2 引用 `auth.uid()` / `auth.jwt()` 的策略都是项目自己写的

Supabase 平台自己的迁移脚本（`postgres-image/migrations/db`）里没有任何这类策略（已做不区分大小写的搜索，零匹配）。

### 1.3 本仓库两个配方用的是未包 `(SELECT ...)` 的写法

| 文件 | 行 |
|---|---|
| `sql/rds-deploy.sql` | 25 |
| `sql/root-multi-tenant-complete.sql` | 154 |

```sql
-- 当前写法
USING (tenant_id = (auth.jwt()->'app_metadata'->>'tenant_id'));
```

这是配方本身的一个待改进点，和下面的 CPU 突刺无关。

---

## 2. 测试条件（用户提供，非本人测量）

出现 CPU 突刺的测试用的策略是：

```sql
USING (true) WITH CHECK (true)
```

这个策略不涉及 `auth.jwt()`。策略表达式是常量，所以"策略逐行求值"这个候选对这次测试不成立，已排除。

---

## 3. 未实测（推断，待验证）

### 3.1 100 并发

| 层 | 推断 | 依据 |
|---|---|---|
| rest 的 HTTP 层 | 不是瓶颈 | 推断，未压测 |
| rest 的连接池 | 默认 10 个连接，多出的请求排队等待 | 默认值来自 PostgREST 源码 `Config.hs` L260 |
| PG | 每个连接一个进程，直连数越大压力越大 | PG 的通用特性，未在本栈测量 |

`PGRST_DB_MAX_ROWS`（单次返回行数上限）默认不限制（`Config.hs` L257）。

### 3.2 CPU 突刺的候选

以下候选都没有在本栈上测量过。

| 候选 | 状态 | 假设的机制 |
|---|---|---|
| RLS 策略逐行求值 | 已排除 | 测试策略是 `USING (true) WITH CHECK (true)`，见第 2 节 |
| schema cache 重载 | 待排查 | 每次 DDL 或 `NOTIFY pgrst` 都会让 rest 重新加载全部表、函数、列的定义 |
| 大结果集序列化 | 待排查 | 单次请求返回的行数多，转 JSON 的开销大 |
| 宿主机到容器的连接转发 | 待排查 | 在 Windows 的 Docker Desktop 上通过宿主机端口访问容器时，每条连接都要经过一次转发。如果压测工具每个请求都新建连接，这部分开销可能落在宿主机的 Docker 进程上，而不是 rest 或 db 容器里 |

### 3.3 包进 `(SELECT ...)` 是否能降低 CPU

```sql
-- 建议写法
USING (tenant_id = (SELECT auth.jwt()->'app_metadata'->>'tenant_id'));
```

- 这是 Supabase 官方文档推荐的模式。
- 依据 1.1，一次请求内这个值不会变，所以逐行重复求值是多余的；包起来不改变过滤结果，只是让它每次请求只算一次。
- **本仓库没有验证过它对 CPU 的实际影响。**

---

## 4. 各项的控制位置

| 项 | 控制位置 | 怎么改 |
|---|---|---|
| RLS 策略 | 没有开关，由策略表达式本身决定，存在数据库里 | 改写 `CREATE POLICY ... USING` 的表达式 |
| schema cache 重载 | 发通知的一侧在数据库里：`pgrst_ddl_watch` 事件触发器和 `pgrst_auto_schema_register` 触发器 | 减少运行期 DDL，或调整触发器是否发 `NOTIFY` |
| 单次返回行数 | rest 容器的环境变量 `PGRST_DB_MAX_ROWS` | 在 compose 的 rest 服务里设置 |
| 连接池大小 | rest 容器的环境变量 `PGRST_DB_POOL` | 同上，默认 10 |

---

## 5. 定位步骤

按顺序做，每一步都能排除或确认一部分候选。

1. **突刺时看 CPU 落在哪里**：容器用 `docker stats`，宿主机上看 Docker 相关进程（例如 `com.docker.backend`、`vmmem`）。
   - `db` 容器高：问题在查询侧，看请求扫描和返回了多少行。
   - `rest` 容器高：问题在重载或序列化。
   - 容器都不高、宿主机的 Docker 进程高：问题在连接转发。
2. **看 rest 是否在反复重载**：`docker logs --since 5m <rest 容器名> 2>&1 | grep "Schema cache"`。
   - 短时间内出现很多行：重载这一项成立。
3. **看 PG 当时在执行什么**：查 `pg_stat_activity` 里 `state = 'active'` 的行。
4. **对比两种压测方式**：一种每个请求新建连接，一种复用连接（keep-alive）。两者的 CPU 差别明显，说明开销在连接上。

做完第 1 步之后，才能知道该往哪个方向继续。

---

## 6. 待办

- [ ] 按第 5 节定位 CPU 突刺的真实来源。
- [ ] 启动本机 Docker，用 `USING (true) WITH CHECK (true)` 的策略和 100 并发复现，测量各容器和宿主机进程的 CPU。
- [ ] 用 `EXPLAIN ANALYZE` 验证 3.3 的写法差异。
- [ ] 验证后，把 1.3 列出的两个配方改成建议写法。
