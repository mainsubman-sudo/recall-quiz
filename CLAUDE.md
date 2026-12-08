# recall-quiz — 인출 연습 퀴즈 앱

초등 6학년 담임(효행초 6-5)이 학생 인출 연습(retrieval practice)용으로 쓰는 퀴즈 웹 앱.
교사가 차시별 퀴즈를 만들어 QR/링크로 배포하면 학생이 번호로 응시하고 즉시 채점·오답 확인.

## 스택·구조
- **바닐라 JS 정적 2페이지** (빌드 없음): `admin.html`(교사, Supabase Auth 로그인) / `quiz.html?id=<퀴즈ID>`(학생, 로그인 없음)
- **백엔드**: Supabase `recall-quiz` (ref `uukdnvaseaygzfnzdady`, 서울). 스키마 전체는 `schema.sql`이 캐노니컬 — DB 변경 시 반드시 함께 갱신
- **배포**: GitHub Pages (main push 시 자동) — https://mainsubman-sudo.github.io/recall-quiz/admin.html
- DB 변경은 Supabase Management API(`POST /v1/projects/{ref}/database/query`)로 실행. 토큰은 `supabase login` 상태 (`~/.supabase/access-token`)
- 비밀 정보: `CREDENTIALS.local.md` (git 미추적)

## 핵심 설계 결정 (바꾸기 전에 사용자와 논의할 것)
1. **학생 식별 = 학생 번호(1~99)**, 로그인·실명 없음. '3'·'03'·'3번' 모두 `norm_student_code`로 동일 정규화 (서버·클라이언트 동일 규칙)
2. **정답 은닉**: 학생(anon)은 `quiz_questions_public` 뷰로만 문항 접근 — 정답·해설 컬럼 자체가 없음. multi 유형은 choices(=정답) 대신 칸 수(blanks)만 노출. 채점은 security definer RPC `submit_attempt`에서만
3. **문항 유형 3종**: choice / short / **multi**(복수 단답 — choices에 칸별 허용표기 배열, 순서 무관 집합 매칭, 전 칸 정답이어야 문항 정답, 칸별 O/X 피드백)
4. **유연 채점** (`answer_matches`): 공백·문장부호 제거 → `/` 허용표기 → **3자 이상만** 레벤슈타인 1 허용 (2자는 완전일치 — 표제/부제 혼동 방지). 단답형 answer는 `정답/허용표기` 형식
5. **복습 재출제 (간격 인출)**: 퀴즈 응시 시 같은 과목의 미극복 오답 최근 2개가 복습 문제로 따라붙음(점수 미합산, `answers.is_review`). **졸업 규칙 v2**: 같은 퀴즈 재응시 정답은 극복으로 안 침 — 복습 문제로 출제됐을 때 맞혀야 소멸, 이후 재오답 시 재진입 (successive relearning)
6. **단답형 우선** 방침: 회상>재인. AI 생성 프롬프트·기본 유형 모두 단답 위주

## 교사 워크플로우
과목→단원→차시 트리(2학기 전체 349+차시 투입됨, 출처: teaching/2학기준비 진도표) → 차시별 퀴즈 작성
(수동 / "빠른 입력" 퀴즐렛식 텍스트: `문제 :: 정답`, `| `로 복수답, `*`로 선택형 정답, 탭 구분 엑셀 복붙 가능 / AI 프롬프트 복사→Claude→JSON 가져오기)
→ 공개 → QR/링크 배포 → 결과(번호순, 문항별 정답률, AI 분석용 복사)

## 운영 방침 (사용자와 합의됨)
- 수업 직후 성공률 70~90% 난이도. 글자 수 힌트는 도입기 유지, 정답률 90%+ 문항부터 제거
- 재응시 권장하되 "하교 전/집에서" (즉시 재응시의 단기기억 인출 방지 — 졸업 규칙 v2가 구조적으로 보완)
- 퀴즈는 draft로 만들어 교사 검토 후 공개

## 로드맵 / 추후 논의
- ✅ D-1 단원 혼합 퀴즈 (2026-12-08): 차시 목록 "단원 D-1 퀴즈" → kind='d1', "단원 문항 모아오기"(post 퀴즈 문항 섞어 복사), 전용 AI 프롬프트
- ✅ 반추 한 줄 (2026-12-08): 제출 직후 선택 입력(attempts.reflection, save_reflection RPC) → 교사 결과 '학생 한 줄 반추' + AI 내보내기 포함
- ✅ 실시간 미제출자 (2026-12-08): app_settings.roster(출석 번호) + 결과 화면 10초 폴링
- 수업 전 퀴즈(pre) — kind 컬럼 준비됨
- 변형 문항 풀 (같은 개념 변형 출제 — 설계안 사용자 승인 대기)
- 맞힌 문제도 간격 재출제 (successive relearning 확장)
- 정답률 90%+ 문항 힌트 일괄 제거 도구
- AI 오개념 분석 리포트, student-manager 연동 (번호가 공통 키)
- 세션 맥락: student-manager 폴더 세션은 로컬 메모리, 전체 현황은 노션 "자료·산출물 카탈로그 > 인출 연습 퀴즈" 참조
