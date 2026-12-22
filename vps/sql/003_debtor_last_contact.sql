-- Office OS (VPS) — latest follow-up per debtor ledger, for the Debtors page's
-- "Last contacted by" column. Before this the page downloaded every follow_up_logs row.
-- security_invoker: the view runs with the caller's rights, so the tables' RLS
-- (staff access + 2FA) still applies. Changes no data. Safe to run again.

create or replace view public.debtor_last_contact
with (security_invoker = true) as
select distinct on (f.ledger_id)
       f.ledger_id,
       f.user_id,
       f.timestamp,
       u.name as user_name
from public.follow_up_logs f
left join public.users u on u.id = f.user_id
where f.ledger_id is not null
order by f.ledger_id, f.timestamp desc, f.log_id desc;

grant select on public.debtor_last_contact to anon, authenticated, service_role;

notify pgrst, 'reload schema';
