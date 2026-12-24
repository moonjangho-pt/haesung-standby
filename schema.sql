-- 해성환경 기동반 · 시장대기조 근무표 & 맞교대 (haesung-standby) 스키마
-- 기존 haesung_contacts(85건)는 그대로 보존하고 컬럼만 추가한다.

-- 1) 사원명부에 대기조 관련 컬럼 추가
alter table public.haesung_contacts add column if not exists is_standby_pool boolean not null default false;
alter table public.haesung_contacts add column if not exists is_veteran_driver boolean not null default false;
alter table public.haesung_contacts add column if not exists standby_order integer;

-- 2) 일자별 3인 근무 슬롯 (slot_no = 1 은 베테랑 기사 자리)
create table if not exists public.haesung_standby_shifts (
  id uuid primary key default gen_random_uuid(),
  shift_date date not null,
  slot_no smallint not null check (slot_no in (1, 2, 3)),
  employee_id text references public.haesung_contacts(id) on delete set null,
  employee_name text not null,
  role_type text not null check (role_type in ('veteran', 'member')),
  memo text,
  updated_at timestamptz default now(),
  unique (shift_date, slot_no)
);

create index if not exists idx_haesung_standby_shifts_date on public.haesung_standby_shifts (shift_date);
create index if not exists idx_haesung_standby_shifts_emp on public.haesung_standby_shifts (employee_id);

-- 3) 근무 변경/맞교대 요청 이력
create table if not exists public.haesung_standby_swaps (
  id uuid primary key default gen_random_uuid(),
  requester_id text references public.haesung_contacts(id) on delete set null,
  requester_name text not null,
  requester_date date not null,
  requester_slot smallint not null,
  target_id text references public.haesung_contacts(id) on delete set null,
  target_name text not null,
  target_date date not null,
  target_slot smallint not null,
  reason text,
  status text not null default '요청' check (status in ('요청', '수락', '거절', '취소')),
  created_at timestamptz default now(),
  responded_at timestamptz
);

create index if not exists idx_haesung_standby_swaps_status on public.haesung_standby_swaps (status);
create index if not exists idx_haesung_standby_swaps_target on public.haesung_standby_swaps (target_id);

-- 4) RLS 전체 허용 정책 (anon, authenticated) — 기존 앱과 동일
alter table public.haesung_standby_shifts enable row level security;
alter table public.haesung_standby_swaps enable row level security;

drop policy if exists "haesung_standby_shifts_allow_all" on public.haesung_standby_shifts;
create policy "haesung_standby_shifts_allow_all" on public.haesung_standby_shifts
  for all to anon, authenticated using (true) with check (true);

drop policy if exists "haesung_standby_swaps_allow_all" on public.haesung_standby_swaps;
create policy "haesung_standby_swaps_allow_all" on public.haesung_standby_swaps
  for all to anon, authenticated using (true) with check (true);

-- 5) GRANT 권한
grant usage on schema public to anon, authenticated;
grant all on public.haesung_standby_shifts to anon, authenticated;
grant all on public.haesung_standby_swaps to anon, authenticated;

-- 6) 맞교대 수락: 두 슬롯을 한 트랜잭션에서 원자적으로 맞교환
create or replace function public.haesung_standby_accept_swap(p_swap_id uuid)
returns jsonb
language plpgsql
as $$
declare
  sw record;
  a record;
  b record;
  cancelled int := 0;
begin
  select * into sw from public.haesung_standby_swaps where id = p_swap_id for update;
  if not found then
    raise exception '변경 요청을 찾을 수 없습니다.';
  end if;
  if sw.status <> '요청' then
    raise exception '이미 처리된 요청입니다. (%)', sw.status;
  end if;

  select * into a from public.haesung_standby_shifts
   where shift_date = sw.requester_date and slot_no = sw.requester_slot for update;
  select * into b from public.haesung_standby_shifts
   where shift_date = sw.target_date and slot_no = sw.target_slot for update;

  if a is null or b is null then
    raise exception '맞교대할 근무 슬롯을 찾을 수 없습니다.';
  end if;
  if a.employee_id is distinct from sw.requester_id or a.employee_name is distinct from sw.requester_name
     or b.employee_id is distinct from sw.target_id or b.employee_name is distinct from sw.target_name then
    raise exception '요청 이후 근무자가 바뀌어 맞교대할 수 없습니다. 새로 요청해 주세요.';
  end if;

  -- 다른 날짜로 맞바꿀 때, 옮겨 간 날짜에 같은 사원이 이미 다른 번호로 배정돼 있으면 막는다.
  if sw.requester_date <> sw.target_date then
    if sw.requester_id is not null and exists (
      select 1 from public.haesung_standby_shifts x
       where x.shift_date = sw.target_date and x.id <> b.id and x.employee_id = sw.requester_id
    ) then
      raise exception '맞교대 후 같은 날짜에 같은 사원이 두 번 배정되어 수락할 수 없습니다.';
    end if;
    if sw.target_id is not null and exists (
      select 1 from public.haesung_standby_shifts x
       where x.shift_date = sw.requester_date and x.id <> a.id and x.employee_id = sw.target_id
    ) then
      raise exception '맞교대 후 같은 날짜에 같은 사원이 두 번 배정되어 수락할 수 없습니다.';
    end if;
  end if;

  -- 슬롯의 역할(1번=베테랑 자리)은 그대로 두고 근무자만 맞바꾼다.
  update public.haesung_standby_shifts
     set employee_id = b.employee_id, employee_name = b.employee_name, updated_at = now()
   where id = a.id;
  update public.haesung_standby_shifts
     set employee_id = a.employee_id, employee_name = a.employee_name, updated_at = now()
   where id = b.id;

  update public.haesung_standby_swaps
     set status = '수락', responded_at = now()
   where id = sw.id;

  -- 같은 슬롯을 걸고 대기 중이던 다른 요청은 충돌로 자동 취소
  update public.haesung_standby_swaps
     set status = '취소', responded_at = now(),
         reason = coalesce(reason, '') || ' [자동취소: 해당 슬롯이 다른 맞교대로 변경됨]'
   where id <> sw.id and status = '요청'
     and (
       (requester_date = sw.requester_date and requester_slot = sw.requester_slot) or
       (target_date = sw.requester_date and target_slot = sw.requester_slot) or
       (requester_date = sw.target_date and requester_slot = sw.target_slot) or
       (target_date = sw.target_date and target_slot = sw.target_slot)
     );
  get diagnostics cancelled = row_count;

  return jsonb_build_object('ok', true, 'swap_id', sw.id, 'cancelled_conflicts', cancelled);
end $$;

grant execute on function public.haesung_standby_accept_swap(uuid) to anon, authenticated;

-- 7) Realtime publication 등록
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'haesung_standby_shifts'
  ) then
    alter publication supabase_realtime add table public.haesung_standby_shifts;
  end if;
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'haesung_standby_swaps'
  ) then
    alter publication supabase_realtime add table public.haesung_standby_swaps;
  end if;
end $$;

-- 8) 스키마 캐시 갱신
notify pgrst, 'reload schema';
