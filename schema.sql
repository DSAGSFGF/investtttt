create extension if not exists pgcrypto;

drop table if exists public.transactions cascade;
drop table if exists public.holdings cascade;
drop table if exists public.news cascade;
drop table if exists public.stocks cascade;
drop table if exists public.market_state cascade;
drop table if exists public.profiles cascade;

create table public.profiles (
  id uuid primary key default gen_random_uuid(),
  nickname text not null unique,
  signup_key text not null unique,
  role text not null default 'user' check (role in ('user', 'admin')),
  money bigint not null default 1000000 check (money >= 0),
  cash bigint not null default 0 check (cash >= 0),
  created_at timestamptz not null default now()
);

create table public.stocks (
  id uuid primary key default gen_random_uuid(),
  symbol text not null unique,
  name text not null,
  initial_price numeric(14,2) not null check (initial_price > 0),
  current_price numeric(14,2) not null check (current_price > 0),
  day_change numeric(8,2) not null default 0,
  status text not null default 'active' check (status in ('scheduled', 'active', 'delisted')),
  listed_at timestamptz not null default now(),
  delisted_at timestamptz,
  created_by uuid references public.profiles(id),
  created_at timestamptz not null default now()
);

create table public.holdings (
  user_id uuid not null references public.profiles(id) on delete cascade,
  stock_id uuid not null references public.stocks(id),
  quantity numeric(18,4) not null default 0 check (quantity >= 0),
  avg_price numeric(14,2) not null default 0 check (avg_price >= 0),
  primary key (user_id, stock_id)
);

create table public.transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  stock_id uuid references public.stocks(id),
  side text not null,
  quantity numeric(18,4) not null default 0,
  price numeric(14,2) not null default 0,
  total numeric(14,2) not null default 0,
  created_at timestamptz not null default now()
);

create table public.news (
  id uuid primary key default gen_random_uuid(),
  stock_id uuid references public.stocks(id),
  title text not null,
  body text not null,
  impact numeric(8,4) not null default 0,
  confidence numeric(4,2) not null default 0.5,
  kind text not null default 'auto',
  created_at timestamptz not null default now()
);

create table public.market_state (
  id int primary key default 1 check (id = 1),
  last_tick_at timestamptz not null default '2000-01-01 00:00:00+00'
);

insert into public.market_state(id) values (1);

alter table public.profiles enable row level security;
alter table public.stocks enable row level security;
alter table public.holdings enable row level security;
alter table public.transactions enable row level security;
alter table public.news enable row level security;
alter table public.market_state enable row level security;

create policy "stocks readable" on public.stocks for select using (true);
create policy "news readable" on public.news for select using (true);

create or replace function public.is_admin_player(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = p_user_id and role = 'admin'
  );
$$;

create or replace function public.enter_player(p_nickname text, p_signup_key text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nickname text;
  v_existing public.profiles%rowtype;
  v_id uuid;
begin
  v_nickname := trim(p_nickname);

  if v_nickname is null or length(v_nickname) < 2 or length(v_nickname) > 12 then
    raise exception '닉네임은 2~12글자로 입력하세요.';
  end if;

  if p_signup_key is null or length(p_signup_key) < 16 then
    raise exception '기기 확인 키가 올바르지 않습니다.';
  end if;

  select * into v_existing from public.profiles where signup_key = p_signup_key;
  if found then
    if v_existing.nickname <> v_nickname then
      raise exception '이 기기에서는 이미 % 닉네임을 사용 중입니다.', v_existing.nickname;
    end if;
    return v_existing.id;
  end if;

  if exists (select 1 from public.profiles where lower(nickname) = lower(v_nickname)) then
    raise exception '이미 사용 중인 닉네임입니다.';
  end if;

  insert into public.profiles(nickname, signup_key, role)
  values (v_nickname, p_signup_key, case when v_nickname = '키요' then 'admin' else 'user' end)
  returning id into v_id;

  return v_id;
end;
$$;

create or replace function public.get_money_top10()
returns table(nickname text, money bigint)
language sql
security definer
set search_path = public
as $$
  select profiles.nickname, profiles.money
  from public.profiles
  order by profiles.money desc, profiles.created_at asc
  limit 10;
$$;

create or replace function public.get_player(p_user_id uuid)
returns table(id uuid, nickname text, role text, money bigint, cash bigint, created_at timestamptz)
language sql
security definer
set search_path = public
as $$
  select p.id, p.nickname, p.role, p.money, p.cash, p.created_at
  from public.profiles p
  where p.id = p_user_id;
$$;

create or replace function public.get_holdings(p_user_id uuid)
returns table(stock_id uuid, symbol text, name text, current_price numeric, quantity numeric, avg_price numeric)
language sql
security definer
set search_path = public
as $$
  select s.id, s.symbol, s.name, s.current_price, h.quantity, h.avg_price
  from public.holdings h
  join public.stocks s on s.id = h.stock_id
  where h.user_id = p_user_id
  order by s.symbol;
$$;

create or replace function public.exchange_cash(p_user_id uuid, p_won bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cash bigint;
begin
  if p_won is null or p_won < 5000 or p_won % 5000 <> 0 then
    raise exception '캐시는 5,000원 단위로만 교환할 수 있습니다.';
  end if;

  v_cash := p_won / 5000;
  update public.profiles
  set money = money - p_won, cash = cash + v_cash
  where id = p_user_id and money >= p_won;

  if not found then
    raise exception '보유 원화가 부족합니다.';
  end if;

  insert into public.transactions(user_id, side, total)
  values (p_user_id, 'cash_exchange', p_won);
end;
$$;

create or replace function public.trade_stock(p_user_id uuid, p_stock_id uuid, p_quantity numeric, p_side text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stock public.stocks%rowtype;
  v_total numeric(14,2);
  v_holding public.holdings%rowtype;
begin
  if not exists (select 1 from public.profiles where id = p_user_id) then
    raise exception '플레이어를 찾을 수 없습니다.';
  end if;

  if p_quantity is null or p_quantity <= 0 then
    raise exception '수량이 올바르지 않습니다.';
  end if;

  select * into v_stock from public.stocks
  where id = p_stock_id and status = 'active'
  for update;

  if not found then
    raise exception '거래 가능한 종목이 아닙니다.';
  end if;

  v_total := round(v_stock.current_price * p_quantity, 2);

  if p_side = 'buy' then
    update public.profiles
    set money = money - ceil(v_total)
    where id = p_user_id and money >= ceil(v_total);

    if not found then
      raise exception '보유 원화가 부족합니다.';
    end if;

    insert into public.holdings(user_id, stock_id, quantity, avg_price)
    values (p_user_id, p_stock_id, p_quantity, v_stock.current_price)
    on conflict (user_id, stock_id) do update
    set avg_price = round(
      ((public.holdings.quantity * public.holdings.avg_price) + (excluded.quantity * excluded.avg_price))
      / nullif(public.holdings.quantity + excluded.quantity, 0),
      2
    ),
    quantity = public.holdings.quantity + excluded.quantity;
  elsif p_side = 'sell' then
    select * into v_holding from public.holdings
    where user_id = p_user_id and stock_id = p_stock_id
    for update;

    if not found or v_holding.quantity < p_quantity then
      raise exception '보유 수량이 부족합니다.';
    end if;

    update public.holdings
    set quantity = quantity - p_quantity
    where user_id = p_user_id and stock_id = p_stock_id;

    delete from public.holdings
    where user_id = p_user_id and stock_id = p_stock_id and quantity = 0;

    update public.profiles
    set money = money + floor(v_total)
    where id = p_user_id;
  else
    raise exception '주문 구분이 올바르지 않습니다.';
  end if;

  insert into public.transactions(user_id, stock_id, side, quantity, price, total)
  values (p_user_id, p_stock_id, p_side, p_quantity, v_stock.current_price, v_total);
end;
$$;

create or replace function public.admin_adjust_user(p_admin_id uuid, p_nickname text, p_money_delta bigint, p_cash_delta bigint)
returns table(nickname text, money bigint, cash bigint)
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin_player(p_admin_id) then
    raise exception '관리자만 사용할 수 있습니다.';
  end if;

  return query
  update public.profiles p
  set money = greatest(0, p.money + coalesce(p_money_delta, 0)),
      cash = greatest(0, p.cash + coalesce(p_cash_delta, 0))
  where lower(p.nickname) = lower(trim(p_nickname))
  returning p.nickname, p.money, p.cash;
end;
$$;

create or replace function public.admin_schedule_listing(p_admin_id uuid, p_symbol text, p_name text, p_initial_price numeric)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stock_id uuid;
begin
  if not public.is_admin_player(p_admin_id) then
    raise exception '관리자만 사용할 수 있습니다.';
  end if;

  if p_symbol is null or length(trim(p_symbol)) < 2 or p_name is null or length(trim(p_name)) < 1 or p_initial_price <= 0 then
    raise exception '상장 정보가 올바르지 않습니다.';
  end if;

  insert into public.stocks(symbol, name, initial_price, current_price, status, listed_at, created_by)
  values (upper(trim(p_symbol)), trim(p_name), p_initial_price, p_initial_price, 'scheduled', now() + interval '12 hours', p_admin_id)
  returning id into v_stock_id;

  insert into public.news(stock_id, title, body, impact, confidence, kind)
  values (
    v_stock_id,
    upper(trim(p_symbol)) || ' 신규 상장 예고',
    trim(p_name) || '이 12시간 후 갈마증권에 상장됩니다. 시작가는 ' || p_initial_price || '원입니다.',
    0.04,
    1,
    'listing'
  );

  return v_stock_id;
end;
$$;

create or replace function public.admin_delist_stock(p_admin_id uuid, p_symbol text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stock_id uuid;
  v_name text;
begin
  if not public.is_admin_player(p_admin_id) then
    raise exception '관리자만 사용할 수 있습니다.';
  end if;

  update public.stocks
  set status = 'delisted', delisted_at = now()
  where symbol = upper(trim(p_symbol)) and status <> 'delisted'
  returning id, name into v_stock_id, v_name;

  if not found then
    raise exception '종목을 찾을 수 없습니다.';
  end if;

  insert into public.news(stock_id, title, body, impact, confidence, kind)
  values (v_stock_id, upper(trim(p_symbol)) || ' 상장폐지', v_name || '이 갈마증권 시장에서 상장폐지되었습니다.', -0.3, 1, 'delist');
end;
$$;

create or replace function public.market_tick()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stock record;
  v_impact numeric;
  v_title text;
  v_body text;
  v_roll numeric;
begin
  if not pg_try_advisory_xact_lock(2026070405) then
    return;
  end if;

  update public.market_state
  set last_tick_at = now()
  where id = 1 and last_tick_at <= now() - interval '5 seconds';

  if not found then
    return;
  end if;

  update public.stocks
  set status = 'active'
  where status = 'scheduled' and listed_at <= now();

  insert into public.news(stock_id, title, body, impact, confidence, kind)
  select id, symbol || ' 거래 시작', name || '이 예정대로 상장되어 24시간 거래가 시작되었습니다.', 0.03, 1, 'listing_live'
  from public.stocks
  where status = 'active'
    and listed_at <= now()
    and listed_at > now() - interval '10 seconds'
    and not exists (
      select 1 from public.news n
      where n.stock_id = stocks.id and n.kind = 'listing_live'
    );

  for v_stock in
    select id, symbol, name, current_price
    from public.stocks
    where status = 'active'
    order by random()
    limit 28
  loop
    v_roll := random();
    v_impact := round(((random() - 0.49) / 22)::numeric, 4);

    if v_roll < 0.12 then
      if v_impact >= 0 then
        v_title := v_stock.symbol || ' 호재성 소식';
        v_body := v_stock.name || '이 신규 계약, 서비스 개선, 투자 기대감으로 관심을 받고 있습니다.';
      else
        v_title := v_stock.symbol || ' 변동성 확대';
        v_body := v_stock.name || '을 둘러싼 비용 증가와 실적 불확실성 보도가 나왔습니다.';
      end if;
      insert into public.news(stock_id, title, body, impact, confidence, kind)
      values (v_stock.id, v_title, v_body, v_impact, round((0.45 + random() * 0.5)::numeric, 2), 'auto');
    end if;

    update public.stocks
    set day_change = round((v_impact * 100 + ((random() - 0.5) * 1.2))::numeric, 2),
        current_price = greatest(10, round((current_price * (1 + v_impact + ((random() - 0.5) / 130)))::numeric, 2))
    where id = v_stock.id;
  end loop;

  delete from public.news
  where created_at < now() - interval '14 days';
end;
$$;

insert into public.stocks(symbol, name, initial_price, current_price, day_change, listed_at)
select
  'GAL' || lpad(gs::text, 3, '0'),
  (array['갈마','한빛','청솔','누리','해온','새벽','태림','유진','백호','도담'])[1 + ((gs - 1) % 10)]
  || (array['전자','바이오','게임즈','로보틱스','푸드','모빌리티','에너지','소프트','메디컬','스페이스'])[1 + ((gs - 1) / 10)],
  (1200 + gs * 173 + ((gs * gs) % 997))::numeric,
  (1200 + gs * 173 + ((gs * gs) % 997))::numeric,
  round((((gs % 11) - 5) * 0.37)::numeric, 2),
  now() - interval '1 day'
from generate_series(1, 100) gs;

insert into public.news(title, body, impact, confidence, kind)
values (
  '갈마증권 시장 개장',
  '100개 초기 종목이 등록되었습니다. 휴장 없이 24시간 같은 가격으로 거래됩니다.',
  0,
  1,
  'system'
);

notify pgrst, 'reload schema';
