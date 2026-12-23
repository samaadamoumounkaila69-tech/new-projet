-- ============================================================
-- SAMA-CHINA MARKET : schéma Supabase
-- À coller dans Supabase > SQL Editor > New query > Run
-- ============================================================

create extension if not exists "pgcrypto";

-- ---------- TABLES ----------

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  full_name text,
  phone text,
  country text,
  role text not null default 'client' check (role in ('client','vendor','admin')),
  created_at timestamptz not null default now()
);

create table if not exists public.shops (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  description text,
  country text,
  city text,
  logo_url text,
  status text not null default 'pending' check (status in ('pending','approved','suspended')),
  created_at timestamptz not null default now()
);

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  name text not null,
  description text,
  price numeric(12,2) not null check (price >= 0),
  moq int not null default 1 check (moq >= 1),
  stock int not null default 0 check (stock >= 0),
  category text,
  image_url text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  shop_id uuid not null references public.shops(id) on delete cascade,
  status text not null default 'new' check (status in ('new','confirmed','shipped','delivered','cancelled')),
  total numeric(12,2) not null default 0,
  shipping_name text,
  shipping_phone text,
  shipping_address text,
  shipping_country text,
  note text,
  created_at timestamptz not null default now()
);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  product_id uuid references public.products(id) on delete set null,
  name text not null,
  price numeric(12,2) not null,
  qty int not null check (qty > 0)
);

-- Une conversation = un couple (boutique, acheteur)
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (length(body) > 0),
  created_at timestamptz not null default now()
);

create index if not exists idx_products_shop on public.products(shop_id);
create index if not exists idx_orders_buyer on public.orders(buyer_id);
create index if not exists idx_orders_shop on public.orders(shop_id);
create index if not exists idx_messages_conv on public.messages(shop_id, buyer_id, created_at);

-- ---------- FONCTIONS UTILITAIRES ----------

create or replace function public.my_role()
returns text language sql security definer stable set search_path = public as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.is_admin()
returns boolean language sql security definer stable set search_path = public as $$
  select coalesce((select role = 'admin' from public.profiles where id = auth.uid()), false)
$$;

create or replace function public.owns_shop(p_shop uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select exists (select 1 from public.shops where id = p_shop and owner_id = auth.uid())
$$;

-- ---------- CRÉATION AUTOMATIQUE DU PROFIL ----------
-- Le rôle "admin" ne peut jamais être choisi à l'inscription.

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_role text := coalesce(new.raw_user_meta_data->>'role', 'client');
begin
  if v_role not in ('client','vendor') then v_role := 'client'; end if;
  insert into public.profiles (id, email, full_name, phone, country, role)
  values (
    new.id,
    new.email,
    new.raw_user_meta_data->>'full_name',
    new.raw_user_meta_data->>'phone',
    new.raw_user_meta_data->>'country',
    v_role
  );
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Seul un admin peut changer le statut d'une boutique
create or replace function public.protect_shop_status()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    new.status := old.status;
    new.owner_id := old.owner_id;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_shop_status on public.shops;
create trigger trg_protect_shop_status
  before update on public.shops
  for each row execute function public.protect_shop_status();

-- ---------- PASSER UNE COMMANDE (prix lus côté serveur) ----------
-- Une commande est créée par boutique concernée.

create or replace function public.place_order(
  p_items jsonb,
  p_name text,
  p_phone text,
  p_address text,
  p_country text,
  p_note text
) returns setof uuid
language plpgsql security definer set search_path = public as $$
declare
  rec record;
  v_order uuid;
begin
  if auth.uid() is null then
    raise exception 'Vous devez être connecté pour commander';
  end if;

  for rec in
    select p.shop_id
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    join public.shops s on s.id = p.shop_id and s.status = 'approved'
    where p.active and x.qty > 0
    group by p.shop_id
  loop
    insert into public.orders (buyer_id, shop_id, shipping_name, shipping_phone, shipping_address, shipping_country, note)
    values (auth.uid(), rec.shop_id, p_name, p_phone, p_address, p_country, p_note)
    returning id into v_order;

    insert into public.order_items (order_id, product_id, name, price, qty)
    select v_order, p.id, p.name, p.price, greatest(x.qty, p.moq)
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    where p.shop_id = rec.shop_id and p.active and x.qty > 0;

    update public.orders
       set total = (select coalesce(sum(price * qty), 0) from public.order_items where order_id = v_order)
     where id = v_order;

    return next v_order;
  end loop;
end $$;

grant execute on function public.place_order(jsonb, text, text, text, text, text) to authenticated;

-- ---------- SÉCURITÉ (Row Level Security) ----------

alter table public.profiles    enable row level security;
alter table public.shops       enable row level security;
alter table public.products    enable row level security;
alter table public.orders      enable row level security;
alter table public.order_items enable row level security;
alter table public.messages    enable row level security;

-- profiles
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select to authenticated using (
  id = auth.uid()
  or public.is_admin()
  or exists (
    select 1 from public.messages m
    where m.buyer_id = profiles.id and public.owns_shop(m.shop_id)
  )
);

drop policy if exists profiles_update_self on public.profiles;
create policy profiles_update_self on public.profiles for update to authenticated
  using (id = auth.uid())
  with check (id = auth.uid() and role = public.my_role());

drop policy if exists profiles_update_admin on public.profiles;
create policy profiles_update_admin on public.profiles for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- shops
drop policy if exists shops_select on public.shops;
create policy shops_select on public.shops for select using (
  status = 'approved' or owner_id = auth.uid() or public.is_admin()
);

drop policy if exists shops_insert on public.shops;
create policy shops_insert on public.shops for insert to authenticated with check (
  owner_id = auth.uid() and public.my_role() in ('vendor','admin') and status = 'pending'
);

drop policy if exists shops_update on public.shops;
create policy shops_update on public.shops for update to authenticated
  using (owner_id = auth.uid() or public.is_admin())
  with check (owner_id = auth.uid() or public.is_admin());

drop policy if exists shops_delete on public.shops;
create policy shops_delete on public.shops for delete to authenticated using (
  owner_id = auth.uid() or public.is_admin()
);

-- products
drop policy if exists products_select on public.products;
create policy products_select on public.products for select using (
  (active and exists (select 1 from public.shops s where s.id = products.shop_id and s.status = 'approved'))
  or public.owns_shop(shop_id)
  or public.is_admin()
);

drop policy if exists products_insert on public.products;
create policy products_insert on public.products for insert to authenticated with check (
  public.owns_shop(shop_id) or public.is_admin()
);

drop policy if exists products_update on public.products;
create policy products_update on public.products for update to authenticated
  using (public.owns_shop(shop_id) or public.is_admin())
  with check (public.owns_shop(shop_id) or public.is_admin());

drop policy if exists products_delete on public.products;
create policy products_delete on public.products for delete to authenticated using (
  public.owns_shop(shop_id) or public.is_admin()
);

-- orders (création uniquement via place_order)
drop policy if exists orders_select on public.orders;
create policy orders_select on public.orders for select to authenticated using (
  buyer_id = auth.uid() or public.owns_shop(shop_id) or public.is_admin()
);

drop policy if exists orders_update on public.orders;
create policy orders_update on public.orders for update to authenticated
  using (public.owns_shop(shop_id) or public.is_admin())
  with check (public.owns_shop(shop_id) or public.is_admin());

-- order_items
drop policy if exists order_items_select on public.order_items;
create policy order_items_select on public.order_items for select to authenticated using (
  exists (select 1 from public.orders o where o.id = order_items.order_id)
);

-- messages
drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated using (
  buyer_id = auth.uid() or public.owns_shop(shop_id) or public.is_admin()
);

drop policy if exists messages_insert on public.messages;
create policy messages_insert on public.messages for insert to authenticated with check (
  sender_id = auth.uid()
  and (buyer_id = auth.uid() or public.owns_shop(shop_id))
);

-- ---------- STOCKAGE DES IMAGES ----------

insert into storage.buckets (id, name, public)
values ('images', 'images', true)
on conflict (id) do nothing;

drop policy if exists images_read on storage.objects;
create policy images_read on storage.objects for select using (bucket_id = 'images');

drop policy if exists images_insert on storage.objects;
create policy images_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'images' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists images_delete on storage.objects;
create policy images_delete on storage.objects for delete to authenticated
  using (bucket_id = 'images' and (storage.foldername(name))[1] = auth.uid()::text);

-- ---------- TEMPS RÉEL (messagerie) ----------

do $$
begin
  begin
    alter publication supabase_realtime add table public.messages;
  exception when duplicate_object then null;
  end;
end $$;

-- ============================================================
-- APRÈS votre première inscription sur le site avec
-- assalamgroupe8@gmail.com, exécutez cette ligne pour devenir admin :
--
--   update public.profiles set role = 'admin'
--   where email = 'assalamgroupe8@gmail.com';
-- ============================================================


-- ============================================================
-- ======================  VERSION 2  ==========================
-- Devises, paiement en ligne (Flutterwave), protections de commandes.
-- Cette partie peut être exécutée sur une base existante (V1 déjà installée)
-- comme sur une base neuve : tout est rejouable sans risque.
-- ============================================================

-- ---------- DEVISES ----------
-- Les prix des produits sont enregistrés en USD ; l'affichage est converti avec ces taux.
-- Taux INDICATIFS : à mettre à jour par l'administrateur (menu Admin > Devises).

create table if not exists public.currency_rates (
  code text primary key,
  per_usd numeric(14,6) not null check (per_usd > 0),
  decimals int not null default 2,
  updated_at timestamptz not null default now()
);

insert into public.currency_rates (code, per_usd, decimals) values
  ('USD', 1,      2),
  ('EUR', 0.93,   2),
  ('XOF', 610,    0),
  ('CNY', 7.20,   2),
  ('AED', 3.6725, 2)
on conflict (code) do nothing;

alter table public.currency_rates enable row level security;

drop policy if exists rates_select on public.currency_rates;
create policy rates_select on public.currency_rates for select using (true);

drop policy if exists rates_admin_write on public.currency_rates;
create policy rates_admin_write on public.currency_rates for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- ---------- COLONNES DE PAIEMENT SUR LES COMMANDES ----------

alter table public.orders add column if not exists currency text not null default 'USD';
alter table public.orders add column if not exists fx_rate numeric(14,6) not null default 1;
alter table public.orders add column if not exists payment_status text not null default 'unpaid';
alter table public.orders add column if not exists paid_at timestamptz;

do $$
begin
  alter table public.orders
    add constraint orders_payment_status_chk check (payment_status in ('unpaid','paid','refunded'));
exception when duplicate_object then null;
end $$;

-- ---------- TABLE DES PAIEMENTS ----------

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  tx_ref text not null unique,
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  order_ids uuid[] not null,
  amount numeric(14,2) not null,
  currency text not null,
  status text not null default 'pending' check (status in ('pending','successful','failed')),
  provider text not null default 'flutterwave',
  created_at timestamptz not null default now(),
  paid_at timestamptz
);

create index if not exists idx_payments_buyer on public.payments(buyer_id);

alter table public.payments enable row level security;

-- Lecture seule pour l'acheteur et l'admin. Aucune écriture depuis le navigateur :
-- seules les fonctions serveur (clé service) créent et valident les paiements.
drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments for select to authenticated using (
  buyer_id = auth.uid() or public.is_admin()
);

-- ---------- PROTECTION DES COMMANDES ----------
-- Un vendeur peut changer le STATUT de livraison de sa commande, rien d'autre
-- (ni le montant, ni le statut de paiement). Les fonctions serveur (auth.uid() nul) ne sont pas limitées.

create or replace function public.protect_order_fields()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null then
    new.buyer_id := old.buyer_id;
    new.shop_id := old.shop_id;
    new.total := old.total;
    new.currency := old.currency;
    new.fx_rate := old.fx_rate;
    new.payment_status := old.payment_status;
    new.paid_at := old.paid_at;
    new.shipping_name := old.shipping_name;
    new.shipping_phone := old.shipping_phone;
    new.shipping_address := old.shipping_address;
    new.shipping_country := old.shipping_country;
    new.note := old.note;
    new.created_at := old.created_at;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_order_fields on public.orders;
create trigger trg_protect_order_fields
  before update on public.orders
  for each row execute function public.protect_order_fields();

-- ---------- PASSER UNE COMMANDE (version 2 : avec devise) ----------

drop function if exists public.place_order(jsonb, text, text, text, text, text);

create or replace function public.place_order(
  p_items jsonb,
  p_name text,
  p_phone text,
  p_address text,
  p_country text,
  p_note text,
  p_currency text default 'USD'
) returns setof uuid
language plpgsql security definer set search_path = public as $$
declare
  rec record;
  v_order uuid;
  v_cur text := upper(coalesce(p_currency, 'USD'));
  v_rate numeric;
  v_total numeric;
begin
  if auth.uid() is null then
    raise exception 'Vous devez être connecté pour commander';
  end if;

  select per_usd into v_rate from public.currency_rates where code = v_cur;
  if v_rate is null then v_cur := 'USD'; v_rate := 1; end if;

  for rec in
    select p.shop_id
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    join public.shops s on s.id = p.shop_id and s.status = 'approved'
    where p.active and x.qty > 0
    group by p.shop_id
  loop
    -- Le total est calculé AVANT l'insertion (le déclencheur de protection interdit de le modifier ensuite)
    select coalesce(sum(p.price * greatest(x.qty, p.moq)), 0) into v_total
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    where p.shop_id = rec.shop_id and p.active and x.qty > 0;

    insert into public.orders (buyer_id, shop_id, total, shipping_name, shipping_phone, shipping_address, shipping_country, note, currency, fx_rate)
    values (auth.uid(), rec.shop_id, v_total, p_name, p_phone, p_address, p_country, p_note, v_cur, v_rate)
    returning id into v_order;

    insert into public.order_items (order_id, product_id, name, price, qty)
    select v_order, p.id, p.name, p.price, greatest(x.qty, p.moq)
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    where p.shop_id = rec.shop_id and p.active and x.qty > 0;

    return next v_order;
  end loop;
end $$;

grant execute on function public.place_order(jsonb, text, text, text, text, text, text) to authenticated;


-- ---------- DROITS D'ACCÈS (API Supabase) ----------
-- Supabase n'ouvre plus toujours les nouvelles tables automatiquement : on le fait explicitement.
-- La vraie protection reste assurée par les règles RLS ci-dessus.

grant usage on schema public to anon, authenticated, service_role;

grant select on public.shops, public.products, public.currency_rates to anon;

grant select, insert, update, delete on all tables in schema public to authenticated;
revoke insert, update, delete on public.payments from authenticated;

grant all on all tables in schema public to service_role;

grant execute on all functions in schema public to anon, authenticated, service_role;
