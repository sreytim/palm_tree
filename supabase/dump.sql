-- Archive dump made 2026-12-03 14:49 UTC
-- Your schemas, tables, functions, policies, triggers, grants and rows, plus storage bucket settings and policies.
-- No user accounts, no keys, no photo files. Email columns are replaced with placeholders.
begin;
set local check_function_bodies = off;
set local search_path = public, extensions;

create extension if not exists pg_trgm with schema public;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists "uuid-ossp" with schema extensions;

create sequence if not exists public.stories_id_seq as bigint;
create sequence if not exists public.archive_entries_id_seq as bigint;
create sequence if not exists public.gallery_images_id_seq as bigint;

CREATE OR REPLACE FUNCTION public.set_updated_at()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  new.updated_at = now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.refresh_entry_search_text(target text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  update public.archive_entries e
  set search_text = lower(
        coalesce(e.title_en, '')       || ' ' ||
        coalesce(e.title_km, '')       || ' ' ||
        coalesce(e.description_en, '') || ' ' ||
        coalesce(e.description_km, '') || ' ' ||
        coalesce(e.contributor, '')    || ' ' ||
        coalesce((
          select string_agg(t.name_en || ' ' || coalesce(t.name_km, ''), ' ')
          from public.entry_topics et
          join public.topics t on t.slug = et.topic_slug
          where et.entry_id = e.id
        ), '')
      )
  where e.id = target;
$function$
;

CREATE OR REPLACE FUNCTION public.archive_entries_search_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (tg_op = 'DELETE') then
    perform public.refresh_entry_search_text(old.id);
  else
    perform public.refresh_entry_search_text(new.id);
  end if;
  return null;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.entry_topics_search_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if (tg_op = 'DELETE') then
    perform public.refresh_entry_search_text(old.entry_id);
  else
    perform public.refresh_entry_search_text(new.entry_id);
  end if;
  return null;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.current_profile_role()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select role from public.profiles where id = (select auth.uid())
$function$
;

CREATE OR REPLACE FUNCTION public.is_editor()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(public.current_profile_role() in ('editor','admin'), false)
$function$
;

CREATE OR REPLACE FUNCTION public.is_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(public.current_profile_role() = 'admin', false)
$function$
;

CREATE OR REPLACE FUNCTION public.entry_is_published(entry text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.archive_entries e
    where e.id = entry and e.status = 'published'
  )
$function$
;

CREATE OR REPLACE FUNCTION public.story_is_published(story text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.stories s
    where s.id = story and s.status = 'published'
  )
$function$
;

CREATE OR REPLACE FUNCTION public.step_is_published(step text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.technique_steps s
    where s.id = step and s.status = 'published'
  )
$function$
;

CREATE OR REPLACE FUNCTION public.handle_new_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  insert into public.profiles (id, display_name, role)
  values (
    new.id,
    new.email,
    case
      when exists (
        select 1 from public.super_admins s where s.email = lower(new.email)
      ) then 'admin'
      else 'contributor'
    end
  )
  on conflict (id) do nothing;

  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.enforce_contribution_rules()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  step_item jsonb;
  tip_item jsonb;
  topic_count integer;
  pending_count integer;
  max_pending constant integer := 5;
begin
  if coalesce(public.current_profile_role(), '') <> 'contributor' then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.id := gen_random_uuid();
    new.created_at := now();
    new.updated_at := now();
    new.owner := auth.uid();
    new.status := 'pending';
    new.featured := false;
    new.is_sample := false;
    new.review_note := null;
    new.reviewed_at := null;
    new.reviewed_by := null;

    -- One account cannot flood the review queue.
    select count(*) into pending_count
    from public.entries e
    where e.owner = auth.uid() and e.status = 'pending';

    if pending_count >= max_pending then
      raise exception 'Submission limit reached';
    end if;
  else
    -- The contribution form never sends a status. A contributor who sends one
    -- is trying to moderate their own entry; refuse it loudly instead of
    -- silently replacing the requested value.
    if new.status is distinct from old.status then
      raise exception 'Only the archive owner can approve, return or moderate an entry'
        using errcode = '42501';
    end if;

    -- Identity, ownership and moderation fields are not the author's to set.
    new.id := old.id;
    new.created_at := old.created_at;
    new.owner := old.owner;
    new.featured := old.featured;
    new.is_sample := old.is_sample;

    if old.status in ('returned', 'published') then
      -- Correcting a returned or published entry resubmits it for review, and
      -- clears the old review note.
      new.status := 'pending';
      new.review_note := null;
      new.reviewed_at := null;
      new.reviewed_by := null;
    else
      new.status := old.status;
      new.review_note := old.review_note;
      new.reviewed_at := old.reviewed_at;
      new.reviewed_by := old.reviewed_by;
    end if;
  end if;

  new.title := btrim(new.title);
  new.description := btrim(coalesce(new.description, ''));
  new.category := btrim(coalesce(new.category, ''));
  new.location := nullif(btrim(coalesce(new.location, '')), '');
  new.entry_date := nullif(btrim(coalesce(new.entry_date, '')), '');
  new.introduction := btrim(coalesce(new.introduction, ''));
  new.image_alt := btrim(coalesce(new.image_alt, ''));
  new.contributor_story := nullif(btrim(coalesce(new.contributor_story, '')), '');
  new.contributor := btrim(coalesce(new.contributor, ''));

  if char_length(new.contributor) not between 1 and 80 then
    raise exception 'Invalid contribution display name';
  end if;
  if char_length(new.title) not between 3 and 120 then
    raise exception 'Invalid contribution title';
  end if;
  if char_length(new.description) not between 20 and 500 then
    raise exception 'Invalid contribution description';
  end if;
  if new.category not in (
    'Palm Leaf Preparation', 'Weaving Techniques', 'House Construction',
    'Attachment Techniques', 'Maintenance & Repair', 'Traditional Houses'
  ) then
    raise exception 'Invalid contribution category';
  end if;

  if cardinality(new.topic_slugs) not between 1 and 5 then
    raise exception 'Invalid contribution topics';
  end if;
  select count(*) into topic_count
  from (
    select distinct topic_slug
    from unnest(new.topic_slugs) as selected(topic_slug)
  ) selected_topics
  join public.topics t on t.slug = selected_topics.topic_slug
  where t.scope = 'archive';
  if topic_count <> cardinality(new.topic_slugs) then
    raise exception 'Invalid contribution topics';
  end if;
  if new.location is not null and char_length(new.location) > 120 then
    raise exception 'Invalid contribution location';
  end if;
  if new.entry_date is not null
     and new.entry_date !~ '^[1-9][0-9]{3}(-((0[1-9])|(1[0-2])))?$' then
    raise exception 'Invalid contribution date';
  end if;
  if char_length(new.introduction) not between 20 and 2000 then
    raise exception 'Invalid contribution introduction';
  end if;
  if jsonb_array_length(new.steps) > 12 then
    raise exception 'Too many contribution steps';
  end if;
  for step_item in select value from jsonb_array_elements(new.steps)
  loop
    if jsonb_typeof(step_item) <> 'object'
       or char_length(btrim(coalesce(step_item->>'title', ''))) not between 3 and 80
       or char_length(btrim(coalesce(step_item->>'description', ''))) not between 10 and 500 then
      raise exception 'Invalid contribution step';
    end if;
  end loop;
  new.steps := (
    select coalesce(
      jsonb_agg(
        jsonb_build_object(
          'title', btrim(value->>'title'),
          'description', btrim(value->>'description')
        ) order by ordinality
      ),
      '[]'::jsonb
    )
    from jsonb_array_elements(new.steps) with ordinality as items(value, ordinality)
  );
  if jsonb_array_length(new.tips) > 10 then
    raise exception 'Too many contribution tips';
  end if;
  for tip_item in select value from jsonb_array_elements(new.tips)
  loop
    if jsonb_typeof(tip_item) <> 'string'
       or char_length(btrim(tip_item #>> '{}')) not between 3 and 300 then
      raise exception 'Invalid contribution tip';
    end if;
  end loop;
  new.tips := (
    select coalesce(
      jsonb_agg(to_jsonb(btrim(value #>> '{}')) order by ordinality),
      '[]'::jsonb
    )
    from jsonb_array_elements(new.tips) with ordinality as items(value, ordinality)
  );
  if new.contributor_story is not null
     and char_length(new.contributor_story) > 3000 then
    raise exception 'Invalid contributor story';
  end if;
  if char_length(new.image_alt) not between 10 and 250 then
    raise exception 'Invalid contribution photo description';
  end if;
  -- The photo must live in the author's own storage folder.
  if new.image_path is null
     or new.image_path not like
       '%/storage/v1/object/public/photos/' || new.owner::text || '/%' then
    raise exception 'Invalid contribution photo';
  end if;

  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.prevent_owner_moderation_changes()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  -- Migrations, the SQL editor and service work have no auth.uid().
  if (select auth.uid()) is null then
    return new;
  end if;

  if coalesce((select public.is_admin()), false) then
    return new;
  end if;

  if new.status is distinct from old.status
     and not (
       coalesce((select public.current_profile_role()), '') = 'contributor'
       and new.owner = (select auth.uid())
       and old.status in ('returned', 'published')
       and new.status = 'pending'
     ) then
    raise exception 'Only the archive owner can approve, return or moderate an entry'
      using errcode = '42501';
  end if;

  if new.featured is distinct from old.featured
     or new.is_sample is distinct from old.is_sample then
    raise exception 'Only the archive owner can approve, return or moderate an entry'
      using errcode = '42501';
  end if;

  -- `enforce_contribution_rules` sorts before this trigger and has already
  -- cleared the review columns while resubmitting a returned or published
  -- entry. Only the contributing owner can reach that transition: an editor
  -- changing a published row's status is refused above, so reviewing can never
  -- unpublish an entry. Removing the old note is part of the resubmission, so
  -- it is allowed here - but the author may only clear the columns, never
  -- write into them.
  if old.status in ('returned', 'published') and new.status = 'pending' then
    if new.review_note is not null
       or new.reviewed_at is not null
       or new.reviewed_by is not null then
      raise exception 'Only the archive owner can write review notes'
        using errcode = '42501';
    end if;

    return new;
  end if;

  if new.review_note is distinct from old.review_note
     or new.reviewed_at is distinct from old.reviewed_at
     or new.reviewed_by is distinct from old.reviewed_by then
    raise exception 'Only the archive owner can write review notes'
      using errcode = '42501';
  end if;

  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.prevent_profile_role_escalation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if new.role is not distinct from old.role then
    return new;
  end if;

  -- Migrations, the SQL editor and service work run without auth.uid() and
  -- must stay able to repair data.
  if (select auth.uid()) is null then
    return new;
  end if;

  if not coalesce((select public.is_admin()), false) then
    raise exception 'Only admins can change profile roles'
      using errcode = '42501';
  end if;

  if old.role = 'admin' and exists (
    select 1
    from auth.users u
    join public.super_admins s on s.email = lower(u.email)
    where u.id = old.id
  ) then
    raise exception 'The archive owner account cannot be demoted'
      using errcode = '42501';
  end if;

  if new.role not in ('reader', 'contributor', 'editor', 'admin') then
    raise exception 'Unknown profile role' using errcode = '22023';
  end if;

  return new;
end;
$function$
;

create table public.entries (
  id uuid default gen_random_uuid() not null,
  created_at timestamp with time zone default now() not null,
  owner uuid not null,
  slug text not null,
  title text not null,
  description text,
  category text,
  topic_slugs text[] default '{}'::text[] not null,
  contributor text,
  location text,
  entry_date text,
  image_path text not null,
  image_alt text,
  introduction text,
  steps jsonb default '[]'::jsonb not null,
  tips jsonb default '[]'::jsonb not null,
  contributor_story text,
  featured boolean default false not null,
  is_sample boolean default false not null,
  status text default 'draft'::text not null,
  updated_at timestamp with time zone default now() not null,
  sort_order integer generated always as (
CASE
    WHEN is_sample THEN
    CASE slug
        WHEN 'preparing-palm-leaves-for-house-covering'::text THEN 1
        WHEN 'the-cross-weave-pattern'::text THEN 2
        WHEN 'raising-the-roof-frame'::text THEN 3
        WHEN 'tying-panels-to-the-roof-frame'::text THEN 4
        WHEN 'seasonal-roof-repair'::text THEN 5
        WHEN 'the-family-house-in-kampong-speu'::text THEN 6
        WHEN 'drying-technique-for-longer-lasting-panels'::text THEN 7
        WHEN 'the-tools-of-a-traditional-thatcher'::text THEN 8
        ELSE 1000
    END
    ELSE 0
END) stored,
  review_note text,
  reviewed_at timestamp with time zone,
  reviewed_by uuid,
  constraint entries_pkey PRIMARY KEY (id),
  constraint entries_slug_key UNIQUE (slug)
);

create table public.archive_categories (
  id text not null,
  name_en text not null,
  name_km text,
  sort_order integer default 0 not null,
  created_at timestamp with time zone default now() not null,
  constraint archive_categories_pkey PRIMARY KEY (id),
  constraint archive_categories_name_en_key UNIQUE (name_en)
);

create table public.topics (
  slug text not null,
  legacy_id text,
  name_en text not null,
  name_km text,
  scope text not null,
  description_en text,
  description_km text,
  sort_order integer default 0 not null,
  created_at timestamp with time zone default now() not null,
  constraint topics_pkey PRIMARY KEY (slug),
  constraint topics_legacy_id_key UNIQUE (legacy_id)
);

create table public.people (
  id text not null,
  slug text not null,
  name text,
  role text not null,
  attribution_label text,
  created_at timestamp with time zone default now() not null,
  constraint people_pkey PRIMARY KEY (id),
  constraint people_slug_key UNIQUE (slug)
);

create table public.profiles (
  id uuid not null,
  display_name text,
  role text default 'reader'::text not null,
  preferred_language text default 'en'::text not null,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  constraint profiles_pkey PRIMARY KEY (id)
);

create table public.stories (
  id text default ('story-'::text || lpad((nextval('stories_id_seq'::regclass))::text, 2, '0'::text)) not null,
  slug text not null,
  person_id text,
  name text not null,
  generation_label text,
  location_label text,
  quote_en text,
  quote_km text,
  title_en text not null,
  title_km text,
  excerpt_en text,
  excerpt_km text,
  portrait_path text,
  full_story jsonb default '[]'::jsonb not null,
  is_sample boolean default false not null,
  status text default 'published'::text not null,
  published_at timestamp with time zone,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  constraint stories_pkey PRIMARY KEY (id),
  constraint stories_slug_key UNIQUE (slug)
);

create table public.archive_entries (
  id text default ('arch-'::text || lpad((nextval('archive_entries_id_seq'::regclass))::text, 2, '0'::text)) not null,
  slug text not null,
  title_en text not null,
  title_km text,
  description_en text,
  description_km text,
  introduction_en text,
  introduction_km text,
  contributor_story_en text,
  contributor_story_km text,
  category_id text not null,
  person_id text,
  source_story_id text,
  contributor text,
  location_label text,
  date_label text,
  occurred_on date,
  hero_image_path text not null,
  hero_image_alt text not null,
  steps jsonb default '[]'::jsonb not null,
  tips jsonb default '[]'::jsonb not null,
  related_images jsonb default '[]'::jsonb not null,
  featured boolean default false not null,
  is_sample boolean default false not null,
  status text default 'published'::text not null,
  published_at timestamp with time zone,
  created_by uuid,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  search_text text default ''::text not null,
  constraint archive_entries_pkey PRIMARY KEY (id),
  constraint archive_entries_slug_key UNIQUE (slug)
);

create table public.technique_steps (
  id text not null,
  slug text not null,
  step_number text not null,
  "position" integer not null,
  title_en text not null,
  title_km text,
  description_en text,
  description_km text,
  tip_en text,
  tip_km text,
  tip_source_entry_id text,
  image_path text,
  image_alt text,
  status text default 'published'::text not null,
  published_at timestamp with time zone,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  constraint technique_steps_pkey PRIMARY KEY (id),
  constraint technique_steps_slug_key UNIQUE (slug),
  constraint technique_steps_position_key UNIQUE ("position")
);

create table public.gallery_images (
  id text default ('gal-'::text || lpad((nextval('gallery_images_id_seq'::regclass))::text, 2, '0'::text)) not null,
  topic_slug text not null,
  image_path text not null,
  alt text not null,
  title_en text not null,
  title_km text,
  description_en text,
  description_km text,
  person_id text,
  contributor text,
  location_label text,
  captured_on date,
  "position" integer default 0 not null,
  is_sample boolean default false not null,
  status text default 'published'::text not null,
  published_at timestamp with time zone,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  constraint gallery_images_pkey PRIMARY KEY (id)
);

create table public.entry_stories (
  entry_id text not null,
  story_id text not null,
  constraint entry_stories_pkey PRIMARY KEY (entry_id, story_id)
);

create table public.entry_steps (
  entry_id text not null,
  step_id text not null,
  constraint entry_steps_pkey PRIMARY KEY (entry_id, step_id)
);

create table public.entry_gallery (
  entry_id text not null,
  image_id text not null,
  constraint entry_gallery_pkey PRIMARY KEY (entry_id, image_id)
);

create table public.entry_topics (
  entry_id text not null,
  topic_slug text not null,
  "position" integer default 0 not null,
  is_primary boolean default false not null,
  constraint entry_topics_pkey PRIMARY KEY (entry_id, topic_slug)
);

create table public.story_gallery (
  story_id text not null,
  image_id text not null,
  constraint story_gallery_pkey PRIMARY KEY (story_id, image_id)
);

create table public.step_gallery (
  step_id text not null,
  image_id text not null,
  constraint step_gallery_pkey PRIMARY KEY (step_id, image_id)
);

create table public.super_admins (
  email text not null,
  note text,
  created_at timestamp with time zone default now() not null,
  constraint super_admins_pkey PRIMARY KEY (email)
);

create or replace view public.public_people with (security_invoker=false) as
 SELECT id,
    slug,
    name,
    role,
    attribution_label
   FROM people
  WHERE (role <> 'sample'::text);

CREATE INDEX entries_owner_idx ON public.entries USING btree (owner);
CREATE INDEX entries_category_idx ON public.entries USING btree (category);
CREATE INDEX entries_status_idx ON public.entries USING btree (status);
CREATE UNIQUE INDEX one_primary_topic_per_entry ON public.entry_topics USING btree (entry_id) WHERE is_primary;
CREATE INDEX archive_entries_status_category_id_idx ON public.archive_entries USING btree (status, category_id);
CREATE INDEX archive_entries_featured_idx ON public.archive_entries USING btree (featured) WHERE featured;
CREATE INDEX archive_entries_person_id_idx ON public.archive_entries USING btree (person_id);
CREATE INDEX archive_entries_source_story_id_idx ON public.archive_entries USING btree (source_story_id);
CREATE INDEX stories_status_idx ON public.stories USING btree (status);
CREATE INDEX stories_person_id_idx ON public.stories USING btree (person_id);
CREATE INDEX technique_steps_status_position_idx ON public.technique_steps USING btree (status, "position");
CREATE INDEX technique_steps_tip_source_entry_id_idx ON public.technique_steps USING btree (tip_source_entry_id);
CREATE INDEX gallery_images_status_position_idx ON public.gallery_images USING btree (status, "position");
CREATE INDEX gallery_images_topic_slug_idx ON public.gallery_images USING btree (topic_slug);
CREATE INDEX gallery_images_person_id_idx ON public.gallery_images USING btree (person_id);
CREATE INDEX entry_stories_story_id_idx ON public.entry_stories USING btree (story_id);
CREATE INDEX entry_steps_step_id_idx ON public.entry_steps USING btree (step_id);
CREATE INDEX entry_gallery_image_id_idx ON public.entry_gallery USING btree (image_id);
CREATE INDEX entry_topics_topic_slug_idx ON public.entry_topics USING btree (topic_slug);
CREATE INDEX story_gallery_image_id_idx ON public.story_gallery USING btree (image_id);
CREATE INDEX step_gallery_image_id_idx ON public.step_gallery USING btree (image_id);
CREATE INDEX archive_entries_search_trgm ON public.archive_entries USING gin (search_text gin_trgm_ops);
CREATE INDEX entries_review_queue_idx ON public.entries USING btree (status, created_at);
CREATE INDEX entries_owner_status_idx ON public.entries USING btree (owner, status);

insert into public.entries (id, created_at, owner, slug, title, description, category, topic_slugs, contributor, location, entry_date, image_path, image_alt, introduction, steps, tips, contributor_story, featured, is_sample, status, updated_at, review_note, reviewed_at, reviewed_by) overriding system value select id, created_at, owner, slug, title, description, category, topic_slugs, contributor, location, entry_date, image_path, image_alt, introduction, steps, tips, contributor_story, featured, is_sample, status, updated_at, review_note, reviewed_at, reviewed_by from json_populate_recordset(null::public.entries, E'[{"id":"7df36a4a-ae00-4dfd-a6e4-7faf7b69154e","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"preparing-palm-leaves-for-house-covering","title":"Preparing Palm Leaves for House Covering","description":"Before a single leaf touches the frame of a roof, it passes through many hands.","category":"Palm Leaf Preparation","topic_slugs":["palm-leaf-houses","palm-leaf-preparation"],"contributor":"Community Elder Interview","location":"Kampong Speu Province, Cambodia (sample)","entry_date":"March 2024","image_path":"/palm_leaf_houses.png","image_alt":"Bundles of palm leaves laid out to prepare for house covering","introduction":"Before a single leaf touches the frame of a roof, it passes through many hands. This entry documents the preparation stage as described by a community elder who learned the technique from her mother in the 1960s. Preparation is considered the foundation of a durable roof — leaves that are poorly chosen or poorly dried will not last a single rainy season.","steps":[{"title": "Selecting mature fronds", "description": "Only fully mature, unopened palm fronds are chosen. Younger leaves are too soft and tear easily; leaves that are too old have already begun to dry unevenly on the tree and become brittle."}, {"title": "Cutting in the early morning", "description": "Fronds are cut early in the day, while the plant retains moisture and the leaf fibers are more flexible, making them easier to bundle and transport without cracking."}, {"title": "Removing damaged leaflets", "description": "Each frond is checked by hand. Leaflets that are torn, insect-damaged, or discolored are trimmed away so they do not weaken the finished panel."}, {"title": "Bundling for transport", "description": "Cleaned fronds are tied into loose bundles with a length of vine or rope, spine-side out, to prevent the delicate leaflets from being crushed on the way back to the household."}],"tips":["Leaves cut during the dry season are said to hold their shape longer once woven.", "A frond that springs back after being gently bent is considered ready; one that stays folded is too old."],"contributor_story":"\\"My mother would wake before sunrise during harvest weeks. She always said the leaf remembers how it was cut — if you tear it in anger, it will tear again on the roof.\\" — as recalled by a community elder, sample contributor.","featured":true,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"759ba894-ed7e-4708-845e-31960197785a","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"the-cross-weave-pattern","title":"The Cross-Weave Pattern","description":"The cross-weave is the technique most families in this community used to bind loose leaflets into a single rigid panel strong enough to shed monsoon rain.","category":"Weaving Techniques","topic_slugs":["roof-covering","leaf-weaving"],"contributor":"Community Elder Interview","location":"Takeo Province, Cambodia (sample)","entry_date":"April 2024","image_path":"/roof_covering.jpg","image_alt":"Detail of a woven palm leaf roofing panel showing the cross pattern","introduction":"The cross-weave is the technique most families in this community used to bind loose leaflets into a single rigid panel strong enough to shed monsoon rain. This entry breaks the weave into its component folds, as demonstrated by a retired thatcher during a recorded interview.","steps":[{"title": "Folding over the spine", "description": "Each leaflet is folded over a central bamboo or wood spine so that two even lengths of leaf hang on either side."}, {"title": "Crossing alternate leaflets", "description": "Working down the spine, alternating leaflets are crossed over one another, left over right, then right over left, to lock them in place without any binding."}, {"title": "Compressing the weave", "description": "After every few crossings, the weaver presses the leaflets tightly together by hand so that no gaps remain for water to pass through."}, {"title": "Securing the row", "description": "A thin strip of split rattan or vine is threaded along the base of the row to hold the completed section firm before it is set aside to dry flat."}],"tips":["A tighter weave near the base of each panel helps prevent pooling water where roof rows will later overlap.", "Weaving is traditionally done in the shade to keep the leaves pliable for longer."],"contributor_story":"\\"It took me two rainy seasons of watching before my hands understood the rhythm. My grandmother never explained it in words — she just wove, and I copied.\\" — as recalled by a community contributor, sample entry.","featured":true,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"a104b530-8c73-45f7-820b-b21a28de9e63","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"raising-the-roof-frame","title":"Raising the Roof Frame","description":"A palm-leaf covering is only as good as the frame beneath it.","category":"House Construction","topic_slugs":["wall-covering","house-construction"],"contributor":"Family Interview, Contributor''s Uncle","location":"Kampong Chhnang Province, Cambodia (sample)","entry_date":"May 2024","image_path":"/wall_covering.jpg","image_alt":"Bamboo frame of a traditional house under construction","introduction":"A palm-leaf covering is only as good as the frame beneath it. This entry documents how one family in the community describes the traditional timber and bamboo frame used to support a steep, water-shedding roof pitch.","steps":[{"title": "Setting the ridge beam", "description": "A single long ridge beam is raised first, typically with the help of several neighbors, and leveled before any other framing begins."}, {"title": "Placing the rafters", "description": "Rafters are spaced evenly from the ridge down to the eaves, with spacing narrow enough to support the woven panels without sagging."}, {"title": "Adding horizontal purlins", "description": "Thinner bamboo purlins run horizontally across the rafters, creating a grid that each palm-leaf panel will be tied onto."}, {"title": "Checking the pitch", "description": "The roof''s steep angle is checked by eye against a nearby completed house, since a shallow pitch causes water to sit rather than drain."}],"tips":["A steeper pitch is favored in areas with heavier rainy-season downpours.", "Bamboo is often smoked over a low fire before use to discourage insects."],"contributor_story":"\\"When we raised our frame, half the village came to help lift the ridge beam. Nobody built alone — that was the tradition as much as the house itself.\\" — as recalled by a family contributor, sample entry.","featured":false,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"bda9a2c4-e448-49ce-baf9-07c8b7d84a19","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"tying-panels-to-the-roof-frame","title":"Tying Panels to the Roof Frame","description":"Attaching the panels is done in careful, overlapping rows, always starting at the eaves and working toward the ridge.","category":"Attachment Techniques","topic_slugs":["palm-leaf-preparation","roof-covering"],"contributor":"Community Elder Interview","location":"Kampong Speu Province, Cambodia (sample)","entry_date":"May 2024","image_path":"/palm_leaf_preparation.jpg","image_alt":"Woven palm leaf panels being tied to a roof frame","introduction":"Attaching the panels is done in careful, overlapping rows, always starting at the eaves and working toward the ridge, so that each higher row sheds water over the row below it — the same principle used with modern shingles.","steps":[{"title": "Aligning the first row", "description": "The bottom row of panels is aligned along the eave, overhanging slightly to direct rainwater away from the walls below."}, {"title": "Lashing to the purlins", "description": "Each panel is lashed to the bamboo purlins with split rattan or rope, tied at consistent intervals along the spine of the panel."}, {"title": "Overlapping each new row", "description": "Every subsequent row is laid to overlap roughly one-third to one-half of the row beneath it, doubling the water-shedding layer at every seam."}, {"title": "Capping the ridge", "description": "At the very top, panels are folded and lashed over the ridge beam itself, sealing the peak where two roof slopes meet."}],"tips":["Consistent overlap between rows matters more than the total number of panels used.", "Ridge capping is often reinforced yearly, since it takes the most direct sun and rain exposure."],"contributor_story":"\\"My father always tied the ridge himself. He said if the top failed, everything below it failed too, no matter how well it was woven.\\" — as recalled by a community elder, sample entry.","featured":true,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"97cba4b3-67ed-47cb-89fa-82dfed1c7e5f","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"seasonal-roof-repair","title":"Seasonal Roof Repair","description":"A well-built palm-leaf roof can last several years, but it is rarely left untouched.","category":"Maintenance & Repair","topic_slugs":["leaf-weaving","maintenance-repair"],"contributor":"Community Elder Interview","location":"Takeo Province, Cambodia (sample)","entry_date":"June 2024","image_path":"/leaf_weaving.jpg","image_alt":"A person repairing a section of a palm leaf roof","introduction":"A well-built palm-leaf roof can last several years, but it is rarely left untouched. This entry documents the yearly inspection and repair ritual described by a longtime resident, usually carried out in the weeks before the rainy season begins.","steps":[{"title": "Inspecting from inside", "description": "On a sunny day, the household checks the underside of the roof for any small points of light, which mark spots where leaves have thinned or cracked."}, {"title": "Marking weak panels", "description": "Weak spots are marked with a loose knot of grass or cloth so they can be found again once the family is back outside."}, {"title": "Weaving patch panels", "description": "Small replacement panels are woven using the same cross-weave technique, sized to match the section being replaced."}, {"title": "Re-lashing the patch", "description": "The old, damaged section is untied, removed, and the new patch is lashed into place using the same overlap principle as the original installation."}],"tips":["Repairs are best done in the dry season, when leaves are easier to source and weave.", "Checking for light spots from inside the house is faster and more reliable than inspecting the roof from outside."],"contributor_story":"\\"Every year before the rains, my whole family spent a morning walking the house, finding the thin spots. It became a kind of yearly ritual, almost like a small celebration before the wet season began.\\" — as recalled by a community elder, sample entry.","featured":false,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"b10fa18a-7a5b-4919-b619-133ecbf84bf9","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"the-family-house-in-kampong-speu","title":"The Family House in Kampong Speu","description":"This entry documents a single household''s house as an example of a still-standing, actively maintained palm-leaf roof.","category":"Traditional Houses","topic_slugs":["house-construction","traditional-house-types"],"contributor":"Household Visit and Interview","location":"Kampong Speu Province, Cambodia (sample)","entry_date":"July 2024","image_path":"/house_construction.jpg","image_alt":"A complete traditional house with a palm leaf roof, raised on wooden stilts","introduction":"This entry documents a single household''s house as an example of a still-standing, actively maintained palm-leaf roof. The house is raised on stilts, a common feature in the region that keeps the living space above seasonal floodwater and improves airflow beneath the covering.","steps":[{"title": "Elevated stilt structure", "description": "The house stands roughly two meters above ground on hardwood stilts, with the space below used for storage, shade, and tools during the day."}, {"title": "Open-sided living area", "description": "Walls are partial or woven from lighter material, allowing air to move freely beneath the deep-pitched, palm-leaf roof above."}, {"title": "Deep roof overhang", "description": "The roof extends well beyond the walls on all sides, protecting the timber structure and interior from direct rain and sun."}],"tips":["Deep overhangs reduce how often the walls and stilts need to be treated or replaced.", "Raised houses like this one are especially common in areas that flood seasonally."],"contributor_story":"\\"This roof has covered three generations of my family. We have replaced sections of it many times, but never all at once — it has always felt like the same roof, just renewed.\\" — as recalled by the household contributor, sample entry.","featured":true,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"07adf65d-00c2-44f6-ac42-f896d9bf3f88","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"drying-technique-for-longer-lasting-panels","title":"Drying Technique for Longer-Lasting Panels","description":"Unlike leaving leaves in direct sun, some households in this community favor a slower, shaded drying process, which they believe results in panels that last longer and resist cracking.","category":"Palm Leaf Preparation","topic_slugs":["traditional-house-types","palm-leaf-preparation"],"contributor":"Community Elder Interview","location":"Kampong Chhnang Province, Cambodia (sample)","entry_date":"August 2024","image_path":"/traditional_house_types.png","image_alt":"Palm leaf panels resting on a raised drying rack in the shade","introduction":"Unlike leaving leaves in direct sun, some households in this community favor a slower, shaded drying process, which they believe results in panels that last longer and resist cracking. This entry documents that approach.","steps":[{"title": "Building a raised rack", "description": "A simple bamboo rack is raised off the ground, allowing air to circulate on all sides of the drying leaves."}, {"title": "Drying in partial shade", "description": "Leaves are laid under a covered but open-sided structure, avoiding both direct sun and dampness from the ground."}, {"title": "Turning the leaves daily", "description": "Leaves are turned once a day for several days so that moisture leaves evenly from both sides."}],"tips":["Leaves dried too quickly in direct sun are said to become brittle and split during weaving.", "A gentle, even color across the dried leaf is used as a visual sign that drying was successful."],"contributor_story":"\\"Direct sun is fast, but fast is not always better. Slow drying in the shade was something my grandfather insisted on, even when the family was in a hurry to finish a roof.\\" — as recalled by a community elder, sample entry.","featured":false,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"315e66a6-a65a-4f8d-acbc-aaee392eb052","created_at":"2026-09-29T08:03:24.479546+00:00","owner":"c20a02f9-8778-4e6b-b001-2ff27604f78b","slug":"the-tools-of-a-traditional-thatcher","title":"The Tools of a Traditional Thatcher","description":"The tools involved in this craft are few, simple, and often handmade.","category":"Weaving Techniques","topic_slugs":["maintenance-repair","tools"],"contributor":"Community Elder Interview","location":"Takeo Province, Cambodia (sample)","entry_date":"August 2024","image_path":"/maintenance_repair.jpeg","image_alt":"A set of traditional hand tools used for palm leaf thatching","introduction":"The tools involved in this craft are few, simple, and often handmade. This entry documents the small set of tools one contributor still keeps and uses today, each with its own specific role.","steps":[{"title": "The cutting knife", "description": "A short, curved blade used both to harvest fronds from the tree and to trim damaged leaflets during preparation."}, {"title": "The splitting tool", "description": "A narrow wooden or bone tool used to split rattan and vine into thin strips for lashing panels to the frame."}, {"title": "The spine gauge", "description": "A length of bamboo used to check that each woven panel''s spine is a consistent width before it is attached to the roof."}],"tips":["Many older tools were handmade and passed down rather than purchased.", "A well-kept cutting knife is often mentioned as a source of pride among older thatchers."],"contributor_story":"\\"This knife belonged to my father. I have sharpened it more times than I can count, but I have never replaced it.\\" — as recalled by a community elder, sample entry.","featured":false,"is_sample":true,"status":"published","updated_at":"2026-09-29T08:03:24.479546+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"c132d55d-a2d3-4368-8889-258012685f4b","created_at":"2026-11-10T07:39:03.621635+00:00","owner":"1ca94fce-47de-4e48-bae4-31868318573d","slug":"fererw-f2e101cb","title":"fererw","description":"egwernjgkgvotyguihjoklcfghvbjnkml,tyiuhoijlknbmvhfguyiu","category":"Palm Leaf Preparation","topic_slugs":["palm-leaf-houses"],"contributor":"Sreytim Tak","location":null,"entry_date":null,"image_path":"https://aaaefyzeuiaoygbccwoh.supabase.co/storage/v1/object/public/photos/1ca94fce-47de-4e48-bae4-31868318573d/77be7ff9-221e-4224-9664-e97e27380460.png","image_alt":"erghwnao;v etbrenwo;jeiqwnewvoc er","introduction":"evrevedxfcgvhbjknlrt576y89uiojkhbgvfyhujknbmbvcfgyhujknbmb vghtyui9o","steps":[],"tips":[],"contributor_story":null,"featured":false,"is_sample":false,"status":"pending","updated_at":"2026-11-10T07:39:03.621635+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"6fda3eaf-a75a-49be-8ef7-cfd7bd9f2202","created_at":"2026-11-13T17:47:43.092738+00:00","owner":"86d44cb2-792f-4d90-a2d3-7c2dfd467a2a","slug":"ddd-7f898e47","title":"Ddd","description":"Ffff Susannah’s ahaha she aaia","category":"Attachment Techniques","topic_slugs":["leaf-weaving"],"contributor":"Xxxxszxcf","location":null,"entry_date":null,"image_path":"https://aaaefyzeuiaoygbccwoh.supabase.co/storage/v1/object/public/photos/86d44cb2-792f-4d90-a2d3-7c2dfd467a2a/d24367f6-4839-4b6a-8837-21fe7648721d.png","image_alt":"Frrrdddc. Dhsjwnbs d s s","introduction":"Fffffffffbsbs s x shakes. Dayna’s. Dhahwbsshs. She send sis s disks.","steps":[],"tips":[],"contributor_story":null,"featured":false,"is_sample":false,"status":"pending","updated_at":"2026-11-13T17:48:36.387462+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}, 
 {"id":"f1050321-ccc8-4258-a70c-ff8c3ef0ddc5","created_at":"2026-11-17T07:49:54.043895+00:00","owner":"a7339cf1-8e99-4214-824f-bbc66bba0100","slug":"wergt-e48b6046","title":"wergt","description":"wqertyuijhgbvfcxzdf bry3guyrgweugdwyfdveywvdvds ehvdyuewrjhabws evwfdwhfeagvryd3ukxwevg edgvshdgewh ewghvdgwevayudw ewvgav3rfyuegdwv ed yewyrvgfyewgywae yrgerfegvfeyrg 4yegrfy3gr yeehefgretg4 yegfrg u3e yhrgf4yugru32wery c egwrhdhggfgfdd  ffgerueryfd hfdgferyeyhfdvbhdgr hgry","category":"Palm Leaf Preparation","topic_slugs":["palm-leaf-houses","wall-covering"],"contributor":"qwtey56u","location":"asdfv","entry_date":null,"image_path":"https://aaaefyzeuiaoygbccwoh.supabase.co/storage/v1/object/public/photos/a7339cf1-8e99-4214-824f-bbc66bba0100/b03b6688-36d5-42f2-b36b-14d8b73e127d.webp","image_alt":"d fhhfhvweudyew","introduction":"s defhr4gyefjndd vgdherwkdmsnn dbgreilwkjsmn fdbfhbreguwehuudfbhe efbehdhbgerhie hrgdbgeru rheuhdjhfuesuhteinmvjtbg rhgbse;ruelfbgdbfrhebgyeyyerubdhfbguegryegrejnfefbr ehdbefeehbfrye erfbgyerhuweg","steps":[],"tips":[],"contributor_story":null,"featured":false,"is_sample":false,"status":"returned","updated_at":"2026-11-17T07:51:07.174177+00:00","review_note":"jup9uho8liujnhbgyuhj,oj;kikj","reviewed_at":"2026-11-17T07:51:06.498+00:00","reviewed_by":"c20a02f9-8778-4e6b-b001-2ff27604f78b"}, 
 {"id":"a0b61700-76b2-4d42-9271-c6b352871cb7","created_at":"2026-11-21T07:26:23.932711+00:00","owner":"507290b3-dcc2-48f8-9220-c5ae8c1c92a2","slug":"sunday-is-the-best-59bd80c5","title":"Sunday is the best","description":"Sunday best day ever","category":"Palm Leaf Preparation","topic_slugs":["palm-leaf-houses"],"contributor":"Happy Sunday","location":"Phnom Penh","entry_date":"2026","image_path":"https://aaaefyzeuiaoygbccwoh.supabase.co/storage/v1/object/public/photos/507290b3-dcc2-48f8-9220-c5ae8c1c92a2/8825aa84-a39e-453c-b556-1b8b7713bb42.png","image_alt":"The photo is a qr to sunday","introduction":"Nothing is great about Sunday","steps":[],"tips":[],"contributor_story":null,"featured":false,"is_sample":false,"status":"pending","updated_at":"2026-11-21T07:26:23.932711+00:00","review_note":null,"reviewed_at":null,"reviewed_by":null}]');

insert into public.archive_categories (id, name_en, name_km, sort_order, created_at) overriding system value select id, name_en, name_km, sort_order, created_at from json_populate_recordset(null::public.archive_categories, '[{"id":"palm-leaf-preparation","name_en":"Palm Leaf Preparation","name_km":"ការរៀបចំស្លឹកត្នោត","sort_order":1,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"weaving-techniques","name_en":"Weaving Techniques","name_km":"បច្ចេកទេសត្បាញ","sort_order":2,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"house-construction","name_en":"House Construction","name_km":"ការសាងសង់ផ្ទះ","sort_order":3,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"attachment-techniques","name_en":"Attachment Techniques","name_km":"បច្ចេកទេសភ្ជាប់","sort_order":4,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"maintenance-repair","name_en":"Maintenance & Repair","name_km":"ការថែទាំ និងជួសជុល","sort_order":5,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"traditional-houses","name_en":"Traditional Houses","name_km":"ផ្ទះប្រពៃណី","sort_order":6,"created_at":"2026-09-29T08:07:18.813558+00:00"}]');

insert into public.topics (slug, legacy_id, name_en, name_km, scope, description_en, description_km, sort_order, created_at) overriding system value select slug, legacy_id, name_en, name_km, scope, description_en, description_km, sort_order, created_at from json_populate_recordset(null::public.topics, '[{"slug":"palm-leaf-houses","legacy_id":"topic-palm-leaf-houses","name_en":"Palm-Leaf Houses","name_km":"ផ្ទះប្រក់ស្លឹកត្នោត","scope":"archive","description_en":"Explore traditional Khmer houses that use palm leaves as a natural material for roofing and walls.","description_km":null,"sort_order":1,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"roof-covering","legacy_id":"topic-roof-covering","name_en":"Roof Covering","name_km":"ការប្រក់ដំបូល","scope":"archive","description_en":"Discover how palm leaves are prepared, layered, and secured to create durable traditional roofing.","description_km":null,"sort_order":2,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"wall-covering","legacy_id":"topic-wall-covering","name_en":"Wall Covering","name_km":"ការបាំងជញ្ជាំង","scope":"archive","description_en":"Learn how palm leaves are woven, arranged, and attached to form natural walls that provide shade and ventilation.","description_km":null,"sort_order":3,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"palm-leaf-preparation","legacy_id":"topic-palm-leaf-preparation","name_en":"Palm Leaf Preparation","name_km":"ការរៀបចំស្លឹកត្នោត","scope":"archive","description_en":"Learn how palm leaves are selected, cut, dried, and prepared before being used for house construction.","description_km":null,"sort_order":4,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"leaf-weaving","legacy_id":"topic-leaf-weaving","name_en":"Leaf Weaving","name_km":"ការត្បាញស្លឹកត្នោត","scope":"archive","description_en":"Explore traditional methods of arranging, weaving, sewing, and binding palm leaves into usable panels.","description_km":null,"sort_order":5,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"house-construction","legacy_id":"topic-house-construction","name_en":"House Construction","name_km":"ការសាងសង់ផ្ទះ","scope":"archive","description_en":"Discover how prepared palm-leaf materials are attached to the wooden or bamboo structure of a traditional house.","description_km":null,"sort_order":6,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"traditional-house-types","legacy_id":"topic-traditional-house-types","name_en":"Traditional House Types","name_km":"ប្រភេទផ្ទះបែបប្រពៃណី","scope":"archive","description_en":"Explore different forms of traditional houses that incorporate palm leaves as part of their construction and covering.","description_km":null,"sort_order":7,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"maintenance-repair","legacy_id":"topic-maintenance-repair","name_en":"Maintenance & Repair","name_km":"ការថែទាំ និងជួសជុល","scope":"archive","description_en":"Learn traditional ways of maintaining, replacing, and repairing palm-leaf roofs and walls to extend their use.","description_km":null,"sort_order":8,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"palm-leaves","legacy_id":"topic-palm-leaves","name_en":"Palm Leaves","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":9,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"traditional-houses","legacy_id":"topic-traditional-houses","name_en":"Traditional Houses","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":10,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"weaving","legacy_id":"topic-weaving","name_en":"Weaving","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":12,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"preparing-leaves","legacy_id":"topic-preparing-leaves","name_en":"Preparing Leaves","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":13,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"attaching-palm-leaves","legacy_id":"topic-attaching-palm-leaves","name_en":"Attaching Palm Leaves","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":14,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"finished-houses","legacy_id":"topic-finished-houses","name_en":"Finished Houses","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":15,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"community-members","legacy_id":"topic-community-members","name_en":"Community Members","name_km":null,"scope":"gallery","description_en":null,"description_km":null,"sort_order":16,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"slug":"tools","legacy_id":"topic-tools","name_en":"Tools","name_km":null,"scope":"archive","description_en":null,"description_km":null,"sort_order":11,"created_at":"2026-09-29T08:07:18.813558+00:00"}]');

insert into public.people (id, slug, name, role, attribution_label, created_at) overriding system value select id, slug, name, role, attribution_label, created_at from json_populate_recordset(null::public.people, '[{"id":"person-01","slug":"yeay-sokha","name":"Yeay Sokha (sample name)","role":"weaver","attribution_label":null,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-02","slug":"ta-sarun","name":"Ta Sarun (sample name)","role":"householder","attribution_label":null,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-03","slug":"srey-neang","name":"Srey Neang (sample name)","role":"weaver","attribution_label":null,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-04","slug":"ta-vibol","name":"Ta Vibol (sample name)","role":"carpenter","attribution_label":null,"created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-community-elder","slug":"community-elder","name":null,"role":"anonymous-contributor","attribution_label":"Community Elder Interview","created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-family-uncle","slug":"family-uncle","name":null,"role":"anonymous-contributor","attribution_label":"Family Interview, Contributor''s Uncle","created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-household-visit","slug":"household-visit","name":null,"role":"anonymous-contributor","attribution_label":"Household Visit and Interview","created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-sample-archive","slug":"sample-archive-entry","name":null,"role":"sample","attribution_label":"Sample Archive Entry","created_at":"2026-09-29T08:07:18.813558+00:00"}, 
 {"id":"person-sample-household","slug":"sample-household-visit","name":null,"role":"sample","attribution_label":"Household Visit, Sample Entry","created_at":"2026-09-29T08:07:18.813558+00:00"}]');

insert into public.profiles (id, display_name, role, preferred_language, created_at, updated_at) overriding system value select id, display_name, role, preferred_language, created_at, updated_at from json_populate_recordset(null::public.profiles, '[{"id":"a7339cf1-8e99-4214-824f-bbc66bba0100","display_name":"rothanayorn268@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-10-06T08:06:33.953118+00:00","updated_at":"2026-10-27T07:22:14.992225+00:00"}, 
 {"id":"44a4159f-15b0-4679-a7bb-f6c5b0daa6f9","display_name":"1234@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-10-06T07:28:40.880407+00:00","updated_at":"2026-11-08T15:06:59.834773+00:00"}, 
 {"id":"d3d256dd-3c0e-4178-880a-b180bac908e9","display_name":"abcmno100@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-10-09T06:53:54.872647+00:00","updated_at":"2026-11-08T15:06:59.834773+00:00"}, 
 {"id":"01d99e43-cb17-47ff-b643-695986a52422","display_name":"francemilk6jan@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-10-27T06:55:47.922666+00:00","updated_at":"2026-11-08T15:06:59.834773+00:00"}, 
 {"id":"c20a02f9-8778-4e6b-b001-2ff27604f78b","display_name":"sreytimt@gmail.com","role":"admin","preferred_language":"en","created_at":"2026-11-08T15:06:59.834773+00:00","updated_at":"2026-11-08T15:18:12.396313+00:00"}, 
 {"id":"206738d4-680b-431b-aaa3-45dbb775cc9e","display_name":"phum.ai.cambodia@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-08T15:45:28.69874+00:00","updated_at":"2026-11-08T15:45:28.69874+00:00"}, 
 {"id":"1ca94fce-47de-4e48-bae4-31868318573d","display_name":"sastrahubbytechey@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-10T07:32:58.844509+00:00","updated_at":"2026-11-10T07:32:58.844509+00:00"}, 
 {"id":"6a5c3052-3cf2-476f-9723-c67a06dccae7","display_name":"user123@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-13T16:37:54.964815+00:00","updated_at":"2026-11-13T16:37:54.964815+00:00"}, 
 {"id":"86d44cb2-792f-4d90-a2d3-7c2dfd467a2a","display_name":"hello@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-13T17:46:03.278395+00:00","updated_at":"2026-11-13T17:46:03.278395+00:00"}, 
 {"id":"83a99042-1b03-48be-ba3f-9a5312ec211f","display_name":"jesse.orndorff+s3-001-taksreytim@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-19T04:47:40.576007+00:00","updated_at":"2026-11-19T04:47:40.576007+00:00"}, 
 {"id":"507290b3-dcc2-48f8-9220-c5ae8c1c92a2","display_name":"limhouykea@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-21T07:24:33.043391+00:00","updated_at":"2026-11-21T07:24:33.043391+00:00"}, 
 {"id":"868e6afe-0909-4dae-8e06-57d02589c727","display_name":"jesse.orndorff+final-001-taksreytim@gmail.com","role":"contributor","preferred_language":"en","created_at":"2026-11-24T02:49:57.425942+00:00","updated_at":"2026-11-24T02:49:57.425942+00:00"}]');

insert into public.super_admins (email, note, created_at) overriding system value select email, note, created_at from json_populate_recordset(null::public.super_admins, '[{"email":"hidden-69995ac645@example.invalid","note":"Archive owner - full control of entries and roles","created_at":"2026-11-08T15:18:12.396313+00:00"}]');

alter table public.entries add constraint entries_steps_check CHECK ((jsonb_typeof(steps) = 'array'::text)) NOT VALID;
alter table public.entries add constraint entries_tips_check CHECK ((jsonb_typeof(tips) = 'array'::text)) NOT VALID;
alter table public.archive_categories add constraint archive_categories_id_check CHECK ((id ~ '^[a-z0-9-]+$'::text)) NOT VALID;
alter table public.topics add constraint topics_slug_check CHECK ((slug ~ '^[a-z0-9-]+$'::text)) NOT VALID;
alter table public.topics add constraint topics_scope_check CHECK ((scope = ANY (ARRAY['archive'::text, 'gallery'::text]))) NOT VALID;
alter table public.people add constraint people_id_check CHECK ((id ~ '^person-[a-z0-9-]+$'::text)) NOT VALID;
alter table public.people add constraint people_role_check CHECK ((role = ANY (ARRAY['weaver'::text, 'householder'::text, 'carpenter'::text, 'anonymous-contributor'::text, 'sample'::text]))) NOT VALID;
alter table public.profiles add constraint profiles_role_check CHECK ((role = ANY (ARRAY['reader'::text, 'contributor'::text, 'editor'::text, 'admin'::text]))) NOT VALID;
alter table public.profiles add constraint profiles_preferred_language_check CHECK ((preferred_language = ANY (ARRAY['en'::text, 'km'::text]))) NOT VALID;
alter table public.stories add constraint stories_id_check CHECK ((id ~ '^story-[0-9]{2,}$'::text)) NOT VALID;
alter table public.stories add constraint stories_full_story_check CHECK ((jsonb_typeof(full_story) = 'array'::text)) NOT VALID;
alter table public.stories add constraint stories_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'archived'::text]))) NOT VALID;
alter table public.archive_entries add constraint archive_entries_id_check CHECK ((id ~ '^arch-[0-9]{2,}$'::text)) NOT VALID;
alter table public.archive_entries add constraint archive_entries_steps_check CHECK ((jsonb_typeof(steps) = 'array'::text)) NOT VALID;
alter table public.archive_entries add constraint archive_entries_tips_check CHECK ((jsonb_typeof(tips) = 'array'::text)) NOT VALID;
alter table public.archive_entries add constraint archive_entries_related_images_check CHECK ((jsonb_typeof(related_images) = 'array'::text)) NOT VALID;
alter table public.archive_entries add constraint archive_entries_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'archived'::text]))) NOT VALID;
alter table public.technique_steps add constraint technique_steps_id_check CHECK ((id ~ '^step-[0-9]{2}-[a-z0-9-]+$'::text)) NOT VALID;
alter table public.technique_steps add constraint technique_steps_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'archived'::text]))) NOT VALID;
alter table public.gallery_images add constraint gallery_images_id_check CHECK ((id ~ '^gal-[0-9]{2,}$'::text)) NOT VALID;
alter table public.gallery_images add constraint gallery_images_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'published'::text, 'archived'::text]))) NOT VALID;
alter table public.entries add constraint entries_review_note_length CHECK (((review_note IS NULL) OR ((char_length(btrim(review_note)) >= 1) AND (char_length(btrim(review_note)) <= 500)))) NOT VALID;
alter table public.super_admins add constraint super_admins_email_check CHECK ((email = lower(email))) NOT VALID;
alter table public.entries add constraint entries_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'published'::text, 'returned'::text]))) NOT VALID;
alter table public.entries add constraint entries_owner_fkey FOREIGN KEY (owner) REFERENCES auth.users(id) NOT VALID;
alter table public.profiles add constraint profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.stories add constraint stories_person_id_fkey FOREIGN KEY (person_id) REFERENCES people(id) ON DELETE SET NULL NOT VALID;
alter table public.archive_entries add constraint archive_entries_category_id_fkey FOREIGN KEY (category_id) REFERENCES archive_categories(id) ON DELETE RESTRICT NOT VALID;
alter table public.archive_entries add constraint archive_entries_person_id_fkey FOREIGN KEY (person_id) REFERENCES people(id) ON DELETE SET NULL NOT VALID;
alter table public.archive_entries add constraint archive_entries_source_story_id_fkey FOREIGN KEY (source_story_id) REFERENCES stories(id) ON DELETE SET NULL NOT VALID;
alter table public.archive_entries add constraint archive_entries_created_by_fkey FOREIGN KEY (created_by) REFERENCES profiles(id) ON DELETE SET NULL NOT VALID;
alter table public.technique_steps add constraint technique_steps_tip_source_entry_id_fkey FOREIGN KEY (tip_source_entry_id) REFERENCES archive_entries(id) ON DELETE SET NULL NOT VALID;
alter table public.gallery_images add constraint gallery_images_topic_slug_fkey FOREIGN KEY (topic_slug) REFERENCES topics(slug) ON DELETE RESTRICT NOT VALID;
alter table public.gallery_images add constraint gallery_images_person_id_fkey FOREIGN KEY (person_id) REFERENCES people(id) ON DELETE SET NULL NOT VALID;
alter table public.entry_stories add constraint entry_stories_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES archive_entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_stories add constraint entry_stories_story_id_fkey FOREIGN KEY (story_id) REFERENCES stories(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_steps add constraint entry_steps_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES archive_entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_steps add constraint entry_steps_step_id_fkey FOREIGN KEY (step_id) REFERENCES technique_steps(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_gallery add constraint entry_gallery_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES archive_entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_gallery add constraint entry_gallery_image_id_fkey FOREIGN KEY (image_id) REFERENCES gallery_images(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_topics add constraint entry_topics_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES archive_entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_topics add constraint entry_topics_topic_slug_fkey FOREIGN KEY (topic_slug) REFERENCES topics(slug) ON DELETE RESTRICT NOT VALID;
alter table public.story_gallery add constraint story_gallery_story_id_fkey FOREIGN KEY (story_id) REFERENCES stories(id) ON DELETE CASCADE NOT VALID;
alter table public.story_gallery add constraint story_gallery_image_id_fkey FOREIGN KEY (image_id) REFERENCES gallery_images(id) ON DELETE CASCADE NOT VALID;
alter table public.step_gallery add constraint step_gallery_step_id_fkey FOREIGN KEY (step_id) REFERENCES technique_steps(id) ON DELETE CASCADE NOT VALID;
alter table public.step_gallery add constraint step_gallery_image_id_fkey FOREIGN KEY (image_id) REFERENCES gallery_images(id) ON DELETE CASCADE NOT VALID;
alter table public.entries add constraint entries_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES auth.users(id) ON DELETE SET NULL NOT VALID;

alter table public.entries enable row level security;
alter table public.archive_categories enable row level security;
alter table public.topics enable row level security;
alter table public.people enable row level security;
alter table public.profiles enable row level security;
alter table public.stories enable row level security;
alter table public.archive_entries enable row level security;
alter table public.technique_steps enable row level security;
alter table public.gallery_images enable row level security;
alter table public.entry_stories enable row level security;
alter table public.entry_steps enable row level security;
alter table public.entry_gallery enable row level security;
alter table public.entry_topics enable row level security;
alter table public.story_gallery enable row level security;
alter table public.step_gallery enable row level security;
alter table public.super_admins enable row level security;

drop policy if exists categories_editor_all on public.archive_categories;
create policy categories_editor_all on public.archive_categories as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists categories_public_read on public.archive_categories;
create policy categories_public_read on public.archive_categories as PERMISSIVE for SELECT to public
  using (true);

drop policy if exists archive_entries_editor_all on public.archive_entries;
create policy archive_entries_editor_all on public.archive_entries as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists archive_entries_public_read on public.archive_entries;
create policy archive_entries_public_read on public.archive_entries as PERMISSIVE for SELECT to public
  using ((status = 'published'::text));

drop policy if exists entries_admin_delete on public.entries;
create policy entries_admin_delete on public.entries as PERMISSIVE for DELETE to authenticated
  using (is_admin());

drop policy if exists entries_admin_update on public.entries;
create policy entries_admin_update on public.entries as PERMISSIVE for UPDATE to authenticated
  using (is_admin())
  with check (is_admin());

drop policy if exists entries_editor_read on public.entries;
create policy entries_editor_read on public.entries as PERMISSIVE for SELECT to authenticated
  using (is_editor());

drop policy if exists entries_editor_update on public.entries;
create policy entries_editor_update on public.entries as PERMISSIVE for UPDATE to authenticated
  using (is_editor())
  with check (is_editor());

drop policy if exists entries_owner_delete on public.entries;
create policy entries_owner_delete on public.entries as PERMISSIVE for DELETE to authenticated
  using (((owner = ( SELECT auth.uid() AS uid)) AND (status = ANY (ARRAY['pending'::text, 'returned'::text]))));

drop policy if exists entries_owner_insert on public.entries;
create policy entries_owner_insert on public.entries as PERMISSIVE for INSERT to authenticated
  with check (((owner = ( SELECT auth.uid() AS uid)) AND (( SELECT current_profile_role() AS current_profile_role) = ANY (ARRAY['contributor'::text, 'editor'::text, 'admin'::text]))));

drop policy if exists entries_owner_read on public.entries;
create policy entries_owner_read on public.entries as PERMISSIVE for SELECT to authenticated
  using ((owner = ( SELECT auth.uid() AS uid)));

drop policy if exists entries_owner_update on public.entries;
create policy entries_owner_update on public.entries as PERMISSIVE for UPDATE to authenticated
  using (((owner = ( SELECT auth.uid() AS uid)) AND (status = ANY (ARRAY['pending'::text, 'returned'::text, 'published'::text]))))
  with check (((owner = ( SELECT auth.uid() AS uid)) AND (status = ANY (ARRAY['pending'::text, 'returned'::text]))));

drop policy if exists entries_public_published on public.entries;
create policy entries_public_published on public.entries as PERMISSIVE for SELECT to anon, authenticated
  using ((status = 'published'::text));

drop policy if exists entry_gallery_editor_all on public.entry_gallery;
create policy entry_gallery_editor_all on public.entry_gallery as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists entry_gallery_public_read on public.entry_gallery;
create policy entry_gallery_public_read on public.entry_gallery as PERMISSIVE for SELECT to public
  using (entry_is_published(entry_id));

drop policy if exists entry_steps_editor_all on public.entry_steps;
create policy entry_steps_editor_all on public.entry_steps as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists entry_steps_public_read on public.entry_steps;
create policy entry_steps_public_read on public.entry_steps as PERMISSIVE for SELECT to public
  using (entry_is_published(entry_id));

drop policy if exists entry_stories_editor_all on public.entry_stories;
create policy entry_stories_editor_all on public.entry_stories as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists entry_stories_public_read on public.entry_stories;
create policy entry_stories_public_read on public.entry_stories as PERMISSIVE for SELECT to public
  using (entry_is_published(entry_id));

drop policy if exists entry_topics_editor_all on public.entry_topics;
create policy entry_topics_editor_all on public.entry_topics as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists entry_topics_public_read on public.entry_topics;
create policy entry_topics_public_read on public.entry_topics as PERMISSIVE for SELECT to public
  using (entry_is_published(entry_id));

drop policy if exists gallery_images_editor_all on public.gallery_images;
create policy gallery_images_editor_all on public.gallery_images as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists gallery_images_public_read on public.gallery_images;
create policy gallery_images_public_read on public.gallery_images as PERMISSIVE for SELECT to public
  using ((status = 'published'::text));

drop policy if exists people_editor_all on public.people;
create policy people_editor_all on public.people as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists profiles_admin_all on public.profiles;
create policy profiles_admin_all on public.profiles as PERMISSIVE for ALL to public
  using (is_admin())
  with check (is_admin());

drop policy if exists profiles_select_self on public.profiles;
create policy profiles_select_self on public.profiles as PERMISSIVE for SELECT to public
  using ((id = ( SELECT auth.uid() AS uid)));

drop policy if exists profiles_update_self on public.profiles;
create policy profiles_update_self on public.profiles as PERMISSIVE for UPDATE to public
  using ((id = ( SELECT auth.uid() AS uid)))
  with check (((id = ( SELECT auth.uid() AS uid)) AND (role = current_profile_role())));

drop policy if exists step_gallery_editor_all on public.step_gallery;
create policy step_gallery_editor_all on public.step_gallery as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists step_gallery_public_read on public.step_gallery;
create policy step_gallery_public_read on public.step_gallery as PERMISSIVE for SELECT to public
  using (step_is_published(step_id));

drop policy if exists stories_editor_all on public.stories;
create policy stories_editor_all on public.stories as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists stories_public_read on public.stories;
create policy stories_public_read on public.stories as PERMISSIVE for SELECT to public
  using ((status = 'published'::text));

drop policy if exists story_gallery_editor_all on public.story_gallery;
create policy story_gallery_editor_all on public.story_gallery as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists story_gallery_public_read on public.story_gallery;
create policy story_gallery_public_read on public.story_gallery as PERMISSIVE for SELECT to public
  using (story_is_published(story_id));

drop policy if exists technique_steps_editor_all on public.technique_steps;
create policy technique_steps_editor_all on public.technique_steps as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists technique_steps_public_read on public.technique_steps;
create policy technique_steps_public_read on public.technique_steps as PERMISSIVE for SELECT to public
  using ((status = 'published'::text));

drop policy if exists topics_editor_all on public.topics;
create policy topics_editor_all on public.topics as PERMISSIVE for ALL to public
  using (is_editor())
  with check (is_editor());

drop policy if exists topics_public_read on public.topics;
create policy topics_public_read on public.topics as PERMISSIVE for SELECT to public
  using (true);

drop policy if exists archive_media_editor_delete on storage.objects;
create policy archive_media_editor_delete on storage.objects as PERMISSIVE for DELETE to authenticated
  using (((bucket_id = 'archive-media'::text) AND is_editor()));

drop policy if exists archive_media_editor_insert on storage.objects;
create policy archive_media_editor_insert on storage.objects as PERMISSIVE for INSERT to authenticated
  with check (((bucket_id = 'archive-media'::text) AND is_editor()));

drop policy if exists archive_media_editor_update on storage.objects;
create policy archive_media_editor_update on storage.objects as PERMISSIVE for UPDATE to authenticated
  using (((bucket_id = 'archive-media'::text) AND is_editor()))
  with check (((bucket_id = 'archive-media'::text) AND is_editor()));

drop policy if exists archive_media_public_read on storage.objects;
create policy archive_media_public_read on storage.objects as PERMISSIVE for SELECT to public
  using ((bucket_id = 'archive-media'::text));

drop policy if exists "contributors delete their own photos" on storage.objects;
create policy "contributors delete their own photos" on storage.objects as PERMISSIVE for DELETE to authenticated
  using (((bucket_id = 'photos'::text) AND ((storage.foldername(name))[1] = ( SELECT (auth.uid())::text AS uid))));

drop policy if exists "contributors upload into their own folder" on storage.objects;
create policy "contributors upload into their own folder" on storage.objects as PERMISSIVE for INSERT to authenticated
  with check (((bucket_id = 'photos'::text) AND ((storage.foldername(name))[1] = ( SELECT (auth.uid())::text AS uid))));

drop policy if exists photos_admin_delete on storage.objects;
create policy photos_admin_delete on storage.objects as PERMISSIVE for DELETE to authenticated
  using (((bucket_id = 'photos'::text) AND is_admin()));

CREATE TRIGGER archive_entries_refresh_search AFTER INSERT OR UPDATE OF title_en, title_km, description_en, description_km, contributor ON public.archive_entries FOR EACH ROW EXECUTE FUNCTION archive_entries_search_trigger();
CREATE TRIGGER entry_topics_refresh_search AFTER INSERT OR DELETE OR UPDATE ON public.entry_topics FOR EACH ROW EXECUTE FUNCTION entry_topics_search_trigger();
CREATE TRIGGER set_updated_at_profiles BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER set_updated_at_archive_entries BEFORE UPDATE ON public.archive_entries FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER set_updated_at_stories BEFORE UPDATE ON public.stories FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER set_updated_at_technique_steps BEFORE UPDATE ON public.technique_steps FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER set_updated_at_gallery_images BEFORE UPDATE ON public.gallery_images FOR EACH ROW EXECUTE FUNCTION set_updated_at();
drop trigger if exists on_auth_user_created on auth.users;
CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION handle_new_user();
CREATE TRIGGER prevent_profile_role_escalation BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION prevent_profile_role_escalation();
CREATE TRIGGER set_updated_at_entries BEFORE UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER enforce_contribution_rules BEFORE INSERT OR UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION enforce_contribution_rules();
CREATE TRIGGER prevent_owner_moderation_changes BEFORE UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION prevent_owner_moderation_changes();

revoke all on table public.entries from anon, authenticated;
grant maintain, references, select, trigger, truncate on table public.entries to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entries to authenticated;
revoke all on table public.archive_categories from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.archive_categories to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.archive_categories to authenticated;
revoke all on table public.topics from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.topics to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.topics to authenticated;
revoke all on table public.people from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.people to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.people to authenticated;
revoke all on table public.profiles from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.profiles to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.profiles to authenticated;
revoke all on table public.stories from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.stories to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.stories to authenticated;
revoke all on table public.archive_entries from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.archive_entries to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.archive_entries to authenticated;
revoke all on table public.technique_steps from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.technique_steps to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.technique_steps to authenticated;
revoke all on table public.gallery_images from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.gallery_images to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.gallery_images to authenticated;
revoke all on table public.entry_stories from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_stories to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_stories to authenticated;
revoke all on table public.entry_steps from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_steps to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_steps to authenticated;
revoke all on table public.entry_gallery from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_gallery to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_gallery to authenticated;
revoke all on table public.entry_topics from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_topics to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.entry_topics to authenticated;
revoke all on table public.story_gallery from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.story_gallery to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.story_gallery to authenticated;
revoke all on table public.step_gallery from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.step_gallery to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.step_gallery to authenticated;
revoke all on table public.public_people from anon, authenticated;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.public_people to anon;
grant delete, insert, maintain, references, select, trigger, truncate, update on table public.public_people to authenticated;
revoke all on table public.super_admins from anon, authenticated;

revoke all on function set_updated_at() from public, anon, authenticated;
revoke all on function refresh_entry_search_text(text) from public, anon, authenticated;
revoke all on function archive_entries_search_trigger() from public, anon, authenticated;
grant execute on function archive_entries_search_trigger() to public;
grant execute on function archive_entries_search_trigger() to anon;
grant execute on function archive_entries_search_trigger() to authenticated;
revoke all on function entry_topics_search_trigger() from public, anon, authenticated;
grant execute on function entry_topics_search_trigger() to public;
grant execute on function entry_topics_search_trigger() to anon;
grant execute on function entry_topics_search_trigger() to authenticated;
revoke all on function current_profile_role() from public, anon, authenticated;
grant execute on function current_profile_role() to public;
grant execute on function current_profile_role() to anon;
grant execute on function current_profile_role() to authenticated;
revoke all on function is_editor() from public, anon, authenticated;
grant execute on function is_editor() to public;
grant execute on function is_editor() to anon;
grant execute on function is_editor() to authenticated;
revoke all on function is_admin() from public, anon, authenticated;
grant execute on function is_admin() to public;
grant execute on function is_admin() to anon;
grant execute on function is_admin() to authenticated;
revoke all on function entry_is_published(text) from public, anon, authenticated;
grant execute on function entry_is_published(text) to public;
grant execute on function entry_is_published(text) to anon;
grant execute on function entry_is_published(text) to authenticated;
revoke all on function story_is_published(text) from public, anon, authenticated;
grant execute on function story_is_published(text) to public;
grant execute on function story_is_published(text) to anon;
grant execute on function story_is_published(text) to authenticated;
revoke all on function step_is_published(text) from public, anon, authenticated;
grant execute on function step_is_published(text) to public;
grant execute on function step_is_published(text) to anon;
grant execute on function step_is_published(text) to authenticated;
revoke all on function handle_new_user() from public, anon, authenticated;
revoke all on function enforce_contribution_rules() from public, anon, authenticated;
revoke all on function prevent_owner_moderation_changes() from public, anon, authenticated;
revoke all on function prevent_profile_role_escalation() from public, anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('archive-media', 'archive-media', 't', '10485760', '{image/jpeg,image/png,image/webp,image/gif,image/svg+xml}') on conflict (id) do nothing;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('photos', 'photos', 't', '5242880', '{image/jpeg,image/png,image/webp}') on conflict (id) do nothing;

commit;