-- Zsound: one lightweight JSON library per account (likes, playlists, saved artists, recents,
-- recommendation profile, audio & UI settings). No audio files, disk cache or artwork.
-- Run once in Supabase > SQL Editor. Shared by Zsound iOS and Zsound Android.

create table if not exists public.zsound_library (
  user_id uuid primary key references auth.users (id) on delete cascade,
  payload jsonb not null,
  updated_at timestamptz not null default now()
);

alter table public.zsound_library enable row level security;

drop policy if exists "zsound_library_select_own" on public.zsound_library;
drop policy if exists "zsound_library_insert_own" on public.zsound_library;
drop policy if exists "zsound_library_update_own" on public.zsound_library;
drop policy if exists "zsound_library_delete_own" on public.zsound_library;

create policy "zsound_library_select_own" on public.zsound_library
  for select using (user_id = auth.uid());
create policy "zsound_library_insert_own" on public.zsound_library
  for insert with check (user_id = auth.uid());
create policy "zsound_library_update_own" on public.zsound_library
  for update using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "zsound_library_delete_own" on public.zsound_library
  for delete using (user_id = auth.uid());

-- The server stamps every write, so all devices compare the same clock.
create or replace function public.zsound_touch_updated_at() returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists zsound_library_touch on public.zsound_library;
create trigger zsound_library_touch
  before insert or update on public.zsound_library
  for each row execute function public.zsound_touch_updated_at();
