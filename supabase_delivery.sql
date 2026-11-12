-- BinsHomeTech customer app database setup
-- Run this in Supabase Dashboard > SQL Editor as a project owner.
-- This script does not insert or delete product data.

create extension if not exists pgcrypto;

-- Product categories. Existing products.category values are preserved.
create table if not exists public.categories (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  created_at timestamptz not null default now()
);

alter table public.products add column if not exists model text;
alter table public.products add column if not exists category text;
alter table public.products add column if not exists image_url text;
alter table public.products add column if not exists description text;
alter table public.products add column if not exists price numeric(12,2) not null default 0;
alter table public.products add column if not exists stock integer not null default 0;
alter table public.products add column if not exists gallery_images jsonb not null default '[]'::jsonb;
alter table public.products add column if not exists key_features jsonb not null default '[]'::jsonb;
alter table public.products add column if not exists specifications jsonb not null default '{}'::jsonb;

-- Persist each authenticated customer's cart without changing product data.
create table if not exists public.cart_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  product_id uuid not null references public.products(id),
  quantity integer not null check (quantity > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint cart_items_user_product_unique unique (user_id, product_id)
);

alter table public.cart_items enable row level security;

drop policy if exists "Users can view their own cart items" on public.cart_items;
create policy "Users can view their own cart items"
on public.cart_items for select to authenticated
using (auth.uid() = user_id);

drop policy if exists "Users can insert their own cart items" on public.cart_items;
create policy "Users can insert their own cart items"
on public.cart_items for insert to authenticated
with check (auth.uid() = user_id);

drop policy if exists "Users can update their own cart items" on public.cart_items;
create policy "Users can update their own cart items"
on public.cart_items for update to authenticated
using (auth.uid() = user_id)
with check (auth.uid() = user_id);

drop policy if exists "Users can delete their own cart items" on public.cart_items;
create policy "Users can delete their own cart items"
on public.cart_items for delete to authenticated
using (auth.uid() = user_id);

create or replace function public.set_cart_items_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists cart_items_set_updated_at on public.cart_items;
create trigger cart_items_set_updated_at
before update on public.cart_items
for each row execute function public.set_cart_items_updated_at();

create table if not exists public.customer_addresses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  label text not null default '',
  recipient_name text not null,
  contact_number text not null,
  region text not null default '',
  province text not null,
  municipality text not null,
  barangay text not null,
  postal_code text not null default '',
  house_number text not null default '',
  street text not null,
  subdivision text not null default '',
  landmark text not null default '',
  purok_sitio text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.customer_addresses enable row level security;

alter table public.customer_addresses alter column label set default '';
alter table public.customer_addresses add column if not exists region text not null default '';
alter table public.customer_addresses add column if not exists subdivision text not null default '';
alter table public.customer_addresses add column if not exists landmark text not null default '';
alter table public.customer_addresses add column if not exists purok_sitio text not null default '';

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conname = 'customer_addresses_bohol_only_check'
      and conrelid = 'public.customer_addresses'::regclass
  ) then
    alter table public.customer_addresses
      add constraint customer_addresses_bohol_only_check
      check (
        lower(btrim(region)) = 'central visayas'
        and lower(btrim(province)) = 'bohol'
      ) not valid;
  end if;
end;
$$;

drop index if exists public.customer_addresses_no_duplicates_idx;
update public.customer_addresses
set street = concat_ws(
      ' / ',
      nullif(btrim(street), ''),
      'Purok/Sitio ' || btrim(purok_sitio)
    ),
    purok_sitio = ''
where btrim(purok_sitio) <> '';

create unique index customer_addresses_no_duplicates_idx
on public.customer_addresses (
  user_id,
  lower(btrim(recipient_name)),
  (
    case
    when regexp_replace(contact_number, '[^0-9]', '', 'g') like '63%'
      then substring(regexp_replace(contact_number, '[^0-9]', '', 'g') from 3)
    when regexp_replace(contact_number, '[^0-9]', '', 'g') like '0%'
      then substring(regexp_replace(contact_number, '[^0-9]', '', 'g') from 2)
    else regexp_replace(contact_number, '[^0-9]', '', 'g')
    end
  ),
  lower(btrim(region)),
  lower(btrim(province)),
  lower(btrim(municipality)),
  lower(btrim(barangay)),
  lower(btrim(postal_code)),
  lower(btrim(house_number)),
  lower(btrim(street)),
  lower(btrim(subdivision)),
  lower(btrim(landmark)),
  lower(btrim(purok_sitio))
);

drop policy if exists "Customers can read their own addresses" on public.customer_addresses;
create policy "Customers can read their own addresses"
on public.customer_addresses for select to authenticated
using (auth.uid() = user_id);

drop policy if exists "Customers can create their own addresses" on public.customer_addresses;
create policy "Customers can create their own addresses"
on public.customer_addresses for insert to authenticated
with check (auth.uid() = user_id);

drop policy if exists "Customers can update their own addresses" on public.customer_addresses;
create policy "Customers can update their own addresses"
on public.customer_addresses for update to authenticated
using (auth.uid() = user_id)
with check (auth.uid() = user_id);

drop policy if exists "Customers can delete their own addresses" on public.customer_addresses;
create policy "Customers can delete their own addresses"
on public.customer_addresses for delete to authenticated
using (auth.uid() = user_id);

alter table public.orders add column if not exists user_id uuid references auth.users(id) on delete set null;
alter table public.orders add column if not exists product_id uuid references public.products(id);
alter table public.orders add column if not exists customer_name text;
alter table public.orders add column if not exists contact_number text;
alter table public.orders add column if not exists shipping_address text;
alter table public.orders add column if not exists payment_method text default 'PayMongo';
alter table public.orders add column if not exists full_address text;
alter table public.orders add column if not exists delivery_notes text;
alter table public.orders add column if not exists total_amount numeric(12,2) not null default 0;
alter table public.orders add column if not exists paymongo_checkout_session_id text;
alter table public.orders add column if not exists updated_at timestamptz not null default now();
alter table public.orders add column if not exists delivery_municipality text;
alter table public.orders add column if not exists delivery_fee numeric(12,2) not null default 0;

create table if not exists public.delivery_rates (
  municipality text primary key,
  delivery_fee numeric(10,2) not null check (delivery_fee >= 0)
);

insert into public.delivery_rates (municipality, delivery_fee) values
  ('Calape', 0),
  ('Loon', 60),
  ('Tubigon', 60),
  ('San Isidro', 65),
  ('Antequera', 65),
  ('Catigbian', 70),
  ('Maribojoc', 70),
  ('Clarin', 70),
  ('Sagbayan (Borja)', 75),
  ('Cortes', 75),
  ('Inabanga', 80),
  ('Balilihan', 80),
  ('Buenavista', 80),
  ('Corella', 85),
  ('Tagbilaran City', 85),
  ('Sikatuna', 85),
  ('Danao', 90),
  ('Getafe', 90),
  ('Dauis', 90),
  ('Panglao', 95),
  ('Baclayon', 95),
  ('Alburquerque', 95),
  ('Bilar', 95),
  ('Carmen', 95),
  ('Sevilla', 95),
  ('Pilar', 100),
  ('Talibon', 100),
  ('Trinidad', 100),
  ('Dagohoy', 100),
  ('Loay', 100),
  ('Loboc', 100),
  ('Lila', 100),
  ('Batuan', 105),
  ('Sierra Bullones', 105),
  ('Dimiao', 105),
  ('Valencia', 105),
  ('Garcia Hernandez', 110),
  ('Jagna', 110),
  ('Guindulman', 110),
  ('Mabini', 110),
  ('Ubay', 115),
  ('Bien Unido', 115),
  ('Alicia', 115),
  ('Anda', 120),
  ('Candijay', 120),
  ('Duero', 120),
  ('San Miguel', 120),
  ('Pres. Carlos P. Garcia (Pitogo)', 125)
on conflict (municipality) do nothing;

alter table public.delivery_rates enable row level security;
grant select on public.delivery_rates to anon, authenticated;
grant insert, update, delete on public.delivery_rates to authenticated;

drop policy if exists "Anyone can read delivery rates" on public.delivery_rates;
create policy "Anyone can read delivery rates"
on public.delivery_rates for select to anon, authenticated
using (true);

drop policy if exists "Admins can manage delivery rates" on public.delivery_rates;
create policy "Admins can manage delivery rates"
on public.delivery_rates for all to authenticated
using ((auth.jwt() -> 'app_metadata' ->> 'role') = 'admin')
with check ((auth.jwt() -> 'app_metadata' ->> 'role') = 'admin');

-- Backfill the header product for existing orders containing one distinct product.
update public.orders as customer_order
set product_id = order_product.product_id
from (
  select order_id, (array_agg(distinct product_id))[1] as product_id
  from public.orders_item
  where product_id is not null
  group by order_id
  having count(distinct product_id) = 1
) as order_product
where customer_order.order_id = order_product.order_id
  and customer_order.product_id is null;

create index if not exists orders_product_id_idx on public.orders(product_id);

alter table public.payments add column if not exists order_id uuid;
alter table public.payments add column if not exists payment_method text default 'PayMongo';
alter table public.payments add column if not exists amount numeric(12,2) not null default 0;
alter table public.payments add column if not exists status text not null default 'pending';
alter table public.payments add column if not exists paymongo_payment_id text;
alter table public.payments add column if not exists paymongo_payment_intent_id text;
alter table public.payments add column if not exists paymongo_checkout_session_id text;
alter table public.payments add column if not exists qr_code_image text;
alter table public.payments add column if not exists expires_at timestamptz;
alter table public.payments add column if not exists paid_at timestamptz;
alter table public.payments add column if not exists created_at timestamptz not null default now();
alter table public.payments add column if not exists updated_at timestamptz not null default now();
alter table public.payments enable row level security;

create index if not exists payments_order_id_idx on public.payments(order_id);
create index if not exists payments_checkout_session_idx
  on public.payments(paymongo_checkout_session_id);
create index if not exists payments_payment_intent_idx
  on public.payments(paymongo_payment_intent_id);
create unique index if not exists payments_one_active_attempt_per_order_idx
  on public.payments(order_id)
  where status in ('creating', 'pending');

insert into public.payments (
  order_id,
  payment_method,
  amount,
  status,
  paymongo_checkout_session_id,
  paid_at,
  created_at,
  updated_at
)
select
  customer_order.id,
  coalesce(customer_order.payment_method, 'PayMongo'),
  customer_order.total_amount,
  coalesce(customer_order.payment_status, 'pending'),
  customer_order.paymongo_checkout_session_id,
  case
    when lower(coalesce(customer_order.payment_status, '')) = 'paid'
      then coalesce(customer_order.updated_at, now())
    else null
  end,
  coalesce(customer_order.created_at, now()),
  coalesce(customer_order.updated_at, now())
from public.orders as customer_order
where customer_order.paymongo_checkout_session_id is not null
  and not exists (
    select 1
    from public.payments as payment
    where payment.paymongo_checkout_session_id = customer_order.paymongo_checkout_session_id
  );

create or replace function public.expire_stale_pending_payments()
returns void
language sql
security definer
set search_path = ''
as $$
  with expired_payments as (
    update public.payments
    set status = 'expired', updated_at = now()
    where lower(status) = 'pending'
      and (
        (expires_at is not null and expires_at <= now())
        or (expires_at is null and created_at < now() - interval '24 hours')
      )
    returning order_id
  ),
  expired_orders as (
    select distinct order_id
    from expired_payments
    where order_id is not null
  )
  update public.orders as customer_order
  set payment_status = 'expired'
  where customer_order.id in (select order_id from expired_orders)
    and lower(coalesce(customer_order.payment_status, '')) = 'pending'
    and not exists (
      select 1
      from public.payments as active_payment
      where active_payment.order_id = customer_order.id
        and lower(active_payment.status) = 'pending'
    );
$$;

revoke all on function public.expire_stale_pending_payments() from public, anon, authenticated;

create extension if not exists pg_cron with schema extensions;

select cron.unschedule(jobid)
from cron.job
where jobname = 'expire-stale-pending-payments';

select cron.schedule(
  'expire-stale-pending-payments',
  '*/15 * * * *',
  'select public.expire_stale_pending_payments();'
);

create index if not exists products_category_idx on public.products(category);
create index if not exists orders_user_id_idx on public.orders(user_id);
create index if not exists orders_order_id_idx on public.orders(order_id);

-- Keep updated_at current when staff changes an order.
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists orders_set_updated_at on public.orders;
create trigger orders_set_updated_at
before update on public.orders
for each row execute function public.set_updated_at();

-- RLS: customers can browse visible products/categories and only access their own orders.
alter table public.products enable row level security;
alter table public.categories enable row level security;
alter table public.orders enable row level security;
-- Keep order rows private to their authenticated owner.

do $$
begin
  if exists (
    select 1 from pg_publication where pubname = 'supabase_realtime'
  ) and not exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'orders'
  ) then
    execute 'alter publication supabase_realtime add table public.orders';
  end if;
end
$$;

drop policy if exists "Anyone can read products" on public.products;
create policy "Anyone can read products"
on public.products for select
using (true);

drop policy if exists "Anyone can read categories" on public.categories;
create policy "Anyone can read categories"
on public.categories for select
using (true);

drop policy if exists "Customers can create their own orders" on public.orders;
create policy "Customers can create their own orders"
on public.orders for insert to authenticated
with check (auth.uid() = user_id);

drop policy if exists "Customers can read their own orders" on public.orders;
create policy "Customers can read their own orders"
on public.orders for select to authenticated
using (auth.uid() = user_id);

drop policy if exists "Customers can update their own orders" on public.orders;
create policy "Customers can update their own orders"
on public.orders for update to authenticated
using (auth.uid() = user_id)
with check (auth.uid() = user_id);

-- Expose only paid quantities for the public product cards, not private orders.
create or replace function public.get_product_sold_counts()
returns table(product_id uuid, sold_count bigint)
language sql
stable
security definer
set search_path = ''
as $$
  select order_item.product_id, sum(order_item.quantity)::bigint as sold_count
  from public.orders_item as order_item
  join public.orders as customer_order
    on customer_order.order_id = order_item.order_id
  where order_item.product_id is not null
    and lower(coalesce(customer_order.payment_status, '')) = 'paid'
  group by order_item.product_id
$$;

revoke all on function public.get_product_sold_counts() from public;
grant execute on function public.get_product_sold_counts() to anon, authenticated;

-- Customers may insert order-item rows only for orders they own.
-- Preserve existing policies and guard against broader permissive INSERT policies.
do $$
declare
  has_other_permissive_insert_policy boolean;
  has_owner_insert_policy boolean;
  has_owner_insert_guard boolean;
begin
  select exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'orders_item'
      and cmd in ('INSERT', 'ALL')
      and permissive = 'PERMISSIVE'
        and policyname <> 'orders_item_insert_own_order'
      and ('authenticated' = any (roles) or 'public' = any (roles))
      ) into has_other_permissive_insert_policy;

  select exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'orders_item'
      and policyname = 'orders_item_insert_own_order'
        and cmd in ('INSERT', 'ALL')
        and permissive = 'PERMISSIVE'
        and 'authenticated' = any (roles)
  ) into has_owner_insert_policy;

  select exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'orders_item'
      and policyname = 'orders_item_insert_own_order_guard'
        and cmd = 'INSERT'
        and permissive = 'RESTRICTIVE'
        and 'authenticated' = any (roles)
  ) into has_owner_insert_guard;

  if not has_owner_insert_policy then
    execute $policy$
      create policy orders_item_insert_own_order
      on public.orders_item
      as permissive
      for insert to authenticated
      with check (
        exists (
          select 1
          from public.orders as customer_order
          where customer_order.order_id = orders_item.order_id
            and customer_order.user_id = (select auth.uid())
        )
      )
    $policy$;
  end if;

  if has_other_permissive_insert_policy and not has_owner_insert_guard then
    execute $policy$
      create policy orders_item_insert_own_order_guard
      on public.orders_item
      as restrictive
      for insert to authenticated
      with check (
        exists (
          select 1
          from public.orders as customer_order
          where customer_order.order_id = orders_item.order_id
            and customer_order.user_id = (select auth.uid())
        )
      )
    $policy$;
  end if;
end
$$;

-- An order may contain multiple appliance rows in orders_item. The legacy
-- unique constraint on order_id incorrectly limited each order to one item.
alter table public.orders_item
drop constraint if exists orders_order_id_key;

create index if not exists orders_item_order_id_idx
on public.orders_item(order_id);

-- Optional starter categories. These are inserted only when absent.
insert into public.categories (name) values
  ('Refrigeration'), ('Television & Entertainment'), ('Laundry Appliances'),
  ('Air Conditioning'), ('Fans & Cooling'), ('Kitchen Appliances'),
  ('Cleaning Appliances'), ('Water Appliances'), ('Cooking Appliances'),
  ('Lighting & Electrical'), ('Home Appliances'), ('Computer & Electronics')
on conflict (name) do nothing;

-- Decrease inventory once when a trusted server confirms an order is paid.
create or replace function public.decrement_product_stock_for_paid_order()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    return new;
  end if;

  update public.products as product
  set stock = greatest(0, coalesce(product.stock, 0) - sold.quantity)
  from (
    select product_id, sum(quantity)::integer as quantity
    from public.orders_item
    where order_id = new.order_id
    group by product_id
  ) as sold
  where product.id = sold.product_id;

  return new;
end;
$$;

revoke all on function public.decrement_product_stock_for_paid_order() from public, anon, authenticated;
grant execute on function public.decrement_product_stock_for_paid_order() to service_role;

drop trigger if exists orders_decrement_stock_after_payment on public.orders;
create trigger orders_decrement_stock_after_payment
after update of payment_status on public.orders
for each row
when (
  lower(coalesce(old.payment_status, '')) <> 'paid'
  and lower(coalesce(new.payment_status, '')) = 'paid'
)
execute function public.decrement_product_stock_for_paid_order();

-- Store support chat. Customers can only read their own messages; staff access
-- requires the trusted app_metadata.role claim.
create table if not exists public.support_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (
    char_length(btrim(body)) between 1 and 2000
  ),
  created_at timestamptz not null default now()
);

alter table public.support_messages
add column if not exists read_at timestamptz;
alter table public.support_messages
add column if not exists deleted_for_everyone boolean not null default false;

create index if not exists support_messages_user_created_idx
on public.support_messages(user_id, created_at);

alter table public.support_messages enable row level security;
grant select, insert on public.support_messages to authenticated;
revoke update on public.support_messages from authenticated;
grant update (read_at) on public.support_messages to authenticated;

drop policy if exists "Users and admins can read support messages"
on public.support_messages;
create policy "Users and admins can read support messages"
on public.support_messages for select to authenticated
using (
  auth.uid() = user_id
  or (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
);

drop policy if exists "Users and admins can send support messages"
on public.support_messages;
create policy "Users and admins can send support messages"
on public.support_messages for insert to authenticated
with check (
  auth.uid() = sender_id
  and (
    auth.uid() = user_id
    or (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
  )
);

drop policy if exists "Admins can mark customer messages as seen"
on public.support_messages;
create policy "Admins can mark customer messages as seen"
on public.support_messages for update to authenticated
using (
  (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
  and sender_id <> auth.uid()
  and read_at is null
)
with check (
  (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
  and sender_id <> auth.uid()
  and read_at is not null
);

drop policy if exists "Users can mark support replies as read"
on public.support_messages;
create policy "Users can mark support replies as read"
on public.support_messages for update to authenticated
using (
  auth.uid() = user_id
  and sender_id <> auth.uid()
  and read_at is null
)
with check (
  auth.uid() = user_id
  and sender_id <> auth.uid()
  and read_at is not null
);

create table if not exists public.support_message_hidden_for (
  message_id uuid not null references public.support_messages(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);

alter table public.support_message_hidden_for enable row level security;
grant select, insert on public.support_message_hidden_for to authenticated;

drop policy if exists "Users can read their hidden support messages"
on public.support_message_hidden_for;
create policy "Users can read their hidden support messages"
on public.support_message_hidden_for for select to authenticated
using (auth.uid() = user_id);

drop policy if exists "Users can hide messages in their own support chat"
on public.support_message_hidden_for;
create policy "Users can hide messages in their own support chat"
on public.support_message_hidden_for for insert to authenticated
with check (
  auth.uid() = user_id
  and exists (
    select 1
    from public.support_messages as message
    where message.id = message_id
      and message.user_id = auth.uid()
  )
);

create or replace function public.delete_support_message_for_everyone(
  p_message_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  deleted_count integer;
begin
  if (select auth.uid()) is null then
    raise exception 'Authentication is required.';
  end if;

  update public.support_messages
  set body = 'This message was deleted.',
      deleted_for_everyone = true
  where id = p_message_id
    and user_id = (select auth.uid())
    and sender_id = (select auth.uid())
    and deleted_for_everyone = false;

  get diagnostics deleted_count = row_count;
  return deleted_count = 1;
end;
$$;

revoke all on function public.delete_support_message_for_everyone(uuid)
from public, anon;
grant execute on function public.delete_support_message_for_everyone(uuid)
to authenticated;

-- Customer notification inbox for order updates and store announcements.
create table if not exists public.user_notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  notification_type text not null check (
    notification_type in ('order', 'announcement')
  ),
  title text not null,
  body text not null,
  order_reference text,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists user_notifications_user_created_idx
on public.user_notifications(user_id, created_at desc);

alter table public.user_notifications enable row level security;
grant select on public.user_notifications to authenticated;
revoke insert, update, delete on public.user_notifications from authenticated;
grant delete on public.user_notifications to authenticated;
grant update (is_read) on public.user_notifications to authenticated;

drop policy if exists "Users can read their own notifications"
on public.user_notifications;
create policy "Users can read their own notifications"
on public.user_notifications for select to authenticated
using (auth.uid() = user_id);

drop policy if exists "Users can delete their own notifications"
on public.user_notifications;
create policy "Users can delete their own notifications"
on public.user_notifications for delete to authenticated
using (auth.uid() = user_id);

drop policy if exists "Users can mark their own notifications as read"
on public.user_notifications;
create policy "Users can mark their own notifications as read"
on public.user_notifications for update to authenticated
using (auth.uid() = user_id and is_read = false)
with check (auth.uid() = user_id and is_read = true);

create table if not exists public.store_announcements (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null references auth.users(id),
  title text not null check (char_length(btrim(title)) between 1 and 120),
  body text not null check (char_length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);

alter table public.store_announcements enable row level security;
grant insert on public.store_announcements to authenticated;

drop policy if exists "Admins can publish store announcements"
on public.store_announcements;
create policy "Admins can publish store announcements"
on public.store_announcements for insert to authenticated
with check (
  auth.uid() = created_by
  and (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
);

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

create or replace function public.publish_store_announcement_notifications()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  insert into public.user_notifications (
    user_id, notification_type, title, body
  )
  select customer.id, 'announcement', new.title, new.body
  from auth.users as customer
  where customer.id <> new.created_by;

  return new;
end;
$$;

revoke all on function public.publish_store_announcement_notifications()
from public, anon, authenticated;

drop trigger if exists store_announcements_notify_customers
on public.store_announcements;
create trigger store_announcements_notify_customers
after insert on public.store_announcements
for each row execute function public.publish_store_announcement_notifications();

do $$
begin
  if exists (
    select 1 from pg_publication where pubname = 'supabase_realtime'
  ) and not exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'support_messages'
  ) then
    execute 'alter publication supabase_realtime add table public.support_messages';
  end if;
  if exists (
    select 1 from pg_publication where pubname = 'supabase_realtime'
  ) and not exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'user_notifications'
  ) then
    execute 'alter publication supabase_realtime add table public.user_notifications';
  end if;
end
$$;

-- Customer reviews can only be submitted for products in a delivered order.
create table if not exists public.product_reviews (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  order_id text not null,
  rating integer not null check (rating between 1 and 5),
  comment text not null default '' check (char_length(comment) <= 2000),
  image_urls text[] not null default '{}'::text[]
    constraint product_reviews_image_urls_limit
    check (cardinality(image_urls) <= 3),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint product_reviews_one_per_order_product
    unique (order_id, user_id, product_id)
);

alter table public.product_reviews
  add column if not exists image_urls text[] not null default '{}'::text[];

alter table public.product_reviews
  drop constraint if exists product_reviews_image_urls_limit;

alter table public.product_reviews
  add constraint product_reviews_image_urls_limit
  check (cardinality(image_urls) <= 3);

alter table public.product_reviews
  drop constraint if exists product_reviews_one_per_customer;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.product_reviews'::regclass
      and conname = 'product_reviews_one_per_order_product'
  ) then
    alter table public.product_reviews
      add constraint product_reviews_one_per_order_product
      unique (order_id, user_id, product_id);
  end if;
end
$$;

create index if not exists product_reviews_product_created_idx
on public.product_reviews(product_id, created_at desc);

alter table public.product_reviews enable row level security;

create or replace function public.get_product_review_summaries()
returns table(product_id uuid, average_rating numeric, review_count bigint)
language sql
stable
security definer
set search_path = ''
as $$
  select
    review.product_id,
    round(avg(review.rating)::numeric, 2) as average_rating,
    count(*)::bigint as review_count
  from public.product_reviews as review
  group by review.product_id
$$;

revoke all on function public.get_product_review_summaries()
from public, anon, authenticated;
grant execute on function public.get_product_review_summaries()
to anon, authenticated;

drop function if exists public.get_product_reviews(uuid);

create function public.get_product_reviews(p_product_id uuid)
returns table(
  rating integer,
  comment text,
  created_at timestamptz,
  masked_name text,
  image_urls text[]
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    review.rating,
    review.comment,
    review.created_at,
    lower(
      left(customer_name.value, 1)
      || '********'
      || right(customer_name.value, 1)
    ),
    review.image_urls
  from public.product_reviews as review
  join auth.users as reviewer on reviewer.id = review.user_id
  cross join lateral (
    select coalesce(
      nullif(
        btrim(
          concat_ws(
            ' ',
            nullif(btrim(reviewer.raw_user_meta_data ->> 'first_name'), ''),
            nullif(btrim(reviewer.raw_user_meta_data ->> 'last_name'), '')
          )
        ),
        ''
      ),
      nullif(btrim(reviewer.raw_user_meta_data ->> 'full_name'), ''),
      nullif(btrim(reviewer.raw_user_meta_data ->> 'name'), ''),
      nullif(split_part(coalesce(reviewer.email, ''), '@', 1), ''),
      'Customer'
    ) as value
  ) as customer_name
  where review.product_id = p_product_id
  order by review.created_at desc
$$;

revoke all on function public.get_product_reviews(uuid)
from public, anon, authenticated;
grant execute on function public.get_product_reviews(uuid)
to anon, authenticated;

drop function if exists public.get_pending_product_reviews();

create or replace function public.get_delivered_order_reviews(p_order_id text)
returns table(
  product_id uuid,
  product_model text,
  quantity integer,
  rating integer,
  comment text
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    order_item.product_id,
    order_item.product_model::text,
    order_item.quantity::integer,
    review.rating,
    review.comment
  from public.orders as customer_order
  join public.orders_item as order_item
    on order_item.order_id = customer_order.order_id
  left join public.product_reviews as review
    on review.product_id = order_item.product_id
   and review.user_id = (select auth.uid())
   and review.order_id = customer_order.order_id::text
  where customer_order.user_id = (select auth.uid())
    and customer_order.order_id::text = btrim(p_order_id)
    and lower(btrim(coalesce(customer_order.status, ''))) = 'delivered'
    and order_item.product_id is not null
  order by order_item.product_model
$$;

revoke all on function public.get_delivered_order_reviews(text)
from public, anon, authenticated;
grant execute on function public.get_delivered_order_reviews(text)
to authenticated;

drop function if exists public.submit_product_review(text, uuid, integer, text);

create function public.submit_product_review(
  p_order_id text,
  p_product_id uuid,
  p_rating integer,
  p_comment text,
  p_image_urls text[] default '{}'::text[]
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  reviewer_id uuid := (select auth.uid());
  review_comment text := coalesce(p_comment, '');
  review_image_urls text[] := coalesce(p_image_urls, '{}'::text[]);
  image_url text;
begin
  if reviewer_id is null then
    raise exception 'Authentication is required to submit a review.';
  end if;
  if p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'Rating must be between 1 and 5 stars.';
  end if;
  if char_length(review_comment) > 2000 then
    raise exception 'Feedback must be 2000 characters or fewer.';
  end if;
  if cardinality(review_image_urls) > 3 then
    raise exception 'A review can include up to three images.';
  end if;
  foreach image_url in array review_image_urls loop
    if image_url is null
      or image_url !~* '^https?://'
      or image_url not like (
      '%/storage/v1/object/public/product-review-images/'
      || reviewer_id::text || '/%'
      ) then
      raise exception 'Review images must be uploaded to your review image folder.';
    end if;
  end loop;
  if not exists (
    select 1
    from public.orders as customer_order
    join public.orders_item as order_item
      on order_item.order_id = customer_order.order_id
    where customer_order.order_id::text = btrim(p_order_id)
      and customer_order.user_id = reviewer_id
      and lower(btrim(coalesce(customer_order.status, ''))) = 'delivered'
      and order_item.product_id = p_product_id
  ) then
    raise exception 'Reviews are available only for your delivered products.';
  end if;

  insert into public.product_reviews (
    product_id, user_id, order_id, rating, comment, image_urls
  ) values (
    p_product_id,
    reviewer_id,
    btrim(p_order_id),
    p_rating,
    review_comment,
    review_image_urls
  )
  on conflict (order_id, user_id, product_id) do nothing;

  if not found then
    raise exception 'You have already reviewed this product for this order.';
  end if;
end;
$$;

revoke all on function public.submit_product_review(
  text, uuid, integer, text, text[]
)
from public, anon, authenticated;
grant execute on function public.submit_product_review(
  text, uuid, integer, text, text[]
)
to authenticated;

insert into storage.buckets (
  id,
  name,
  public,
  file_size_limit,
  allowed_mime_types
)
values (
  'product-review-images',
  'product-review-images',
  true,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp']::text[]
)
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

-- Review photos are public for display, but authenticated users can only
-- upload or remove files inside their own user-id folder.
drop policy if exists "Customers upload their own product review images"
  on storage.objects;
create policy "Customers upload their own product review images"
on storage.objects for insert to authenticated
with check (
  bucket_id = 'product-review-images'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);

drop policy if exists "Customers delete their own product review images"
  on storage.objects;
create policy "Customers delete their own product review images"
on storage.objects for delete to authenticated
using (
  bucket_id = 'product-review-images'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);

-- After running this script, put real values into products.model,
-- products.category, products.description, products.image_url, products.price,
-- and products.stock. Product gallery_images should be a JSON array of image URLs,
-- key_features a JSON array of product-specific features, and specifications a
-- JSON object of product-specific labels and values, for example:
-- gallery_images: ["https://example.com/front.jpg", "https://example.com/inside.jpg"]
-- key_features: [{"label": "Inverter cooling", "value": "Yes"}]
-- specifications: {"Capacity": "8.2 cu. ft.", "Cooling": "Inverter"}
-- Do not put a PayMongo secret key in Flutter or in this file.
