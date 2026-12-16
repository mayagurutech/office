-- Office OS (VPS) — indexes for the filters and sort orders the app uses most.
-- Indexes only speed up lookups; they do not change any data. Safe to run again.

-- task_logs (largest table): history per client/user, newest first; date-range reports.
create index if not exists task_logs_ts_log_idx       on public.task_logs (timestamp desc, log_id desc);
create index if not exists task_logs_client_ts_idx    on public.task_logs (client_id, timestamp desc);
create index if not exists task_logs_user_ts_idx      on public.task_logs (user_id, timestamp desc);
create index if not exists task_logs_task_idx         on public.task_logs (task_id);

-- tasks: open tasks, tasks per client / service.
create index if not exists tasks_client_idx           on public.tasks (client_id);
create index if not exists tasks_status_idx           on public.tasks (status);
create index if not exists tasks_service_idx          on public.tasks (service_id);

-- task_history: per client / user / type, by date.
create index if not exists task_history_client_ts_idx on public.task_history (client_id, timestamp desc);
create index if not exists task_history_user_ts_idx   on public.task_history (user_id, timestamp desc);
create index if not exists task_history_type_ts_idx   on public.task_history (task_type, timestamp desc);

-- recovery: payments and follow-ups per ledger.
create index if not exists payments_ledger_idx        on public.payments (ledger_id, payment_date);
create index if not exists follow_up_logs_ledger_idx  on public.follow_up_logs (ledger_id, timestamp desc);
create index if not exists follow_up_logs_ts_idx      on public.follow_up_logs (timestamp desc);

analyze public.task_logs, public.tasks, public.task_history, public.payments, public.follow_up_logs;
