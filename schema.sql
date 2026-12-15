-- recall-quiz 스키마
create extension if not exists fuzzystrmatch;  -- 단답 오타 허용(levenshtein)
-- 교사 = authenticated (Supabase Auth), 학생 = anon (로그인 없음, 학생 번호 1~99)

create table subjects (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  sort int not null default 0
);

create table units (
  id uuid primary key default gen_random_uuid(),
  subject_id uuid not null references subjects(id) on delete cascade,
  name text not null,
  sort int not null default 0
);

create table lessons (
  id uuid primary key default gen_random_uuid(),
  unit_id uuid not null references units(id) on delete cascade,
  name text not null,
  sort int not null default 0
);

create table quizzes (
  id uuid primary key default gen_random_uuid(),
  lesson_id uuid not null references lessons(id) on delete cascade,
  kind text not null default 'post' check (kind in ('pre','post','d1')),
  title text not null default '',
  status text not null default 'draft' check (status in ('draft','published','closed')),
  published_at timestamptz,                  -- 공개 시점 (포털 최신순 정렬 기준, 공개할 때마다 갱신)
  created_at timestamptz not null default now()
);

create table questions (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references quizzes(id) on delete cascade,
  sort int not null default 0,
  type text not null default 'choice' check (type in ('choice','short','multi','open')),
  body text not null,
  choices jsonb,                      -- 선택형: ["보기1",...] / 복수단답형: [["정답","허용표기"],...] / 서술형(open): 사용 안 함
  answer text not null,               -- 선택형: 정답 인덱스 문자열("0"), 단답형: 정답 텍스트
  explanation text not null default ''
);

create table attempts (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references quizzes(id) on delete cascade,
  student_code text not null,
  score int,
  total int,
  reflection text,                            -- 제출 후 학생 한 줄 반추 (선택)
  submitted_at timestamptz not null default now()
);

create table answers (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references attempts(id) on delete cascade,
  question_id uuid not null references questions(id) on delete cascade,
  response text not null default '',
  is_correct boolean not null default false,
  is_review boolean not null default false   -- 복습 재출제 문항 여부 (본 퀴즈 점수에 미포함)
);

-- 교사 전용 설정 (예: roster = 출석 번호 배열 — 결과 화면 미제출자 표시용)
create table app_settings (
  key text primary key,
  value jsonb not null
);

-- ── RLS ──────────────────────────────────────────────
alter table app_settings enable row level security;
create policy t_all on app_settings for all to authenticated using (true) with check (true);
alter table subjects  enable row level security;
alter table units     enable row level security;
alter table lessons   enable row level security;
alter table quizzes   enable row level security;
alter table questions enable row level security;
alter table attempts  enable row level security;
alter table answers   enable row level security;

-- 교사(authenticated): 전부 허용
create policy t_all on subjects  for all to authenticated using (true) with check (true);
create policy t_all on units     for all to authenticated using (true) with check (true);
create policy t_all on lessons   for all to authenticated using (true) with check (true);
create policy t_all on quizzes   for all to authenticated using (true) with check (true);
create policy t_all on questions for all to authenticated using (true) with check (true);
create policy t_all on attempts  for all to authenticated using (true) with check (true);
create policy t_all on answers   for all to authenticated using (true) with check (true);

-- 학생(anon): 과목/단원/차시 이름 + 공개된 퀴즈 메타만 읽기
create policy a_read on subjects for select to anon using (true);
create policy a_read on units    for select to anon using (true);
create policy a_read on lessons  for select to anon using (true);
create policy a_read on quizzes  for select to anon using (status = 'published');
-- questions는 anon 정책 없음 — 정답 노출 방지. 아래 뷰/RPC로만 접근.

-- 공개 퀴즈의 문항(정답·해설 제외) — 뷰 소유자 권한으로 RLS 우회 (의도된 security definer)
create or replace view quiz_questions_public as
  select q.id, q.quiz_id, q.sort, q.type, q.body,
    case when q.type = 'multi' then null else q.choices end as choices,
    case when q.type = 'multi' then jsonb_array_length(q.choices) end as blanks
  from questions q
  join quizzes z on z.id = q.quiz_id
  where z.status = 'published';
grant select on quiz_questions_public to anon, authenticated;

-- ── 채점 유틸 + 제출 RPC ─────────────────────────
create or replace function norm_student_code(t text) returns text
language sql immutable as $f$
  select case
    when regexp_replace(coalesce(t,''), '[^0-9]', '', 'g') ~ '^[0-9]{1,3}$'
     and (regexp_replace(coalesce(t,''), '[^0-9]', '', 'g'))::int between 1 and 99
    then (regexp_replace(coalesce(t,''), '[^0-9]', '', 'g'))::int::text
  end;
$f$;

create or replace function norm_answer(t text) returns text
language sql immutable as $f$
  select lower(regexp_replace(coalesce(t,''), '[[:space:][:punct:]·ㆍ…]+', '', 'g'));
$f$;

create or replace function answer_matches(p_resp text, p_accept text[]) returns boolean
language plpgsql immutable as $f$
declare a text; r text := norm_answer(p_resp);
begin
  if r = '' then return false; end if;
  foreach a in array p_accept loop
    a := norm_answer(a);
    if a = '' then continue; end if;
    if r = a then return true; end if;
    if char_length(a) >= 3 and abs(char_length(r) - char_length(a)) <= 1
       and levenshtein(r, a) <= 1 then return true; end if;
  end loop;
  return false;
end$f$;

create or replace function grade_multi(p_choices jsonb, p_resp jsonb) returns jsonb
language plpgsql immutable as $f$
declare
  n int := coalesce(jsonb_array_length(p_choices), 0);
  inputs text[] := '{}';
  used boolean[];
  detail jsonb := '[]'::jsonb;
  variants text[];
  matched_idx int;
  all_ok boolean := true;
begin
  if p_resp is not null and jsonb_typeof(p_resp) = 'array' then
    select coalesce(array_agg(x), '{}') into inputs from jsonb_array_elements_text(p_resp) t(x);
  end if;
  used := array_fill(false, array[greatest(coalesce(array_length(inputs,1),0),1)]);
  for gi in 0..n-1 loop
    select coalesce(array_agg(x), '{}') into variants from jsonb_array_elements_text(p_choices -> gi) t(x);
    matched_idx := null;
    if array_length(inputs,1) is not null then
      for i in 1..array_length(inputs,1) loop
        if not used[i] and answer_matches(inputs[i], variants) then matched_idx := i; exit; end if;
      end loop;
    end if;
    if matched_idx is not null then used[matched_idx] := true; else all_ok := false; end if;
    detail := detail || jsonb_build_object('answer', variants[1],
      'matched', matched_idx is not null,
      'input', case when matched_idx is not null then inputs[matched_idx] end);
  end loop;
  return jsonb_build_object('correct', all_ok and n > 0, 'detail', detail);
end$f$;

create or replace function submit_attempt(p_quiz_id uuid, p_student_code text, p_responses jsonb, p_review_responses jsonb default '{}'::jsonb, p_reflection text default null)
returns jsonb
language plpgsql security definer set search_path = public as $f$
declare
  v_quiz quizzes%rowtype;
  v_q record;
  v_key text;
  v_resp text;
  v_correct boolean;
  v_detail jsonb;
  v_multi jsonb;
  v_score int := 0;
  v_total int := 0;
  v_attempt_id uuid;
  v_results jsonb := '[]'::jsonb;
  v_review jsonb := '[]'::jsonb;
begin
  select * into v_quiz from quizzes where id = p_quiz_id;
  if not found or v_quiz.status <> 'published' then
    raise exception 'quiz_not_available';
  end if;
  p_student_code := norm_student_code(p_student_code);
  if p_student_code is null then
    raise exception 'invalid_student_code';
  end if;

  insert into attempts (quiz_id, student_code, reflection)
  values (p_quiz_id, p_student_code, nullif(left(trim(coalesce(p_reflection, '')), 500), ''))
  returning id into v_attempt_id;

  for v_q in select * from questions where quiz_id = p_quiz_id order by sort loop
    v_detail := null;
    -- 서술형(WTL): 채점·점수 제외, 복습 재출제 비대상(is_correct=true로 기록)
    if v_q.type = 'open' then
      v_resp := coalesce(p_responses ->> v_q.id::text, '');
      insert into answers (attempt_id, question_id, response, is_correct)
      values (v_attempt_id, v_q.id, v_resp, true);
      v_results := v_results || jsonb_build_object(
        'question_id', v_q.id, 'correct', null, 'response', v_resp,
        'answer', v_q.answer, 'explanation', v_q.explanation, 'detail', null);
      continue;
    end if;
    v_total := v_total + 1;
    if v_q.type = 'multi' then
      v_multi := grade_multi(v_q.choices, p_responses -> v_q.id::text);
      v_correct := (v_multi ->> 'correct')::boolean;
      v_detail := v_multi -> 'detail';
      v_resp := coalesce((p_responses -> v_q.id::text)::text, '');
    elsif v_q.type = 'short' then
      v_resp := coalesce(p_responses ->> v_q.id::text, '');
      v_correct := answer_matches(v_resp, string_to_array(v_q.answer, '/'));
    else
      v_resp := coalesce(p_responses ->> v_q.id::text, '');
      v_correct := v_resp = v_q.answer;
    end if;
    if v_correct then v_score := v_score + 1; end if;

    insert into answers (attempt_id, question_id, response, is_correct)
    values (v_attempt_id, v_q.id, v_resp, v_correct);

    v_results := v_results || jsonb_build_object(
      'question_id', v_q.id, 'correct', v_correct, 'response', v_resp,
      'answer', v_q.answer, 'explanation', v_q.explanation, 'detail', v_detail);
  end loop;

  for v_key in select jsonb_object_keys(p_review_responses) loop
    select * into v_q from questions where id = v_key::uuid and quiz_id <> p_quiz_id;
    if not found or v_q.type = 'open' then continue; end if;
    v_detail := null;
    if v_q.type = 'multi' then
      v_multi := grade_multi(v_q.choices, p_review_responses -> v_key);
      v_correct := (v_multi ->> 'correct')::boolean;
      v_detail := v_multi -> 'detail';
      v_resp := coalesce((p_review_responses -> v_key)::text, '');
    elsif v_q.type = 'short' then
      v_resp := coalesce(p_review_responses ->> v_key, '');
      v_correct := answer_matches(v_resp, string_to_array(v_q.answer, '/'));
    else
      v_resp := coalesce(p_review_responses ->> v_key, '');
      v_correct := v_resp = v_q.answer;
    end if;

    insert into answers (attempt_id, question_id, response, is_correct, is_review)
    values (v_attempt_id, v_q.id, v_resp, v_correct, true);

    v_review := v_review || jsonb_build_object(
      'question_id', v_q.id, 'correct', v_correct, 'response', v_resp,
      'answer', v_q.answer, 'explanation', v_q.explanation, 'detail', v_detail);
  end loop;

  update attempts set score = v_score, total = v_total where id = v_attempt_id;

  return jsonb_build_object('attempt_id', v_attempt_id, 'score', v_score,
    'total', v_total, 'results', v_results, 'review_results', v_review);
end$f$;

create or replace function get_review_questions(p_quiz_id uuid, p_student_code text)
returns jsonb
language sql security definer set search_path = public as $f$
  -- 복습 후보: 본 퀴즈에서 틀린 적이 있고, 그 "마지막 오답 이후" 복습 정답이 없는 문항.
  -- 같은 퀴즈 재응시로 맞힌 것은 극복으로 치지 않음 (간격을 둔 복습 인출을 통과해야 졸업).
  with cand as (
    select ans.question_id,
      max(a.submitted_at) filter (where not ans.is_review and not ans.is_correct) as last_wrong_main,
      max(a.submitted_at) filter (where ans.is_review and ans.is_correct)        as last_ok_review,
      max(a.submitted_at) filter (where not ans.is_correct)                      as last_wrong_any
    from answers ans join attempts a on a.id = ans.attempt_id
    where a.student_code = norm_student_code(p_student_code)
    group by ans.question_id
  ), pick as (
    select q.id, q.type, q.body,
      case when q.type = 'multi' then null else q.choices end as choices,
      case when q.type = 'multi' then jsonb_array_length(q.choices) end as blanks,
      l.name as lesson_name, c.last_wrong_any
    from cand c
    join questions q on q.id = c.question_id
    join quizzes z on z.id = q.quiz_id
    join lessons l on l.id = z.lesson_id
    join units u on u.id = l.unit_id
    where c.last_wrong_main is not null
      and (c.last_ok_review is null or c.last_ok_review < c.last_wrong_main)
      and q.quiz_id <> p_quiz_id
      and u.subject_id = (
        select u2.subject_id from quizzes z2
        join lessons l2 on l2.id = z2.lesson_id
        join units u2 on u2.id = l2.unit_id
        where z2.id = p_quiz_id)
    order by c.last_wrong_any desc
    limit 2
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'type', type, 'body', body, 'choices', choices, 'blanks', blanks,
    'lesson_name', lesson_name) order by last_wrong_any desc), '[]'::jsonb)
  from pick;
$f$;



-- 학생이 자기 지난 응시 기록(오답·해설 포함)을 다시 보는 RPC
create or replace function get_my_attempts(p_quiz_id uuid, p_student_code text)
returns jsonb
language sql security definer set search_path = public as $f$
  select coalesce(jsonb_agg(jsonb_build_object(
    'attempt_id', a.id, 'score', a.score, 'total', a.total,
    'submitted_at', a.submitted_at, 'reflection', a.reflection,
    'results', (
      select jsonb_agg(jsonb_build_object(
        'question_id', ans.question_id, 'correct', ans.is_correct,
        'response', ans.response, 'answer', q.answer,
        'explanation', q.explanation, 'body', q.body, 'choices', q.choices,
        'type', q.type, 'sort', q.sort) order by q.sort)
      from answers ans join questions q on q.id = ans.question_id
      where ans.attempt_id = a.id and not ans.is_review)
  ) order by a.submitted_at desc), '[]'::jsonb)
  from attempts a
  where a.quiz_id = p_quiz_id and a.student_code = norm_student_code(p_student_code);
$f$;

grant execute on function submit_attempt(uuid, text, jsonb, jsonb, text) to anon, authenticated;
grant execute on function get_my_attempts(uuid, text) to anon, authenticated;
grant execute on function get_review_questions(uuid, text) to anon, authenticated;

-- 제출 직후 학생 반추 저장 (attempt_id는 제출 응답으로만 알 수 있음)
create or replace function save_reflection(p_attempt_id uuid, p_text text)
returns void language sql security definer set search_path = public as $f$
  update attempts set reflection = left(coalesce(p_text, ''), 500) where id = p_attempt_id;
$f$;
grant execute on function save_reflection(uuid, text) to anon, authenticated;
