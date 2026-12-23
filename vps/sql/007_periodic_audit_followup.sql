-- Office OS (VPS) — Periodic Audits: next follow-up date, and only admins can remove an audit.
-- Only adds. Safe to run again.

begin;

alter table public.periodic_audit_engagements
    add column if not exists followup_date date;

create or replace function public.periodic_audit_guard_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
declare uid text := (select auth.jwt()) -> 'app_metadata' ->> 'app_user_id';
begin
    -- Deeper than 1 = the client itself is being deleted, which has its own rules.
    if pg_trigger_depth() = 1 and uid is not null
       and not exists (select 1 from public.users u
                       where u.id::text = uid and (u.role = 'Admin' or u.name = 'Mayank')) then
        raise exception 'Only an admin can remove a client from Periodic Audits';
    end if;
    return old;
end $$;
drop trigger if exists periodic_audit_guard_delete on public.periodic_audit_engagements;
create trigger periodic_audit_guard_delete before delete on public.periodic_audit_engagements
    for each row execute function public.periodic_audit_guard_delete();

commit;

notify pgrst, 'reload schema';
