-- READ-ONLY: shows how the sales and stock tables are set up. Changes nothing.
-- Returns table structure and three counts; no customer, order or user details.
--
-- Run it in the Supabase SQL Editor, then copy the single "structure" cell.

with t(name) as (
  values ('products'), ('pos_orders'), ('pos_order_items'), ('pos_payments'),
         ('supplier_orders'), ('supplier_order_items')
),
rel as (
  select c.oid, c.relname, c.relrowsecurity
  from pg_class c
  join t on t.name = c.relname
  where c.relnamespace = 'public'::regnamespace
)
select jsonb_pretty(jsonb_build_object(
  'columns', (
    select jsonb_agg(format('%s.%s %s%s%s', rel.relname, a.attname,
             format_type(a.atttypid, a.atttypmod),
             case when a.attnotnull then ' not null' else '' end,
             coalesce(' default ' || pg_get_expr(d.adbin, d.adrelid), ''))
           order by rel.relname, a.attnum)
    from rel
    join pg_attribute a on a.attrelid = rel.oid and a.attnum > 0 and not a.attisdropped
    left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
  ),
  'constraints', (
    select jsonb_agg(format('%s: %s', rel.relname, pg_get_constraintdef(k.oid)) order by rel.relname, k.conname)
    from rel join pg_constraint k on k.conrelid = rel.oid
  ),
  'indexes', (
    select jsonb_agg(pg_get_indexdef(i.indexrelid) order by rel.relname, i.indexrelid)
    from rel join pg_index i on i.indrelid = rel.oid
  ),
  'triggers', (
    select jsonb_agg(jsonb_build_object('trigger', pg_get_triggerdef(g.oid), 'function', pg_get_functiondef(g.tgfoid))
           order by rel.relname, g.tgname)
    from rel join pg_trigger g on g.tgrelid = rel.oid and not g.tgisinternal
  ),
  'row_security', (
    select jsonb_object_agg(rel.relname, rel.relrowsecurity) from rel
  ),
  'policies', (
    select jsonb_agg(format('%s: %s | %s | %s | using %s | check %s',
             p.tablename, p.policyname, p.cmd, p.roles, p.qual, p.with_check)
           order by p.tablename, p.policyname)
    from pg_policies p join t on t.name = p.tablename
    where p.schemaname = 'public'
  ),
  'security_fix_function_exists', to_regprocedure('public.is_app_user()') is not null,
  'counts', jsonb_build_object(
    'duplicate_order_codes', (select count(*) from (
       select order_code from public.pos_orders
       where order_code is not null group by order_code having count(*) > 1) x),
    'products_with_negative_stock', (select count(*) from public.products where quantity < 0),
    'products_with_no_stock_value', (select count(*) from public.products where quantity is null)
  )
)) as structure;
