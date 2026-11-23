-- ============================================================
-- Root 多租户完整调整方案（可执行脚本）
-- 场景分块，按需执行。每块独立，有前置依赖已标注。
-- 
-- 全部基于 vanilla PG 17.6 实测（2026-11-20 ~ 11-23）。
-- 详细文档：docs/root-multi-tenant.md
-- ============================================================

-- ############################################################
-- 块 A：Provider 一次性操作（超管执行，= 真实世界的云工单）
-- 前置：无
-- ############################################################

-- A1. 开户
CREATE ROLE root LOGIN CREATEROLE PASSWORD 'CHANGE_ME';
CREATE DATABASE appdb OWNER root;

-- A2. BYPASSRLS 种子（user.c L339：双属性缺一不可）
CREATE ROLE svc_seed NOLOGIN CREATEROLE BYPASSRLS;
GRANT svc_seed TO root;

-- A3. 参数授权（realtime 的 log_min_messages；SUSET 墙）
GRANT SET ON PARAMETER log_min_messages TO root;

-- A4. 扩展预装 + GRANT OPTION（如需 pg_net 等）
CREATE EXTENSION IF NOT EXISTS pg_net;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA net TO root WITH GRANT OPTION;
-- 注意：init 链迁移脚本已自动给 authenticated/anon 授了 PUBLIC EXECUTE
-- 如需收紧，追加：
--   REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA net FROM PUBLIC;
--   REVOKE USAGE ON SCHEMA net FROM PUBLIC;

-- A5. pg_hba 白名单（RDS 控制台操作，SQL 做不了）

-- ############################################################
-- 块 B：root 一次性部署（在 appdb 执行）
-- 前置：块 A 完成
-- ############################################################

-- B1. 种子变身建 service_role（BYPASSRLS 版）
SET ROLE svc_seed;
  CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
  GRANT service_role TO root;
RESET ROLE;

-- B2. API 层角色
CREATE ROLE authenticator LOGIN PASSWORD 'CHANGE_ME_TOO' NOINHERIT;
CREATE ROLE anon NOLOGIN NOINHERIT;
CREATE ROLE authenticated NOLOGIN NOINHERIT;
GRANT anon, authenticated, service_role TO authenticator;

-- B3. realtime 依赖的三个角色
--   （vanilla PG 无 supautils 拦 CREATE ROLE —— 主栈做不到这里能做）
CREATE ROLE supabase_realtime_admin NOLOGIN NOINHERIT;
CREATE ROLE supabase_admin NOLOGIN NOINHERIT;
CREATE ROLE dashboard_user NOLOGIN;
GRANT supabase_realtime_admin, supabase_admin TO root;

-- B4. realtime 参数授权也要给（A3 是给 root 的，这个给角色本身）
-- （Provider 已在 A3 完成对 root 的；这里作为 root 无法做 GRANT SET ON PARAMETER，
--   Provider 工单需额外补一行：
--   GRANT SET ON PARAMETER log_min_messages TO supabase_realtime_admin;）

-- B5. schema 壳
CREATE SCHEMA IF NOT EXISTS _realtime;   -- realtime 迁移目标
CREATE SCHEMA IF NOT EXISTS realtime;    -- realtime 消息
CREATE SCHEMA IF NOT EXISTS auth;       -- auth 函数壳（GoTrue 填充）
CREATE SCHEMA IF NOT EXISTS app_config; -- 配置表
GRANT ALL ON SCHEMA _realtime TO root;
GRANT ALL ON SCHEMA realtime TO root;

-- B6. auth 函数（如果 auth 容器不跑，手动建；跑则跳过——GoTrue 自迁移会建）
-- 来源：GoTrue 迁移 20220531120530 原文
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql stable AS
$$ SELECT COALESCE(
     NULLIF(current_setting('request.jwt.claim', true), ''),
     NULLIF(current_setting('request.jwt.claims', true), '')
   )::jsonb $$;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql stable AS
$$ SELECT NULLIF(auth.jwt()->>'sub', '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO anon, authenticated, service_role;

-- B7. pre_config 表（RDS 唯一可行的热配置路线）
CREATE TABLE app_config.pgrst_config (name text PRIMARY KEY, value text NOT NULL);
CREATE OR REPLACE FUNCTION app_config.pre_config() RETURNS void LANGUAGE plpgsql AS
$$ DECLARE r record; BEGIN
  FOR r IN SELECT name, value FROM app_config.pgrst_config LOOP
    PERFORM set_config('pgrst.' || r.name, r.value, false);
  END LOOP; END $$;
GRANT USAGE ON SCHEMA app_config TO authenticator;
GRANT SELECT ON app_config.pgrst_config TO authenticator;
GRANT EXECUTE ON FUNCTION app_config.pre_config() TO authenticator;

-- B8. 初始配置
INSERT INTO app_config.pgrst_config VALUES ('db_schemas', 'public');

-- B9. 管道函数（替代事件触发器——RDS 上建不了 EVENT TRIGGER）
CREATE OR REPLACE FUNCTION app_config.register_schema(p_schema text)
RETURNS text LANGUAGE plpgsql
SECURITY DEFINER SET search_path = pg_catalog, app_config
AS $$
DECLARE v_current text; v_new text;
BEGIN
  IF p_schema IS NULL OR p_schema !~ '^tenant_[a-z0-9_]{0,58}$' THEN
    RAISE WARNING 'register_schema: 跳过 %（不在白名单）', p_schema;
    RETURN 'SKIPPED';
  END IF;
  SELECT value INTO v_current FROM app_config.pgrst_config WHERE name = 'db_schemas';
  IF v_current IS NULL THEN RETURN 'NO_CONFIG'; END IF;
  IF EXISTS (SELECT 1 FROM unnest(string_to_array(v_current, ',')) t WHERE btrim(t) = p_schema) THEN
    RETURN 'ALREADY_REGISTERED';
  END IF;
  v_new := v_current || ', ' || p_schema;
  UPDATE app_config.pgrst_config SET value = v_new WHERE name = 'db_schemas';
  PERFORM pg_notify('pgrst', 'reload schema');
  RETURN v_new;
END $$;

CREATE OR REPLACE FUNCTION app_config.unregister_schema(p_schema text)
RETURNS text LANGUAGE plpgsql
SECURITY DEFINER SET search_path = pg_catalog, app_config
AS $$
DECLARE v_current text; v_new text;
BEGIN
  SELECT value INTO v_current FROM app_config.pgrst_config WHERE name = 'db_schemas';
  IF v_current IS NULL THEN RETURN 'NO_CONFIG'; END IF;
  SELECT string_agg(btrim(t), ', ') INTO v_new
  FROM unnest(string_to_array(v_current, ',')) t
  WHERE btrim(t) <> p_schema;
  UPDATE app_config.pgrst_config SET value = v_new WHERE name = 'db_schemas';
  PERFORM pg_notify('pgrst', 'reload schema');
  RETURN v_new;
END $$;

REVOKE ALL ON FUNCTION app_config.register_schema(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION app_config.unregister_schema(text) FROM PUBLIC;

-- ############################################################
-- 块 C：业务表 + RLS（root 执行）
-- 前置：块 B 完成
-- ############################################################

-- C1. 示例：多租户业务表
CREATE TABLE public.orders (
  id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id text NOT NULL,
  amt int NOT NULL
);
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.orders TO anon, authenticated;

CREATE POLICY tenant_isolation ON public.orders TO authenticated
  USING (tenant_id = (auth.jwt()->'app_metadata'->>'tenant_id'));

-- C2. service_role 也授权读（BYPASSRLS 版的管理员绕路）
GRANT SELECT ON public.orders TO service_role;

-- ############################################################
-- 块 D：客户角色（root 执行，每个客户一份）
-- 前置：块 B 完成
-- ############################################################

-- D1. 建客户角色（单管理员模式：一个 customer_admin 即可）
CREATE ROLE customer_admin LOGIN CREATEROLE PASSWORD 'CUST_CHANGE_ME';

-- D2. 授权正常工作
GRANT CREATE ON DATABASE appdb TO customer_admin;
GRANT USAGE ON SCHEMA auth TO customer_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA auth TO customer_admin;
GRANT service_role TO customer_admin;
-- 注意：membership ≠ ADMIN OPTION → customer 能 SET ROLE 但改不了 service_role

-- D3. 授予读业务表权限（或 GRANT SELECT ON ALL TABLES IN SCHEMA public）
GRANT SELECT ON ALL TABLES IN SCHEMA public TO customer_admin;

-- ############################################################
-- 块 E：多租户 schema 注册（root 执行，每次部署新租户时）
-- 前置：块 B9 完成
-- ############################################################

-- E1. 建租户 schema + 表 + 授权
-- CREATE SCHEMA tenant_xxx;
-- GRANT USAGE ON SCHEMA tenant_xxx TO anon, authenticated;
-- CREATE TABLE tenant_xxx.data (...);
-- GRANT SELECT ON tenant_xxx.data TO anon, authenticated;

-- E2. 注册到 PostgREST 名单
SELECT app_config.register_schema('tenant_xxx');
-- → 配置表更新 + NOTIFY → rest 热加载 → Accept-Profile:tenant_xxx 即可用

-- E3. 注销（删除租户后）
-- DROP SCHEMA tenant_xxx CASCADE;
-- SELECT app_config.unregister_schema('tenant_xxx');

-- ############################################################
-- 块 F：备份恢复（灾难恢复 SOP）
-- 前置：pg_dump 已恢复
-- ############################################################

-- F1. pg_dump 恢复后，以下对象自动回来：
--   ✅ 表+数据 / 函数 / RLS 策略 / 扩展 / pre_config 表及内容
-- F2. 以下对象需要重跑：
--   ❌ 角色定义 → 重跑块 B1-B4
--   ❌ 角色成员资格 → 重跑块 B2/B3/D2 中的 GRANT
--   ❌ app_config.pgrst_config 的内容已在 dump 里 → 不需要额外设种子

-- F3. 恢复验证清单
-- SELECT count(*) FROM _realtime.tenants;               -- realtime 租户在
-- SELECT value FROM app_config.pgrst_config;              -- 配置在
-- SELECT has_function_privilege('authenticated', 'app_config.pre_config()', 'EXECUTE'); -- 权限在

-- ############################################################
-- 安全边界速查（不执行，仅参考）
-- ############################################################
-- session SET pgrst.x          → USERSET，任何人可
-- ALTER ROLE x SET pgrst.y     → RDS 上被参数 ACL 墙挡（guc.c L6754-67）
-- GRANT SET ON PARAMETER      → 仅超管可授
-- CREATE ROLE x BYPASSRLS     → 仅 BYPASSRLS 属性持有者（user.c L339）
-- member 资格不继承属性        → SET ROLE 变身才行
-- CREATE EVENT TRIGGER        → 仅超管（RDS 上不可 → 用管道函数）
