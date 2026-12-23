begin;

alter table public.ken_coupons drop constraint if exists ken_coupons_code_check;
alter table public.ken_coupons add constraint ken_coupons_code_check
  check (code=upper(btrim(code)) and code ~ '^[A-Z0-9][A-Z0-9_%-]{2,31}$');

commit;
