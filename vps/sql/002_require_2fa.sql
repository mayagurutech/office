-- Office OS (VPS) — every staff session must have passed the authenticator-app code (aal2)
-- before it can read or change any table. This is an extra RESTRICTIVE policy: it is combined
-- with AND with the existing "staff full access" policies, so it can only narrow access.
-- The server functions use the service role, which bypasses RLS (login keeps working).
-- Changes no data. Safe to run again.

do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "Office OS requires 2FA" on public.%I', t);
    execute format(
      'create policy "Office OS requires 2FA" on public.%I as restrictive for all to anon, authenticated '
      || 'using ((select auth.jwt() ->> ''aal'') = ''aal2'') '
      || 'with check ((select auth.jwt() ->> ''aal'') = ''aal2'')', t);
  end loop;
end $$;
