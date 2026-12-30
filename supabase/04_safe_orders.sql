-- Saves sales, order deletions and supplier arrivals in one all-or-nothing step.
--
-- Only adds three functions. It does not change tables, access rules or existing
-- rows, and the current app keeps working after it runs.
-- Run this BEFORE deploying the app version that uses it.
-- Undo with 05_safe_orders_rollback.sql.
--
-- The functions run with the caller's own permissions (security invoker), so the
-- "app users only" rules from 01_security_fix.sql still apply.

begin;

-- 1) Save a sale: order + items + stock + payment.
-- order_code identifies the sale: sending the same code again returns the saved
-- order instead of creating a second one.
create or replace function public.create_pos_order(p_order jsonb, p_items jsonb)
returns public.pos_orders
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_order public.pos_orders;
  v_code text := nullif(trim(p_order ->> 'order_code'), '');
  v_problem text;
begin
  if not public.is_app_user() then
    raise exception 'You do not have access to save orders.';
  end if;
  if v_code is null then
    raise exception 'The order code is missing.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add products before submitting an order.';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_items) as i(product_id uuid, quantity numeric)
    where i.product_id is null or i.quantity is null or i.quantity < 1 or i.quantity <> trunc(i.quantity)
  ) then
    raise exception 'Every product needs a whole quantity of at least 1.';
  end if;

  insert into pos_orders (order_code, client_name, subtotal, discount_type, discount_value,
                          total_price, total_profit, paid, paid_at)
  values (v_code,
          nullif(trim(p_order ->> 'client_name'), ''),
          coalesce((p_order ->> 'subtotal')::numeric, 0),
          coalesce(p_order ->> 'discount_type', '%'),
          coalesce((p_order ->> 'discount_value')::numeric, 0),
          coalesce((p_order ->> 'total_price')::numeric, 0),
          coalesce((p_order ->> 'total_profit')::numeric, 0),
          coalesce((p_order ->> 'paid')::boolean, false),
          case when (p_order ->> 'paid')::boolean then now() end)
  on conflict (order_code) do nothing
  returning * into v_order;

  if not found then
    select * into strict v_order from pos_orders where order_code = v_code;
    return v_order;
  end if;

  -- Lock the products (always in the same order) so that two sales of the same
  -- product wait for each other instead of both using the old stock number.
  perform 1 from products
  where id in (select i.product_id from jsonb_to_recordset(p_items) as i(product_id uuid))
  order by id
  for update;

  select string_agg(
           case when p.id is null then format('%s is no longer in stock', w.product_name)
                else format('only %s left of %s', p.quantity, p.name) end,
           ', ' order by w.product_name)
  into v_problem
  from (
    select i.product_id, max(i.product_name) as product_name, sum(i.quantity) as quantity
    from jsonb_to_recordset(p_items) as i(product_id uuid, product_name text, quantity numeric)
    group by i.product_id
  ) w
  left join products p on p.id = w.product_id
  where p.id is null or p.quantity < w.quantity;

  if v_problem is not null then
    raise exception 'Not enough stock: %.', v_problem;
  end if;

  insert into pos_order_items (pos_order_id, product_id, product_name, quantity,
                               unit_price, total_price, profit_price, total_profit)
  select v_order.id, i.product_id, i.product_name, i.quantity::integer,
         coalesce(i.unit_price, 0), coalesce(i.total_price, 0),
         coalesce(i.profit_price, 0), coalesce(i.total_profit, 0)
  from jsonb_to_recordset(p_items) as i(product_id uuid, product_name text, quantity numeric,
       unit_price numeric, total_price numeric, profit_price numeric, total_profit numeric);

  update products p
  set quantity = p.quantity - w.quantity, updated_at = now()
  from (
    select i.product_id, sum(i.quantity)::integer as quantity
    from jsonb_to_recordset(p_items) as i(product_id uuid, quantity numeric)
    group by i.product_id
  ) w
  where p.id = w.product_id;

  if v_order.paid then
    insert into pos_payments (id, pos_order_id, order_code, amount, payment_date, note)
    values ('PAY-' || gen_random_uuid(), v_order.id, v_order.order_code,
            v_order.total_price, v_order.paid_at, 'Full payment');
  end if;

  return v_order;
end;
$$;

-- 2) Delete a sale and put its stock back.
-- Products that were deleted since the sale are skipped.
create or replace function public.delete_pos_order(p_order_id uuid)
returns void
language plpgsql
security invoker
set search_path = public
as $$
begin
  perform 1 from pos_orders where id = p_order_id for update;
  if not found then
    raise exception 'This order was not found. It may already be deleted.';
  end if;

  perform 1 from products
  where id in (select product_id from pos_order_items where pos_order_id = p_order_id)
  order by id
  for update;

  update products p
  set quantity = p.quantity + w.quantity, updated_at = now()
  from (
    select product_id, sum(quantity)::integer as quantity
    from pos_order_items
    where pos_order_id = p_order_id and product_id is not null
    group by product_id
  ) w
  where p.id = w.product_id;

  -- Items and payments are removed with the order (on delete cascade).
  delete from pos_orders where id = p_order_id;
end;
$$;

-- 3) Mark a supplier order as arrived and add its stock, once only.
create or replace function public.receive_supplier_order(p_order_id uuid)
returns public.supplier_orders
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_order public.supplier_orders;
begin
  select * into v_order from supplier_orders where id = p_order_id for update;
  if not found then
    raise exception 'This supplier order was not found. It may have been cancelled.';
  end if;
  if v_order.status = 'arrived' then
    return v_order;
  end if;
  if v_order.status <> 'pending' then
    raise exception 'This supplier order was cancelled.';
  end if;

  perform 1 from products
  where id in (select product_id from supplier_order_items where supplier_order_id = p_order_id)
  order by id
  for update;

  update products p
  set quantity = p.quantity + w.quantity, updated_at = now()
  from (
    select product_id, sum(quantity)::integer as quantity
    from supplier_order_items
    where supplier_order_id = p_order_id and product_id is not null
    group by product_id
  ) w
  where p.id = w.product_id;

  update supplier_orders
  set status = 'arrived', arrived_at = now(), updated_at = now()
  where id = p_order_id
  returning * into v_order;

  return v_order;
end;
$$;

revoke execute on function public.create_pos_order(jsonb, jsonb) from public, anon;
revoke execute on function public.delete_pos_order(uuid) from public, anon;
revoke execute on function public.receive_supplier_order(uuid) from public, anon;
grant execute on function public.create_pos_order(jsonb, jsonb) to authenticated;
grant execute on function public.delete_pos_order(uuid) to authenticated;
grant execute on function public.receive_supplier_order(uuid) to authenticated;

commit;

-- Let the API see the new functions right away.
notify pgrst, 'reload schema';
