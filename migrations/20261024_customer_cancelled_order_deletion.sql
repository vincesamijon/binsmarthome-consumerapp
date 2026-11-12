create or replace function public.delete_cancelled_customer_order(
  p_order_id text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_order_row_id public.orders.id%type;
begin
  if (select auth.uid()) is null then
    raise exception 'Authentication is required.';
  end if;

  select customer_order.id
  into target_order_row_id
  from public.orders as customer_order
  where customer_order.order_id = p_order_id
    and customer_order.user_id = (select auth.uid())
    and lower(coalesce(customer_order.status, '')) = 'cancelled'
  for update;

  if not found then
    return false;
  end if;

  delete from public.orders_item as order_item
  where order_item.order_id = p_order_id;

  delete from public.orders as customer_order
  where customer_order.id = target_order_row_id
    and customer_order.user_id = (select auth.uid())
    and lower(coalesce(customer_order.status, '')) = 'cancelled';

  return found;
end;
$$;

revoke all on function public.delete_cancelled_customer_order(text)
from public, anon;
grant execute on function public.delete_cancelled_customer_order(text)
to authenticated;
