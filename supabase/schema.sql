-- Vayalorum: full database schema. Run once in a NEW Supabase project (SQL editor).
-- All access goes through the functions below; tables are locked (RLS on, no direct access).
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

create or replace function public.ist_day(t timestamptz) returns date language sql stable as $$ select (t at time zone 'Asia/Kolkata')::date $$;

create table public.staff(
  id text primary key check (id ~ '^[a-z0-9._-]{3,30}$'),
  name text not null,
  role text not null default 'staff' check (role in ('staff','admin')),
  pass_hash text not null,
  active boolean not null default true,
  failed_attempts int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now(),
  created_by text,
  removed_at timestamptz,
  removed_by text);
create table public.sessions(token_hash text primary key, staff_id text not null references public.staff(id), created_at timestamptz not null default now(), expires_at timestamptz not null);
create table public.menu_items(id serial primary key, name text not null, price numeric(10,2) not null check (price>=0), active boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(), updated_by text);
create table public.bills(
  id bigserial primary key,
  created_at timestamptz not null default now(),
  synced_at timestamptz not null default now(),
  client_time timestamptz,
  client_id uuid unique,
  staff_id text not null references public.staff(id),
  method text not null check (method in ('cash','online','credit')),
  total numeric(10,2) not null,
  paid numeric(10,2) not null default 0,
  due numeric(10,2) not null default 0,
  cash_given numeric(10,2),
  change_returned numeric(10,2),
  customer_name text);
create table public.bill_items(id bigserial primary key, bill_id bigint not null references public.bills(id) on delete cascade, item_id int, item_name text not null, unit_price numeric(10,2) not null, qty int not null check (qty>0), line_total numeric(10,2) not null);
create table public.payments(id bigserial primary key, bill_id bigint not null references public.bills(id) on delete cascade, received_at timestamptz not null default now(), amount numeric(10,2) not null check (amount>0), method text not null check (method in ('cash','online')), staff_id text not null references public.staff(id), kind text not null default 'sale' check (kind in ('sale','balance')));
create table public.purchases(id bigserial primary key, created_at timestamptz not null default now(), admin_id text not null references public.staff(id), amount numeric(10,2) not null check (amount>0), note text, removed_at timestamptz, removed_by text);
create table public.logs(id bigserial primary key, at timestamptz not null default now(), level text not null default 'info', staff_id text, action text not null, detail jsonb);
create table public.system_state(id int primary key default 1 check (id=1), halted boolean not null default false, reason text, source text, halted_at timestamptz, halted_by text, ref bigint);
insert into public.system_state(id) values (1);
create table public.archive_days(day date primary key, copied_at timestamptz, bills_count int, purchases_count int, status text not null default 'copied' check (status in ('copied','cleared')), cleared_at timestamptz, cleared_by text);
create index on public.bills(created_at); create index on public.payments(received_at); create index on public.purchases(created_at); create index on public.logs(at); create index on public.bills(due) where due>0;
create index on public.sessions(staff_id); create index on public.bills(staff_id); create index on public.payments(bill_id); create index on public.payments(staff_id); create index on public.bill_items(bill_id); create index on public.purchases(admin_id);

alter table public.staff enable row level security; alter table public.sessions enable row level security; alter table public.menu_items enable row level security;
alter table public.bills enable row level security; alter table public.bill_items enable row level security; alter table public.payments enable row level security;
alter table public.purchases enable row level security; alter table public.logs enable row level security; alter table public.system_state enable row level security; alter table public.archive_days enable row level security;

insert into public.menu_items(name,price) values ('Puttu',30),('Dosa',40),('Appam',12),('Parotta',15),('Chapati',12),('Idli',10),('Beef fry',140),('Chicken grill (1/4)',120),('Chicken biryani',180),('Ghee rice',90),('Kerala meals',110),('Fresh juice',40);

-- ---------- internal helpers ----------
create or replace function public._log(p_level text,p_staff text,p_action text,p_detail jsonb default null) returns void language sql security definer set search_path=public as $$
  insert into public.logs(level,staff_id,action,detail) values (p_level,p_staff,p_action,p_detail) $$;

create or replace function public._auth(p_token text,p_admin boolean default false) returns public.staff language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff;
begin
  select st.* into s from public.sessions se join public.staff st on st.id=se.staff_id
   where se.token_hash=encode(digest(coalesce(p_token,''),'sha256'),'hex') and se.expires_at>now() and st.active;
  if not found then raise exception 'unauthorized' using errcode='28000'; end if;
  if p_admin and s.role<>'admin' then raise exception 'Admin only' using errcode='42501'; end if;
  return s;
end $$;

create or replace function public._live() returns void language plpgsql security definer set search_path=public as $$
begin if (select halted from public.system_state where id=1) then raise exception 'system_halted'; end if; end $$;

-- ---------- sign in / status ----------
create or replace function public.login(p_id text,p_password text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff; tok text;
begin
  select * into s from public.staff where id=lower(trim(coalesce(p_id,''))) and active;
  if not found then
    perform public._log('warn',null,'login_failed',jsonb_build_object('id',left(coalesce(p_id,''),30)));
    return json_build_object('error','Wrong ID or password');
  end if;
  if s.locked_until is not null and s.locked_until>now() then return json_build_object('error','Too many tries. Try again in a few minutes.'); end if;
  if s.pass_hash<>crypt(coalesce(p_password,''),s.pass_hash) then
    update public.staff set failed_attempts=case when failed_attempts>=4 then 0 else failed_attempts+1 end, locked_until=case when failed_attempts>=4 then now()+interval '10 minutes' end where id=s.id;
    perform public._log('warn',s.id,'login_failed',null);
    return json_build_object('error','Wrong ID or password');
  end if;
  update public.staff set failed_attempts=0,locked_until=null where id=s.id;
  delete from public.sessions where expires_at<now();
  tok:=encode(gen_random_bytes(32),'hex');
  insert into public.sessions(token_hash,staff_id,expires_at) values (encode(digest(tok,'sha256'),'hex'),s.id,now()+interval '14 hours');
  perform public._log('info',s.id,'login',null);
  return json_build_object('token',tok,'id',s.id,'name',s.name,'role',s.role);
end $$;

create or replace function public.logout(p_token text) returns void language plpgsql security definer set search_path=public,extensions as $$
declare sid text;
begin
  delete from public.sessions where token_hash=encode(digest(coalesce(p_token,''),'sha256'),'hex') returning staff_id into sid;
  if sid is not null then perform public._log('info',sid,'logout',null); end if;
end $$;

create or replace function public.system_status(p_token text default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare st public.system_state;
begin
  select * into st from public.system_state where id=1;
  if p_token is null then return json_build_object('halted',st.halted); end if;
  perform public._auth(p_token);
  return json_build_object('halted',st.halted,'reason',st.reason,'source',st.source,'halted_at',st.halted_at,'halted_by',st.halted_by,'ref',st.ref);
end $$;

create or replace function public.report_error(p_token text,p_source text,p_message text,p_detail jsonb default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff; lid bigint;
begin
  s:=public._auth(p_token);
  insert into public.logs(level,staff_id,action,detail) values ('error',s.id,coalesce(left(p_source,60),'client_error'),jsonb_build_object('message',left(coalesce(p_message,''),500),'detail',p_detail)) returning id into lid;
  update public.system_state set halted=true,reason=left(coalesce(p_message,'Unknown error'),300),source=left(coalesce(p_source,'client'),60),halted_at=now(),halted_by=s.id,ref=lid where id=1 and not halted;
  return json_build_object('ref',lid);
end $$;

create or replace function public.resume_system(p_token text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff;
begin
  a:=public._auth(p_token,true);
  update public.system_state set halted=false where id=1;
  perform public._log('info',a.id,'system_resumed',null);
  return json_build_object('ok',true);
end $$;

-- ---------- staff accounts (admin) ----------
create or replace function public.bootstrap_admin(p_id text,p_name text,p_password text) returns void language plpgsql security definer set search_path=public,extensions as $$
begin
  if exists (select 1 from public.staff where role='admin') then raise exception 'An admin already exists'; end if;
  if length(coalesce(p_password,''))<8 then raise exception 'Use at least 8 characters'; end if;
  insert into public.staff(id,name,role,pass_hash,created_by) values (lower(trim(p_id)),trim(p_name),'admin',crypt(p_password,gen_salt('bf')),'setup');
end $$;

create or replace function public.staff_add(p_token text,p_id text,p_name text,p_password text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; v text:=lower(trim(coalesce(p_id,'')));
begin
  a:=public._auth(p_token,true);
  if v !~ '^[a-z0-9._-]{3,30}$' then raise exception 'ID must be 3 to 30 letters, numbers, dot, dash or underscore'; end if;
  if length(coalesce(p_password,''))<6 then raise exception 'Password must be at least 6 characters'; end if;
  if coalesce(trim(p_name),'')='' then raise exception 'Name is required'; end if;
  if exists (select 1 from public.staff where id=v) then raise exception 'That ID is already used'; end if;
  insert into public.staff(id,name,role,pass_hash,created_by) values (v,trim(p_name),'staff',crypt(p_password,gen_salt('bf')),a.id);
  perform public._log('info',a.id,'staff_added',jsonb_build_object('id',v,'name',trim(p_name)));
  return json_build_object('ok',true);
end $$;

create or replace function public.staff_remove(p_token text,p_id text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; t public.staff;
begin
  a:=public._auth(p_token,true);
  select * into t from public.staff where id=p_id;
  if not found then raise exception 'No such staff'; end if;
  if t.role='admin' then raise exception 'The admin account cannot be removed'; end if;
  update public.staff set active=false,removed_at=now(),removed_by=a.id where id=t.id;
  delete from public.sessions where staff_id=t.id;
  perform public._log('info',a.id,'staff_removed',jsonb_build_object('id',t.id));
  return json_build_object('ok',true);
end $$;

create or replace function public.staff_set_password(p_token text,p_id text,p_new text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; t public.staff;
begin
  a:=public._auth(p_token,true);
  if length(coalesce(p_new,''))<6 then raise exception 'Password must be at least 6 characters'; end if;
  select * into t from public.staff where id=p_id and active;
  if not found then raise exception 'No such staff'; end if;
  if t.role='admin' then raise exception 'Change your own password from the Staff tab'; end if;
  update public.staff set pass_hash=crypt(p_new,gen_salt('bf')),failed_attempts=0,locked_until=null where id=t.id;
  delete from public.sessions where staff_id=t.id;
  perform public._log('info',a.id,'staff_password_reset',jsonb_build_object('id',t.id));
  return json_build_object('ok',true);
end $$;

create or replace function public.change_password(p_token text,p_old text,p_new text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff;
begin
  s:=public._auth(p_token);
  if s.pass_hash<>crypt(coalesce(p_old,''),s.pass_hash) then raise exception 'Current password is wrong'; end if;
  if length(coalesce(p_new,''))<8 then raise exception 'Use at least 8 characters'; end if;
  update public.staff set pass_hash=crypt(p_new,gen_salt('bf')) where id=s.id;
  perform public._log('info',s.id,'password_changed',null);
  return json_build_object('ok',true);
end $$;

create or replace function public.staff_list(p_token text) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._auth(p_token,true);
  return (select coalesce(json_agg(json_build_object('id',st.id,'name',st.name,'role',st.role,'active',st.active,'last_login',(select max(l.at) from public.logs l where l.staff_id=st.id and l.action='login')) order by st.active desc,st.created_at),'[]'::json) from public.staff st);
end $$;

-- ---------- menu ----------
create or replace function public.menu_list(p_token text) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff;
begin
  s:=public._auth(p_token);
  return (select coalesce(json_agg(json_build_object('id',id,'name',name,'price',price,'active',active) order by id),'[]'::json) from public.menu_items where active or s.role='admin');
end $$;

create or replace function public.menu_add(p_token text,p_name text,p_price numeric) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; v_id int;
begin
  a:=public._auth(p_token,true);
  if coalesce(trim(p_name),'')='' or p_price is null or p_price<0 then raise exception 'Enter the item name and a price'; end if;
  insert into public.menu_items(name,price,updated_by) values (trim(p_name),p_price,a.id) returning id into v_id;
  perform public._log('info',a.id,'menu_added',jsonb_build_object('id',v_id,'name',trim(p_name),'price',p_price));
  return json_build_object('id',v_id);
end $$;

create or replace function public.menu_update(p_token text,p_id int,p_price numeric default null,p_active boolean default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; m public.menu_items;
begin
  a:=public._auth(p_token,true);
  select * into m from public.menu_items where id=p_id;
  if not found then raise exception 'No such item'; end if;
  if p_price is not null and p_price<0 then raise exception 'Price cannot be negative'; end if;
  update public.menu_items set price=coalesce(p_price,price),active=coalesce(p_active,active),updated_at=now(),updated_by=a.id where id=m.id;
  perform public._log('info',a.id,case when p_active is not null and p_active<>m.active then (case when p_active then 'menu_restored' else 'menu_removed' end) else 'menu_price_changed' end,jsonb_build_object('id',m.id,'name',m.name,'old_price',m.price,'new_price',coalesce(p_price,m.price)));
  return json_build_object('ok',true);
end $$;

-- ---------- billing ----------
create or replace function public.bill_create(p_token text,p_items jsonb,p_method text,p_cash_given numeric default null,p_customer text default null,p_client_id uuid default null,p_client_time timestamptz default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff; b public.bills; v_total numeric; v_paid numeric; v_due numeric; v_id bigint; v_change numeric; v_at timestamptz; v_n int; v_ok int;
begin
  s:=public._auth(p_token);
  if p_client_id is not null then
    select * into b from public.bills where client_id=p_client_id;
    if found then return json_build_object('id',b.id,'total',b.total,'paid',b.paid,'due',b.due,'change',b.change_returned,'duplicate',true); end if;
  end if;
  perform public._live();
  if p_method not in ('cash','online','credit') then raise exception 'Unknown payment method'; end if;
  if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'The order is empty'; end if;
  select count(*) into v_n from jsonb_to_recordset(p_items) as i(item_id int,qty int) where i.qty>0;
  select count(*),coalesce(sum(m.price*i.qty),0) into v_ok,v_total from jsonb_to_recordset(p_items) as i(item_id int,qty int) join public.menu_items m on m.id=i.item_id where i.qty>0;
  if v_n=0 or v_n<>v_ok then raise exception 'Unknown item in the order'; end if;
  if p_method='cash' and coalesce(p_cash_given,0)<=0 then raise exception 'Enter the cash received'; end if;
  v_at:=case when p_client_time is null then now() else greatest(now()-interval '3 days',least(now(),p_client_time)) end;
  if public.ist_day(v_at)<public.ist_day(now()) and exists (select 1 from public.archive_days where day=public.ist_day(v_at)) then v_at:=now(); end if;
  v_paid:=case p_method when 'online' then v_total when 'cash' then least(p_cash_given,v_total) else 0 end;
  v_due:=v_total-v_paid;
  if v_due>0 and coalesce(trim(p_customer),'')='' then raise exception 'Customer name is needed to keep a balance'; end if;
  v_change:=case when p_method='cash' then greatest(p_cash_given-v_total,0) end;
  insert into public.bills(created_at,client_time,client_id,staff_id,method,total,paid,due,cash_given,change_returned,customer_name)
   values (v_at,p_client_time,p_client_id,s.id,p_method,v_total,v_paid,v_due,case when p_method='cash' then p_cash_given end,v_change,nullif(trim(p_customer),'')) returning id into v_id;
  insert into public.bill_items(bill_id,item_id,item_name,unit_price,qty,line_total) select v_id,m.id,m.name,m.price,i.qty,m.price*i.qty from jsonb_to_recordset(p_items) as i(item_id int,qty int) join public.menu_items m on m.id=i.item_id where i.qty>0;
  if v_paid>0 then insert into public.payments(bill_id,received_at,amount,method,staff_id,kind) values (v_id,v_at,v_paid,case when p_method='online' then 'online' else 'cash' end,s.id,'sale'); end if;
  perform public._log('info',s.id,'bill_created',jsonb_build_object('bill',v_id,'total',v_total,'method',p_method,'due',v_due,'customer',nullif(trim(p_customer),''),'offline',p_client_time is not null and p_client_time<now()-interval '1 minute'));
  return json_build_object('id',v_id,'total',v_total,'paid',v_paid,'due',v_due,'change',v_change);
end $$;

create or replace function public.bill_collect(p_token text,p_bill_id bigint,p_amount numeric,p_method text default 'cash') returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff; b public.bills;
begin
  s:=public._auth(p_token); perform public._live();
  if p_method not in ('cash','online') then raise exception 'Unknown payment method'; end if;
  select * into b from public.bills where id=p_bill_id for update;
  if not found then raise exception 'Bill not found'; end if;
  if p_amount is null or p_amount<=0 or p_amount>b.due then raise exception 'Amount must be more than 0 and not more than the balance'; end if;
  update public.bills set paid=paid+p_amount,due=due-p_amount where id=b.id;
  insert into public.payments(bill_id,amount,method,staff_id,kind) values (b.id,p_amount,p_method,s.id,'balance');
  perform public._log('info',s.id,'balance_collected',jsonb_build_object('bill',b.id,'amount',p_amount,'customer',b.customer_name,'method',p_method));
  return json_build_object('due',b.due-p_amount);
end $$;

create or replace function public.dues_list(p_token text) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._auth(p_token);
  return (select coalesce(json_agg(json_build_object('id',id,'created_at',created_at,'customer_name',customer_name,'due',due,'total',total) order by created_at),'[]'::json) from public.bills where due>0);
end $$;

create or replace function public.bills_range(p_token text,p_from date default null,p_to date default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare s public.staff; f date; t date;
begin
  s:=public._auth(p_token);
  if s.role='admin' then f:=coalesce(p_from,public.ist_day(now())); t:=coalesce(p_to,f); else f:=public.ist_day(now()); t:=f; end if;
  return (select coalesce(json_agg(x order by x.id desc),'[]'::json) from (
    select b.id,b.created_at,b.staff_id,b.method,b.total,b.paid,b.due,b.cash_given,b.change_returned,b.customer_name,
      (select json_agg(json_build_object('name',i.item_name,'qty',i.qty,'unit_price',i.unit_price,'line_total',i.line_total) order by i.id) from public.bill_items i where i.bill_id=b.id) as items
    from public.bills b where public.ist_day(b.created_at) between f and t) x);
end $$;

-- ---------- admin: purchases, summary, logs ----------
create or replace function public.purchase_add(p_token text,p_amount numeric,p_note text default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; v_id bigint;
begin
  a:=public._auth(p_token,true);
  if p_amount is null or p_amount<=0 then raise exception 'Enter the amount paid'; end if;
  insert into public.purchases(admin_id,amount,note) values (a.id,p_amount,nullif(trim(p_note),'')) returning id into v_id;
  perform public._log('info',a.id,'purchase_added',jsonb_build_object('id',v_id,'amount',p_amount,'note',left(coalesce(p_note,''),200)));
  return json_build_object('id',v_id);
end $$;

create or replace function public.purchase_remove(p_token text,p_id bigint) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; p public.purchases;
begin
  a:=public._auth(p_token,true);
  update public.purchases set removed_at=now(),removed_by=a.id where id=p_id and removed_at is null returning * into p;
  if not found then raise exception 'Purchase not found'; end if;
  perform public._log('info',a.id,'purchase_removed',jsonb_build_object('id',p.id,'amount',p.amount,'note',left(coalesce(p.note,''),200)));
  return json_build_object('ok',true);
end $$;

create or replace function public.purchases_range(p_token text,p_from date default null,p_to date default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare f date; t date;
begin
  perform public._auth(p_token,true);
  f:=coalesce(p_from,public.ist_day(now())); t:=coalesce(p_to,f);
  return (select coalesce(json_agg(json_build_object('id',id,'created_at',created_at,'amount',amount,'note',note,'by',admin_id) order by id desc),'[]'::json) from public.purchases where removed_at is null and public.ist_day(created_at) between f and t);
end $$;

create or replace function public.summary(p_token text,p_day date default null) returns json language plpgsql security definer set search_path=public,extensions as $$
declare d date;
begin
  perform public._auth(p_token,true);
  d:=coalesce(p_day,public.ist_day(now()));
  return json_build_object('day',d,
    'bills',(select count(*) from public.bills where public.ist_day(created_at)=d),
    'sales',(select coalesce(sum(total),0) from public.bills where public.ist_day(created_at)=d),
    'cash',(select coalesce(sum(amount),0) from public.payments where method='cash' and public.ist_day(received_at)=d),
    'online',(select coalesce(sum(amount),0) from public.payments where method='online' and public.ist_day(received_at)=d),
    'purchases',(select coalesce(sum(amount),0) from public.purchases where removed_at is null and public.ist_day(created_at)=d),
    'day_due',(select coalesce(sum(due),0) from public.bills where public.ist_day(created_at)=d),
    'pending',(select coalesce(sum(due),0) from public.bills where due>0));
end $$;

create or replace function public.logs_list(p_token text,p_limit int default 200) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._auth(p_token,true);
  return (select coalesce(json_agg(x order by x.id desc),'[]'::json) from (select id,at,level,staff_id,action,detail from public.logs order by id desc limit least(coalesce(p_limit,200),1000)) x);
end $$;

-- ---------- nightly backup + clearance ----------
create or replace function public.archive_mark_copied(p_day date,p_bills int,p_purchases int) returns void language plpgsql security definer set search_path=public as $$
begin
  insert into public.archive_days(day,copied_at,bills_count,purchases_count,status) values (p_day,now(),p_bills,p_purchases,'copied')
  on conflict (day) do update set copied_at=now(),bills_count=excluded.bills_count,purchases_count=excluded.purchases_count where public.archive_days.status='copied';
end $$;

create or replace function public.archive_list(p_token text) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._auth(p_token,true);
  return (select coalesce(json_agg(x order by x.day desc),'[]'::json) from (
    select a.day,a.status,a.copied_at,a.cleared_at,a.bills_count,a.purchases_count,
      case when a.status='copied' then (select coalesce(sum(total),0) from public.bills where public.ist_day(created_at)=a.day) end as sales,
      case when a.status='copied' then (select coalesce(sum(amount),0) from public.purchases where removed_at is null and public.ist_day(created_at)=a.day) end as purchases,
      case when a.status='copied' then (select count(*) from public.bills where public.ist_day(created_at)<=a.day and due>0) end as kept_count,
      case when a.status='copied' then (select coalesce(sum(due),0) from public.bills where public.ist_day(created_at)<=a.day and due>0) end as kept_due
    from public.archive_days a) x);
end $$;

create or replace function public.archive_clear(p_token text,p_day date) returns json language plpgsql security definer set search_path=public,extensions as $$
declare a public.staff; ad public.archive_days; nb int; np int; kept int;
begin
  a:=public._auth(p_token,true); perform public._live();
  select * into ad from public.archive_days where day=p_day;
  if not found or ad.status<>'copied' then raise exception 'This day has not been copied to the Google Sheet yet'; end if;
  if exists (select 1 from (select public.ist_day(created_at) d from public.bills union select public.ist_day(received_at) from public.payments union select public.ist_day(created_at) from public.purchases) x
             where x.d<=p_day and not exists (select 1 from public.archive_days z where z.day=x.d)) then
    raise exception 'An older day is not backed up yet. Clearing is blocked to protect your records';
  end if;
  with gone as (select b.id from public.bills b where public.ist_day(b.created_at)<=p_day and b.due=0
                 and not exists (select 1 from public.payments p where p.bill_id=b.id and public.ist_day(p.received_at)>p_day))
  delete from public.bills where id in (select id from gone);
  get diagnostics nb=row_count;
  delete from public.purchases where public.ist_day(created_at)<=p_day;
  get diagnostics np=row_count;
  select count(*) into kept from public.bills where public.ist_day(created_at)<=p_day and due>0;
  update public.archive_days set status='cleared',cleared_at=now(),cleared_by=a.id where day>=ad.day and day<=p_day and status='copied';
  perform public._log('info',a.id,'archive_cleared',jsonb_build_object('day',p_day,'bills_deleted',nb,'purchases_deleted',np,'pending_kept',kept));
  return json_build_object('bills_deleted',nb,'purchases_deleted',np,'pending_kept',kept);
end $$;

-- ---------- backup access: a limited key, so the master database key is never needed ----------
create table public.settings(key text primary key, value text);
alter table public.settings enable row level security;
create or replace function public._backup_ok(p_secret text) returns void language plpgsql security definer set search_path=public,extensions as $$
begin
  if coalesce(p_secret,'')='' or not exists (select 1 from public.settings where key='backup_secret_hash' and value=encode(digest(p_secret,'sha256'),'hex')) then raise exception 'unauthorized' using errcode='28000'; end if;
end $$;
create or replace function public.set_backup_secret(p_secret text) returns void language plpgsql security definer set search_path=public,extensions as $$
begin
  if length(coalesce(p_secret,''))<24 then raise exception 'Secret must be at least 24 characters'; end if;
  insert into public.settings(key,value) values ('backup_secret_hash',encode(digest(p_secret,'sha256'),'hex')) on conflict (key) do update set value=excluded.value;
end $$;
create or replace function public.backup_days(p_secret text) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._backup_ok(p_secret);
  return (select coalesce(json_agg(q.d order by q.d),'[]'::json) from (
    select distinct x.d from (select public.ist_day(created_at) d from public.bills union select public.ist_day(received_at) from public.payments union select public.ist_day(created_at) from public.purchases) x
    where x.d<public.ist_day(now()) and not exists (select 1 from public.archive_days z where z.day=x.d)) q);
end $$;
create or replace function public.backup_day(p_secret text,p_day date) returns json language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._backup_ok(p_secret);
  return json_build_object(
    'bills',(select coalesce(json_agg(b order by b.id),'[]'::json) from (select bl.*,(select coalesce(json_agg(i order by i.id),'[]'::json) from public.bill_items i where i.bill_id=bl.id) as items from public.bills bl where public.ist_day(bl.created_at)=p_day) b),
    'payments',(select coalesce(json_agg(p order by p.id),'[]'::json) from public.payments p where public.ist_day(p.received_at)=p_day),
    'purchases',(select coalesce(json_agg(u order by u.id),'[]'::json) from public.purchases u where public.ist_day(u.created_at)=p_day),
    'logs',(select coalesce(json_agg(l order by l.id),'[]'::json) from public.logs l where public.ist_day(l.at)=p_day));
end $$;
create or replace function public.backup_mark(p_secret text,p_day date,p_bills int,p_purchases int) returns void language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._backup_ok(p_secret);
  perform public.archive_mark_copied(p_day,p_bills,p_purchases);
  perform public._log('info','system','sheet_copy_ok',jsonb_build_object('day',p_day,'bills',p_bills,'purchases',p_purchases));
end $$;
create or replace function public.backup_fail(p_secret text,p_message text,p_halt boolean default false) returns void language plpgsql security definer set search_path=public,extensions as $$
begin
  perform public._backup_ok(p_secret);
  perform public._log('error','system','sheet_copy_failed',jsonb_build_object('message',left(coalesce(p_message,''),500)));
  if p_halt then update public.system_state set halted=true,reason='Nightly Google Sheet backup failed',source='nightly',halted_at=now(),halted_by='system' where id=1 and not halted; end if;
end $$;
alter function public.ist_day(timestamptz) set search_path = '';

-- ---------- permissions (run last) ----------
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.login(text,text), public.logout(text), public.system_status(text), public.report_error(text,text,text,jsonb), public.resume_system(text),
  public.staff_add(text,text,text,text), public.staff_remove(text,text), public.staff_set_password(text,text,text), public.change_password(text,text,text), public.staff_list(text),
  public.menu_list(text), public.menu_add(text,text,numeric), public.menu_update(text,int,numeric,boolean),
  public.bill_create(text,jsonb,text,numeric,text,uuid,timestamptz), public.bill_collect(text,bigint,numeric,text), public.dues_list(text), public.bills_range(text,date,date),
  public.purchase_add(text,numeric,text), public.purchase_remove(text,bigint), public.purchases_range(text,date,date), public.summary(text,date), public.logs_list(text,int),
  public.archive_list(text), public.archive_clear(text,date) to anon;
grant execute on function public.backup_days(text), public.backup_day(text,date), public.backup_mark(text,date,int,int), public.backup_fail(text,text,boolean) to anon;
revoke all on all tables in schema public from public;
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
