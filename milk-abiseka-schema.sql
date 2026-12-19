-- MILK ABISEKA DISTRIBUTOR - PostgreSQL schema
-- Jalankan di Supabase SQL Editor pada project BARU.
create extension if not exists pgcrypto;

create type public.app_role as enum ('admin','warehouse','sales','cashier','delivery');
create type public.invoice_status as enum ('draft','confirmed','paid','partial','cancelled');
create type public.delivery_status as enum ('pending','packed','shipped','delivered','failed');

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text,
  role public.app_role not null default 'sales',
  created_at timestamptz not null default now()
);

create or replace function public.current_role()
returns public.app_role language sql stable security definer
set search_path = public
as $$ select role from public.profiles where id = auth.uid() $$;

create or replace function public.has_role(allowed public.app_role[])
returns boolean language sql stable security definer
set search_path = public
as $$ select coalesce(public.current_role() = any(allowed), false) $$;

create table public.products (
  id uuid primary key default gen_random_uuid(),
  sku text not null unique,
  name text not null,
  unit text not null check (unit in ('karton','dus','pak','liter','botol')),
  units_per_pack numeric(14,3) not null default 1 check (units_per_pack > 0),
  stock numeric(14,3) not null default 0 check (stock >= 0),
  min_stock numeric(14,3) not null default 0 check (min_stock >= 0),
  buy_price numeric(14,2) not null default 0 check (buy_price >= 0),
  sell_price numeric(14,2) not null default 0 check (sell_price >= 0),
  wholesale_price numeric(14,2) not null default 0 check (wholesale_price >= 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.customers (
  id uuid primary key default gen_random_uuid(),
  customer_code text unique,
  name text not null,
  phone text,
  address text,
  credit_limit numeric(14,2) not null default 0,
  created_at timestamptz not null default now()
);

create table public.invoices (
  id uuid primary key default gen_random_uuid(),
  invoice_no text not null unique,
  customer_id uuid references public.customers(id),
  invoice_date date not null default current_date,
  due_date date,
  status public.invoice_status not null default 'draft',
  subtotal numeric(14,2) not null default 0,
  discount numeric(14,2) not null default 0,
  total numeric(14,2) not null default 0,
  paid_amount numeric(14,2) not null default 0,
  notes text,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);

create table public.invoice_items (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  product_id uuid not null references public.products(id),
  quantity numeric(14,3) not null check (quantity > 0),
  unit text not null,
  unit_price numeric(14,2) not null check (unit_price >= 0),
  line_total numeric(14,2) generated always as (round(quantity * unit_price,2)) stored
);

create table public.stock_movements (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id),
  movement_type text not null check (movement_type in ('opening','purchase','sale','return','adjustment','transfer')),
  quantity numeric(14,3) not null,
  reference text,
  notes text,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.invoices(id),
  amount numeric(14,2) not null check (amount > 0),
  payment_method text,
  paid_at timestamptz not null default now(),
  created_by uuid references auth.users(id)
);

create table public.deliveries (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null unique references public.invoices(id),
  status public.delivery_status not null default 'pending',
  courier_name text,
  tracking_note text,
  shipped_at timestamptz,
  delivered_at timestamptz,
  updated_at timestamptz not null default now()
);

create or replace function public.make_invoice_no()
returns text language plpgsql
as $$
declare candidate text;
begin
  loop
    candidate := 'INV-' || to_char(current_date,'YYYYMMDD') || '-' ||
      lpad(nextval('public.invoice_number_seq')::text, 4, '0');
    exit when not exists(select 1 from public.invoices where invoice_no = candidate);
  end loop;
  return candidate;
end $$;

create sequence if not exists public.invoice_number_seq start 1;

create or replace function public.set_invoice_no()
returns trigger language plpgsql
as $$ begin
  if new.invoice_no is null or new.invoice_no = '' then new.invoice_no := public.make_invoice_no(); end if;
  return new;
end $$;
create trigger invoices_set_no before insert on public.invoices
for each row execute function public.set_invoice_no();

-- Atomic invoice creation: inserts invoice/items and reduces stock in one transaction.
create or replace function public.create_invoice(
  p_customer_id uuid,
  p_items jsonb,
  p_due_date date default null,
  p_discount numeric default 0,
  p_notes text default null
) returns text
language plpgsql security definer
set search_path = public
as $$
declare
  v_invoice_id uuid;
  v_invoice_no text;
  v_subtotal numeric(14,2) := 0;
  v_item jsonb;
  v_product public.products%rowtype;
  v_qty numeric(14,3);
  v_price numeric(14,2);
  v_total numeric(14,2);
begin
  if not public.has_role(array['admin','sales','cashier']::public.app_role[]) then
    raise exception 'Tidak memiliki hak membuat faktur';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Item faktur wajib diisi';
  end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_product from public.products where id = (v_item->>'product_id')::uuid and is_active for update;
    if not found then raise exception 'Produk tidak ditemukan atau tidak aktif'; end if;
    v_qty := (v_item->>'quantity')::numeric;
    if v_qty <= 0 or v_product.stock < v_qty then raise exception 'Stok tidak mencukupi untuk %', v_product.name; end if;
    v_price := coalesce((v_item->>'unit_price')::numeric, v_product.sell_price);
    if v_price < 0 then raise exception 'Harga tidak valid'; end if;
    v_subtotal := v_subtotal + round(v_qty * v_price,2);
  end loop;
  if p_discount < 0 or p_discount > v_subtotal then raise exception 'Diskon tidak valid'; end if;
  v_total := v_subtotal - p_discount;
  insert into public.invoices(invoice_no,customer_id,due_date,subtotal,discount,total,notes,created_by,status)
  values ('',p_customer_id,p_due_date,v_subtotal,p_discount,v_total,p_notes,auth.uid(),'confirmed')
  returning id, invoice_no into v_invoice_id,v_invoice_no;

  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_product from public.products where id = (v_item->>'product_id')::uuid for update;
    v_qty := (v_item->>'quantity')::numeric;
    v_price := coalesce((v_item->>'unit_price')::numeric, v_product.sell_price);
    insert into public.invoice_items(invoice_id,product_id,quantity,unit,unit_price)
      values(v_invoice_id,v_product.id,v_qty,v_product.unit,v_price);
    update public.products set stock = stock - v_qty, updated_at = now() where id = v_product.id;
    insert into public.stock_movements(product_id,movement_type,quantity,reference,created_by)
      values(v_product.id,'sale',-v_qty,v_invoice_no,auth.uid());
  end loop;
  insert into public.deliveries(invoice_id) values(v_invoice_id);
  return v_invoice_no;
end $$;

-- Profiles are provisioned by an administrator in Supabase Auth + profiles table.
alter table public.profiles enable row level security;
alter table public.products enable row level security;
alter table public.customers enable row level security;
alter table public.invoices enable row level security;
alter table public.invoice_items enable row level security;
alter table public.stock_movements enable row level security;
alter table public.payments enable row level security;
alter table public.deliveries enable row level security;

create policy "profile read self or admin" on public.profiles for select to authenticated
using (id = auth.uid() or public.has_role(array['admin']::public.app_role[]));
create policy "admin manage profiles" on public.profiles for all to authenticated
using (public.has_role(array['admin']::public.app_role[]))
with check (public.has_role(array['admin']::public.app_role[]));

create policy "staff read products" on public.products for select to authenticated using (true);
create policy "admin warehouse manage products" on public.products for all to authenticated
using (public.has_role(array['admin','warehouse']::public.app_role[]))
with check (public.has_role(array['admin','warehouse']::public.app_role[]));

create policy "staff read customers" on public.customers for select to authenticated using (true);
create policy "sales roles manage customers" on public.customers for all to authenticated
using (public.has_role(array['admin','sales','cashier']::public.app_role[]))
with check (public.has_role(array['admin','sales','cashier']::public.app_role[]));

create policy "staff read invoices" on public.invoices for select to authenticated using (true);
create policy "admin sales cashier invoice" on public.invoices for insert to authenticated
with check (public.has_role(array['admin','sales','cashier']::public.app_role[]));
create policy "admin cashier update invoices" on public.invoices for update to authenticated
using (public.has_role(array['admin','cashier']::public.app_role[]))
with check (public.has_role(array['admin','cashier']::public.app_role[]));

create policy "staff read invoice items" on public.invoice_items for select to authenticated using (true);
create policy "staff read stock movement" on public.stock_movements for select to authenticated using (true);
create policy "admin warehouse stock movement" on public.stock_movements for insert to authenticated
with check (public.has_role(array['admin','warehouse']::public.app_role[]));

create policy "staff read payments" on public.payments for select to authenticated using (true);
create policy "admin cashier record payments" on public.payments for insert to authenticated
with check (public.has_role(array['admin','cashier']::public.app_role[]));

create policy "staff read deliveries" on public.deliveries for select to authenticated using (true);
create policy "delivery roles update deliveries" on public.deliveries for update to authenticated
using (public.has_role(array['admin','delivery','warehouse']::public.app_role[]))
with check (public.has_role(array['admin','delivery','warehouse']::public.app_role[]));

grant usage on schema public to authenticated;
grant select, insert, update, delete on public.products, public.customers, public.invoices,
  public.invoice_items, public.stock_movements, public.payments, public.deliveries, public.profiles to authenticated;
grant usage, select on sequence public.invoice_number_seq to authenticated;
grant execute on function public.create_invoice(uuid,jsonb,date,numeric,text) to authenticated;
