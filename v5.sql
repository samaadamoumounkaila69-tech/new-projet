-- SAMA-CHINA MARKET : mise à jour V5 (logo, service client, livraison, transitaires, priorité, validation des livraisons)
-- À exécuter APRÈS v4.sql, dans Supabase > SQL Editor. Rejouable. Ne supprime aucune donnée.
begin;
do $$ begin
  if to_regclass('public.platform_settings') is null then raise exception 'Exécutez d''abord v4.sql, puis ce fichier'; end if;
end $$;

-- ---------- LOGO DU SITE ET WHATSAPP DU SERVICE CLIENT (admin) ----------
alter table public.platform_settings add column if not exists logo_url text;
alter table public.platform_settings add column if not exists whatsapp text;

-- ---------- PRIORITÉ DES BOUTIQUES (admin seul) ----------
alter table public.shops add column if not exists priority int not null default 0;
create or replace function public.protect_shop_priority()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if tg_op = 'INSERT' then new.priority := 0; else new.priority := old.priority; end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_shop_priority on public.shops;
create trigger trg_protect_shop_priority before insert or update on public.shops
  for each row execute function public.protect_shop_priority();

-- ---------- SERVICE CLIENT ----------
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  subject text not null check (length(subject) between 1 and 120),
  body text not null check (length(body) between 1 and 3000),
  reply text,
  created_at timestamptz not null default now()
);
alter table public.support_tickets enable row level security;
drop policy if exists tickets_select on public.support_tickets;
create policy tickets_select on public.support_tickets for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists tickets_insert on public.support_tickets;
create policy tickets_insert on public.support_tickets for insert to authenticated with check (user_id = auth.uid() and reply is null);
drop policy if exists tickets_admin on public.support_tickets;
create policy tickets_admin on public.support_tickets for update to authenticated using (public.is_admin()) with check (public.is_admin());

create or replace function public.notify_ticket()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.notifications (user_id, kind, link) select id, 'ticket', '#/admin/support' from public.profiles where role = 'admin';
  elsif new.reply is distinct from old.reply then
    insert into public.notifications (user_id, kind, link) values (new.user_id, 'reply', '#/support');
  end if;
  return new;
end $$;
drop trigger if exists trg_notify_ticket on public.support_tickets;
create trigger trg_notify_ticket after insert or update on public.support_tickets
  for each row execute function public.notify_ticket();

-- ---------- MOYENS DE LIVRAISON (gérés par l'admin) ----------
create table if not exists public.delivery_methods (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  details text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.delivery_methods enable row level security;
drop policy if exists delivery_select on public.delivery_methods;
create policy delivery_select on public.delivery_methods for select using (active or public.is_admin());
drop policy if exists delivery_admin on public.delivery_methods;
create policy delivery_admin on public.delivery_methods for all to authenticated using (public.is_admin()) with check (public.is_admin());
insert into public.delivery_methods (name, details)
select * from (values
  ('Fret aérien', 'Tarif et délai à convenir'),
  ('Fret maritime', 'Tarif et délai à convenir'),
  ('Express', 'Tarif et délai à convenir'),
  ('Livraison locale', 'Tarif et délai à convenir')) v(n, d)
where not exists (select 1 from public.delivery_methods);

-- ---------- TRANSITAIRES ----------
create table if not exists public.forwarders (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null unique references public.profiles(id) on delete cascade,
  company text not null check (length(company) between 2 and 100),
  routes text not null,
  modes text not null,
  rates text,
  city text,
  country text,
  status text not null default 'pending' check (status in ('pending','approved','suspended')),
  created_at timestamptz not null default now()
);
alter table public.forwarders enable row level security;
drop policy if exists fw_select on public.forwarders;
create policy fw_select on public.forwarders for select using (status = 'approved' or owner_id = auth.uid() or public.is_admin());
drop policy if exists fw_insert on public.forwarders;
create policy fw_insert on public.forwarders for insert to authenticated with check (owner_id = auth.uid() and status = 'pending');
drop policy if exists fw_update on public.forwarders;
create policy fw_update on public.forwarders for update to authenticated
  using (owner_id = auth.uid() or public.is_admin()) with check (owner_id = auth.uid() or public.is_admin());
drop policy if exists fw_delete on public.forwarders;
create policy fw_delete on public.forwarders for delete to authenticated using (public.is_admin());

create or replace function public.protect_forwarder()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if tg_op = 'UPDATE' then new.status := old.status; new.owner_id := old.owner_id; end if;
    if public.has_contact(concat_ws(' | ', new.company, new.routes, new.modes, new.rates, new.city)) then
      raise exception 'Interdit : numéros, e-mails, liens et contacts hors du site';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_forwarder on public.forwarders;
create trigger trg_protect_forwarder before insert or update on public.forwarders
  for each row execute function public.protect_forwarder();

create or replace function public.notify_forwarder()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, kind, link) select id, 'transit', '#/admin/transit' from public.profiles where role = 'admin';
  return new;
end $$;
drop trigger if exists trg_notify_forwarder on public.forwarders;
create trigger trg_notify_forwarder after insert on public.forwarders
  for each row execute function public.notify_forwarder();

-- ---------- LIVRAISON CHOISIE SUR LA COMMANDE ----------
alter table public.orders add column if not exists delivery_method text;
alter table public.orders add column if not exists forwarder_id uuid references public.forwarders(id) on delete set null;

-- seul l'acheteur (via set_delivery) peut fixer la livraison ; la boutique ne peut pas la modifier
create or replace function public.protect_order_delivery()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and coalesce(current_setting('sama.delivery', true), '') <> 'on' then
    new.delivery_method := old.delivery_method;
    -- la suppression d'un transitaire peut toujours vider le champ
    if new.forwarder_id is not null or exists (select 1 from public.forwarders where id = old.forwarder_id) then new.forwarder_id := old.forwarder_id; end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_order_delivery on public.orders;
create trigger trg_protect_order_delivery before update on public.orders
  for each row execute function public.protect_order_delivery();

create or replace function public.set_delivery(p_orders uuid[], p_method uuid, p_forwarder uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_name text; v_fw uuid; v_owner uuid;
begin
  select name into v_name from public.delivery_methods where id = p_method and active;
  select id, owner_id into v_fw, v_owner from public.forwarders where id = p_forwarder and status = 'approved';
  perform set_config('sama.delivery', 'on', true);
  update public.orders set delivery_method = v_name, forwarder_id = v_fw
   where id = any(p_orders) and buyer_id = auth.uid() and created_at > now() - interval '5 minutes'
     and delivery_method is null and forwarder_id is null;
  if found and v_fw is not null then
    insert into public.notifications (user_id, kind, link) values (v_owner, 'shipment', '#/transit/space');
  end if;
  perform set_config('sama.delivery', '', true);
end $$;

-- le transitaire ne voit que les commandes qui lui sont confiées, sans les montants
create or replace function public.forwarder_orders()
returns table (id uuid, created_at timestamptz, status text, delivery_method text, shop_name text, shop_city text,
               recipient text, phone text, address text, country text, items text)
language sql security definer stable set search_path = public as $$
  select o.id, o.created_at, o.status, o.delivery_method, s.name, concat_ws(', ', s.city, s.country),
         o.shipping_name, o.shipping_phone, o.shipping_address, o.shipping_country,
         (select string_agg(i.qty || ' × ' || i.name, ', ') from public.order_items i where i.order_id = o.id)
  from public.orders o
  join public.forwarders f on f.id = o.forwarder_id and f.owner_id = auth.uid() and f.status = 'approved'
  join public.shops s on s.id = o.shop_id
  order by o.created_at desc
$$;

revoke execute on function public.set_delivery(uuid[], uuid, uuid), public.forwarder_orders() from public, anon;
grant execute on function public.set_delivery(uuid[], uuid, uuid), public.forwarder_orders() to authenticated;
alter table public.orders add column if not exists archived_at timestamptz;

-- une commande validée n'est visible (et modifiable) que par l'admin
drop policy if exists orders_archived on public.orders;
create policy orders_archived on public.orders as restrictive for select to authenticated
  using (archived_at is null or public.is_admin());

-- seul l'admin valide, et seulement une commande marquée « Livrée »
create or replace function public.protect_order_archive()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.archived_at is distinct from old.archived_at then
    if not public.is_admin() then new.archived_at := old.archived_at;
    elsif new.archived_at is not null and new.status <> 'delivered' then
      raise exception 'La commande doit d''abord être marquée Livrée';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_order_archive on public.orders;
create trigger trg_protect_order_archive before update on public.orders
  for each row execute function public.protect_order_archive();

-- prévenir l'admin qu'une livraison attend sa validation
create or replace function public.notify_delivered()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'delivered' and old.status is distinct from 'delivered' then
    insert into public.notifications (user_id, kind, link)
    select id, 'delivered', '#/admin/orders' from public.profiles where role = 'admin';
  end if;
  return new;
end $$;
drop trigger if exists trg_notify_delivered on public.orders;
create trigger trg_notify_delivered after update on public.orders
  for each row execute function public.notify_delivered();

-- le transitaire peut marquer « Livrée » les commandes qui lui sont confiées
create or replace function public.forwarder_delivered(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.orders o set status = 'delivered'
   where o.id = p_order and o.archived_at is null and o.status <> 'cancelled'
     and exists (select 1 from public.forwarders f where f.id = o.forwarder_id and f.owner_id = auth.uid() and f.status = 'approved');
  if not found then raise exception 'Commande non disponible'; end if;
end $$;

create or replace function public.forwarder_orders()
returns table (id uuid, created_at timestamptz, status text, delivery_method text, shop_name text, shop_city text,
               recipient text, phone text, address text, country text, items text)
language sql security definer stable set search_path = public as $$
  select o.id, o.created_at, o.status, o.delivery_method, s.name, concat_ws(', ', s.city, s.country),
         o.shipping_name, o.shipping_phone, o.shipping_address, o.shipping_country,
         (select string_agg(i.qty || ' × ' || i.name, ', ') from public.order_items i where i.order_id = o.id)
  from public.orders o
  join public.forwarders f on f.id = o.forwarder_id and f.owner_id = auth.uid() and f.status = 'approved'
  join public.shops s on s.id = o.shop_id
  where o.archived_at is null
  order by o.created_at desc
$$;
revoke execute on function public.forwarder_delivered(uuid) from public, anon;
grant execute on function public.forwarder_delivered(uuid) to authenticated;
commit;
