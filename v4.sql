-- SAMA-CHINA MARKET : mise à jour V4 (affiliation, membres, appels). À exécuter après la V3. Rejouable.
begin;

-- ---------- MEMBRES DE BOUTIQUE (produits + messages) ----------
create table if not exists public.shop_members (
  shop_id uuid not null references public.shops(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  email text,
  accepted boolean not null default false,
  primary key (shop_id, user_id)
);
alter table public.shop_members enable row level security;
drop policy if exists members_select on public.shop_members;
create policy members_select on public.shop_members for select to authenticated
  using (user_id = auth.uid() or public.owns_shop(shop_id) or public.is_admin());
drop policy if exists members_delete on public.shop_members;
create policy members_delete on public.shop_members for delete to authenticated
  using (user_id = auth.uid() or public.owns_shop(shop_id) or public.is_admin());

create or replace function public.manages_shop(p_shop uuid)
returns boolean language sql security definer stable set search_path = public as $$
  select public.owns_shop(p_shop) or exists
    (select 1 from public.shop_members where shop_id = p_shop and user_id = auth.uid() and accepted)
$$;

create or replace function public.invite_member(p_shop uuid, p_email text)
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid;
begin
  if not coalesce(public.owns_shop(p_shop), false) then raise exception 'Réservé au propriétaire de la boutique'; end if;
  select id into v_user from public.profiles where lower(email) = lower(trim(p_email));
  if v_user is null then raise exception 'Cette personne doit d''abord créer un compte sur le site'; end if;
  if v_user = auth.uid() then raise exception 'Vous êtes déjà le propriétaire'; end if;
  insert into public.shop_members (shop_id, user_id, email) values (p_shop, v_user, lower(trim(p_email)))
  on conflict do nothing;
  if found then
    insert into public.notifications (user_id, kind, link) values (v_user, 'invite', '#/account');
  end if;
end $$;

-- invitations reçues (avec le nom de la boutique, même si elle n'est pas encore approuvée)
create or replace function public.my_shop_memberships()
returns table (shop_id uuid, name text, accepted boolean)
language sql security definer stable set search_path = public as $$
  select m.shop_id, s.name, m.accepted from public.shop_members m
  join public.shops s on s.id = m.shop_id where m.user_id = auth.uid()
$$;

create or replace function public.accept_invite(p_shop uuid)
returns void language sql security definer set search_path = public as $$
  update public.shop_members set accepted = true where shop_id = p_shop and user_id = auth.uid()
$$;

drop policy if exists shops_member_select on public.shops;
create policy shops_member_select on public.shops for select to authenticated using (public.manages_shop(id));
drop policy if exists products_member on public.products;
create policy products_member on public.products for all to authenticated
  using (public.manages_shop(shop_id)) with check (public.manages_shop(shop_id));
drop policy if exists messages_member_select on public.messages;
create policy messages_member_select on public.messages for select to authenticated using (public.manages_shop(shop_id));
drop policy if exists messages_member_insert on public.messages;
create policy messages_member_insert on public.messages for insert to authenticated
  with check (sender_id = auth.uid() and public.manages_shop(shop_id));
drop policy if exists profiles_member_select on public.profiles;
create policy profiles_member_select on public.profiles for select to authenticated using (
  exists (select 1 from public.messages m where m.buyer_id = profiles.id and public.manages_shop(m.shop_id))
);

create or replace function public.notify_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.sender_id = new.buyer_id then
    insert into public.notifications (user_id, kind, link)
    select u, 'message', '#/messages/' || new.shop_id || '/' || new.buyer_id from (
      select owner_id as u from public.shops where id = new.shop_id
      union select user_id from public.shop_members where shop_id = new.shop_id and accepted) x
    where u <> new.sender_id;
  else
    insert into public.notifications (user_id, kind, link)
    values (new.buyer_id, 'message', '#/messages/' || new.shop_id || '/' || new.buyer_id);
  end if;
  return new;
end $$;

-- ---------- AFFILIATION (payée par le site, sur sa commission) ----------
create table if not exists public.platform_settings (
  id int primary key default 1 check (id = 1),
  affiliate_percent numeric(4,2) not null default 1 check (affiliate_percent between 0 and 5)
);
insert into public.platform_settings (id) values (1) on conflict do nothing;
alter table public.platform_settings enable row level security;
drop policy if exists settings_read on public.platform_settings;
create policy settings_read on public.platform_settings for select using (true);
drop policy if exists settings_admin on public.platform_settings;
create policy settings_admin on public.platform_settings for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

create table if not exists public.affiliate_sales (
  order_id uuid primary key references public.orders(id) on delete cascade,
  affiliate_id uuid not null references public.profiles(id) on delete cascade,
  amount numeric(12,2) not null,
  created_at timestamptz not null default now()
);
alter table public.affiliate_sales enable row level security;
drop policy if exists aff_select on public.affiliate_sales;
create policy aff_select on public.affiliate_sales for select to authenticated
  using (affiliate_id = auth.uid() or public.is_admin());

create or replace function public.attach_ref(p_orders uuid[], p_ref uuid)
returns void language sql security definer set search_path = public as $$
  insert into public.affiliate_sales (order_id, affiliate_id, amount)
  select o.id, p_ref, round(o.total * c.affiliate_percent / 100, 2)
  from public.orders o
  join public.shops s on s.id = o.shop_id
  cross join public.platform_settings c
  where o.id = any(p_orders) and o.buyer_id = auth.uid() and p_ref <> auth.uid() and s.owner_id <> p_ref
    and o.created_at > now() - interval '5 minutes' and c.affiliate_percent > 0
    and exists (select 1 from public.profiles where id = p_ref)
    and not exists (select 1 from public.shop_members m where m.shop_id = s.id and m.user_id = p_ref)
  on conflict do nothing
$$;

-- l'affilié voit ses gains ; l'admin voit ceux de tous
create or replace function public.affiliate_report()
returns table (email text, amount numeric, paid boolean, created_at timestamptz)
language sql security definer stable set search_path = public as $$
  select p.email, a.amount, o.payment_status = 'paid', a.created_at
  from public.affiliate_sales a
  join public.orders o on o.id = a.order_id
  join public.profiles p on p.id = a.affiliate_id
  where (a.affiliate_id = auth.uid() or public.is_admin()) and o.status <> 'cancelled'
  order by a.created_at desc
$$;

-- ---------- APPELS AUDIO (client vers boutique) ----------
create table if not exists public.calls (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  answered_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.calls enable row level security;
drop policy if exists calls_select on public.calls;
create policy calls_select on public.calls for select to authenticated
  using (buyer_id = auth.uid() or public.manages_shop(shop_id));
drop policy if exists calls_insert on public.calls;
create policy calls_insert on public.calls for insert to authenticated with check (
  buyer_id = auth.uid() and answered_by is null and not public.manages_shop(shop_id)
  and exists (select 1 from public.shops s where s.id = shop_id and s.status = 'approved')
);

create or replace function public.answer_call(p_call uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update public.calls set answered_by = auth.uid()
  where id = p_call and answered_by is null and public.manages_shop(shop_id)
    and created_at > now() - interval '2 minutes';
  return found;
end $$;

create or replace function public.notify_call()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.calls where buyer_id = new.buyer_id and created_at > now() - interval '1 minute') > 3 then
    raise exception 'Trop d''appels : patientez une minute';
  end if;
  insert into public.notifications (user_id, kind, link)
  select u, 'call', '#/call/' || new.id from (
    select owner_id as u from public.shops where id = new.shop_id
    union select user_id from public.shop_members where shop_id = new.shop_id and accepted) x;
  return new;
end $$;
drop trigger if exists trg_notify_call on public.calls;
create trigger trg_notify_call after insert on public.calls
  for each row execute function public.notify_call();

revoke execute on function public.invite_member(uuid, text), public.attach_ref(uuid[], uuid),
  public.answer_call(uuid), public.affiliate_report(), public.accept_invite(uuid), public.my_shop_memberships() from public, anon;
grant execute on function public.invite_member(uuid, text), public.attach_ref(uuid[], uuid),
  public.answer_call(uuid), public.affiliate_report(), public.accept_invite(uuid), public.my_shop_memberships() to authenticated;
commit;
