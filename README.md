# recall-quiz — 인출 연습 퀴즈 앱

학생들의 인출 연습(retrieval practice)을 유도하는 수업 후 퀴즈 웹 앱.
장기적으로 student-manager와 데이터 연동 예정.

## 구성
- `admin.html` — 교사용 관리 화면 (Supabase Auth 로그인 필요)
  - 상단 과목 탭 → 좌측 단원 → 가운데 차시 목록 → 차시별 수업 후 퀴즈
  - 문항 편집(선택형/단답형), JSON 일괄 가져오기(AI 생성), AI 생성 프롬프트 복사
  - 공개/비공개 전환, 학생 링크 복사, 결과(학생별 점수·문항별 정답률), AI 분석용 내보내기
- `quiz.html?id=<퀴즈ID>` — 학생용 응시 화면 (로그인 없음)
  - 학생 번호(1~99) 입력 → 응시 → 즉시 채점 → 오답·해설 확인, 재응시·지난 기록 보기 ('3'·'03'·'3번' 모두 동일 정규화)
- `config.js` — Supabase URL + anon 키 (공개돼도 되는 값)
- `schema.sql` — DB 스키마 전체 (테이블·RLS·채점 RPC)

## 백엔드 (Supabase)
- 프로젝트: `recall-quiz` (ref: `uukdnvaseaygzfnzdady`, 서울 리전)
- 교사 계정 등 비밀 정보는 `CREDENTIALS.local.md` 참조 (git 미추적)
- 보안 구조:
  - 학생(anon)은 `quiz_questions_public` 뷰로만 문항 접근 — **정답·해설 컬럼 자체가 없음**
  - 채점은 서버 RPC `submit_attempt`(security definer)에서 수행, 제출 후에야 정답·해설 반환
  - `attempts`/`answers`는 교사만 직접 조회 가능. 학생은 `get_my_attempts`로 자기 코드 기록만
  - 서버에 실명 없음 — 학생 번호만 저장 (학교·반 정보가 없어 번호만으로는 식별 불가. student-manager 출결·과제와 같은 키라 연동 용이)

## 실행/테스트
로컬: `open admin.html` (파일 직접 열기 가능, 빌드 없음)
배포: GitHub Pages 등 정적 호스팅에 세 파일(admin/quiz/config) 업로드 예정

## 로드맵
1. ~~MVP: 수업 후 퀴즈 + 학생 링크 응시 + 결과 대시보드~~ (완료)
2. 틀린 문제 자동 재출제(간격 인출), 수업 전 퀴즈, 단원평가 D-1 퀴즈
3. AI 오개념 분석 리포트, student-manager로 결과 import
