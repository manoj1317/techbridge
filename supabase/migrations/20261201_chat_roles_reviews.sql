-- TechBridge messaging, multi-role accounts, consultation requests and verified reviews.
-- Apply in Supabase SQL Editor after the existing supabase/schema.sql.
create extension if not exists pgcrypto;

-- Keep the signup-selected role as the default, while allowing additional approved roles.
alter table public.profiles add column if not exists country text;
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('student','adviser','jobseeker','employer','community'));

create table if not exists public.user_roles (
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('student','adviser','jobseeker','employer','community')),
  status text not null default 'active' check (status in ('active','pending','rejected','suspended')),
  is_default boolean not null default false,
  granted_at timestamptz not null default now(),
  primary key (user_id, role)
);
alter table public.user_roles enable row level security;
drop policy if exists "Users read own roles" on public.user_roles;
create policy "Users read own roles" on public.user_roles for select to authenticated using (auth.uid() = user_id);
drop policy if exists "Users request roles" on public.user_roles;
create policy "Users request roles" on public.user_roles for insert to authenticated with check (auth.uid() = user_id and role <> 'adviser' and status = 'pending' and is_default = false);
-- Role grants/approvals are intentionally reserved for trusted server-side admin operations.

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
declare user_role text;
declare preferred text;
begin
  user_role := coalesce(new.raw_user_meta_data->>'role','student');
  if user_role not in ('student','adviser','jobseeker','employer','community') then user_role := 'student'; end if;
  preferred := coalesce(new.raw_user_meta_data->>'preferred_language','en');
  if preferred not in ('en','te','hi','ml') then preferred := 'en'; end if;
  insert into public.profiles (id,full_name,role,preferred_language,education_level,career_domain,country)
  values (new.id,coalesce(new.raw_user_meta_data->>'full_name',''),user_role,preferred,
    nullif(new.raw_user_meta_data->>'education_level',''),
    nullif(new.raw_user_meta_data->>'career_domain',''),
    nullif(new.raw_user_meta_data->>'country',''))
  on conflict (id) do nothing;
  insert into public.user_roles(user_id,role,status,is_default)
  values (new.id,user_role,case when user_role='adviser' then 'pending' else 'active' end,true)
  on conflict (user_id,role) do nothing;
  if user_role = 'adviser' then
    insert into public.adviser_applications (user_id,full_name,email,domain,experience_years,bio)
    values (new.id,coalesce(new.raw_user_meta_data->>'full_name',''),new.email,
      coalesce(new.raw_user_meta_data->>'career_domain','General'),
      coalesce(nullif(new.raw_user_meta_data->>'experience_years','')::integer,0),
      coalesce(new.raw_user_meta_data->>'bio',''))
    on conflict (user_id) do nothing;
  end if;
  return new;
end;
$$;

create table if not exists public.conversations (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  last_message_at timestamptz not null default now()
);
create table if not exists public.conversation_participants (
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  joined_at timestamptz not null default now(),
  last_read_at timestamptz,
  primary key (conversation_id,user_id)
);
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 5000),
  created_at timestamptz not null default now(),
  edited_at timestamptz,
  deleted_at timestamptz
);
create index if not exists messages_conversation_created_idx on public.messages(conversation_id,created_at);
create index if not exists conversations_last_message_idx on public.conversations(last_message_at desc);

alter table public.conversations enable row level security;
alter table public.conversation_participants enable row level security;
alter table public.messages enable row level security;

drop policy if exists "Participants view their conversations" on public.conversations;
create policy "Participants view their conversations" on public.conversations for select to authenticated
using (exists(select 1 from public.conversation_participants cp where cp.conversation_id=id and cp.user_id=auth.uid()));
drop policy if exists "Users view conversation participants" on public.conversation_participants;
create policy "Users view conversation participants" on public.conversation_participants for select to authenticated
using (exists(select 1 from public.conversation_participants mine where mine.conversation_id=conversation_id and mine.user_id=auth.uid()));
drop policy if exists "Participants read messages" on public.messages;
create policy "Participants read messages" on public.messages for select to authenticated
using (exists(select 1 from public.conversation_participants cp where cp.conversation_id=messages.conversation_id and cp.user_id=auth.uid()));
drop policy if exists "Participants send own messages" on public.messages;
create policy "Participants send own messages" on public.messages for insert to authenticated
with check (sender_id=auth.uid() and exists(select 1 from public.conversation_participants cp where cp.conversation_id=messages.conversation_id and cp.user_id=auth.uid()));
drop policy if exists "Senders edit own messages" on public.messages;
create policy "Senders edit own messages" on public.messages for update to authenticated
using (sender_id=auth.uid()) with check (sender_id=auth.uid());

create or replace function public.start_conversation(other_user_id uuid)
returns uuid language plpgsql security definer set search_path=public
as $$
declare new_conversation_id uuid;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if other_user_id is null or other_user_id=auth.uid() then raise exception 'Choose another user'; end if;
  if not exists(select 1 from auth.users where id=other_user_id) then raise exception 'User not found'; end if;
  select c.id into new_conversation_id
  from public.conversations c
  join public.conversation_participants a on a.conversation_id=c.id and a.user_id=auth.uid()
  join public.conversation_participants b on b.conversation_id=c.id and b.user_id=other_user_id
  where (select count(*) from public.conversation_participants p where p.conversation_id=c.id)=2
  limit 1;
  if new_conversation_id is null then
    insert into public.conversations(created_by) values(auth.uid()) returning id into new_conversation_id;
    insert into public.conversation_participants(conversation_id,user_id)
    values(new_conversation_id,auth.uid()),(new_conversation_id,other_user_id);
  end if;
  return new_conversation_id;
end;
$$;
revoke all on function public.start_conversation(uuid) from public;
grant execute on function public.start_conversation(uuid) to authenticated;

create or replace function public.touch_conversation_on_message()
returns trigger language plpgsql security definer set search_path=public
as $$
begin
  update public.conversations set last_message_at=new.created_at where id=new.conversation_id;
  return new;
end;
$$;
drop trigger if exists touch_conversation_after_message on public.messages;
create trigger touch_conversation_after_message after insert on public.messages
for each row execute function public.touch_conversation_on_message();

create table if not exists public.consultation_bookings (
  id uuid primary key default gen_random_uuid(),
  learner_id uuid not null references auth.users(id) on delete cascade,
  adviser_id uuid not null references auth.users(id) on delete cascade,
  conversation_id uuid references public.conversations(id) on delete set null,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  status text not null default 'proposed' check (status in ('proposed','accepted','payment_pending','confirmed','completed','cancelled','declined')),
  meeting_url text,
  calendar_event_id text,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint booking_time_valid check (ends_at>starts_at),
  constraint booking_two_distinct_users check (learner_id<>adviser_id)
);
create index if not exists bookings_learner_date_idx on public.consultation_bookings(learner_id,starts_at);
create index if not exists bookings_adviser_date_idx on public.consultation_bookings(adviser_id,starts_at);
alter table public.consultation_bookings enable row level security;
drop policy if exists "Booking participants read bookings" on public.consultation_bookings;
create policy "Booking participants read bookings" on public.consultation_bookings for select to authenticated
using (auth.uid()=learner_id or auth.uid()=adviser_id);
drop policy if exists "Booking participants propose bookings" on public.consultation_bookings;
create policy "Booking participants propose bookings" on public.consultation_bookings for insert to authenticated
with check (auth.uid()=created_by and (auth.uid()=learner_id or auth.uid()=adviser_id) and status='proposed');
drop policy if exists "Booking participants update bookings" on public.consultation_bookings;
create policy "Booking participants update bookings" on public.consultation_bookings for update to authenticated
using (auth.uid()=learner_id or auth.uid()=adviser_id)
with check (auth.uid()=learner_id or auth.uid()=adviser_id);

create table if not exists public.adviser_reviews (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null unique references public.consultation_bookings(id) on delete cascade,
  learner_id uuid not null references auth.users(id) on delete cascade,
  adviser_id uuid not null references auth.users(id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  review_text text check (review_text is null or char_length(review_text)<=2000),
  moderation_status text not null default 'visible' check (moderation_status in ('visible','reported','hidden')),
  created_at timestamptz not null default now(),
  constraint review_two_distinct_users check (learner_id<>adviser_id)
);
alter table public.adviser_reviews enable row level security;
drop policy if exists "Public can read visible adviser reviews" on public.adviser_reviews;
create policy "Public can read visible adviser reviews" on public.adviser_reviews for select to authenticated
using (moderation_status='visible' or learner_id=auth.uid());
drop policy if exists "Learners review completed bookings" on public.adviser_reviews;
create policy "Learners review completed bookings" on public.adviser_reviews for insert to authenticated
with check (
  learner_id=auth.uid() and exists(
    select 1 from public.consultation_bookings b
    where b.id=booking_id and b.learner_id=auth.uid()
      and b.adviser_id=adviser_reviews.adviser_id and b.status='completed'
  )
);

-- Add message rows to Supabase Realtime if the publication exists.
do $$
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime')
     and not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
end $$;

-- Security-definer membership check avoids recursive RLS lookups between
-- conversations, participants and messages.
create or replace function public.is_conversation_participant(target_conversation_id uuid)
returns boolean language sql stable security definer set search_path=public
as $$
  select exists(
    select 1 from public.conversation_participants cp
    where cp.conversation_id=target_conversation_id and cp.user_id=auth.uid()
  );
$$;
revoke all on function public.is_conversation_participant(uuid) from public;
grant execute on function public.is_conversation_participant(uuid) to authenticated;

drop policy if exists "Participants view their conversations" on public.conversations;
create policy "Participants view their conversations" on public.conversations for select to authenticated
using (public.is_conversation_participant(id));
drop policy if exists "Users view conversation participants" on public.conversation_participants;
create policy "Users view conversation participants" on public.conversation_participants for select to authenticated
using (user_id=auth.uid() or public.is_conversation_participant(conversation_id));
drop policy if exists "Participants read messages" on public.messages;
create policy "Participants read messages" on public.messages for select to authenticated
using (public.is_conversation_participant(conversation_id));
