-- SAMA-CHINA MARKET : mise à jour V8 (agence officielle, contrôle des agences, modules, pages, assistant IA)
-- À exécuter APRÈS v7.sql, dans Supabase > SQL Editor. Rejouable. Ne supprime aucune donnée.
begin;
do $$ begin
  if to_regclass('public.fw_messages') is null then raise exception 'Exécutez d''abord v7.sql, puis ce fichier'; end if;
end $$;

-- ---------- AGENCE OFFICIELLE DE LA PLATEFORME ----------
alter table public.forwarders add column if not exists official boolean not null default false;
create unique index if not exists one_official_forwarder on public.forwarders(official) where official;
create or replace function public.protect_official()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if tg_op = 'INSERT' then new.official := false; else new.official := old.official; end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_official on public.forwarders;
create trigger trg_protect_official before insert or update on public.forwarders
  for each row execute function public.protect_official();
drop policy if exists fw_admin_insert on public.forwarders;
create policy fw_admin_insert on public.forwarders for insert to authenticated with check (public.is_admin());

-- ---------- CONTRÔLE DE TOUTES LES AGENCES (admin) ----------
create or replace function public.admin_shipments()
returns table (id uuid, created_at timestamptz, status text, payment_status text, shop_name text, recipient text,
               country text, delivery_method text, forwarder_id uuid, company text, buyer_id uuid,
               tracking_no text, received_at timestamptz, transit_at timestamptz, arrived_at timestamptz)
language sql security definer stable set search_path = public as $$
  select o.id, o.created_at, o.status, o.payment_status, s.name, o.shipping_name, o.shipping_country,
         o.delivery_method, f.id, f.company, o.buyer_id, o.tracking_no, o.received_at, o.transit_at, o.arrived_at
  from public.orders o
  join public.shops s on s.id = o.shop_id
  left join public.forwarders f on f.id = o.forwarder_id
  where public.is_admin() and o.archived_at is null and o.status <> 'cancelled'
  order by o.created_at desc limit 300
$$;

-- confier ou retirer un colis à une agence
create or replace function public.admin_assign(p_order uuid, p_forwarder uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_owner uuid; v_buyer uuid; v_old uuid;
begin
  if not public.is_admin() then raise exception 'Réservé à l''administrateur'; end if;
  if p_forwarder is not null then
    select owner_id into v_owner from public.forwarders where id = p_forwarder and status = 'approved';
    if v_owner is null then raise exception 'Agence non approuvée'; end if;
  end if;
  select forwarder_id into v_old from public.orders where id = p_order and archived_at is null;
  if v_old is not distinct from p_forwarder then return; end if;
  perform set_config('sama.delivery', 'on', true);
  update public.orders set forwarder_id = p_forwarder where id = p_order and archived_at is null returning buyer_id into v_buyer;
  perform set_config('sama.delivery', '', true);
  if v_buyer is null then raise exception 'Commande non disponible'; end if;
  insert into public.notifications (user_id, kind, link) values (v_buyer, 'tracking', '#/orders');
  if v_owner is not null then
    insert into public.notifications (user_id, kind, link) values (v_owner, 'shipment', '#/transit/space');
  end if;
end $$;

-- corriger l'étape de suivi (en avant ou en arrière)
create or replace function public.admin_track(p_order uuid, p_step text)
returns void language plpgsql security definer set search_path = public as $$
declare v_buyer uuid;
begin
  if not public.is_admin() then raise exception 'Réservé à l''administrateur'; end if;
  if p_step is null or p_step not in ('none','received','transit','arrived') then raise exception 'Étape inconnue'; end if;
  perform set_config('sama.track', 'on', true);
  update public.orders o set
      tracking_no = coalesce(o.tracking_no, 'SC-' || upper(left(o.id::text, 8))),
      received_at = case when p_step = 'none' then null else coalesce(o.received_at, now()) end,
      transit_at  = case when p_step in ('transit','arrived') then coalesce(o.transit_at, now()) end,
      arrived_at  = case when p_step = 'arrived' then coalesce(o.arrived_at, now()) end
   where o.id = p_order and o.archived_at is null returning o.buyer_id into v_buyer;
  perform set_config('sama.track', '', true);
  if v_buyer is null then raise exception 'Commande non disponible'; end if;
  insert into public.notifications (user_id, kind, link) values (v_buyer, 'tracking', '#/orders');
end $$;

-- l'admin peut intervenir dans toute conversation d'agence
create or replace function public.fw_can_write(p_fw uuid, p_client uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select public.is_admin() or exists (select 1 from public.forwarders f where f.id = p_fw and f.status = 'approved' and (
    (p_client = auth.uid() and f.owner_id <> auth.uid())
    or (f.owner_id = auth.uid() and p_client <> auth.uid() and (
         exists (select 1 from public.fw_messages m where m.forwarder_id = p_fw and m.client_id = p_client)
      or exists (select 1 from public.orders o where o.forwarder_id = p_fw and o.buyer_id = p_client)))))
$$;

create or replace function public.notify_fw_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_owner uuid;
begin
  select owner_id into v_owner from public.forwarders where id = new.forwarder_id;
  insert into public.notifications (user_id, kind, link)
  select u, 'fwmsg', '#/fwchat/' || new.forwarder_id || '/' || new.client_id
  from (select v_owner as u union select new.client_id) x where u <> new.sender_id;
  return new;
end $$;

create or replace function public.admin_fw_conversations()
returns table (forwarder_id uuid, client_id uuid, name text, body text, created_at timestamptz)
language sql security definer stable set search_path = public as $$
  select * from (
    select distinct on (m.forwarder_id, m.client_id) m.forwarder_id, m.client_id,
           f.company || ' ↔ ' || coalesce(p.full_name, ''), m.body, m.created_at
    from public.fw_messages m
    join public.forwarders f on f.id = m.forwarder_id
    join public.profiles p on p.id = m.client_id
    where public.is_admin()
    order by m.forwarder_id, m.client_id, m.created_at desc) x
  order by 5 desc
$$;

-- ---------- MODULES, PAGES ET ANNONCES ----------
alter table public.platform_settings add column if not exists modules jsonb not null default '{}';

create table if not exists public.site_pages (
  id uuid primary key default gen_random_uuid(),
  kind text not null default 'page' check (kind in ('page','banner')),
  audience text not null default 'all' check (audience in ('all','vendors','forwarders')),
  title text not null check (length(title) between 1 and 100),
  body text not null default '' check (length(body) <= 5000),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.site_pages enable row level security;
drop policy if exists pages_select on public.site_pages;
create policy pages_select on public.site_pages for select using (
  public.is_admin() or (active and (
    audience = 'all'
    or (audience = 'vendors' and exists (select 1 from public.profiles where id = auth.uid() and role = 'vendor'))
    or (audience = 'forwarders' and exists (select 1 from public.forwarders where owner_id = auth.uid())))));
drop policy if exists pages_admin on public.site_pages;
create policy pages_admin on public.site_pages for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ---------- ASSISTANT IA : QUOTA QUOTIDIEN ----------
create table if not exists public.ai_usage (
  user_id uuid not null references public.profiles(id) on delete cascade,
  day date not null default current_date,
  n int not null default 0,
  primary key (user_id, day)
);
alter table public.ai_usage enable row level security;  -- aucun accès direct

-- 20 questions par personne et 400 pour tout le site, par jour
create or replace function public.ai_take_quota()
returns boolean language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if auth.uid() is null then return false; end if;
  if exists (select 1 from public.platform_settings where modules->>'ai' = 'false') then return false; end if;
  if (select coalesce(sum(n), 0) from public.ai_usage where day = current_date) >= 400 then return false; end if;
  insert into public.ai_usage as u (user_id, n) values (auth.uid(), 1)
  on conflict (user_id, day) do update set n = u.n + 1 where u.n < 20
  returning n into v_n;
  return v_n is not null;
end $$;

-- ---------- DROITS ----------
grant select on public.site_pages, public.platform_settings to anon;
grant select, insert, update, delete on public.site_pages to authenticated;
grant select, update on public.platform_settings to authenticated;
grant all on public.site_pages, public.ai_usage to service_role;
revoke execute on function public.admin_shipments(), public.admin_assign(uuid, uuid), public.admin_track(uuid, text),
  public.admin_fw_conversations(), public.ai_take_quota() from public, anon;
grant execute on function public.admin_shipments(), public.admin_assign(uuid, uuid), public.admin_track(uuid, text),
  public.admin_fw_conversations(), public.ai_take_quota() to authenticated;
commit;
