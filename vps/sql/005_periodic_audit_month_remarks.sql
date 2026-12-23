-- Office OS (VPS) — Periodic Audits: remarks written in the month drawer.
-- The log remembers which area and month an update is about, and the remark itself.
-- Only adds columns. Safe to run again.

begin;

alter table public.periodic_audit_log
    add column if not exists area text,
    add column if not exists month smallint check (month between 1 and 12),
    add column if not exists remark text;

-- Updates logged before this change start with the area name ("Bank: done till Jun").
update public.periodic_audit_log l
   set area = a.area
  from public.periodic_audit_areas a
 where l.area is null and a.engagement_id = l.engagement_id and starts_with(l.note, a.area || ':');

commit;

notify pgrst, 'reload schema';
