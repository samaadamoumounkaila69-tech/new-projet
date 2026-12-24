-- SAMA-CHINA MARKET : mise à jour V7 (espace transitaire complet)
-- À exécuter APRÈS v5.sql, dans Supabase > SQL Editor. Rejouable. Ne supprime aucune donnée.
begin;
do $$ begin
  if to_regclass('public.forwarders') is null then raise exception 'Exécutez d''abord v5.sql, puis ce fichier'; end if;
end $$;

-- ---------- PROFIL : LOGO, PHOTOS ----------
alter table public.forwarders add column if not exists logo_url text;
alter table public.forwarders add column if not exists photos text[] not null default '{}';

-- ---------- TARIFS PAR TRAJET (prix en USD) ----------
create table if not exists public.forwarder_rates (
  id uuid primary key default gen_random_uuid(),
  forwarder_id uuid not null references public.forwarders(id) on delete cascade,
  origin text not null check (length(origin) between 2 and 60),
  destination text not null check (length(destination) between 2 and 60),
  mode text not null check (mode in ('air','sea','road','express')),
  price_kg numeric(10,2) check (price_kg >= 0),
  price_cbm numeric(10,2) check (price_cbm >= 0),
  days int check (days between 1 and 365),
  created_at timestamptz not null default now(),
  check (price_kg is not null or price_cbm is not null)
);
create or replace function public.owns_forwarder(p uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select exists (select 1 from public.forwarders where id = p and owner_id = auth.uid())
$$;
alter table public.forwarder_rates enable row level security;
drop policy if exists fwr_select on public.forwarder_rates;
create policy fwr_select on public.forwarder_rates for select using (
  exists (select 1 from public.forwarders f where f.id = forwarder_id));  -- suit la visibilité du transitaire
drop policy if exists fwr_write on public.forwarder_rates;
create policy fwr_write on public.forwarder_rates for all to authenticated
  using (public.owns_forwarder(forwarder_id) or public.is_admin())
  with check (public.owns_forwarder(forwarder_id) or public.is_admin());

create or replace function public.check_rate()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() and public.has_contact(concat_ws(' | ', new.origin, new.destination)) then
    raise exception 'Interdit : numéros, e-mails, liens et contacts hors du site';
  end if;
  return new;
end $$;
drop trigger if exists trg_check_rate on public.forwarder_rates;
create trigger trg_check_rate before insert or update on public.forwarder_rates
  for each row execute function public.check_rate();

-- ---------- SUIVI DES COLIS ----------
alter table public.orders add column if not exists tracking_no text;
alter table public.orders add column if not exists received_at timestamptz;
alter table public.orders add column if not exists transit_at timestamptz;
alter table public.orders add column if not exists arrived_at timestamptz;

-- seul forwarder_track peut modifier le suivi
create or replace function public.protect_order_tracking()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and coalesce(current_setting('sama.track', true), '') <> 'on' then
    new.tracking_no := old.tracking_no; new.received_at := old.received_at;
    new.transit_at := old.transit_at; new.arrived_at := old.arrived_at;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_order_tracking on public.orders;
create trigger trg_protect_order_tracking before update on public.orders
  for each row execute function public.protect_order_tracking();

create or replace function public.forwarder_track(p_order uuid, p_step text, p_no text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_no text := upper(trim(coalesce(p_no, ''))); v_buyer uuid;
begin
  if p_step is null or p_step not in ('received','transit','arrived') then raise exception 'Étape inconnue'; end if;
  if v_no <> '' and v_no !~ '^[A-Z0-9-]{4,30}$' then
    raise exception 'Numéro de suivi : 4 à 30 lettres, chiffres ou tirets';
  end if;
  perform set_config('sama.track', 'on', true);
  update public.orders o set
      tracking_no = coalesce(nullif(v_no, ''), o.tracking_no, 'SC-' || upper(left(o.id::text, 8))),
      received_at = coalesce(o.received_at, now()),
      transit_at  = case when p_step in ('transit','arrived') then coalesce(o.transit_at, now()) else o.transit_at end,
      arrived_at  = case when p_step = 'arrived' then coalesce(o.arrived_at, now()) else o.arrived_at end,
      status = case when p_step in ('transit','arrived') and o.status in ('new','confirmed') then 'shipped' else o.status end
   where o.id = p_order and o.archived_at is null and o.status not in ('cancelled','delivered')
     and exists (select 1 from public.forwarders f where f.id = o.forwarder_id and f.owner_id = auth.uid() and f.status = 'approved')
   returning o.buyer_id into v_buyer;
  perform set_config('sama.track', '', true);
  if v_buyer is null then raise exception 'Commande non disponible'; end if;
  insert into public.notifications (user_id, kind, link) values (v_buyer, 'tracking', '#/orders');
end $$;

create or replace function public.forwarder_shipments()
returns table (id uuid, created_at timestamptz, status text, delivery_method text, shop_name text, shop_city text,
               recipient text, phone text, address text, country text, items text,
               tracking_no text, received_at timestamptz, transit_at timestamptz, arrived_at timestamptz,
               forwarder_id uuid, buyer_id uuid)
language sql security definer stable set search_path = public as $$
  select o.id, o.created_at, o.status, o.delivery_method, s.name, concat_ws(', ', s.city, s.country),
         o.shipping_name, o.shipping_phone, o.shipping_address, o.shipping_country,
         (select string_agg(i.qty || ' × ' || i.name, ', ') from public.order_items i where i.order_id = o.id),
         o.tracking_no, o.received_at, o.transit_at, o.arrived_at, f.id, o.buyer_id
  from public.orders o
  join public.forwarders f on f.id = o.forwarder_id and f.owner_id = auth.uid() and f.status = 'approved'
  join public.shops s on s.id = o.shop_id
  where o.archived_at is null
  order by o.created_at desc
$$;

-- des nombres seulement : les commandes validées restent invisibles
create or replace function public.forwarder_stats()
returns table (total bigint, active bigint, delivered bigint, month bigint)
language sql security definer stable set search_path = public as $$
  select count(*),
         count(*) filter (where o.status not in ('delivered','cancelled')),
         count(*) filter (where o.status = 'delivered'),
         count(*) filter (where o.created_at >= date_trunc('month', now()))
  from public.orders o
  join public.forwarders f on f.id = o.forwarder_id and f.owner_id = auth.uid()
  where o.status <> 'cancelled'
$$;

-- ---------- MESSAGERIE CLIENT / TRANSITAIRE ----------
create table if not exists public.fw_messages (
  id uuid primary key default gen_random_uuid(),
  forwarder_id uuid not null references public.forwarders(id) on delete cascade,
  client_id uuid not null references public.profiles(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists idx_fw_messages on public.fw_messages(forwarder_id, client_id, created_at);

-- le transitaire ne peut écrire qu'à un client qui l'a contacté ou qui lui a confié un colis
create or replace function public.fw_can_write(p_fw uuid, p_client uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select exists (select 1 from public.forwarders f where f.id = p_fw and f.status = 'approved' and (
    (p_client = auth.uid() and f.owner_id <> auth.uid())
    or (f.owner_id = auth.uid() and p_client <> auth.uid() and (
         exists (select 1 from public.fw_messages m where m.forwarder_id = p_fw and m.client_id = p_client)
      or exists (select 1 from public.orders o where o.forwarder_id = p_fw and o.buyer_id = p_client)))))
$$;

alter table public.fw_messages enable row level security;
drop policy if exists fwm_select on public.fw_messages;
create policy fwm_select on public.fw_messages for select to authenticated
  using (client_id = auth.uid() or public.owns_forwarder(forwarder_id) or public.is_admin());
drop policy if exists fwm_insert on public.fw_messages;
create policy fwm_insert on public.fw_messages for insert to authenticated
  with check (sender_id = auth.uid() and public.fw_can_write(forwarder_id, client_id));

drop trigger if exists trg_block_contact_fw on public.fw_messages;
create trigger trg_block_contact_fw before insert on public.fw_messages
  for each row execute function public.block_contact_message();

create or replace function public.notify_fw_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_owner uuid;
begin
  select owner_id into v_owner from public.forwarders where id = new.forwarder_id;
  insert into public.notifications (user_id, kind, link)
  values (case when new.sender_id = new.client_id then v_owner else new.client_id end,
          'fwmsg', '#/fwchat/' || new.forwarder_id || '/' || new.client_id);
  return new;
end $$;
drop trigger if exists trg_notify_fw_message on public.fw_messages;
create trigger trg_notify_fw_message after insert on public.fw_messages
  for each row execute function public.notify_fw_message();

-- liste des conversations, avec le nom seulement (ni e-mail ni téléphone)
create or replace function public.fw_conversations()
returns table (forwarder_id uuid, client_id uuid, name text, body text, created_at timestamptz, as_forwarder boolean)
language sql security definer stable set search_path = public as $$
  select * from (
    select distinct on (m.forwarder_id, m.client_id) m.forwarder_id, m.client_id,
           case when f.owner_id = auth.uid() then coalesce(p.full_name, '') else f.company end,
           m.body, m.created_at, f.owner_id = auth.uid()
    from public.fw_messages m
    join public.forwarders f on f.id = m.forwarder_id
    join public.profiles p on p.id = m.client_id
    where m.client_id = auth.uid() or f.owner_id = auth.uid()
    order by m.forwarder_id, m.client_id, m.created_at desc) x
  order by 5 desc
$$;

-- ---------- DROITS ----------
grant select on public.forwarders, public.forwarder_rates, public.delivery_methods to anon;
grant select, insert, update, delete on public.forwarders, public.forwarder_rates, public.delivery_methods to authenticated;
grant select, insert, update on public.support_tickets to authenticated;
grant select, insert on public.fw_messages to authenticated;
grant all on public.forwarders, public.forwarder_rates, public.fw_messages to service_role;
revoke execute on function public.forwarder_track(uuid, text, text), public.forwarder_shipments(),
  public.forwarder_stats(), public.fw_conversations() from public, anon;
grant execute on function public.forwarder_track(uuid, text, text), public.forwarder_shipments(),
  public.forwarder_stats(), public.fw_conversations() to authenticated;
grant execute on function public.owns_forwarder(uuid), public.fw_can_write(uuid, uuid) to anon, authenticated;

do $$ begin
  alter publication supabase_realtime add table public.fw_messages;
exception when duplicate_object then null; end $$;
commit;
