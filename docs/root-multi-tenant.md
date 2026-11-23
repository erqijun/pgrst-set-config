# Root 角色模型与多租户完整方案

> 基于 vanilla PG 17.6 全流程实测（2026-11-20 ~ 11-21）。
> 所有结论都有实验证据 + 内核源码行号支撑。
> 适用场景：Supabase 自托管迁移到 root（非超管）模式 + RDS/云平台多租户适配。

---

## 目录

1. [方案总览](#1-方案总览)
2. [三角色三防线模型](#2-三角色三防线模型)
3. [场景 A：自托管镜像栈（root 替换 supabase_admin）](#3-场景-a自托管镜像栈)
4. [场景 B：RDS 模式（vanilla PG + 组件部署）](#4-场景-brds-模式)
5. [多租户隔离](#5-多租户隔离)
6. [PostgREST 配置：两条路线](#6-postgrest-配置两条路线)
7. [扩展开关](#7-扩展开关)
8. [realtime on RDS](#8-realtime-on-rds)
9. [备份恢复 SOP](#9-备份恢复-sop)
10. [降级清单与安全边界](#10-降级清单与安全边界)
11. [实测记录索引](#11-实测记录索引)

---

## 1. 方案总览

```
┌─────────────────────────────────────────────────────────┐
│                    Provider（超管，一次性）                │
│  开户 / 建种子角色 / 参数授权 / 扩展预装                    │
└──────────────────────┬──────────────────────────────────┘
                       │ 开户后超管退场
┌──────────────────────▼──────────────────────────────────┐
│              root（CREATEROLE 非超管，平台管理员）         │
│  init 重放 / 组件管理 / 租户管理 / 配置管理                │
│  = creator-ADMIN on 全部平台角色（谁建谁管）               │
└──────┬──────────┬──────────┬───────────────┬────────────┘
       │          │          │               │
┌──────▼───┐ ┌───▼────┐ ┌───▼─────┐ ┌──────▼────────┐
│ 客户连接  │ │ API 层 │ │ 组件连接 │ │ 共享池          │
│ customer │ │ auth/  │ │ rest/   │ │ supavisor/    │
│ _admin   │ │ rest   │ │ storage │ │ realtime      │
│          │ │        │ │         │ │ (per-tenant   │
│ 无平台   │ │ authen-│ │ 组件专属 │ │  db_host)     │
│ 角色     │ │ ticator│ │ admin   │ │               │
│ ADMIN    │ │ SET ROLE│ │ 角色    │ │               │
└──────────┘ └────────┘ └─────────┘ └───────────────┘
```

核心决策依据（全部实测验证）：

| 问题 | 答案 | 证据 |
|---|---|---|
| 谁管平台角色？ | root（creator-ADMIN） | user.c L1022-46：CREATEROLE+ADMIN on target |
| root 能设种子吗？ | 自托管能（supautils 抬权）；RDS 不能（参数 ACL 墙） | guc.c L6754-67：占位符仅"超管或显权" |
| 客户能改平台角色吗？ | 不能（没建过 → 没 ADMIN） | 五攻全拦实测 |
| BYPASSRLS 在 RDS 能用吗？ | 能（种子配方） | user.c L339：有属性的角色可建同属性角色 |
| 事件触发器在 RDS 能建吗？ | 不能（超管专属） | CREATE EVENT TRIGGER 实测被拒 |
| 多客户同库安全吗？ | 安全（PG 默认 schema 隔离） | 七项测试全过 |

---

## 2. 三角色三防线模型

### 角色清单

```
svc_seed     NOLOGIN CREATEROLE BYPASSRLS  ← 种子（仅管道变身用）
root         LOGIN    CREATEROLE           ← 平台管理员
customer_admin LOGIN CREATEROLE            ← 客户连接用
```

### 三道防线

```
防线 ①：种子隔离
  svc_seed 不可直连（NOLOGIN），仅 root 能 SET ROLE 进去
  用途：一次性创建 BYPASSRLS 角色后立即 RESET

防线 ②：creator-ADMIN 隔离
  root 建了平台角色 → root 有 ADMIN → root 能管
  customer_admin 没建过 → 无 ADMIN → 改不了
  内核机制：user.c L1022-46 "CREATEROLE + ADMIN on target"

防线 ③：属性门槛
  BYPASSRLS 属性只传给被明确授予的角色
  customer_admin 无此属性 → 建不了 BYPASSRLS 角色
  service_role_v2 有 BYPASSRLS 但无 CREATEROLE → 不能借它复制特权
```

### 五攻全拦实测

| 攻击 | 结果 | 挡它的机制 |
|---|---|---|
| `ALTER ROLE authenticator SET ...` | ❌ | 无 ADMIN（没建过它） |
| `ALTER ROLE service_role SET ...` | ❌ | 同上 |
| `CREATE ROLE evil NOLOGIN BYPASSRLS` | ❌ | 无 BYPASSRLS 属性 |
| `SET ROLE authenticator` | ❌ | 无成员资格 |
| `DROP ROLE authenticator` | ❌ | 无 ADMIN |

三正全通：
| 正常操作 | 结果 |
|---|---|
| `CREATE TABLE public.my_stuff` | ✅ 库级 CREATE 已授 |
| `SELECT FROM orders`（RLS 表） | ✅ 0 行（RLS 正确拦截） |
| `SET ROLE service_role_v2; SELECT` | ✅ 2 行（绕 RLS 做管理） |

---

## 3. 场景 A：自托管镜像栈

### 前提
postgres-image 已跑完 init 链（supabase_admin 超管创建了全部平台角色/扩展/supautils）。
root 在 init 之后、组件 boot 之前介入。

### 一次性操作（详见 `sql/root-init-fresh.sql`）

```sql
-- root 的属性（非超管，够用）
CREATE ROLE root LOGIN CREATEROLE BYPASSRLS REPLICATION PASSWORD '...';

-- 成员资格（复用已有平台角色）
GRANT supabase_privileged_role, pg_monitor,
      supabase_auth_admin, supabase_storage_admin, supabase_functions_admin
TO root;

-- re-own 组件 schema（realtime/supavisor/analytics 的连接身份切到 root）
ALTER SCHEMA _realtime OWNER TO root;
ALTER SCHEMA realtime OWNER TO root;
ALTER SCHEMA _supavisor OWNER TO root;   -- in _supabase db！
ALTER SCHEMA _analytics OWNER TO root;
ALTER DATABASE _supabase OWNER TO root;

-- compose 连接串替换（DB_USER=root / DATABASE_URL=ecto://root:...）
```

### 种子（表驱动路线，推荐）

```sql
-- 用 pre_config 表存 pgrst 配置（绕开参数 ACL 墙）
INSERT INTO app_config.pgrst_config (name, value)
VALUES ('db_schemas', 'public, graphql_public');
NOTIFY pgrst, 'reload schema';
```

### 已知边界

| 事项 | 影响 | 代偿 |
|---|---|---|
| `supabase_realtime_admin` 不存在 | realtime dump 跳过（migrations_ran=0） | 功能无碍，容器 healthy |
| pg_ident.conf 在镜像层 | 升级丢失 | 升级后重跑一行：`echo "supabase_map root root" >> pg_ident.conf` |
| root 密码 = POSTGRES_PASSWORD | 与 .env 共享 | 云模式改独立密码 |

---

## 4. 场景 B：RDS 模式

### Provider 一次性操作（= 云工单/控制台）

```sql
-- ① 开户
CREATE ROLE root LOGIN CREATEROLE PASSWORD '...';
CREATE DATABASE appdb OWNER root;

-- ② BYPASSRLS 种子（L339：双属性缺一不可）
CREATE ROLE svc_seed NOLOGIN CREATEROLE BYPASSRLS;
GRANT svc_seed TO root;

-- ③ 参数授权（realtime 的 log_min_messages）
GRANT SET ON PARAMETER log_min_messages TO root;
GRANT SET ON PARAMETER log_min_messages TO supabase_realtime_admin;

-- ④ 扩展预装 + 授权（如需 pg_net 等）
CREATE EXTENSION pg_net;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA net TO root WITH GRANT OPTION;

-- ⑤ pg_hba 白名单（RDS 控制台 IP 白名单，root 不可为）
```

### root 一次性部署（详见 `sql/rds-deploy.sql` + `sql/root-multi-tenant-complete.sql`）

```sql
-- ① 建平台角色（无 BYPASSRLS 的降级版 + 种子变身的 BYPASSRLS 版）
SET ROLE svc_seed;
  CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
RESET ROLE;

CREATE ROLE authenticator LOGIN PASSWORD '...' NOINHERIT;
CREATE ROLE anon NOLOGIN NOINHERIT;
CREATE ROLE authenticated NOLOGIN NOINHERIT;
GRANT anon, authenticated, service_role TO authenticator;

-- ② realtime 依赖的三个角色（vanilla PG 无 supautils，root 可直接建）
CREATE ROLE supabase_realtime_admin NOLOGIN NOINHERIT;
CREATE ROLE supabase_admin NOLOGIN NOINHERIT;
CREATE ROLE dashboard_user NOLOGIN;
GRANT supabase_realtime_admin, supabase_admin TO root;

-- ③ 建 schema（realtime 迁移目标 + auth + 业务 + 配置）
CREATE SCHEMA _realtime; CREATE SCHEMA realtime;
CREATE SCHEMA auth; CREATE SCHEMA app_config;

-- ④ auth 函数（如果 auth 容器不跑）
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql stable AS
$$ SELECT COALESCE(
     NULLIF(current_setting('request.jwt.claim', true), ''),
     NULLIF(current_setting('request.jwt.claims', true), '')
   )::jsonb $$;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql stable AS
$$ SELECT NULLIF(auth.jwt()->>'sub', '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO anon, authenticated, service_role;

-- ⑤ pre_config 表（RDS 唯一可行的热配置路线）
CREATE TABLE app_config.pgrst_config (name text PRIMARY KEY, value text NOT NULL);
CREATE OR REPLACE FUNCTION app_config.pre_config() RETURNS void LANGUAGE plpgsql AS
$$ DECLARE r record; BEGIN
  FOR r IN SELECT name, value FROM app_config.pgrst_config LOOP
    PERFORM set_config('pgrst.' || r.name, r.value, false);
  END LOOP; END $$;
GRANT USAGE ON SCHEMA app_config TO authenticator;
GRANT SELECT ON app_config.pgrst_config TO authenticator;
GRANT EXECUTE ON FUNCTION app_config.pre_config() TO authenticator;
INSERT INTO app_config.pgrst_config VALUES ('db_schemas', 'public');
```

### 组件 env（相对主栈的差异）

```
# PostgREST
PGRST_DB_URI=postgres://authenticator:...@rds-pg:5432/appdb
PGRST_DB_PRE_CONFIG=app_config.pre_config    ← RDS 正统挂钩（env）
PGRST_DB_SCHEMAS=public
PGRST_DB_ANON_ROLE=anon
PGRST_JWT_SECRET=<secret>

# Realtime
DB_HOST=rds-pg
DB_USER=root
DB_PASSWORD=...
SELF_HOST_TENANT_DB_HOST=rds-pg    ← 关键：租户 CDC 连本库（默认 host.docker.internal:5433 会超时）
SELF_HOST_TENANT_DB_PORT=5432
SEED_SELF_HOST=true
API_JWT_JWKS 不传                   ← env 复制值会炸 Jason.decode!
```

### 管道函数（替代事件触发器）

```sql
-- 注册（CREATE SCHEMA 后管道调用）
SELECT app_config.register_schema('tenant_x');
-- → UPDATE 表 + NOTIFY pgrst 'reload schema' → rest 热加载

-- 注销（DROP SCHEMA 后）
SELECT app_config.unregister_schema('tenant_x');
```

---

## 5. 多租户隔离

### 同库多客户（模式 ③，实测七项全过）

```sql
-- root 建客户角色
CREATE ROLE customer_admin LOGIN CREATEROLE PASSWORD '...';
CREATE ROLE customer_b LOGIN CREATEROLE PASSWORD '...';
GRANT CREATE ON DATABASE appdb TO customer_admin, customer_b;
GRANT USAGE ON SCHEMA auth TO customer_admin, customer_b;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO customer_admin, customer_b;

-- 每个 CREATE SCHEMA 天然隔离（PG 默认只给创建者 USAGE）
-- customer_admin 只能进自己建的 schema
-- customer_b 只能进自己建的 schema
-- 互看对方的表  → permission denied for schema
-- 互删对方的    → must be owner
-- 互改对方角色  → permission denied to alter role
```

### RLS 行级隔离（JWT 驱动）

```sql
CREATE TABLE public.orders (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id text NOT NULL, amt int NOT NULL);
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.orders TO anon, authenticated;

CREATE POLICY tenant_isolation ON public.orders TO authenticated
  USING (tenant_id = (auth.jwt()->'app_metadata'->>'tenant_id'));
```

实测（手工铸币 HS256 JWT）：
- anon → `[]`（RLS 拦截）
- JWT(tenant_id=a) → `[{"id":1,"tenant_id":"a","amt":100}]`（只见 a 行）
- UPDATE 配置表 + NOTIFY → Accept-Profile:tenant_x = 200（表驱动热配置）

### 服务端角色层级

```
authenticator（LOGIN，rest 连接用）
  ├── GRANT anon TO authenticator          → anon 请求
  ├── GRANT authenticated TO authenticator  → JWT 请求
  └── GRANT service_role TO authenticator   → service key 请求（BYPASSRLS）
```

---

## 6. PostgREST 配置：两条路线

### 路线 ①：ALTER ROLE SET（自托管镜像栈可用）

```sql
ALTER ROLE authenticator SET pgrst.db_schemas = 'public, graphql_public';
NOTIFY pgrst, 'reload schema';
```

- 原理：pg_db_role_setting → PostgREST 启动时读 → 覆盖 env 默认值
- **限制**：RDS 上不可行——占位符参数需超管或 pg_parameter_acl 显权（guc.c L6754-67）
- **依赖**：自托管镜像栈的 supautils 抬权让 root 能过参数 ACL 检查

### 路线 ②：pre_config 表（RDS 唯一路线，推荐统一用）

```
配置存普通表 → rest 每次读配置时函数 set_config 进会话 → USERSET 无墙
→ UPDATE 表 + NOTIFY → 热生效（实测 200/406 双向验证）
→ pg_dump 自动带走（备份恢复友好——比路线 ① 更好）
```

部署：
```sql
-- 表 + 函数 + 授权（见上文 §4 ⑤）
-- rest env: PGRST_DB_PRE_CONFIG=app_config.pre_config
-- 热更新: UPDATE app_config.pgrst_config SET value='...' WHERE name='db_schemas'; NOTIFY pgrst, 'reload schema';
```

### 两路对比

| | ALTER ROLE SET | pre_config 表 |
|---|---|---|
| 自托管 | ✅（supautils 抬权） | ✅ |
| RDS | ❌（参数 ACL 墙） | ✅ |
| pg_dump 备份 | ❌（role settings 不在 dump 里） | ✅（普通表自动带走） |
| 热更新 | ✅ NOTIFY | ✅ NOTIFY |
| 多租户 | ✅（per-role） | ✅（per-tenant 表行） |

---

## 7. 扩展开关

### 默认行为（init 链自动完成）

Supabase 的迁移脚本（如 `20250220051611_pg_net_perms_fix.sql`）自动完成：
```sql
GRANT USAGE ON SCHEMA net TO authenticated, anon, ...;
GRANT ALL ON FUNCTION net.http_get TO PUBLIC;  -- =X
```
→ **无需额外操作，authenticated/anon 默认可调 pg_net**

### 如需收紧（更安全但非默认）

```sql
-- Provider（超管，init 后一次性）：
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA net FROM PUBLIC;
REVOKE USAGE ON SCHEMA net FROM PUBLIC;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA net TO root WITH GRANT OPTION;

-- 之后 root 的开关才是真开关（没有 PUBLIC 兜底）：
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA net TO authenticated;   -- 开
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA net FROM authenticated; -- 关
```

### 安全注意

```
PG 默认：函数 PUBLIC 有 EXECUTE → 不撤 = 开关是假的（只剪了显式线，默认门还开着）
先 REVOKE PUBLIC → 再 GRANT/REVOKE 例外 → 这才是真正的"开关"
```

---

## 8. realtime on RDS

### 4 项前置（全部实测验证）

| # | 问题 | 解法 |
|---|---|---|
| 1 | `log_min_messages` SUSET 参数墙 | `GRANT SET ON PARAMETER log_min_messages TO root`（provider 工单） |
| 2 | 三平台角色不存在 | root 建 supabase_realtime_admin / supabase_admin / dashboard_user + 挂成员 |
| 3 | API_JWT_JWKS env 复制值炸 Jason.decode | 不传 JWKS（nil 即跳过） |
| 4 | 租户 CDC 默认连 host.docker.internal:5433 | `SELF_HOST_TENANT_DB_HOST` 显式指向本库 |

### 端到端验证结果

```
Tenant set-up successfully           ✓
health: {"healthy":true}             ✓
WS 101 Switching Protocols           ✓
phx_reply status:ok                  ✓
双客户端 A 发广播 → B 收到           ✓
```

### 客户端连接要点

```
WS 端点 = /socket/websocket（Phoenix 挂载约定，envoy 做 prefix_rewrite）
tenant 从 Host 头第一段解析（realtime-dev.xxx）
```

### 共享池模式

realtime 的租户 CDC 连接存 `_realtime.extensions` 表（加密，经 DB_ENC_KEY）——
天然支持 per-tenant `db_host` → **一套共享 realtime 服务可对接 N 个 RDS 实例**。

---

## 9. 备份恢复 SOP

### RDS 场景三步

```
1. pg_dump 恢复（数据/schema/函数/RLS/扩展 全自动回来）
2. 重跑 root-init 脚本（角色 + 属性 + 成员资格）
3. pre_config 表里的配置值已在 dump 里 → 不需要额外设种子
```

### 对 pg_dump 的完整盘点（实测）

| 对象 | 在 dump 里？ | 恢复后能用？ |
|---|---|---|
| 表 + 数据 | ✅ | ✅ |
| 函数（pre_config 等） | ✅ | ✅ |
| RLS 策略 | ✅ | ✅ |
| 扩展（CREATE EXTENSION 语句） | ✅ | ✅ |
| 注册参数的 ALTER ROLE SET | ✅ | ✅ |
| **占位符 ALTER ROLE SET（pgrst.*）** | ❌ | 走 pre_config 表 ✓ |
| **角色成员资格** | ❌ | **需重跑 GRANT** |
| **角色定义** | ❌ | **需重跑 root-init** |

---

## 10. 降级清单与安全边界

### 最终降级清单（2026-11-23 全量）

| 降级 | 严重度 | 状态 / 缓解 |
|---|---|---|
| 非受信扩展全部不可用 | **高** | 应用层重建 / provider 预装（配方已有） |
| 事件触发器不可用 | 中 | 管道函数代偿（register/unregister_schema） |
| safeupdate 护栏丢失 | 中 | 应用层 SQL 审计 |
| service_role 无 BYPASSRLS | ~~高~~ | **已解决**（种子配方） |
| realtime on RDS | ~~高~~ | **已解决**（4 项前置） |

### 内核权限速查（源码行号）

```
session SET pgrst.x          → USERSET，任何人 ✓（guc.c L1198）
ALTER ROLE x SET pgrst.y     → 角色层：creator-ADMIN 过 ✓（user.c L1022-46）
                                参数层：占位符仅"超管或 pg_parameter_acl"✗（guc.c L6754-67）
GRANT SET ON PARAMETER       → 仅超管可授（实测 root CREATEROLE 被拒）
CREATE ROLE x BYPASSRLS      → 仅 BYPASSRLS 属性持有者（user.c L339）
CREATE EVENT TRIGGER         → 仅超管（实测 "Must be superuser"）
member 资格继承属性           → 不可（has_bypassrls_privilege 认属性不认 membership）
SET ROLE 变身获取属性         → 可（current_user 带上属性）
```

---

## 11. 实测记录索引

所有实验在本仓库的 SQL 脚本中可复现：

| 配方 | 文件 |
|---|---|
| root 全量初始化（自托管） | `sql/root-init-fresh.sql` |
| RDS Supabase-lite 部署 | `sql/rds-deploy.sql` |
| BYPASSRLS 种子角色 | `sql/rds-seed-setup.sql` |
| 客户角色双层模型 | `sql/rds-customer-role.sql` |
| 管道函数（注册/注销） | `sql/rds-pipeline.sql` |
| pre_config 表驱动热配置 | `sql/preconfig-test.sql` |
| realtime RDS 前置 | `sql/rds-realtime-setup.sql` |
| 扩展开关（GRANT/REVOKE） | `sql/rds-ext-toggle.sql` |
| 事件触发器（自托管） | `sql/auto_register_schema.sql` |
| 攻击测试 | `sql/attack_test.sql` |
| 本文档 | `docs/root-multi-tenant.md` |

内核源码证据（`evidence/` 目录）：

| 文件 | 关键行号 | 作用 |
|---|---|---|
| guc.c | L6754-6767 | 占位符 ALTER ROLE SET 的参数 ACL 检查 |
| guc.c | L1198 | 占位符注册为 PGC_USERSET |
| user.c | L1022-1046 | ALTER ROLE 的 CREATEROLE+ADMIN 检查 |
| user.c | L333-344 | REPLICATION/BYPASSRLS 属性继承检查 |
| Database.hs | L42-43, L94-133 | PostgREST 的 pgrst.* 前缀和 queryDbSettings |
