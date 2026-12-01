-- TechBridge founding adviser programme: 30 initial places, then a waitlist.
-- Run after 20261201_chat_roles_reviews.sql in the Supabase SQL Editor.
begin;

alter table public.adviser_applications
  drop constraint if exists adviser_applications_status_check;
alter table public.adviser_applications
  add constraint adviser_applications_status_check
  check (status in ('pending','approved','rejected','waitlisted'));

alter table public.adviser_applications
  add column if not exists linkedin_url text,
  add column if not exists is_founder boolean not null default false,
  add column if not exists priority_until timestamptz;

alter table public.user_roles
  drop constraint if exists user_roles_status_check;
alter table public.user_roles
  add constraint user_roles_status_check
  check (status in ('active','pending','rejected','suspended','waitlisted'));

create table if not exists public.adviser_programme_settings (
  id boolean primary key default true check (id),
  founding_limit integer not null default 30 check (founding_limit > 0),
  priority_months integer not null default 6 check (priority_months > 0),
  updated_at timestamptz not null default now()
);
insert into public.adviser_programme_settings(id,founding_limit,priority_months)
values (true,30,6)
on conflict (id) do update set founding_limit=excluded.founding_limit,
  priority_months=excluded.priority_months, updated_at=now();

-- Allocate existing adviser applications by signup date, up to the first 30.
with ranked as (
  select id, user_id, row_number() over(order by created_at,id) as slot
  from public.adviser_applications
  where status <> 'rejected'
), assigned as (
  update public.adviser_applications a
  set status=case when r.slot <= 30 then 'approved' else 'waitlisted' end,
      is_founder=(r.slot <= 30),
      priority_until=case when r.slot <= 30 then now() + interval '6 months' else null end
  from ranked r where a.id=r.id
  returning a.user_id,a.status
)
update public.user_roles ur
set status=case when a.status='approved' then 'active' else 'waitlisted' end
from assigned a
where ur.user_id=a.user_id and ur.role='adviser';

-- Signup allocates a place atomically, so concurrent registrations cannot exceed 30.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  user_role text;
  preferred text;
  adviser_status text := 'active';
  adviser_app_status text := 'approved';
  founder_slot boolean := false;
  cap integer := 30;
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

  if user_role='adviser' then
    perform pg_advisory_xact_lock(hashtext('techbridge_adviser_founder_slots'));
    select founding_limit into cap from public.adviser_programme_settings where id=true;
    cap := coalesce(cap,30);
    if (select count(*) from public.adviser_applications where is_founder=true and priority_until>now()) < cap then
      founder_slot := true;
      adviser_status := 'active';
      adviser_app_status := 'approved';
    else
      adviser_status := 'waitlisted';
      adviser_app_status := 'waitlisted';
    end if;
  end if;

  insert into public.user_roles(user_id,role,status,is_default)
  values (new.id,user_role,adviser_status,true)
  on conflict (user_id,role) do nothing;

  if user_role='adviser' then
    insert into public.adviser_applications
      (user_id,full_name,email,domain,experience_years,bio,linkedin_url,status,is_founder,priority_until)
    values (new.id,coalesce(new.raw_user_meta_data->>'full_name',''),new.email,
      coalesce(new.raw_user_meta_data->>'career_domain','General'),
      coalesce(nullif(new.raw_user_meta_data->>'experience_years','')::integer,0),
      coalesce(new.raw_user_meta_data->>'bio',''),
      nullif(new.raw_user_meta_data->>'linkedin_url',''),
      adviser_app_status,founder_slot,
      case when founder_slot then now() + make_interval(months => (select priority_months from public.adviser_programme_settings where id=true)) else null end)
    on conflict (user_id) do nothing;
  end if;
  return new;
end;
$$;

commit;
