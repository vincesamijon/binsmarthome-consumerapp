-- Allow an order to contain multiple appliance rows.
alter table public.orders_item
drop constraint if exists orders_order_id_key;

create index if not exists orders_item_order_id_idx
on public.orders_item(order_id);
