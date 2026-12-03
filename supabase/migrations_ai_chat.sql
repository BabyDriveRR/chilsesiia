-- ===== ШІ-помічник у чаті з клієнтом =====
-- режим чату заявки: on — відповідає ШІ; off — веде менеджер; handoff — клієнт/ШІ покликали менеджера
alter table public.orders add column if not exists ai_mode text not null default 'on' check (ai_mode in ('on','off','handoff'));
alter table public.orders add column if not exists ai_handoff_reason text check (ai_handoff_reason is null or char_length(ai_handoff_reason) <= 300);
alter table public.orders add column if not exists ai_handoff_at timestamptz;

-- повідомлення від ШІ (відповідь клієнту від імені «Помічника Чілсесії»)
alter table public.messages drop constraint if exists messages_sender_check;
alter table public.messages add constraint messages_sender_check check (sender in ('client','staff','ai'));

-- лічильники: відповідь ШІ рахується як відповідь команди (клієнт бачить «непрочитане»)
create or replace function private.on_message() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare u text; s text;
begin
  if new.sender = 'client' then
    update public.orders set last_client_msg_at = new.created_at, unread_staff = unread_staff + 1 where id = new.order_id;
  else
    update public.orders set last_staff_msg_at = new.created_at, unread_client = unread_client + 1,
      ai_mode = case when new.sender = 'staff' and ai_mode <> 'off' then 'off' else ai_mode end
    where id = new.order_id;
  end if;
  select value into u from private.bot_config where key = 'url';
  select value into s from private.bot_config where key = 'secret';
  if u is not null and s is not null then
    perform net.http_post(url := u, body := jsonb_build_object('type', 'MESSAGE', 'record', to_jsonb(new)),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-zalik-secret', s), timeout_milliseconds := 60000);
  end if;
  return new;
exception when others then
  raise warning 'on_message: %', sqlerrm;
  return new;
end $$;

-- клієнт читає й відповіді ШІ
create or replace function public.client_read(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_my_order(p) then raise exception 'forbidden'; end if;
  update public.messages set read_at = now() where order_id = p and sender in ('staff','ai') and read_at is null;
  update public.orders set unread_client = 0 where id = p and unread_client <> 0;
end $$;

-- кнопка «Покликати менеджера» в кабінеті на сайті
create or replace function public.client_handoff(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_my_order(p) then raise exception 'forbidden'; end if;
  update public.orders set ai_mode = 'handoff', ai_handoff_at = now(), ai_handoff_reason = 'Клієнт натиснув «Покликати менеджера»'
  where id = p and ai_mode <> 'handoff';
  insert into public.messages (order_id, sender, via, body) values (p, 'client', 'site', '🙋 Покличте, будь ласка, менеджера');
end $$;
revoke all on function public.client_handoff(uuid) from public, anon;
grant execute on function public.client_handoff(uuid) to authenticated;

-- кабінет клієнта: + режим чату
drop function if exists public.my_orders();
create or replace function public.my_orders()
returns table (id uuid, no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date,
               paid1 integer, paid2 integer, subject text, topic text, unread_client integer, archived boolean, reviewed boolean, ai_mode text)
language sql stable security definer set search_path = public as $$
  select o.id, o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.subject, o.topic, o.unread_client, o.archived,
         exists (select 1 from public.reviews r where r.order_id = o.id), o.ai_mode
  from public.orders o where auth.uid() is not null and o.client_user_id = auth.uid()
  order by o.created_at desc limit 50;
$$;
grant execute on function public.my_orders() to authenticated;

-- загальний вимикач (Налаштування → «ШІ відповідає клієнтам»)
insert into public.settings (key, value) values ('ai_chat', '{"on": true}') on conflict (key) do nothing;
