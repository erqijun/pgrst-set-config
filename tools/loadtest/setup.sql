DROP POLICY IF EXISTS tenant_isolation ON public.orders;
CREATE POLICY open_all ON public.orders FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
INSERT INTO public.orders (tenant_id, amt) SELECT 'bulk', g FROM generate_series(1, 20000) g;
SELECT count(*) AS orders_rows FROM public.orders;
SELECT policyname, roles::text, qual, with_check FROM pg_policies WHERE tablename = 'orders';
