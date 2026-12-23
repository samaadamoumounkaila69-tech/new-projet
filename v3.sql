-- SAMA-CHINA MARKET : mise à jour V3
-- À exécuter UNE FOIS après schema.sql (rejouable). Ne supprime aucune boutique, aucun vendeur, aucun produit.
-- Ensuite, ne relancez plus schema.sql.
begin;

alter table public.shops add column if not exists grade text not null default 'standard';
alter table public.products add column if not exists image_url2 text;
alter table public.products add column if not exists adult boolean not null default false;
alter table public.orders add column if not exists commission numeric(12,2) not null default 0;
alter table public.orders add column if not exists discount numeric(12,2) not null default 0;
alter table public.orders add column if not exists promo_code text;

-- ---------- GRADES (admin seul) ----------
create or replace function public.protect_shop_grade()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if tg_op = 'INSERT' then new.grade := 'standard'; else new.grade := old.grade; end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_shop_grade on public.shops;
create trigger trg_protect_shop_grade before insert or update on public.shops
  for each row execute function public.protect_shop_grade();

-- ---------- 100 PUBLICATIONS MAX ----------
create or replace function public.limit_products()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform 1 from public.shops where id = new.shop_id for update;
  if (select count(*) from public.products where shop_id = new.shop_id) >= 100 then
    raise exception 'Limite atteinte : 100 publications par boutique';
  end if;
  return new;
end $$;
drop trigger if exists trg_limit_products on public.products;
create trigger trg_limit_products before insert on public.products
  for each row execute function public.limit_products();

-- ---------- PRODUITS 18+ ----------
-- Date de naissance déclarée une seule fois, visible par l'intéressé et l'admin seulement.
create table if not exists public.birthdates (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  birth_date date not null check (birth_date > date '1900-01-01')
);
alter table public.birthdates enable row level security;
drop policy if exists birth_select on public.birthdates;
create policy birth_select on public.birthdates for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists birth_insert on public.birthdates;
create policy birth_insert on public.birthdates for insert to authenticated with check (user_id = auth.uid() and birth_date <= current_date);
drop policy if exists birth_admin on public.birthdates;
create policy birth_admin on public.birthdates for update to authenticated using (public.is_admin()) with check (public.is_admin());

create or replace function public.is_adult()
returns boolean language sql security definer stable set search_path = public as $$
  select exists (select 1 from public.birthdates where user_id = auth.uid()
                 and birth_date <= current_date - interval '18 years')
$$;

drop policy if exists products_select on public.products;
create policy products_select on public.products for select using (
  (active and (not adult or public.is_adult())
    and exists (select 1 from public.shops s where s.id = products.shop_id and s.status = 'approved'))
  or public.owns_shop(shop_id) or public.is_admin()
);

-- ---------- CODES PROMO (par boutique) ----------
create table if not exists public.promo_codes (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  code text not null check (code = upper(code) and length(code) between 3 and 20),
  percent int not null check (percent between 1 and 90),
  active boolean not null default true,
  unique (shop_id, code)
);
alter table public.promo_codes enable row level security;
drop policy if exists promo_owner on public.promo_codes;
create policy promo_owner on public.promo_codes for all to authenticated
  using (public.owns_shop(shop_id) or public.is_admin())
  with check (public.owns_shop(shop_id) or public.is_admin());

-- ---------- COMMANDE : promo + commission 5 % ----------
drop function if exists public.place_order(jsonb, text, text, text, text, text, text);
create or replace function public.place_order(
  p_items jsonb, p_name text, p_phone text, p_address text, p_country text, p_note text,
  p_currency text default 'USD', p_promo text default null
) returns setof uuid
language plpgsql security definer set search_path = public as $$
declare
  rec record; v_order uuid;
  v_cur text := upper(coalesce(p_currency, 'USD'));
  v_code text := upper(trim(coalesce(p_promo, '')));
  v_rate numeric; v_sub numeric; v_pct int; v_disc numeric; v_used boolean := false;
begin
  if auth.uid() is null then raise exception 'Vous devez être connecté pour commander'; end if;
  select per_usd into v_rate from public.currency_rates where code = v_cur;
  if v_rate is null then v_cur := 'USD'; v_rate := 1; end if;

  for rec in
    select p.shop_id
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    join public.shops s on s.id = p.shop_id and s.status = 'approved'
    where p.active and x.qty > 0 and (not p.adult or public.is_adult())
    group by p.shop_id
  loop
    select coalesce(sum(p.price * greatest(x.qty, p.moq)), 0) into v_sub
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    where p.shop_id = rec.shop_id and p.active and x.qty > 0 and (not p.adult or public.is_adult());

    v_pct := null;
    select percent into v_pct from public.promo_codes where shop_id = rec.shop_id and code = v_code and active;
    if v_pct is not null then v_used := true; end if;
    v_disc := round(v_sub * coalesce(v_pct, 0) / 100.0, 2);

    insert into public.orders (buyer_id, shop_id, total, discount, promo_code, commission,
      shipping_name, shipping_phone, shipping_address, shipping_country, note, currency, fx_rate)
    values (auth.uid(), rec.shop_id, v_sub - v_disc, v_disc, case when v_pct is not null then v_code end,
      round((v_sub - v_disc) * 0.05, 2), p_name, p_phone, p_address, p_country, p_note, v_cur, v_rate)
    returning id into v_order;

    insert into public.order_items (order_id, product_id, name, price, qty)
    select v_order, p.id, p.name, p.price, greatest(x.qty, p.moq)
    from jsonb_to_recordset(p_items) as x(product_id uuid, qty int)
    join public.products p on p.id = x.product_id
    where p.shop_id = rec.shop_id and p.active and x.qty > 0 and (not p.adult or public.is_adult());

    return next v_order;
  end loop;
  -- un code saisi mais refusé annule toute la commande
  if v_code <> '' and not v_used then raise exception 'Code promo non valide'; end if;
end $$;
grant execute on function public.place_order(jsonb, text, text, text, text, text, text, text) to authenticated;

create or replace function public.protect_order_money()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null then
    new.commission := old.commission; new.discount := old.discount; new.promo_code := old.promo_code;
  end if;
  return new;
end $$;
drop trigger if exists trg_protect_order_money on public.orders;
create trigger trg_protect_order_money before update on public.orders
  for each row execute function public.protect_order_money();

-- ---------- NOTIFICATIONS ----------
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null,
  link text,
  read boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.notifications enable row level security;
drop policy if exists notif_select on public.notifications;
create policy notif_select on public.notifications for select to authenticated using (user_id = auth.uid());
drop policy if exists notif_update on public.notifications;
create policy notif_update on public.notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

create or replace function public.notify_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_owner uuid;
begin
  select owner_id into v_owner from public.shops where id = new.shop_id;
  insert into public.notifications (user_id, kind, link)
  values (case when new.sender_id = new.buyer_id then v_owner else new.buyer_id end,
          'message', '#/messages/' || new.shop_id || '/' || new.buyer_id);
  return new;
end $$;
drop trigger if exists trg_notify_message on public.messages;
create trigger trg_notify_message after insert on public.messages
  for each row execute function public.notify_message();

create or replace function public.notify_order()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_owner uuid;
begin
  select owner_id into v_owner from public.shops where id = new.shop_id;
  if tg_op = 'INSERT' then
    insert into public.notifications (user_id, kind, link) values (v_owner, 'order', '#/vendor/orders');
  elsif new.payment_status = 'paid' and old.payment_status is distinct from 'paid' then
    insert into public.notifications (user_id, kind, link) values
      (v_owner, 'paid', '#/vendor/orders'), (new.buyer_id, 'paid', '#/orders');
  end if;
  return new;
end $$;
drop trigger if exists trg_notify_order on public.orders;
create trigger trg_notify_order after insert or update on public.orders
  for each row execute function public.notify_order();

do $$ begin
  alter publication supabase_realtime add table public.notifications;
exception when duplicate_object then null; end $$;

-- ---------- PAS D'ÉCHANGE HORS DU SITE ----------
create or replace function public.has_contact(t text)
returns boolean language sql immutable as $$
  select coalesce(t, '') ~* '([a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}|https?://|www\.|wa\.me|t\.me/|whats ?app|telegram|wechat|微信|واتساب|(\+|00)?[0-9]([ .()-]{0,2}[0-9]){7,})'
$$;

create or replace function public.block_contact_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() and public.has_contact(new.body) then
    raise exception 'Interdit : numéros, e-mails, liens et contacts hors du site';
  end if;
  return new;
end $$;
drop trigger if exists trg_block_contact_message on public.messages;
create trigger trg_block_contact_message before insert on public.messages
  for each row execute function public.block_contact_message();

create or replace function public.block_contact_text()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    if (tg_op = 'INSERT' or new.description is distinct from old.description or new.name is distinct from old.name)
       and (public.has_contact(new.description) or public.has_contact(new.name)) then
      raise exception 'Interdit : numéros, e-mails, liens et contacts hors du site';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_block_contact_shop on public.shops;
create trigger trg_block_contact_shop before insert or update on public.shops
  for each row execute function public.block_contact_text();
drop trigger if exists trg_block_contact_product on public.products;
create trigger trg_block_contact_product before insert or update on public.products
  for each row execute function public.block_contact_text();

commit;
