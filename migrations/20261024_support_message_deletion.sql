alter table public.support_messages
add column if not exists deleted_for_everyone boolean not null default false;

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
