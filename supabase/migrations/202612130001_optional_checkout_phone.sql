begin;

-- El comprador llega a Ken Store desde el WhatsApp que abre el checkout; no se le pide escribir su número.
alter table public.orders alter column wa drop not null;
alter table public.orders add column if not exists checkout_guest_token uuid;

create or replace function public.ken_submit_checkout(hold_id uuid, order_ref text, customer_name text, phone text,
  delivery_data text, delivery_label text, allow_late boolean, guest_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  customer uuid := auth.uid();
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
  select * into hold from public.ken_checkout_holds
    where id=hold_id and customer_id is not distinct from customer and guest_token is not distinct from request_token
    for update;
  if not found then raise exception 'KEN_RESERVATION_MISSING'; end if;
  if hold.order_id is not null then
    select * into saved from public.orders where id=hold.order_id;
    return to_jsonb(saved);
  end if;
  instant := clock_timestamp();
  select value into item from jsonb_array_elements(catalog.products) where value->>'id'=hold.product_id::text;
  snapshot:=coalesce(hold.product_snapshot,public.ken_checkout_snapshot(item));
  late := hold.expires_at<=instant or item is null;
  if hold.released or (late and (hold.price=0 or not coalesce(allow_late,false))) then raise exception 'KEN_RESERVATION_EXPIRED'; end if;
  if snapshot is null then raise exception 'KEN_UNAVAILABLE'; end if;
  if hold.price=0 and exists(select 1 from public.orders o where o.pid=hold.product_id and o.status<>'rechazado'
    and ((customer is not null and o.customer_id=customer)
      or (hold.guest_token is not null and o.checkout_guest_token=hold.guest_token))) then
    raise exception 'KEN_GIFT_ALREADY_CLAIMED';
  end if;
  stock := (item->>'st')::integer;
  if not late and stock is not null and stock<=public.ken_checkout_available(hold.product_id,hold.id) then
    if hold.price>0 and coalesce(allow_late,false) then late:=true; else raise exception 'KEN_OUT_OF_STOCK'; end if;
  end if;
  insert into public.orders(id,pid,pn,cat,sub,price,extra,extra_label,wa,voucher,name,email,date,status,reason,
    customer_id,late_checkout,access_duration,plan_name,checkout_guest_token)
  values(order_ref,hold.product_id,snapshot->>'n',snapshot->>'c',snapshot->>'s',hold.price,btrim(delivery_data),delivery_label,
    phone,'',btrim(customer_name),auth.jwt()->>'email',instant,'pendiente','',customer,late,
    coalesce(snapshot->'accessDuration','null'::jsonb),snapshot->>'planName',request_token)
  returning * into saved;
  update public.ken_checkout_holds set order_id=saved.id,released=late,
    expires_at=case when late then expires_at else instant+interval '2 hours' end where id=hold.id;
  return to_jsonb(saved);
end
$$;

revoke all on function public.ken_submit_checkout(uuid,text,text,text,text,text,boolean,uuid) from public;
grant execute on function public.ken_submit_checkout(uuid,text,text,text,text,text,boolean,uuid) to anon, authenticated;

commit;
