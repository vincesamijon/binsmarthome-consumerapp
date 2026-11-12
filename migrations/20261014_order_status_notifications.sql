create or replace function public.notify_order_status_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  order_reference text;
  current_status text;
  previous_status text;
  previous_payment_status text;
  current_payment_status text;
begin
  if new.user_id is null then
    return new;
  end if;

  order_reference := coalesce(
    to_jsonb(new) ->> 'order_id',
    to_jsonb(new) ->> 'id',
    'order'
  );

  previous_payment_status := lower(
    coalesce(to_jsonb(old) ->> 'payment_status', '')
  );
  current_payment_status := lower(
    coalesce(to_jsonb(new) ->> 'payment_status', '')
  );
  if previous_payment_status <> 'paid'
     and current_payment_status = 'paid' then
    insert into public.user_notifications (
      user_id, notification_type, title, body, order_reference
    ) values (
      new.user_id,
      'order',
      'Payment confirmed',
      'Your payment for order ' || order_reference || ' is confirmed.',
      order_reference
    );
  end if;

  previous_status := lower(
    regexp_replace(
      btrim(coalesce(to_jsonb(old) ->> 'status', '')),
      '[_-]+',
      ' ',
      'g'
    )
  );
  current_status := lower(
    regexp_replace(
      btrim(coalesce(to_jsonb(new) ->> 'status', '')),
      '[_-]+',
      ' ',
      'g'
    )
  );
  if previous_status <> current_status
     and current_status in (
       'confirmed',
       'approved',
       'processing',
       'shipped',
       'out for delivery',
       'delivered'
     ) then
    insert into public.user_notifications (
      user_id, notification_type, title, body, order_reference
    ) values (
      new.user_id,
      'order',
      case current_status
        when 'confirmed' then 'Order confirmed'
        when 'approved' then 'Order confirmed'
        when 'processing' then 'Order processing'
        when 'shipped' then 'Order shipped'
        when 'out for delivery' then 'Order out for delivery'
        when 'delivered' then 'Order delivered'
      end,
      case
        when current_status in ('confirmed', 'approved') then
          'Your order ' || order_reference || ' has been confirmed.'
        else
          'Your order ' || order_reference || ' is now ' ||
          case current_status
            when 'out for delivery' then 'Out for Delivery'
            else initcap(current_status)
          end || '.'
      end,
      order_reference
    );
  end if;

  return new;
end;
$$;

revoke all on function public.notify_order_status_change()
from public, anon, authenticated;

drop trigger if exists orders_notify_customer_status_change on public.orders;
create trigger orders_notify_customer_status_change
after update of payment_status, status on public.orders
for each row execute function public.notify_order_status_change();
