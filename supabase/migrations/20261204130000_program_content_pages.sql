-- Content hub: a merchant lists pages of its own site that creators can share, such as
-- lessons, articles or a sample class. Every creator link can open any of them: the link
-- gets ?content=<page key>, the click is recorded and credited exactly as before, and the
-- visitor lands on that page (with kma_click) instead of the landing page.
--
-- Pages must be on the same site as the program's landing page, so a link never sends
-- people anywhere the brand does not own. A page that is removed keeps its key, so a link
-- already shared for it opens the landing page and never someone else's page.
begin;

create table public.program_pages (
  id uuid primary key default gen_random_uuid(),
  program_id uuid not null references public.affiliate_programs(id) on delete cascade,
  key text not null check (key ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and char_length(key) <= 48),
  title text not null check (char_length(title) between 1 and 80),
  description text check (char_length(description) between 1 and 200),
  url text not null check (char_length(url) <= 2000),
  position integer not null,
  status text not null default 'active' check (status in ('active', 'removed')),
  removed_at timestamptz,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (program_id, key),
  check ((status = 'active') = (removed_at is null))
);
create index program_pages_program on public.program_pages(program_id, position) where status = 'active';
alter table public.program_pages enable row level security;
revoke all on public.program_pages from public, anon, authenticated;
grant all on public.program_pages to service_role;

-- Which page a click opened. One row per click at most; the click itself is unchanged.
create table public.program_page_clicks (
  click_record_id uuid primary key references public.clicks(id),
  page_id uuid not null references public.program_pages(id),
  created_at timestamptz not null default now()
);
create index program_page_clicks_page on public.program_page_clicks(page_id);
alter table public.program_page_clicks enable row level security;
revoke all on public.program_page_clicks from public, anon, authenticated;
grant all on public.program_page_clicks to service_role;

-- The site ------------------------------------------------------------------------------------

-- The registrable domain of an https address: "marathon.speaksix.com" gives "speaksix.com",
-- "shop.brand.co.uk" gives "brand.co.uk", "brand.vercel.app" stays itself. Without a public
-- suffix list, the common two-part country endings and shared hosting domains are named.
create function kma_internal.program_site_of(p_url text) returns text
language plpgsql immutable set search_path = '' as $$
declare
  shared constant text[] := array[
    'co.uk', 'org.uk', 'ac.uk', 'gov.uk', 'me.uk', 'com.au', 'net.au', 'org.au', 'co.nz', 'org.nz',
    'com.br', 'net.br', 'org.br', 'co.jp', 'ne.jp', 'or.jp', 'co.kr', 'co.in', 'net.in', 'org.in',
    'co.za', 'org.za', 'com.ng', 'org.ng', 'com.gh', 'co.ke', 'com.mx', 'com.ar', 'com.co', 'com.tr',
    'com.cn', 'com.hk', 'com.sg', 'com.my', 'com.ph', 'co.id', 'co.il', 'com.pl', 'com.ua', 'com.eg',
    'com.sa', 'co.th', 'com.vn', 'com.pk', 'com.pe', 'com.ec', 'com.uy',
    'vercel.app', 'netlify.app', 'pages.dev', 'workers.dev', 'github.io', 'gitlab.io', 'web.app',
    'firebaseapp.com', 'herokuapp.com', 'onrender.com', 'fly.dev', 'railway.app', 'replit.app',
    'azurewebsites.net', 'cloudfront.net', 'appspot.com', 'webflow.io', 'framer.website',
    'framer.app', 'wixsite.com', 'squarespace.com', 'myshopify.com', 'carrd.co', 'notion.site',
    'super.site', 'softr.app', 'bubbleapps.io', 'glide.page', 'typedream.app', 'wordpress.com',
    'blogspot.com', 'substack.com', 'ghost.io', 'beehiiv.com', 'medium.com', 'teachable.com',
    'thinkific.com', 'mykajabi.com', 'kajabi.com', 'podia.com', 'systeme.io', 'gumroad.com',
    'stan.store', 'linktr.ee', 'hotmart.com'
  ];
  v_host text := lower(substring(p_url from '^https://([^/:?#]+)'));
  v_labels text[];
  v_count integer;
begin
  if v_host is null then return null; end if;
  v_labels := string_to_array(v_host, '.');
  v_count := array_length(v_labels, 1);
  if v_count < 2 then return null; end if;
  if v_count >= 3 and array_to_string(v_labels[v_count - 1:v_count], '.') = any(shared) then
    return array_to_string(v_labels[v_count - 2:v_count], '.');
  end if;
  return array_to_string(v_labels[v_count - 1:v_count], '.');
end $$;

-- Whether an address is on the same site as the program's landing page.
create function kma_internal.program_page_on_site(p public.affiliate_programs, p_url text) returns boolean
language sql immutable set search_path = '' as $$
  select kma_internal.program_site_of(p.landing_url) is not null
    and (lower(substring(p_url from '^https://([^/:?#]+)')) = kma_internal.program_site_of(p.landing_url)
      or lower(substring(p_url from '^https://([^/:?#]+)')) like '%.' || kma_internal.program_site_of(p.landing_url))
$$;

-- A key for a new page, from its title: "Ordering coffee" gives "ordering-coffee", then
-- "ordering-coffee-2" when that is taken (by a page shown or removed).
create function kma_internal.program_page_key(p_program uuid, p_title text) returns text
language plpgsql stable set search_path = '' as $$
declare
  v_base text := trim(both '-' from regexp_replace(lower(p_title), '[^a-z0-9]+', '-', 'g'));
  v_key text;
  v_n integer := 1;
begin
  v_base := trim(both '-' from left(v_base, 40));
  if v_base = '' then v_base := 'page'; end if;
  v_key := v_base;
  while exists (select 1 from public.program_pages g where g.program_id = p_program and g.key = v_key) loop
    v_n := v_n + 1;
    v_key := v_base || '-' || v_n;
  end loop;
  return v_key;
end $$;

-- What the clicks that opened each page of a program brought from a moment on: clicks, sales
-- and their commission, counted as the Links page counts them. For one creator, or for all of
-- them when p_affiliate is null.
create function kma_internal.program_page_stats(p_program uuid, p_affiliate uuid, p_from timestamptz)
returns table (page_id uuid, clicks bigint, sales bigint, earnings_minor bigint)
language sql stable set search_path = '' as $$
  select q.page_id, sum(q.clicks)::bigint, sum(q.sales)::bigint, sum(q.earnings_minor)::bigint
  from (
    select c.page_id, count(*) as clicks, 0::bigint as sales, 0::bigint as earnings_minor
    from public.program_pages g
    join public.program_page_clicks c on c.page_id = g.id
    join public.clicks k on k.id = c.click_record_id and not k.is_bot and k.occurred_at >= p_from
      and (p_affiliate is null or k.affiliate_id = p_affiliate)
    where g.program_id = p_program
    group by c.page_id
    union all
    select c.page_id, 0, count(*), coalesce(sum(x.amount_minor), 0)::bigint
    from public.program_pages g
    join public.program_page_clicks c on c.page_id = g.id
    join public.program_sales s on s.click_record_id = c.click_record_id and s.program_id = p_program
      and s.paid_at >= p_from and (p_affiliate is null or s.affiliate_id = p_affiliate)
    join public.program_commissions x on x.sale_id = s.id and x.status in ('owed', 'held', 'approved')
    where g.program_id = p_program
    group by c.page_id) q
  group by q.page_id
$$;

-- The merchant ----------------------------------------------------------------------------------

-- What the Program page shows: the pages in order, with the clicks that opened each one and
-- the sales and rewards those clicks brought in the last 30 days, across all creators.
create function public.workspace_program_pages(p_workspace_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id);
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_from timestamptz := date_trunc('day', now()) - interval '29 days';
begin
  return jsonb_build_object(
    'program', p.id is not null,
    'can_manage', v_role in ('owner', 'admin'),
    'site', kma_internal.program_site_of(p.landing_url),
    'pages', coalesce((
      select jsonb_agg(jsonb_build_object('id', g.id, 'key', g.key, 'title', g.title,
          'description', g.description, 'url', g.url,
          'clicks', coalesce(t.clicks, 0), 'sales', coalesce(t.sales, 0))
        order by g.position, g.created_at)
      from public.program_pages g
      left join kma_internal.program_page_stats(p.id, null, v_from) t on t.page_id = g.id
      where g.program_id = p.id and g.status = 'active'), '[]'::jsonb));
end $$;

-- Adds a page ({"title", "url", "description"}) or changes one ({"id", ...}). The key, and so
-- every link already shared, stays the same when the title or address changes.
create function public.workspace_program_save_page(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_id uuid;
  v_title text;
  v_url text;
  v_description text;
begin
  perform kma_internal.program_member_input(p_input, array['id', 'title', 'url', 'description']);
  if p.id is null then
    perform kma_internal.program_fail('program_required', 'Create your program first, then add pages');
  end if;
  if kma_internal.program_site_of(p.landing_url) is null then
    perform kma_internal.program_fail('site_required', 'Add your landing page to the program first, so pages can be checked against your site');
  end if;
  if jsonb_typeof(p_input->'id') not in ('string', 'null') and p_input ? 'id' then
    perform kma_internal.program_fail('invalid_input', 'id must be text');
  end if;
  if jsonb_typeof(p_input->'id') = 'string' then
    begin
      v_id := (p_input->>'id')::uuid;
    exception when others then
      perform kma_internal.program_fail('page_not_found', 'That page is no longer there', 'P0002');
    end;
    if not exists (select 1 from public.program_pages g where g.id = v_id and g.program_id = p.id and g.status = 'active') then
      perform kma_internal.program_fail('page_not_found', 'That page is no longer there', 'P0002');
    end if;
  end if;
  if jsonb_typeof(p_input->'title') is distinct from 'string' or char_length(trim(p_input->>'title')) = 0 then
    perform kma_internal.program_fail('invalid_title', 'Give the page a title');
  end if;
  v_title := regexp_replace(trim(p_input->>'title'), '\s+', ' ', 'g');
  if char_length(v_title) > 80 then
    perform kma_internal.program_fail('invalid_title', 'Keep the title to 80 characters');
  end if;
  if jsonb_typeof(p_input->'url') is distinct from 'string' then
    perform kma_internal.program_fail('invalid_page_url', 'Enter the page address');
  end if;
  v_url := trim(p_input->>'url');
  if not public.is_production_https_url(v_url, true) then
    perform kma_internal.program_fail('invalid_page_url', 'The page must be a public https address');
  end if;
  if not kma_internal.program_page_on_site(p, v_url) then
    perform kma_internal.program_fail('page_off_site',
      format('The page must be on %s, the same site as your landing page', kma_internal.program_site_of(p.landing_url)));
  end if;
  if p_input ? 'description' and jsonb_typeof(p_input->'description') not in ('string', 'null') then
    perform kma_internal.program_fail('invalid_description', 'The description must be text');
  end if;
  v_description := nullif(regexp_replace(trim(coalesce(p_input->>'description', '')), '\s+', ' ', 'g'), '');
  if char_length(v_description) > 200 then
    perform kma_internal.program_fail('invalid_description', 'Keep the description to 200 characters');
  end if;

  if v_id is null then
    -- One page at a time per program, so two admins adding pages get different keys.
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('program-pages:' || p.id::text, 0));
    if (select count(*) from public.program_pages g where g.program_id = p.id and g.status = 'active') >= 100 then
      perform kma_internal.program_fail('too_many_pages', 'A program can have up to 100 pages. Remove one to add another');
    end if;
    insert into public.program_pages(program_id, key, title, description, url, position, updated_by)
    values (p.id, kma_internal.program_page_key(p.id, v_title), v_title, v_description, v_url,
      coalesce((select max(g.position) + 1 from public.program_pages g where g.program_id = p.id and g.status = 'active'), 1),
      auth.uid());
  else
    update public.program_pages
    set title = v_title, description = v_description, url = v_url, updated_by = auth.uid(), updated_at = now()
    where id = v_id;
  end if;
  return public.workspace_program_pages(p_workspace_id);
end $$;

-- Takes a page out of the hub. Links already shared for it open the landing page again.
create function public.workspace_program_remove_page(p_workspace_id uuid, p_page uuid) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
begin
  update public.program_pages
  set status = 'removed', removed_at = now(), updated_by = auth.uid(), updated_at = now()
  where id = p_page and program_id = p.id and status = 'active';
  if not found then
    perform kma_internal.program_fail('page_not_found', 'That page is no longer there', 'P0002');
  end if;
  return public.workspace_program_pages(p_workspace_id);
end $$;

-- Moves a page one place up or down in the order creators see.
create function public.workspace_program_move_page(p_workspace_id uuid, p_page uuid, p_direction text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_ids uuid[];
  v_at integer;
  v_other integer;
begin
  if p_direction is null or p_direction not in ('up', 'down') then
    perform kma_internal.program_fail('invalid_input', 'Move a page up or down');
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('program-pages:' || p.id::text, 0));
  select array_agg(g.id order by g.position, g.created_at) into v_ids
  from public.program_pages g where g.program_id = p.id and g.status = 'active';
  v_at := array_position(v_ids, p_page);
  if v_at is null then
    perform kma_internal.program_fail('page_not_found', 'That page is no longer there', 'P0002');
  end if;
  v_other := v_at + case when p_direction = 'up' then -1 else 1 end;
  if v_other between 1 and array_length(v_ids, 1) then
    v_ids[v_at] := v_ids[v_other];
    v_ids[v_other] := p_page;
  end if;
  update public.program_pages g set position = o.place, updated_at = now()
  from unnest(v_ids) with ordinality as o(id, place)
  where g.id = o.id and g.position is distinct from o.place;
  return public.workspace_program_pages(p_workspace_id);
end $$;

-- The creator ----------------------------------------------------------------------------------

-- The pages of every program the creator is an active member of, in the brand's order, with
-- what the creator's clicks on each one brought in the last 30 days of their calendar.
create function public.partner_program_pages() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := kma_internal.program_creator(false);
  v_zone text := kma_internal.program_link_timezone(v_affiliate);
  v_today date := (now() at time zone v_zone)::date;
  v_from timestamptz := (v_today - 29)::timestamp at time zone v_zone;
begin
  return jsonb_build_object('programs', coalesce((
    select jsonb_agg(jsonb_build_object('program_id', p.id, 'slug', p.slug, 'pages', coalesce((
        select jsonb_agg(jsonb_build_object('key', g.key, 'title', g.title, 'description', g.description,
            'url', g.url, 'clicks', coalesce(t.clicks, 0), 'sales', coalesce(t.sales, 0),
            'earnings_minor', coalesce(t.earnings_minor, 0))
          order by g.position, g.created_at)
        from public.program_pages g
        left join kma_internal.program_page_stats(p.id, v_affiliate, v_from) t on t.page_id = g.id
        where g.program_id = p.id and g.status = 'active'), '[]'::jsonb))
      order by p.slug)
    from public.affiliate_programs p
    where p.status in ('live', 'paused') and exists (
      select 1 from public.affiliate_program_members m
      where m.program_id = p.id and m.affiliate_id = v_affiliate and m.status = 'active')), '[]'::jsonb));
end $$;

-- The redirect ----------------------------------------------------------------------------------

-- A readable creator link with ?content=<key>: the click goes through the one tracking path
-- (every status, scope, rate-limit, bot and credit check), then the visitor is sent to that
-- page of the program instead of its landing page, and the page is noted for the click. An
-- unknown or removed key sends the visitor to the landing page as before.
create function public.register_program_page_click(p_path text, p_page text, p_context jsonb)
returns table(click_id text, destination_url text, is_bot boolean)
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_page public.program_pages;
  r record;
begin
  if p_page ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and char_length(p_page) <= 48 then
    select g.* into v_page
    from kma_internal.tracking_link_aliases a
    join public.affiliate_links l on l.id = a.link_id
    join public.affiliate_programs p on p.product_id = l.product_id and p.status in ('live', 'paused')
    join public.program_pages g on g.program_id = p.id and g.key = p_page and g.status = 'active'
    where a.path = p_path
      and kma_internal.program_page_on_site(p, g.url);
  end if;
  select * into r from public.register_short_tracking_click(p_path, p_context);
  if v_page.id is not null then
    if r.click_id is not null then
      insert into public.program_page_clicks(click_record_id, page_id)
      select k.id, v_page.id from public.clicks k where k.public_click_id = r.click_id
      on conflict do nothing;
    end if;
    return query select r.click_id, v_page.url, r.is_bot;
    return;
  end if;
  return query select r.click_id, r.destination_url, r.is_bot;
end $$;

revoke all on function kma_internal.program_site_of(text), kma_internal.program_page_on_site(public.affiliate_programs, text),
  kma_internal.program_page_key(uuid, text), kma_internal.program_page_stats(uuid, uuid, timestamptz)
  from public, anon, authenticated, service_role;
revoke all on function public.workspace_program_pages(uuid), public.workspace_program_save_page(uuid, jsonb),
  public.workspace_program_remove_page(uuid, uuid), public.workspace_program_move_page(uuid, uuid, text),
  public.partner_program_pages(), public.register_program_page_click(text, text, jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.workspace_program_pages(uuid), public.workspace_program_save_page(uuid, jsonb),
  public.workspace_program_remove_page(uuid, uuid), public.workspace_program_move_page(uuid, uuid, text),
  public.partner_program_pages()
  to authenticated;
grant execute on function public.register_program_page_click(text, text, jsonb) to service_role;

commit;
