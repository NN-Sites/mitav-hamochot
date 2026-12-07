-- =====================================================================
--  סקר מיטב המוחות — סכמת Supabase
--  הריצו את כל הקובץ הזה פעם אחת ב-Supabase → SQL Editor → Run
--  אפשר להריץ אותו שוב בבטחה. אחרי ההרצה — קבעו את מייל האדמין (ראו README).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- טבלאות ----------
create table if not exists public.surveys (
  id           bigint generated always as identity primary key,
  number       int  not null unique,
  title        text not null,
  description  text,
  questions    jsonb not null default '[]'::jsonb,
  is_active    boolean not null default false,
  strict_ip    boolean not null default true,   -- true = הצבעה אחת לכל IP
  show_results boolean not null default false,  -- להציג תוצאות לתלמידים אחרי ההצבעה
  created_at   timestamptz not null default now()
);

create table if not exists public.responses (
  id         bigint generated always as identity primary key,
  survey_id  bigint not null references public.surveys(id) on delete cascade,
  ip_hash    text not null,      -- ה-IP נשמר רק כגיבוב (hash), לא כטקסט גלוי
  device_id  text,
  answers    jsonb not null,
  created_at timestamptz not null default now()
);
create index if not exists responses_survey_ip_idx on public.responses (survey_id, ip_hash);

create table if not exists public.admin_settings (
  id          int primary key default 1 check (id = 1),
  salt        text not null default encode(extensions.gen_random_bytes(16), 'hex'),
  admin_email text   -- רק המייל הזה (מאומת) יכול להיכנס לדף האדמין
);
alter table public.admin_settings add column if not exists admin_email text;
alter table public.admin_settings drop column if exists password_hash;
insert into public.admin_settings (id) values (1) on conflict (id) do nothing;

-- ניקוי גרסה ישנה (התחברות בסיסמה)
drop function if exists public._check_admin(text);
drop function if exists public.admin_login(text);
drop function if exists public.admin_list_surveys(text);
drop function if exists public.admin_get_survey(text, bigint);
drop function if exists public.admin_save_survey(text, jsonb);
drop function if exists public.admin_set_active(text, bigint, boolean);
drop function if exists public.admin_delete_survey(text, bigint);
drop function if exists public.admin_delete_response(text, bigint);
drop function if exists public.admin_change_password(text, text);

-- אף אחד לא ניגש לטבלאות ישירות — רק דרך הפונקציות למטה
alter table public.surveys        enable row level security;
alter table public.responses      enable row level security;
alter table public.admin_settings enable row level security;
revoke all on public.surveys, public.responses, public.admin_settings from anon, authenticated;

-- ---------- עזרים פנימיים ----------
create or replace function public._client_ip() returns text
language plpgsql stable as $$
declare h json; ip text;
begin
  h := nullif(current_setting('request.headers', true), '')::json;
  if h is null then return 'unknown'; end if;
  ip := coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', split_part(h->>'x-forwarded-for', ',', 1));
  return coalesce(nullif(trim(ip), ''), 'unknown');
end $$;

create or replace function public._ip_hash() returns text
language sql stable security definer set search_path = public, extensions as $$
  select encode(digest(public._client_ip() || (select salt from public.admin_settings where id = 1), 'sha256'), 'hex');
$$;

create or replace function public._has_voted(p_survey bigint, p_strict boolean, p_device text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (
    select 1 from public.responses r
    where r.survey_id = p_survey
      and r.ip_hash = public._ip_hash()
      and (p_strict or r.device_id is not distinct from p_device)
  );
$$;

create or replace function public._public_results(p_survey bigint) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'total', (select count(*) from public.responses where survey_id = p_survey),
    'counts', coalesce((
      select jsonb_object_agg(qid, counts) from (
        select q->>'id' as qid,
               (select coalesce(jsonb_object_agg(v, c), '{}'::jsonb) from (
                  select r.answers->>(q->>'id') as v, count(*) as c
                  from public.responses r
                  where r.survey_id = p_survey and r.answers ? (q->>'id')
                  group by 1) x) as counts
        from public.surveys s, jsonb_array_elements(s.questions) q
        where s.id = p_survey and q->>'type' = 'choice'
      ) t), '{}'::jsonb)
  );
$$;

create or replace function public._check_admin() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null or not exists (
    select 1 from auth.users u, public.admin_settings a
    where u.id = auth.uid() and a.id = 1
      and u.email_confirmed_at is not null
      and a.admin_email is not null
      and lower(u.email) = lower(trim(a.admin_email))
  ) then
    raise exception 'אין הרשאת ניהול לחשבון הזה' using errcode = '42501', hint = 'not_admin';
  end if;
end $$;

-- ---------- פונקציות ציבוריות (תלמידים) ----------
create or replace function public.get_active_survey(p_device text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s public.surveys; v boolean;
begin
  select * into s from public.surveys where is_active order by number desc limit 1;
  if not found then return jsonb_build_object('survey', null); end if;
  v := public._has_voted(s.id, s.strict_ip, p_device);
  return jsonb_build_object(
    'survey', jsonb_build_object('id', s.id, 'number', s.number, 'title', s.title,
                                 'description', s.description, 'questions', s.questions,
                                 'show_results', s.show_results),
    'voted', v,
    'results', case when v and s.show_results then public._public_results(s.id) end
  );
end $$;

create or replace function public.submit_vote(p_survey_id bigint, p_answers jsonb, p_device text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s public.surveys; h text;
begin
  select * into s from public.surveys where id = p_survey_id and is_active;
  if not found then raise exception 'הסקר הזה כבר לא פעיל'; end if;
  if jsonb_typeof(p_answers) <> 'object' or length(p_answers::text) > 20000 then
    raise exception 'תשובות לא תקינות';
  end if;
  h := public._ip_hash();
  perform pg_advisory_xact_lock(hashtext(p_survey_id::text || h));
  if public._has_voted(s.id, s.strict_ip, p_device) then
    raise exception 'כבר הצבעת בסקר הזה' using hint = 'already_voted';
  end if;
  insert into public.responses (survey_id, ip_hash, device_id, answers)
  values (s.id, h, left(p_device, 64), p_answers);
  return jsonb_build_object('ok', true,
    'results', case when s.show_results then public._public_results(s.id) end);
end $$;

-- ---------- פונקציות אדמין ----------
create or replace function public.admin_login() returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin perform public._check_admin(); return true; end $$;

create or replace function public.admin_list_surveys() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._check_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', s.id, 'number', s.number, 'title', s.title, 'is_active', s.is_active,
      'strict_ip', s.strict_ip, 'show_results', s.show_results, 'created_at', s.created_at,
      'question_count', jsonb_array_length(s.questions),
      'responses', (select count(*) from public.responses r where r.survey_id = s.id)
    ) order by s.number desc)
    from public.surveys s), '[]'::jsonb);
end $$;

create or replace function public.admin_get_survey(p_survey_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._check_admin();
  return (
    select jsonb_build_object(
      'survey', to_jsonb(s),
      'responses', coalesce((
        select jsonb_agg(jsonb_build_object('id', r.id, 'created_at', r.created_at,
                 'ip_tag', left(r.ip_hash, 6), 'answers', r.answers) order by r.created_at desc)
        from public.responses r where r.survey_id = s.id), '[]'::jsonb))
    from public.surveys s where s.id = p_survey_id);
end $$;

create or replace function public.admin_save_survey(p_survey jsonb) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare v_id bigint; v_num int;
begin
  perform public._check_admin();
  v_num := nullif(p_survey->>'number', '')::int;
  if nullif(p_survey->>'id', '') is null then
    insert into public.surveys (number, title, description, questions, strict_ip, show_results)
    values (coalesce(v_num, (select coalesce(max(number), 0) + 1 from public.surveys)),
            p_survey->>'title', p_survey->>'description',
            coalesce(p_survey->'questions', '[]'::jsonb),
            coalesce((p_survey->>'strict_ip')::boolean, true),
            coalesce((p_survey->>'show_results')::boolean, false))
    returning id into v_id;
  else
    update public.surveys set
      number       = coalesce(v_num, number),
      title        = p_survey->>'title',
      description  = p_survey->>'description',
      questions    = coalesce(p_survey->'questions', questions),
      strict_ip    = coalesce((p_survey->>'strict_ip')::boolean, strict_ip),
      show_results = coalesce((p_survey->>'show_results')::boolean, show_results)
    where id = (p_survey->>'id')::bigint
    returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.admin_set_active(p_survey_id bigint, p_active boolean) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._check_admin();
  if p_active then update public.surveys set is_active = false where id <> p_survey_id and is_active; end if;
  update public.surveys set is_active = p_active where id = p_survey_id;
end $$;

create or replace function public.admin_delete_survey(p_survey_id bigint) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._check_admin();
  delete from public.surveys where id = p_survey_id;
end $$;

create or replace function public.admin_delete_response(p_response_id bigint) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public._check_admin();
  delete from public.responses where id = p_response_id;
end $$;

-- ---------- הרשאות ----------
revoke execute on function public._client_ip(), public._ip_hash(), public._has_voted(bigint, boolean, text),
  public._public_results(bigint), public._check_admin() from public, anon, authenticated;

grant execute on function public.get_active_survey(text), public.submit_vote(bigint, jsonb, text) to anon, authenticated;

revoke execute on function public.admin_login(), public.admin_list_surveys(), public.admin_get_survey(bigint),
  public.admin_save_survey(jsonb), public.admin_set_active(bigint, boolean),
  public.admin_delete_survey(bigint), public.admin_delete_response(bigint) from public, anon;
grant execute on function public.admin_login(), public.admin_list_surveys(), public.admin_get_survey(bigint),
  public.admin_save_survey(jsonb), public.admin_set_active(bigint, boolean),
  public.admin_delete_survey(bigint), public.admin_delete_response(bigint) to authenticated;

-- ---------- סקר ראשון לדוגמה ----------
insert into public.surveys (number, title, description, questions, is_active, show_results)
select 1, 'סקר הכיתה הגדול', 'סקר קצר של 30 שניות. אנונימי לגמרי — בלי שמות.',
  '[
    {"id":"q1","type":"choice","text":"איך היה השבוע שלכם?","required":true,"options":["🔥 מטורף","🙂 בסדר גמור","😴 משעמם","😵 קשה"]},
    {"id":"q2","type":"choice","text":"איזה שיעור היה הכי טוב השבוע?","required":true,"options":["מתמטיקה","אנגלית","היסטוריה","ספורט"]},
    {"id":"q3","type":"text","text":"משהו שתרצו להגיד לכיתה? (לא חובה)","required":false,"options":[]}
  ]'::jsonb, true, true
where not exists (select 1 from public.surveys);
