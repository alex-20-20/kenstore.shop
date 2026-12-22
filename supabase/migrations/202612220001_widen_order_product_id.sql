-- Product IDs can be 13-digit timestamps. Keep order IDs in bigint too.
-- Preserve the existing row-level security policies while changing the column type.
do $migration$
declare
  saved_policies jsonb;
  policy_row record;
  role_list text;
  create_sql text;
begin
  select jsonb_agg(to_jsonb(policy))
    into saved_policies
    from pg_policies as policy
   where schemaname = 'public'
     and tablename = 'orders';

  for policy_row in
    select *
      from jsonb_to_recordset(coalesce(saved_policies, '[]'::jsonb)) as policy(
        policyname text,
        permissive text,
        roles name[],
        cmd text,
        qual text,
        with_check text
      )
  loop
    execute format('drop policy %I on public.orders', policy_row.policyname);
  end loop;

  alter table public.orders
    alter column pid type bigint using pid::bigint;

  for policy_row in
    select *
      from jsonb_to_recordset(coalesce(saved_policies, '[]'::jsonb)) as policy(
        policyname text,
        permissive text,
        roles name[],
        cmd text,
        qual text,
        with_check text
      )
  loop
    select string_agg(quote_ident(role_name), ', ')
      into role_list
      from unnest(policy_row.roles) as roles(role_name);

    create_sql := format(
      'create policy %I on public.orders as %s for %s to %s',
      policy_row.policyname,
      policy_row.permissive,
      policy_row.cmd,
      role_list
    );

    if policy_row.qual is not null then
      create_sql := create_sql || format(' using (%s)', policy_row.qual);
    end if;

    if policy_row.with_check is not null then
      create_sql := create_sql || format(' with check (%s)', policy_row.with_check);
    end if;

    execute create_sql;
  end loop;
end
$migration$;
