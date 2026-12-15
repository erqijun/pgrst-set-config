DROP POLICY IF EXISTS open_all ON public.orders;
CREATE POLICY tenant_isolation ON public.orders TO authenticated
  USING (tenant_id = (auth.jwt()->'app_metadata'->>'tenant_id'));
DELETE FROM public.orders WHERE tenant_id = 'bulk';
SELECT count(*) AS orders_rows FROM public.orders;
SELECT policyname, roles::text, qual FROM pg_policies WHERE tablename = 'orders';
