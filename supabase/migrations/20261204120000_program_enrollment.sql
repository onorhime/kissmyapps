-- Enrollment status: a merchant whose product starts in groups (a course, a marathon, a
-- cohort) tells its creators whether people can register now, join a waitlist, or neither,
-- and when the next group starts. Creators see it beside their link and in the marketplace.
--
-- It is a notice, not a term: it is not part of the agreement, nothing is reviewed, and it
-- changes nothing about clicks, sales or what anyone earns. Links keep working whatever it
-- says. A program without a row shows nothing, as before.
begin;

create table public.program_enrollment (
  program_id uuid primary key references public.affiliate_programs(id) on delete cascade,
  status text not null check (status in ('open', 'waitlist', 'closed')),
  next_start_on date,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now()
);
alter table public.program_enrollment enable row level security;
revoke all on public.program_enrollment from public, anon, authenticated;
grant all on public.program_enrollment to service_role;

-- The merchant ----------------------------------------------------------------------------------

-- What the Program page shows: whether there is a program, whether the member may change the
-- notice, and the notice as saved (null when nothing is shown).
create function public.workspace_program_enrollment(p_workspace_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id);
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
begin
  return jsonb_build_object(
    'program', p.id is not null,
    'can_manage', v_role in ('owner', 'admin'),
    'enrollment', (select jsonb_build_object('status', e.status, 'next_start_on', e.next_start_on,
        'updated_at', e.updated_at)
      from public.program_enrollment e where e.program_id = p.id));
end $$;

-- Sets the notice ({"status": "open" | "waitlist" | "closed", "next_start_on": "YYYY-MM-DD"
-- or null}), or takes it away ({"status": null}). For the workspace's admins and owner.
create function public.workspace_program_set_enrollment(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_status text;
  v_start date;
begin
  perform kma_internal.program_member_input(p_input, array['status', 'next_start_on']);
  if p.id is null then
    perform kma_internal.program_fail('program_required', 'Create your program first, then tell creators about enrollment');
  end if;
  if jsonb_typeof(p_input->'status') not in ('string', 'null') or p_input->'status' is null
    or (jsonb_typeof(p_input->'status') = 'string' and p_input->>'status' not in ('open', 'waitlist', 'closed')) then
    perform kma_internal.program_fail('invalid_input', 'Choose open, waitlist or closed');
  end if;
  v_status := p_input->>'status';
  if p_input ? 'next_start_on' and jsonb_typeof(p_input->'next_start_on') <> 'null' then
    if jsonb_typeof(p_input->'next_start_on') <> 'string' or p_input->>'next_start_on' !~ '^\d{4}-\d{2}-\d{2}$' then
      perform kma_internal.program_fail('invalid_input', 'Enter the next start as a date');
    end if;
    begin
      v_start := (p_input->>'next_start_on')::date;
    exception when others then
      perform kma_internal.program_fail('invalid_input', 'Enter the next start as a date');
    end;
    -- A day of slack either side of today, for time zones.
    if v_start < current_date - 1 then
      perform kma_internal.program_fail('invalid_input', 'The next start cannot be in the past');
    end if;
    if v_start > current_date + 730 then
      perform kma_internal.program_fail('invalid_input', 'The next start must be within two years');
    end if;
  end if;
  if v_status is null then
    if v_start is not null then
      perform kma_internal.program_fail('invalid_input', 'Choose open, waitlist or closed to show a start date');
    end if;
    delete from public.program_enrollment where program_id = p.id;
  else
    insert into public.program_enrollment(program_id, status, next_start_on, updated_by)
    values (p.id, v_status, v_start, auth.uid())
    on conflict (program_id) do update
      set status = excluded.status, next_start_on = excluded.next_start_on,
        updated_by = excluded.updated_by, updated_at = now();
  end if;
  return public.workspace_program_enrollment(p_workspace_id);
end $$;

-- The creator ----------------------------------------------------------------------------------

-- The notices of every program the creator can see: the ones they are or were in, and the
-- live programs of the marketplace. A start date that has passed in the creator's calendar
-- is left out, so an old date is never shown as the next one.
create function public.partner_program_enrollments() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := kma_internal.program_creator(false);
  v_today date := (now() at time zone kma_internal.program_link_timezone(v_affiliate))::date;
begin
  return jsonb_build_object('programs', coalesce((
    select jsonb_agg(jsonb_build_object('program_id', p.id, 'slug', p.slug, 'status', e.status,
        'next_start_on', case when e.next_start_on >= v_today then e.next_start_on end)
      order by p.slug)
    from public.program_enrollment e
    join public.affiliate_programs p on p.id = e.program_id
    where p.status in ('live', 'paused') and (
      (p.status = 'live' and p.marketplace_listed)
      or exists (select 1 from public.affiliate_program_members m
        where m.program_id = p.id and m.affiliate_id = v_affiliate))), '[]'::jsonb));
end $$;

revoke all on function public.workspace_program_enrollment(uuid), public.workspace_program_set_enrollment(uuid, jsonb),
  public.partner_program_enrollments()
  from public, anon, authenticated, service_role;
grant execute on function public.workspace_program_enrollment(uuid), public.workspace_program_set_enrollment(uuid, jsonb),
  public.partner_program_enrollments()
  to authenticated;

commit;
