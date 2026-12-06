-- recall-quiz 초기 스키마 (MVP: 수업 후 퀴즈)
-- 교사 = authenticated (Supabase Auth), 학생 = anon (로그인 없음, STU_XXXX 코드)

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
  created_at timestamptz not null default now()
);

create table questions (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references quizzes(id) on delete cascade,
  sort int not null default 0,
  type text not null default 'choice' check (type in ('choice','short')),
  body text not null,
  choices jsonb,                      -- 선택형: ["보기1","보기2",...]
  answer text not null,               -- 선택형: 정답 인덱스 문자열("0"), 단답형: 정답 텍스트
  explanation text not null default ''
);

create table attempts (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references quizzes(id) on delete cascade,
  student_code text not null,
  score int,
  total int,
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

-- ── RLS ──────────────────────────────────────────────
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
create view quiz_questions_public as
  select q.id, q.quiz_id, q.sort, q.type, q.body, q.choices
  from questions q
  join quizzes z on z.id = q.quiz_id
  where z.status = 'published';
grant select on quiz_questions_public to anon, authenticated;

-- ── 제출 + 서버 채점 RPC ─────────────────────────────
-- p_review_responses: 복습 재출제 문항 응답 {question_id: 응답}. 점수에 미포함, is_review로 기록.
create or replace function submit_attempt(p_quiz_id uuid, p_student_code text, p_responses jsonb, p_review_responses jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quiz quizzes%rowtype;
  v_q record;
  v_key text;
  v_resp text;
  v_correct boolean;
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
  p_student_code := upper(trim(p_student_code));
  if p_student_code !~ '^STU_[0-9A-Z]{3,8}$' then
    raise exception 'invalid_student_code';
  end if;

  insert into attempts (quiz_id, student_code)
  values (p_quiz_id, p_student_code)
  returning id into v_attempt_id;

  for v_q in select * from questions where quiz_id = p_quiz_id order by sort loop
    v_total := v_total + 1;
    v_resp := coalesce(p_responses ->> v_q.id::text, '');
    if v_q.type = 'short' then
      v_correct := lower(regexp_replace(v_resp, '\s', '', 'g'))
                 = lower(regexp_replace(v_q.answer, '\s', '', 'g'));
    else
      v_correct := v_resp = v_q.answer;
    end if;
    if v_correct then v_score := v_score + 1; end if;

    insert into answers (attempt_id, question_id, response, is_correct)
    values (v_attempt_id, v_q.id, v_resp, v_correct);

    v_results := v_results || jsonb_build_object(
      'question_id', v_q.id, 'correct', v_correct, 'response', v_resp,
      'answer', v_q.answer, 'explanation', v_q.explanation);
  end loop;

  -- 복습 문항 채점 (다른 퀴즈 소속 문항, 점수 미합산)
  for v_key in select jsonb_object_keys(p_review_responses) loop
    select * into v_q from questions where id = v_key::uuid and quiz_id <> p_quiz_id;
    if not found then continue; end if;
    v_resp := coalesce(p_review_responses ->> v_key, '');
    if v_q.type = 'short' then
      v_correct := lower(regexp_replace(v_resp, '\s', '', 'g'))
                 = lower(regexp_replace(v_q.answer, '\s', '', 'g'));
    else
      v_correct := v_resp = v_q.answer;
    end if;

    insert into answers (attempt_id, question_id, response, is_correct, is_review)
    values (v_attempt_id, v_q.id, v_resp, v_correct, true);

    v_review := v_review || jsonb_build_object(
      'question_id', v_q.id, 'correct', v_correct, 'response', v_resp,
      'answer', v_q.answer, 'explanation', v_q.explanation);
  end loop;

  update attempts set score = v_score, total = v_total where id = v_attempt_id;

  return jsonb_build_object('attempt_id', v_attempt_id, 'score', v_score,
    'total', v_total, 'results', v_results, 'review_results', v_review);
end$$;

-- 복습 재출제 문항 선정: 같은 과목에서 "마지막 응답이 오답"인 문항 중 최근 2개 (현재 퀴즈 제외)
create or replace function get_review_questions(p_quiz_id uuid, p_student_code text)
returns jsonb
language sql
security definer
set search_path = public
as $$
  with latest as (
    select distinct on (ans.question_id)
      ans.question_id, ans.is_correct, a.submitted_at
    from answers ans
    join attempts a on a.id = ans.attempt_id
    where a.student_code = upper(trim(p_student_code))
    order by ans.question_id, a.submitted_at desc
  ), pick as (
    select q.id, q.type, q.body, q.choices, l.name as lesson_name, latest.submitted_at
    from latest
    join questions q on q.id = latest.question_id
    join quizzes z on z.id = q.quiz_id
    join lessons l on l.id = z.lesson_id
    join units u on u.id = l.unit_id
    where latest.is_correct = false
      and q.quiz_id <> p_quiz_id
      and u.subject_id = (
        select u2.subject_id from quizzes z2
        join lessons l2 on l2.id = z2.lesson_id
        join units u2 on u2.id = l2.unit_id
        where z2.id = p_quiz_id)
    order by latest.submitted_at desc
    limit 2
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'type', type, 'body', body, 'choices', choices,
    'lesson_name', lesson_name) order by submitted_at desc), '[]'::jsonb)
  from pick;
$$;

-- 학생이 자기 지난 응시 기록(오답·해설 포함)을 다시 보는 RPC
create or replace function get_my_attempts(p_quiz_id uuid, p_student_code text)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'attempt_id', a.id, 'score', a.score, 'total', a.total,
    'submitted_at', a.submitted_at,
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
  where a.quiz_id = p_quiz_id and a.student_code = upper(p_student_code);
$$;

grant execute on function submit_attempt(uuid, text, jsonb, jsonb) to anon, authenticated;
grant execute on function get_my_attempts(uuid, text) to anon, authenticated;
grant execute on function get_review_questions(uuid, text) to anon, authenticated;
