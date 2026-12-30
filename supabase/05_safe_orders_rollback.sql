-- UNDO for 04_safe_orders.sql. Removes the three functions; no rows are changed.
-- Go back to the previous app version FIRST: the new version can't save sales
-- without these functions.

begin;
drop function if exists public.create_pos_order(jsonb, jsonb);
drop function if exists public.delete_pos_order(uuid);
drop function if exists public.receive_supplier_order(uuid);
commit;

notify pgrst, 'reload schema';
