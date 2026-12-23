-- Office OS (VPS) — Periodic Audits as ongoing work: each area (Bank, Sales, GST ...) is
-- "done till" a month, instead of a checklist per quarter.
-- Months are numbered inside the financial year: 0 = nothing done, 1 = April ... 12 = March.
--
-- Adds new tables and columns and converts existing progress once per audit. The old tables
-- (periodic_audit_periods, periodic_audit_item_status) are only read, never changed.
-- Safe to run again.

begin;

-- ------------------------------------------------------------------ tables
alter table public.periodic_audit_engagements
    add column if not exists reviewed_till smallint not null default 0 check (reviewed_till between 0 and 12),
    add column if not exists reviewed_by uuid references public.users(id) on delete set null,
    add column if not exists reviewed_at timestamptz,
    add column if not exists reported_till smallint not null default 0 check (reported_till between 0 and 12),
    add column if not exists reminded_at timestamptz,
    add column if not exists once_done jsonb not null default '{}'::jsonb,   -- { "<item id>": true }
    add column if not exists converted_at timestamptz;                       -- set once old progress is copied

create table if not exists public.periodic_audit_areas (
    engagement_id uuid not null references public.periodic_audit_engagements(id) on delete cascade,
    area text not null,
    done_till smallint not null default 0 check (done_till between 0 and 12),
    not_needed boolean not null default false,
    asked_at timestamptz,            -- set while we wait for the client
    ask_text text,                   -- null = text worked out from the months left
    received_at timestamptz,         -- client data came in, not checked yet
    updated_by uuid references public.users(id) on delete set null,
    updated_at timestamptz not null default now(),
    primary key (engagement_id, area)
);

create table if not exists public.periodic_audit_queries (
    id uuid primary key default gen_random_uuid(),
    engagement_id uuid not null references public.periodic_audit_engagements(id) on delete cascade,
    area text not null,
    month smallint not null check (month between 1 and 12),
    question text not null default '',
    created_by uuid references public.users(id) on delete set null,
    created_at timestamptz not null default now(),
    answered_at timestamptz
);
create index if not exists periodic_audit_queries_eng_idx on public.periodic_audit_queries (engagement_id);

create table if not exists public.periodic_audit_log (
    id bigint generated always as identity primary key,
    engagement_id uuid not null references public.periodic_audit_engagements(id) on delete cascade,
    user_id uuid references public.users(id) on delete set null,
    note text not null,
    created_at timestamptz not null default now()
);
create index if not exists periodic_audit_log_eng_idx on public.periodic_audit_log (engagement_id, created_at desc);

-- ------------------------------------------------------------------ access: staff only, with 2FA
do $$
declare t text;
begin
    foreach t in array array['periodic_audit_areas', 'periodic_audit_queries', 'periodic_audit_log'] loop
        execute format('alter table public.%I enable row level security', t);
        execute format('drop policy if exists "Office OS staff full access" on public.%I', t);
        execute format(
            'create policy "Office OS staff full access" on public.%I for all to authenticated
                 using (((select auth.jwt()) -> ''app_metadata'' ->> ''app_user_id'') is not null)
                 with check (((select auth.jwt()) -> ''app_metadata'' ->> ''app_user_id'') is not null)', t);
        execute format('drop policy if exists "Office OS requires 2FA" on public.%I', t);
        execute format(
            'create policy "Office OS requires 2FA" on public.%I as restrictive for all to anon, authenticated
                 using ((select auth.jwt() ->> ''aal'') = ''aal2'')
                 with check ((select auth.jwt() ->> ''aal'') = ''aal2'')', t);
        execute format('grant select, insert, update, delete on public.%I to authenticated, service_role', t);
    end loop;
end $$;

-- ------------------------------------------------------------------ rules kept by the database
-- Only an admin can move "reviewed till" forward.
create or replace function public.periodic_audit_guard_review() returns trigger
language plpgsql security definer set search_path = '' as $$
declare uid text := (select auth.jwt()) -> 'app_metadata' ->> 'app_user_id';
begin
    if new.reviewed_till > old.reviewed_till and uid is not null
       and not exists (select 1 from public.users u
                       where u.id::text = uid and (u.role = 'Admin' or u.name = 'Mayank')) then
        raise exception 'Only an admin can sign off a periodic audit';
    end if;
    return new;
end $$;
drop trigger if exists periodic_audit_guard_review on public.periodic_audit_engagements;
create trigger periodic_audit_guard_review before update of reviewed_till on public.periodic_audit_engagements
    for each row execute function public.periodic_audit_guard_review();

-- Work moved back after a review has to be reviewed (and reported) again.
create or replace function public.periodic_audit_step_back() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
    if not new.not_needed and (new.done_till < old.done_till or old.not_needed) then
        update public.periodic_audit_engagements e
           set reviewed_till = least(e.reviewed_till, x.cap),
               reported_till = least(e.reported_till, x.cap)
          from (select g.id, (new.done_till / s.step) * s.step as cap
                  from public.periodic_audit_engagements g,
                       lateral (select case g.frequency when 'monthly' then 1 when 'half_yearly' then 6 else 3 end as step) s
                 where g.id = new.engagement_id) x
         where e.id = x.id and (e.reviewed_till > x.cap or e.reported_till > x.cap);
    end if;
    return null;
end $$;
drop trigger if exists periodic_audit_step_back on public.periodic_audit_areas;
create trigger periodic_audit_step_back after update on public.periodic_audit_areas
    for each row execute function public.periodic_audit_step_back();

-- ------------------------------------------------------------------ checklist: give each point an area
-- Only points without a section are touched; ids stay the same.
update public.periodic_audit_templates t
   set items = (
        select jsonb_agg(
            case when coalesce(trim(i ->> 'section'), '') <> '' then i
            else i || jsonb_build_object('section', case
                when i ->> 'item' ~* 'opening bal'                          then 'Once a year'
                when i ->> 'item' ~* '^send .*(party|client)'               then 'Report'
                when i ->> 'item' ~* 'bank'                                 then 'Bank'
                when i ->> 'item' ~* 'sales'                                then 'Sales'
                when i ->> 'item' ~* 'purchase'                             then 'Purchase'
                when i ->> 'item' ~* '\mtds\M'                              then 'TDS'
                when i ->> 'item' ~* '\mgst'                                then 'GST'
                when i ->> 'item' ~* 'expense|suspense|voucher|cash'        then 'Expenses'
                when i ->> 'item' ~* 'salary|payroll|esic|\mpf\M'           then 'Payroll'
                else 'Final books' end) end
            order by n)
        from jsonb_array_elements(t.items) with ordinality x(i, n)),
       updated_at = now()
 where exists (select 1 from jsonb_array_elements(t.items) i where coalesce(trim(i ->> 'section'), '') = '');

-- ------------------------------------------------------------------ copy existing progress, once per audit
create temporary table pa_new on commit drop as
    select e.id, e.template_id,
           case e.frequency when 'monthly' then 1 when 'half_yearly' then 6 else 3 end as step
      from public.periodic_audit_engagements e
     where e.converted_at is null;

create temporary table pa_items on commit drop as
    select t.id as template_id, i ->> 'id' as item_id, i ->> 'item' as item, trim(i ->> 'section') as area
      from public.periodic_audit_templates t, jsonb_array_elements(t.items) i;

-- Last month of an old period key: M04 -> 1, Q1 -> 3, H1 -> 6.
create or replace function pg_temp.pa_month(p text) returns int language sql immutable as $$
    select case left(p, 1) when 'Q' then substr(p, 2)::int * 3
                           when 'H' then substr(p, 2)::int * 6
                           else (substr(p, 2)::int + 8) % 12 + 1 end $$;

-- An area is done till the last period before the first one with any point still open.
insert into public.periodic_audit_areas (engagement_id, area, done_till, updated_by, updated_at)
select n.id, a.area,
       coalesce((select min(m) - n.step
                   from generate_series(n.step, 12, n.step) m
                  where exists (select 1 from pa_items i
                                 where i.template_id = n.template_id and i.area = a.area
                                   and not exists (select 1 from public.periodic_audit_item_status s
                                                    where s.engagement_id = n.id and s.item_id = i.item_id
                                                      and pg_temp.pa_month(s.period) = m
                                                      and s.status in ('Done', 'N/A')))), 12),
       l.updated_by, coalesce(l.updated_at, now())
  from pa_new n
  join (select distinct template_id, area from pa_items) a
    on a.template_id = n.template_id and a.area not in ('Once a year', 'Report')
  left join lateral (select s.updated_by, s.updated_at
                       from public.periodic_audit_item_status s
                       join pa_items i on i.template_id = n.template_id and i.item_id = s.item_id and i.area = a.area
                      where s.engagement_id = n.id
                      order by s.updated_at desc limit 1) l on true
on conflict do nothing;

insert into public.periodic_audit_queries (engagement_id, area, month, question, created_by, created_at)
select n.id, i.area, pg_temp.pa_month(s.period), i.item || coalesce(': ' || nullif(trim(s.remark), ''), ''), s.updated_by, s.updated_at
  from pa_new n
  join public.periodic_audit_item_status s on s.engagement_id = n.id and s.status = 'Query'
  join pa_items i on i.template_id = n.template_id and i.item_id = s.item_id and i.area not in ('Once a year', 'Report');

-- Old remarks stay readable in the client's recent updates.
insert into public.periodic_audit_log (engagement_id, user_id, note, created_at)
select n.id, s.updated_by, s.period || ', ' || i.item || ': ' || trim(s.remark), s.updated_at
  from pa_new n
  join public.periodic_audit_item_status s on s.engagement_id = n.id and trim(coalesce(s.remark, '')) <> ''
  join pa_items i on i.template_id = n.template_id and i.item_id = s.item_id
union all
select n.id, p.updated_by, p.period || ' remarks: ' || trim(p.remarks), p.updated_at
  from pa_new n
  join public.periodic_audit_periods p on p.engagement_id = n.id and trim(coalesce(p.remarks, '')) <> '';

update public.periodic_audit_engagements e
   set once_done = coalesce((select jsonb_object_agg(distinct s.item_id, true)
                               from public.periodic_audit_item_status s
                               join pa_items i on i.template_id = n.template_id and i.item_id = s.item_id and i.area = 'Once a year'
                              where s.engagement_id = n.id and s.status in ('Done', 'N/A')), '{}'::jsonb),
       converted_at = now()
  from pa_new n
 where e.id = n.id;

commit;

notify pgrst, 'reload schema';
