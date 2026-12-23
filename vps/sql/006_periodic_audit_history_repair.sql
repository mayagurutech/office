-- Office OS (VPS) — Periodic Audits: link older history rows to their area and month, so the
-- month drawer shows them. Text, person and time of every update are kept.
-- Safe to run again.

begin;

-- Remarks copied from the old checklist: "Q1, Bank Statement in Tally: suspense pending".
update public.periodic_audit_log l
   set area = i ->> 'section',
       month = case left(l.note, 1) when 'Q' then substr(split_part(l.note, ',', 1), 2)::int * 3
                                    when 'H' then substr(split_part(l.note, ',', 1), 2)::int * 6
                                    else (substr(split_part(l.note, ',', 1), 2)::int + 8) % 12 + 1 end,
       remark = substr(l.note, length(split_part(l.note, ',', 1) || ', ' || (i ->> 'item') || ': ') + 1),
       note = (i ->> 'section') || ': ' || split_part(l.note, ',', 1) || ' remark, ' || (i ->> 'item')
  from public.periodic_audit_engagements e
  join public.periodic_audit_templates t on t.id = e.template_id,
       jsonb_array_elements(t.items) i
 where e.id = l.engagement_id and l.area is null and l.remark is null
   and l.note ~ '^(Q[1-4]|H[12]|M(0[1-9]|1[0-2])), '
   and starts_with(substr(l.note, length(split_part(l.note, ',', 1)) + 3), (i ->> 'item') || ': ');

-- "Bank: ..." and "Undone: Bank: ..." belong to Bank.
update public.periodic_audit_log l
   set area = a.area
  from public.periodic_audit_areas a
 where l.area is null and a.engagement_id = l.engagement_id
   and starts_with(regexp_replace(l.note, '^(Undone: )+', ''), a.area || ':');

-- "done till Apr" is about April.
update public.periodic_audit_log l
   set month = m.n
  from unnest(array['Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec','Jan','Feb','Mar']) with ordinality m(name, n)
 where l.month is null and l.area is not null and l.note ~ (': done till ' || m.name || '$');

commit;
