-- CSL Reading Coach, version 2: run once in Supabase > SQL Editor, after setup.sql.
-- Adds one row per reading session, teacher class settings (question language,
-- question count, text length, study dates), question exclusions by the teacher,
-- and the student's choice about saving chatbot conversations. Nothing is deleted.

-- ---------- class settings and chat consent ----------
alter table public.classes add column if not exists settings jsonb not null default '{}'::jsonb;
do $$ begin
  alter table public.classes add constraint classes_settings_size check (pg_column_size(settings) < 20000);
exception when duplicate_object then null; end $$;

alter table public.profiles add column if not exists chat_consent boolean not null default false;
alter table public.profiles add column if not exists consent_at timestamptz;

grant update (name, settings) on public.classes to authenticated;
grant update (display_name, chat_consent, consent_at) on public.profiles to authenticated;

-- ---------- reading sessions: one row each ----------
create table if not exists public.sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  class_id uuid references public.classes(id) on delete set null,
  status text not null default 'reading' check (status in ('reading','questions','submitted','complete')),
  level int check (level between 1 and 11),
  data jsonb not null default '{}'::jsonb check (pg_column_size(data) < 300000),
  started_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists sessions_user_idx on public.sessions (user_id, started_at);

create or replace function public.session_owner(sid uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select user_id from sessions where id = sid;
$$;

-- ---------- teacher marks on single questions (exclude from or include in the score) ----------
create table if not exists public.question_flags (
  session_id uuid not null references public.sessions(id) on delete cascade,
  qi int not null check (qi between 0 and 30),
  excluded boolean not null default true,
  note text not null default '' check (char_length(note) <= 300),
  teacher_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (session_id, qi)
);

alter table public.sessions enable row level security;
alter table public.question_flags enable row level security;

-- sessions: students read and write their own; the teacher reads their students' sessions
drop policy if exists ses_read on public.sessions;
create policy ses_read on public.sessions for select to authenticated
  using (user_id = auth.uid() or public.teaches_student(user_id));
drop policy if exists ses_insert on public.sessions;
create policy ses_insert on public.sessions for insert to authenticated
  with check (user_id = auth.uid());
drop policy if exists ses_update on public.sessions;
create policy ses_update on public.sessions for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- question flags: the student sees marks on their own sessions; the teacher writes them
drop policy if exists qf_read on public.question_flags;
create policy qf_read on public.question_flags for select to authenticated
  using (public.session_owner(session_id) = auth.uid() or public.teaches_student(public.session_owner(session_id)));
drop policy if exists qf_write on public.question_flags;
create policy qf_write on public.question_flags for all to authenticated
  using (public.teaches_student(public.session_owner(session_id)))
  with check (public.teaches_student(public.session_owner(session_id)) and teacher_id = auth.uid());

-- texts: the teacher can also read texts written for their students
drop policy if exists texts_read on public.texts;
create policy texts_read on public.texts for select to authenticated
  using (created_by is null or created_by = auth.uid() or public.teaches_student(created_by));

grant select, insert, update on public.sessions to authenticated;
grant select, insert, update, delete on public.question_flags to authenticated;
grant all on public.sessions, public.question_flags to service_role;
revoke all on function public.session_owner(uuid) from public, anon;
grant execute on function public.session_owner(uuid) to authenticated;
