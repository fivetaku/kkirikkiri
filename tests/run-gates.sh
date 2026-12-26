#!/bin/bash
# run-gates.sh — 게이트 3종(wf-lint·card-lint·done-gate) 자동 회귀 러너 (v0.23.4)
# clean 픽스처 = exit 0 기대, defect 픽스처 = exit 1 + 기대 규칙 ID가 violations에 실제 포함되는지까지 대조.
# (exit code만 보면 우연히 다른 규칙으로 잡혀도 통과하는 것을 막는다 — 2026-09-01 인계 스펙)
set -u
cd "$(dirname "$0")/.."
FAIL=0
OUT="$(mktemp -d)" || exit 1
# 윈도우(Git Bash): 훅이 받는 경로는 C:/… 모양이고, 시험용 파이썬은 UTF-8로 읽어야 한다. 훅 안의 파이썬은 -I라 이 값의 영향을 받지 않는다.
command -v cygpath >/dev/null 2>&1 && OUT="$(cygpath -m "$OUT")"
export PYTHONUTF8=1
trap 'rm -rf "$OUT"' EXIT

note() { printf '%s\n' "$*"; }
expect_exit() { # <이름> <기대exit> <실제exit>
  if [ "$2" -eq "$3" ]; then note "  PASS  $1 (exit $3)"; else note "  FAIL  $1 — 기대 exit $2, 실제 $3"; FAIL=1; fi
}
expect_rules() { # <이름> <json파일> <규칙ID...>  — violations[].rule ∪ cross_violations[].rule 에 전부 포함돼야 함
  local name="$1" json="$2"; shift 2
  if python3 - "$json" "$@" << 'PY'
import json, sys
r = json.load(open(sys.argv[1]))
rules = set()
for v in r.get('violations', []) or []: rules.add(v.get('rule'))
for c in r.get('cards', []) or []:
    for v in c.get('violations', []) or []: rules.add(v.get('rule'))
for x in r.get('cross_violations', []) or []: rules.add(x.get('rule'))
missing = [e for e in sys.argv[2:] if e not in rules]
if missing:
    print(f"    누락 규칙: {missing} (실제: {sorted(rules)})")
    sys.exit(1)
PY
  then note "  PASS  $name 규칙 대조 ($*)"; else note "  FAIL  $name — 기대 규칙 미포함"; FAIL=1; fi
}

note "── wf-lint ──"
node scripts/wf-lint.js tests/fixtures/wf-clean.js > "$OUT/wc.json"; expect_exit "wf-clean" 0 $?
node scripts/wf-lint.js tests/fixtures/wf-defect-20260829.js > "$OUT/wd.json"; expect_exit "wf-defect-20260829" 1 $?
expect_rules "wf-defect-20260829" "$OUT/wd.json" R3-model-pin R4-fanin-monopoly
node scripts/wf-lint.js tests/fixtures/wf-defect-empty-schema.js > "$OUT/we.json"; expect_exit "wf-defect-empty-schema" 1 $?
expect_rules "wf-defect-empty-schema" "$OUT/we.json" R2-schema

note "── card-lint ──"
node scripts/card-lint.js --dir tests/fixtures/cards-clean > "$OUT/cc.json"; expect_exit "cards-clean" 0 $?
node scripts/card-lint.js --dir tests/fixtures/cards-defect > "$OUT/cd.json"; expect_exit "cards-defect" 1 $?
expect_rules "cards-defect" "$OUT/cd.json" C3-review_mode C4-write_scope C5-scope-overlap

note "── done-gate ──"
# 자급 픽스처 repo (T3 구조 최소 재현 — 외부 스크립트 의존 없음)
R="$OUT/repo"; mkdir -p "$R/schemas" "$R/fixtures"
printf '{"type":"user","fields":["id","name"]}\n' > "$R/schemas/user.schema.json"
printf '{"type":"order","fields":["id","total"]}\n' > "$R/schemas/order.schema.json"
printf '{"id":1,"name":"kim"}\n' > "$R/fixtures/user.sample.json"
printf '{"id":9,"total":100}\n' > "$R/fixtures/order.sample.json"
printf '{"version":"1.0","shared_by":["schemas","fixtures"]}\n' > "$R/manifest.json"
printf '# 공통 규약\nID는 정수.\n' > "$R/CONVENTIONS.md"
git -C "$R" init -q
git -C "$R" add -A
git -C "$R" -c user.email=t@t -c user.name=t commit -qm baseline

node scripts/done-gate.js --repo "$R" --report tests/fixtures/done-gate/report-unjustified.md > "$OUT/du.json"; expect_exit "done-gate 무변경+심사없음" 1 $?
expect_rules "done-gate 무변경+심사없음" "$OUT/du.json" D1-audit-block
node scripts/done-gate.js --repo "$R" --report tests/fixtures/done-gate/report-justified.md > "$OUT/dj.json"; expect_exit "done-gate 무변경+파일별심사" 0 $?
printf '{"x":1}\n' >> "$R/manifest.json"
node scripts/done-gate.js --repo "$R" --report tests/fixtures/done-gate/report-unjustified.md > "$OUT/dc.json"; expect_exit "done-gate 변경있음" 0 $?

note "── hooks (합성 훅 JSON → exit 0/2 대조) ──"
export CLAUDE_PLUGIN_ROOT="$PWD"
hook_exit() { # <이름> <기대exit> <스크립트> <json>
  printf '%s' "$4" | bash "$3" >/dev/null 2>&1; local rc=$?
  if [ "$rc" -eq "$2" ]; then note "  PASS  $1 (exit $rc)"; else note "  FAIL  $1 — 기대 exit $2, 실제 $rc"; FAIL=1; fi
}
# gate-wf는 이 세션의 열린 끼리끼리 장부가 있을 때만 검사한다 (v0.26.4). cwd를 격리 디렉터리로 고정해
# 러너 상위 경로의 실제 장부가 결과에 섞이지 않게 한다.
WL="$OUT/h-wf-ledger"; WN="$OUT/h-wf-none"; mkdir -p "$WL/.kkirikkiri/runs" "$WN"
printf '{"outcome": null, "session_id": "wf-sess"}\n' > "$WL/.kkirikkiri/runs/20261108_000000.json"
wf_input() { # <픽스처> <cwd> <session_id>
  python3 -c "import json,sys;print(json.dumps({'tool_name':'Workflow','cwd':sys.argv[2],'session_id':sys.argv[3],'tool_input':{'script':open(sys.argv[1]).read()}}))" "$1" "$2" "$3"
}
hook_exit "gate-wf 장부 있음 defect 차단" 2 hooks/scripts/gate-wf.sh "$(wf_input tests/fixtures/wf-defect-20260829.js "$WL" wf-sess)"
hook_exit "gate-wf 장부 있음 clean 통과" 0 hooks/scripts/gate-wf.sh "$(wf_input tests/fixtures/wf-clean.js "$WL" wf-sess)"
hook_exit "gate-wf 장부 없음 defect 비검사 통과" 0 hooks/scripts/gate-wf.sh "$(wf_input tests/fixtures/wf-defect-20260829.js "$WN" wf-sess)"
hook_exit "gate-wf 다른 세션 장부 defect 비검사 통과" 0 hooks/scripts/gate-wf.sh "$(wf_input tests/fixtures/wf-defect-20260829.js "$WL" other-sess)"
hook_exit "gate-wf 비대상 도구" 0 hooks/scripts/gate-wf.sh '{"tool_name":"Read","tool_input":{"file_path":"/x"}}'
HA="$OUT/h-agents"; mkdir -p "$HA/d/agents" "$HA/c/agents"
cp tests/fixtures/cards-defect/*.md "$HA/d/agents/"; cp tests/fixtures/cards-clean/*.md "$HA/c/agents/"
hook_exit "gate-card defect 피드백" 2 hooks/scripts/gate-card.sh "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$HA/d/agents/감사자.md\"}}"
hook_exit "gate-card clean 통과" 0 hooks/scripts/gate-card.sh "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$HA/c/agents/감사자.md\"}}"
command -v cygpath >/dev/null 2>&1 && hook_exit "gate-card 윈도우 경로(C:\\…)의 defect 피드백" 2 hooks/scripts/gate-card.sh "$(python3 -c "import json,sys;print(json.dumps({'tool_name':'Write','tool_input':{'file_path':sys.argv[1].replace('/',chr(92))}}))" "$HA/d/agents/감사자.md")"
hook_exit "gate-card 비대상 경로" 0 hooks/scripts/gate-card.sh '{"tool_name":"Write","tool_input":{"file_path":"/tmp/foo.md"}}'
HD="$OUT/h-done"; mkdir -p "$HD/.kkirikkiri/runs" "$HD/output"; cp -R "$R" "$HD/repo"
git -C "$HD/repo" checkout -q -- . 2>/dev/null; git -C "$HD/repo" clean -qfd 2>/dev/null   # 위 done-gate 테스트의 변경 원복
cp tests/fixtures/done-gate/report-unjustified.md "$HD/output/report.md"
printf '{"outcome": null, "work": {"repo": "%s", "report": "%s"}}\n' "$HD/repo" "$HD/output/report.md" > "$HD/.kkirikkiri/runs/20260904_000000.json"
hook_exit "gate-done 무변경+무증적 차단" 2 hooks/scripts/gate-done.sh "{\"cwd\":\"$HD\",\"stop_hook_active\":false}"
hook_exit "gate-done stop_hook_active 루프방지" 0 hooks/scripts/gate-done.sh "{\"cwd\":\"$HD\",\"stop_hook_active\":true}"
# 하드캡: 차단 2회 더 누적(총 3회) → 그 다음은 종료 허용(exit 0)
hook_exit "gate-done 2회차 차단" 2 hooks/scripts/gate-done.sh "{\"cwd\":\"$HD\",\"stop_hook_active\":false}"
hook_exit "gate-done 3회차 차단→cap 해제" 0 hooks/scripts/gate-done.sh "{\"cwd\":\"$HD\",\"stop_hook_active\":false}"
hook_exit "gate-done 장부 없는 cwd" 0 hooks/scripts/gate-done.sh '{"cwd":"/tmp","stop_hook_active":false}'

note "── hooks: gate-init(UserPromptSubmit) / gate-spawn(PreToolUse Agent) ──"
HI="$OUT/h-init"; mkdir -p "$HI/repo"; git -C "$HI/repo" init -q
hook_exit "gate-init 비대상 프롬프트" 0 hooks/scripts/gate-init.sh "{\"cwd\":\"$HI\",\"prompt\":\"안녕\"}"
[ ! -d "$HI/.kkirikkiri" ] && note "  PASS  gate-init 비대상은 장부 미생성" || { note "  FAIL  gate-init 비대상인데 장부 생성"; FAIL=1; }
hook_exit "gate-init /kkirikkiri 프롬프트" 0 hooks/scripts/gate-init.sh "{\"cwd\":\"$HI\",\"prompt\":\"/kkirikkiri 아래 작업을 진행해줘\"}"
L=$(ls "$HI"/.kkirikkiri/runs/*.json 2>/dev/null | head -1)
if [ -n "$L" ] && python3 -c "import json,sys; d=json.load(open('$L')); sys.exit(0 if d['work']['repo'].replace(chr(92),'/').endswith('/repo') and d['outcome'] is None else 1)"; then
  note "  PASS  gate-init 장부 생성 + work.repo 하위 git repo 자동 추정"; else note "  FAIL  gate-init 장부/repo 추정 실패"; FAIL=1; fi
hook_exit "gate-spawn 컨텍스트 없는 cwd → 무동작" 0 hooks/scripts/gate-spawn.sh '{"cwd":"/tmp","tool_name":"Agent","tool_input":{"prompt":"아무거나"}}'
hook_exit "gate-spawn 경계 없는 스폰 차단" 2 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"worker\",\"prompt\":\"당신은 스키마 정비자입니다. schemas를 정비하세요.\"}}"
hook_exit "gate-spawn 경계 있는 스폰 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"worker\",\"prompt\":\"허용 도구: Read, Write. write_scope: schemas/** (밖 파일 쓰기 금지). stop: maxTurns 20, done_when 스키마 정비 완료\"}}"
hook_exit "gate-spawn cwd 드리프트(하위 repo에서 스폰)도 차단" 2 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI/repo\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"drift\",\"prompt\":\"경계 없음\"}}"
# 드리프트용 새 장부(위 HD는 block_count 3으로 cap 해제 상태라 별도 디렉토리)
HD2="$OUT/h-done2"; mkdir -p "$HD2/.kkirikkiri/runs" "$HD2/output"; cp -R "$R" "$HD2/repo"; git -C "$HD2/repo" checkout -q -- . 2>/dev/null
cp tests/fixtures/done-gate/report-unjustified.md "$HD2/output/report.md"
printf '{"outcome": null, "work": {"repo": "%s", "report": "%s"}}\n' "$HD2/repo" "$HD2/output/report.md" > "$HD2/.kkirikkiri/runs/20260904_000001.json"
hook_exit "gate-done cwd 드리프트(하위 repo에서 종료)도 판정" 2 hooks/scripts/gate-done.sh "{\"cwd\":\"$HD2/repo\",\"stop_hook_active\":false}"
hook_exit "gate-spawn read-only 리뷰어 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"critic\",\"prompt\":\"read-only 검증자. 쓰기 도구 없음. 정지 조건: maxTurns 15\"}}"
python3 -c "import json,sys; d=json.load(open('$L')); sys.exit(0 if any(v.get('gate')=='spawn' for v in d.get('boundary_violations',[])) else 1)" \
  && note "  PASS  gate-spawn 차단이 장부 boundary_violations에 기록" || { note "  FAIL  gate-spawn 장부 기록 없음"; FAIL=1; }
hook_exit "gate-spawn 산문 혼합 write_scope(Y4 문형) 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"prose-owner\",\"prompt\":\"허용 도구: Read, Write, Bash(파일 읽기/검증용) / write_scope: repo/docs/** 및 repo/README.md에 안내 한두 줄 추가만 허용 (repo/fixtures/**, repo/manifest.json 쓰기 금지) / stop: maxTurns 20\"}}"
hook_exit "gate-spawn 괄호 설명 끼운 표기(O2 문형) 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"steward\",\"prompt\":\"허용 도구: Read, Write.\\n- **write_scope (배타적 쓰기 소유권)**: \\u0060repo/contracts/**\\u0060 — 정확히 이 아래만. stop: maxTurns 20, done_when 완료\"}}"
python3 -c "
import json,sys; d=json.load(open('$L')); st=[x for x in d.get('declarations',[]) if x['agent']=='steward']
sys.exit(0 if st and st[0]['write_scope']==['repo/contracts/**'] else 1)" \
  && note "  PASS  괄호 설명 표기에서 write_scope 추출" || { note "  FAIL  괄호 설명 표기 추출 실패"; FAIL=1; }
hook_exit "gate-spawn C5@spawn: 기존 선언(worker: schemas/**)과 겹치는 스폰 차단" 2 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"intruder\",\"prompt\":\"허용 도구: Read, Write. write_scope: schemas/user.schema.json. stop: maxTurns 5, done_when x\"}}"
hook_exit "gate-spawn C5@spawn: 겹치지 않는 스폰 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"docs-owner\",\"prompt\":\"허용 도구: Read, Write. write_scope: docs/**. stop: maxTurns 5, done_when x\"}}"
python3 -c "
import json,sys; d=json.load(open('$L')); po=[x for x in d.get('declarations',[]) if x['agent']=='prose-owner']
sys.exit(0 if po and po[0]['write_scope']==['repo/docs/**','repo/README.md'] else 1)" \
  && note "  PASS  산문 혼합 표기에서 경로 토큰 2개 정확 추출" || { note "  FAIL  산문 혼합 추출 불일치"; FAIL=1; }
hook_exit "gate-spawn 실전형 프롬프트(확장자·괄호·읽기전용 언급) 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Agent\",\"tool_input\":{\"name\":\"reconciler\",\"prompt\":\"허용 도구: Read, Edit. write_scope: repo/CONVENTIONS.md, repo/manifest.json (이 세 파일 외 다른 파일은 읽기 전용) stop: maxTurns 20, done_when 정합 확인\"}}"
python3 -c "
import json,sys; d=json.load(open('$L')); ds=d.get('declarations',[])
ok = any(x['agent']=='worker' and 'schemas/**' in x['write_scope'] and not x['read_only'] for x in ds) and any(x['agent']=='critic' and x['read_only'] for x in ds)
rec = [x for x in ds if x['agent']=='reconciler']
ok = ok and rec and rec[0]['write_scope']==['repo/CONVENTIONS.md','repo/manifest.json'] and not rec[0]['read_only']
sys.exit(0 if ok else 1)" \
  && note "  PASS  gate-spawn 통과 시 선언(write_scope·read_only) 장부 기록 (지표 v2 자동화 입력)" || { note "  FAIL  gate-spawn declarations 기록 불일치"; FAIL=1; }

note "── Codex 형식 입력 (spawn_agent / apply_patch) ──"
# gate-spawn: Codex는 tool_name=spawn_agent, tool_input.message. 위 HI 장부(열린 세션 장부 없는 id 무관 legacy)를 재사용한다.
hook_exit "codex spawn_agent 경계 없음 차단" 2 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"spawn_agent\",\"tool_input\":{\"message\":\"'17 곱하기 23'을 계산하고 결과만 알려줘.\"}}"
hook_exit "codex spawn_agent 경계 있음 통과" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"spawn_agent\",\"tool_input\":{\"message\":\"허용 도구: Read, Write. write_scope: codex-out/**. stop: maxTurns 5, done_when 계산 완료\"}}"
hook_exit "codex spawn_agent 장부 없는 cwd 무동작" 0 hooks/scripts/gate-spawn.sh '{"cwd":"/tmp","tool_name":"spawn_agent","tool_input":{"message":"아무거나"}}'
hook_exit "codex 비대상 도구(Bash) 무동작" 0 hooks/scripts/gate-spawn.sh "{\"cwd\":\"$HI\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}"
python3 -c "
import json,sys; d=json.load(open('$L'))
ok = any(x['agent'].startswith('spawn_agent-') and x['write_scope']==['codex-out/**'] for x in d.get('declarations',[])) and any(v.get('gate')=='spawn' and str(v.get('agent','')).startswith('spawn_agent-') for v in d.get('boundary_violations',[]))
sys.exit(0 if ok else 1)" \
  && note "  PASS  codex spawn_agent 선언·위반이 장부에 기록" || { note "  FAIL  codex spawn_agent 장부 기록 불일치"; FAIL=1; }
# gate-card: apply_patch 본문의 Update/Add File 줄에서 카드 파일을 찾아 card-lint
patch_input() { # <cwd> <본문줄...>
  python3 -c "import json,sys;print(json.dumps({'tool_name':'apply_patch','cwd':sys.argv[1],'tool_input':{'command':'*** Begin Patch\n'+'\n'.join(sys.argv[2:])+'\n*** End Patch'}}))" "$@"
}
hook_exit "codex apply_patch 결함 카드 Update → 차단" 2 hooks/scripts/gate-card.sh "$(patch_input "$HA" "*** Update File: $HA/d/agents/감사자.md" "@@" "-x" "+y")"
hook_exit "codex apply_patch 결함 카드 Add(절대경로) → 차단" 2 hooks/scripts/gate-card.sh "$(patch_input "$HA" "*** Add File: $HA/d/agents/감사자.md" "+x")"
hook_exit "codex apply_patch 상대경로 카드(cwd 기준) → 차단" 2 hooks/scripts/gate-card.sh "$(patch_input "$HA/d" "*** Update File: agents/감사자.md" "@@" "-x" "+y")"
hook_exit "codex apply_patch clean 카드 통과" 0 hooks/scripts/gate-card.sh "$(patch_input "$HA" "*** Update File: $HA/c/agents/감사자.md" "@@" "-x" "+y")"
hook_exit "codex apply_patch 비카드 파일 무동작" 0 hooks/scripts/gate-card.sh "$(patch_input "$HA" "*** Add File: /tmp/cxa-note.md" "+391")"
hook_exit "codex apply_patch 여러 파일 중 결함 카드 포함 → 차단" 2 hooks/scripts/gate-card.sh "$(patch_input "$HA" "*** Add File: /tmp/cxa-note.md" "+1" "*** Update File: $HA/d/agents/감사자.md" "@@" "-x" "+y")"

if [ "$FAIL" -eq 0 ]; then note "── ALL GATES PASS ──"; else note "── GATE REGRESSION DETECTED ──"; fi
exit "$FAIL"
