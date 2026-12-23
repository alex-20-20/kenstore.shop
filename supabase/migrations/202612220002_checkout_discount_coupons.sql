begin;

create table if not exists public.ken_coupons (
  code text primary key check (code=upper(btrim(code)) and code ~ '^[A-Z0-9][A-Z0-9_%-]{2,31}$'),
  discount_type text not null check (discount_type in ('percent','fixed')),
  discount_value numeric(8,2) not null check (discount_value>0 and (discount_type<>'percent' or discount_value<100)),
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at>starts_at),
  active boolean not null default true,
  created_at timestamptz not null default clock_timestamp()
);
alter table public.ken_coupons enable row level security;
revoke all on public.ken_coupons from public,anon,authenticated;
grant select,insert,update,delete on public.ken_coupons to authenticated;
create policy ken_coupons_admin on public.ken_coupons for all to authenticated
  using ((select auth.jwt()->'app_metadata'->'kenstore_admin')='true'::jsonb)
  with check ((select auth.jwt()->'app_metadata'->'kenstore_admin')='true'::jsonb);

alter table public.ken_checkout_holds
  add column if not exists coupon_base_price numeric(12,2),
  add column if not exists coupon_discount numeric(12,2) not null default 0,
  add column if not exists coupon_code text;
alter table public.orders
  add column if not exists original_price numeric(12,2),
  add column if not exists discount_amount numeric(12,2) not null default 0,
  add column if not exists coupon_code text;
update public.orders set original_price=price where original_price is null;

create or replace function public.ken_apply_checkout_coupon(p_hold_id uuid,p_guest_token uuid,p_code text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  customer uuid := auth.uid();
  hold public.ken_checkout_holds%rowtype;
  coupon public.ken_coupons%rowtype;
  instant timestamptz := clock_timestamp();
  base numeric(12,2);
  discount numeric(12,2);
  final_price numeric(12,2);
  normalized text := upper(btrim(coalesce(p_code,'')));
begin
  if (p_guest_token is null and customer is null) then raise exception 'KEN_GUEST_TOKEN_REQUIRED'; end if;
  select h.* into hold from public.ken_checkout_holds h
    where h.id=p_hold_id and h.customer_id is not distinct from customer and h.guest_token is not distinct from p_guest_token
    for update;
  if not found then raise exception 'KEN_RESERVATION_MISSING'; end if;
  if hold.order_id is not null or hold.released or hold.expires_at<=instant then raise exception 'KEN_RESERVATION_EXPIRED'; end if;
  base:=round(coalesce(hold.coupon_base_price,hold.price),2);
  if normalized='' then
    update public.ken_checkout_holds set price=base,coupon_base_price=null,coupon_discount=0,coupon_code=null where id=hold.id;
    return jsonb_build_object('code',null,'discount',0,'base_price',base,'final_price',base);
  end if;
  select c.* into coupon from public.ken_coupons c
    where c.code=normalized and c.active and c.starts_at<=instant and c.ends_at>instant;
  if not found then raise exception 'KEN_COUPON_INVALID'; end if;
  if base<=0 then raise exception 'KEN_COUPON_NOT_APPLICABLE'; end if;
  if coupon.discount_type='percent' then
    discount:=least(base-.01,round(base*coupon.discount_value/100,2));
  else
    discount:=least(base-.01,coupon.discount_value);
  end if;
  final_price:=round(base-discount,2);
  update public.ken_checkout_holds set price=final_price,coupon_base_price=base,
    coupon_discount=discount,coupon_code=coupon.code where id=hold.id;
  return jsonb_build_object('code',coupon.code,'discount',discount,'base_price',base,
    'final_price',final_price,'discount_type',coupon.discount_type,'discount_value',coupon.discount_value,
    'ends_at',coupon.ends_at);
end
$$;
revoke all on function public.ken_apply_checkout_coupon(uuid,uuid,text) from public;
grant execute on function public.ken_apply_checkout_coupon(uuid,uuid,text) to anon,authenticated;

create or replace function public.ken_reserve_product_plan(product bigint,selected_plan text,guest_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  customer uuid := auth.uid();
  request_token alias for $3;
  catalog public.store_catalog%rowtype;
  item jsonb;
  plan jsonb;
  snapshot jsonb;
  quoted_price numeric;
  first_plan boolean;
  hold public.ken_checkout_holds%rowtype;
  instant timestamptz;
  stock integer;
begin
  if request_token is null and customer is null then raise exception 'KEN_GUEST_TOKEN_REQUIRED'; end if;
  select * into catalog from public.store_catalog where id=1 for update;
  instant:=clock_timestamp();
  select value into item from jsonb_array_elements(catalog.products) where value->>'id'=product::text;
  if item is null or item->>'paused'='true' or coalesce(catalog.site->>'maint','')<>''
    or not exists (
      select 1 from jsonb_array_elements(
        jsonb_build_array(jsonb_build_object('category',item->>'c','subs',
          case when jsonb_typeof(item->'subcategories')='array' and item->'subcategories'<>'[]'::jsonb then item->'subcategories'
          else jsonb_build_array(coalesce(item->>'s','')) end))
        || case when jsonb_typeof(item->'extraCategories')='array' then item->'extraCategories' else '[]'::jsonb end
      ) placement
      cross join lateral jsonb_array_elements(case when jsonb_typeof(placement->'subs')='array' and placement->'subs'<>'[]'::jsonb
        then placement->'subs' else jsonb_build_array(''::text) end) as member(value)
      where not exists (
        select 1 from jsonb_array_elements(case when jsonb_typeof(catalog.site->'hiddenCatalog')='array'
          then catalog.site->'hiddenCatalog' else '[]'::jsonb end) as hidden(value)
        where hidden.value=jsonb_build_array(placement->>'category')
           or hidden.value=jsonb_build_array(to_jsonb(placement->>'category'),member.value)
      )
    ) then raise exception 'KEN_UNAVAILABLE'; end if;
  if jsonb_typeof(item->'plans')='array' and jsonb_array_length(item->'plans')>0 then
    select value,(ordinality=1) into plan,first_plan
      from jsonb_array_elements(item->'plans') with ordinality where value->>'id'=selected_plan limit 1;
    if plan is null then raise exception 'KEN_PLAN_UNAVAILABLE'; end if;
    quoted_price:=(plan->>'price')::numeric;
    if quoted_price<=0 then raise exception 'KEN_PLAN_UNAVAILABLE'; end if;
    if first_plan then quoted_price:=public.ken_effective_price(item||jsonb_build_object('p',quoted_price),instant); end if;
    snapshot:=public.ken_checkout_snapshot(item)||jsonb_build_object('planName',plan->>'name','accessDuration',plan->'duration');
  else
    if selected_plan is not null then raise exception 'KEN_PLAN_UNAVAILABLE'; end if;
    quoted_price:=public.ken_effective_price(item,instant);
    snapshot:=public.ken_checkout_snapshot(item);
  end if;
  stock:=(item->>'st')::integer;
  select h.* into hold from public.ken_checkout_holds h
    where h.product_id=product and h.customer_id is not distinct from customer and h.guest_token is not distinct from request_token
      and h.plan_key is not distinct from selected_plan and h.expires_at>instant and h.order_id is null and not h.released limit 1;
  if stock is not null and stock<=public.ken_checkout_available(product,hold.id) then raise exception 'KEN_OUT_OF_STOCK'; end if;
  if hold.id is null then
    insert into public.ken_checkout_holds(customer_id,guest_token,product_id,price,expires_at,product_snapshot,plan_key)
      values(customer,request_token,product,quoted_price,instant+interval '15 minutes',snapshot,selected_plan) returning * into hold;
  end if;
  return jsonb_build_object('id',hold.id,'price',hold.price,'expires_at',hold.expires_at,'server_time',instant,
    'product',hold.product_snapshot,'coupon_code',hold.coupon_code,'coupon_discount',hold.coupon_discount,
    'coupon_base_price',hold.coupon_base_price,
    'coupon_type',(select c.discount_type from public.ken_coupons c where c.code=hold.coupon_code),
    'coupon_value',(select c.discount_value from public.ken_coupons c where c.code=hold.coupon_code));
end
$$;
revoke all on function public.ken_reserve_product_plan(bigint,text,uuid) from public;
grant execute on function public.ken_reserve_product_plan(bigint,text,uuid) to anon,authenticated;

create or replace function public.ken_submit_checkout(hold_id uuid,order_ref text,customer_name text,phone text,
  delivery_data text,delivery_label text,allow_late boolean,guest_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  customer uuid:=auth.uid();
  request_token alias for $8;
  catalog public.store_catalog%rowtype;
  item jsonb;
  snapshot jsonb;
  hold public.ken_checkout_holds%rowtype;
  saved public.orders%rowtype;
  instant timestamptz;
  late boolean;
  stock integer;
begin
  if (request_token is null and customer is null) or order_ref is null or order_ref !~ '^KEN-[A-F0-9]{12}$'
    or (phone is not null and phone !~ '^519[0-9]{8}$')
    or coalesce(char_length(btrim(customer_name)),0) not between 1 and 200
    or char_length(coalesce(delivery_data,''))>500 or char_length(coalesce(delivery_label,''))>150 then
    raise exception 'KEN_INVALID_ORDER';
  end if;
  select * into catalog from public.store_catalog where id=1 for update;
  select h.* into hold from public.ken_checkout_holds h
    where h.id=hold_id and h.customer_id is not distinct from customer and h.guest_token is not distinct from request_token for update;
  if not found then raise exception 'KEN_RESERVATION_MISSING'; end if;
  if hold.order_id is not null then select * into saved from public.orders where id=hold.order_id; return to_jsonb(saved); end if;
  instant:=clock_timestamp();
  select value into item from jsonb_array_elements(catalog.products) where value->>'id'=hold.product_id::text;
  snapshot:=coalesce(hold.product_snapshot,public.ken_checkout_snapshot(item));
  late:=hold.expires_at<=instant or item is null;
  if hold.released or (late and (hold.price=0 or not coalesce(allow_late,false))) then raise exception 'KEN_RESERVATION_EXPIRED'; end if;
  if snapshot is null then raise exception 'KEN_UNAVAILABLE'; end if;
  if hold.price=0 and exists(select 1 from public.orders o where o.pid=hold.product_id and o.status<>'rechazado'
    and ((customer is not null and o.customer_id=customer) or (hold.guest_token is not null and o.checkout_guest_token=hold.guest_token))) then
    raise exception 'KEN_GIFT_ALREADY_CLAIMED';
  end if;
  stock:=(item->>'st')::integer;
  if not late and stock is not null and stock<=public.ken_checkout_available(hold.product_id,hold.id) then
    if hold.price>0 and coalesce(allow_late,false) then late:=true; else raise exception 'KEN_OUT_OF_STOCK'; end if;
  end if;
  insert into public.orders(id,pid,pn,cat,sub,price,extra,extra_label,wa,voucher,name,email,date,status,reason,
    customer_id,late_checkout,access_duration,plan_name,checkout_guest_token,original_price,discount_amount,coupon_code)
  values(order_ref,hold.product_id,snapshot->>'n',snapshot->>'c',snapshot->>'s',hold.price,btrim(delivery_data),delivery_label,
    phone,'',btrim(customer_name),auth.jwt()->>'email',instant,'pendiente','',customer,late,
    coalesce(snapshot->'accessDuration','null'::jsonb),snapshot->>'planName',request_token,
    coalesce(hold.coupon_base_price,hold.price),coalesce(hold.coupon_discount,0),hold.coupon_code) returning * into saved;
  update public.ken_checkout_holds set order_id=saved.id,released=late,
    expires_at=case when late then expires_at else instant+interval '2 hours' end where id=hold.id;
  return to_jsonb(saved);
end
$$;
revoke all on function public.ken_submit_checkout(uuid,text,text,text,text,text,boolean,uuid) from public;
grant execute on function public.ken_submit_checkout(uuid,text,text,text,text,text,boolean,uuid) to anon,authenticated;

commit;
