#!/usr/bin/env bash
# scripts/pending-decisions.sh の境界(#173)を、gh のスタブ・使い捨ての git リポジトリに置いた
# 報告キュー・固定した「今」で検証する。macOS 標準の /bin/bash 3.2 で対象を実行する。
set -euo pipefail

source_root=$(git rev-parse --show-toplevel)
target="$source_root/scripts/pending-decisions.sh"
bash_bin=${PENDING_DECISIONS_TEST_BASH:-/bin/bash}

work=$(mktemp -d)
case "$work" in
  /tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/*) ;;
  *)
    echo "unsafe temporary directory: $work" >&2
    exit 1
    ;;
esac
cleanup() {
  chmod -R u+rwx -- "$work" 2>/dev/null || true
  rm -rf -- "$work"
}
trap cleanup EXIT

failures=0
cases=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# 2026-12-16T00:00:00Z
now=$(jq -n '"2026-12-16T00:00:00Z" | fromdateiso8601')

# --- gh のスタブ -------------------------------------------------------------
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_GH_LOG:?}"
case "${1:-} ${2:-}" in
  "issue list")
    [[ ${STUB_ISSUE_STATUS:-0} -eq 0 ]] || {
      echo "stub: issue list failed" >&2
      exit "$STUB_ISSUE_STATUS"
    }
    cat "${STUB_ISSUES:?}"
    ;;
  "pr list")
    [[ ${STUB_PR_STATUS:-0} -eq 0 ]] || {
      echo "stub: pr list failed" >&2
      exit "$STUB_PR_STATUS"
    }
    cat "${STUB_PRS:?}"
    ;;
  *) exit 64 ;;
esac
EOF
chmod +x "$work/bin/gh"

echo '[]' >"$work/empty.json"

# --- 使い捨てのリポジトリと worktree -------------------------------------------
repo="$work/repo"
git init --quiet "$repo"
git -C "$repo" -c user.name=test -c user.email=test@example.invalid \
  commit --quiet --allow-empty -m init
git -C "$repo" worktree add --quiet "$work/wt" -b wt
queue="$repo/local/agent-artifacts/report-queue"

reset_queue() {
  chmod -R u+rwx -- "$repo/local" 2>/dev/null || true
  rm -rf -- "$repo/local"
}

# run_case <dir> [VAR=value ...]: 対象を実行し、$out(標準出力)と $status を設定する。
run_case() {
  local dir=$1
  shift
  : >"$work/gh.log"
  set +e
  out=$(
    cd "$dir" &&
      env PATH="$work/bin:$PATH" STUB_GH_LOG="$work/gh.log" \
        STUB_ISSUES="${STUB_ISSUES:-$work/empty.json}" STUB_PRS="${STUB_PRS:-$work/empty.json}" \
        PENDING_DECISIONS_NOW="$now" "$@" "$bash_bin" "$target" 2>"$work/stderr"
  )
  status=$?
  set -e
}

# expect <name> <jq 式>: 直前の出力に対して jq 式が true であること。
expect() {
  cases=$((cases + 1))
  if ! printf '%s' "$out" | jq -e "$2" >/dev/null 2>&1; then
    fail "$1: 期待 ${2} / status=${status} / 出力=${out} / stderr=$(cat "$work/stderr")"
  fi
}

expect_status() {
  cases=$((cases + 1))
  [[ $status -eq $1 ]] || fail "$2: status=${status}、期待=${1}"
}

write_item() {
  mkdir -p "$queue"
  printf '%s' "$2" >"$queue/$1"
}

item() {
  # item <priority> <created> <status>: 正典テンプレート(report-queue SKILL.md)どおりの項目
  printf -- '---\npriority: %s\ncreated: %s\nsource: test\nrelated: #1\nstatus: %s\n---\n\n要点の行\n詳細\n' "$1" "$2" "$3"
}

# --- 引数 ----------------------------------------------------------------------
reset_queue
set +e
"$bash_bin" "$target" --summary >/dev/null 2>&1
status=$?
set -e
expect_status 64 "引数を渡すと 64"

# --- キューが無い・空 ---------------------------------------------------------
reset_queue
run_case "$repo"
expect_status 0 "キュー無し"
expect "キュー無し: 0件で complete" \
  '.complete == true and .total == 0 and .counts == {reportQueue: 0, pullRequest: 0, issue: 0}
   and .oldestAgeDays == null and .unknownAgeCount == 0 and .releasePending == []
   and .sources.reportQueue.status == "ok" and .schemaVersion == 1
   and .generatedAt == "2026-12-16T00:00:00Z"'

mkdir -p "$queue"
run_case "$repo"
expect "空のキュー" '.complete == true and .counts.reportQueue == 0'

# --- pending と reported、タイトル、時差 ---------------------------------------
reset_queue
# +0900 の 08:00 = 前日 23:00Z → 25時間 → 1日(時差を無視すると 0日、符号を逆にしても 0日)
write_item a-plus.md "$(item P2 2026-12-15T08:00:00+0900 pending)"
# -0500 の 20:00(秒なし)= 15日 01:00Z → 23時間 → 0日(時差を無視すると 1日)
write_item b-minus.md "$(item P3 2026-12-14T20:00-0500 reported)"
# 未来の日時 → 0日
write_item c-future.md "$(item P1 2026-12-20T00:00:00+0000 pending)"
echo ignored >"$queue/note.txt"
mkdir -p "$queue/sub"
write_item sub/nested.md "$(item P1 2026-12-01T00:00:00+0000 pending)"
run_case "$repo"
expect_status 0 "通常の項目"
expect "pending と reported の両方を数え、.md 以外とサブディレクトリを無視する" \
  '.counts.reportQueue == 3 and ([.items[].id] | sort) == ["a-plus.md", "b-minus.md", "c-future.md"]'
expect "+0900 の日数" '(.items[] | select(.id == "a-plus.md") | .ageDays) == 1'
expect "-0500(秒なし)の日数" '(.items[] | select(.id == "b-minus.md") | .ageDays) == 0'
expect "未来の日時は 0日" '(.items[] | select(.id == "c-future.md") | .ageDays) == 0'
expect "createdAt を UTC で出す" \
  '(.items[] | select(.id == "a-plus.md") | .createdAt) == "2026-12-14T23:00:00Z"'
expect "title は frontmatter 後の最初の空でない行" \
  '[.items[].title] | all(. == "要点の行")'
expect "detail に priority と status" \
  '(.items[] | select(.id == "b-minus.md") | .detail) == {priority: "P3", status: "reported"}'
expect "並び順: 日数の降順、同値は kind・id 順" \
  '[.items[].id] == ["a-plus.md", "b-minus.md", "c-future.md"] and .oldestAgeDays == 1'

# --- worktree から実行 ----------------------------------------------------------
run_case "$work/wt"
expect "worktree からメインチェックアウトのキューを読む" '.counts.reportQueue == 3'

# --- 壊れた項目 ---------------------------------------------------------------
reset_queue
write_item n-nofm.md "frontmatter が無い本文"
write_item n-prio.md "$(item P9 2026-12-15T00:00:00+0000 pending)"
write_item n-status.md "$(item P1 2026-12-15T00:00:00+0000 done)"
write_item n-created.md "$(item P1 2026/12/15 pending)"
write_item n-feb30.md "$(item P1 2026-02-30T12:00:00+0000 pending)"
write_item n-month13.md "$(item P1 2026-13-45T10:00:00+0900 pending)"
write_item n-unclosed.md $'---\npriority: P1\n'
write_item ok.md "$(item P2 2026-12-10T00:00:00+0000 pending)"
write_item unreadable.md "$(item P2 2026-12-10T00:00:00+0000 pending)"
chmod 000 "$queue/unreadable.md"
run_case "$repo"
expect_status 0 "壊れた項目があっても 0"
expect "壊れた項目も数から落とさない" '.counts.reportQueue == 9 and .complete == true'
expect "壊れた項目は invalid、日数 null" \
  '[.items[] | select(.id != "ok.md") | .detail.invalid == true and .ageDays == null and .createdAt == null] | length == 8 and all'
expect "読めないファイルの理由" \
  '(.items[] | select(.id == "unreadable.md") | .detail.reason) == "ファイルを読めない"'
expect "暦として不正な日付(02-30 の正規化、13月でのエラー)も invalid" \
  '[.items[] | select(.id == "n-feb30.md" or .id == "n-month13.md") | .detail.invalid] == [true, true]'
expect "正常な項目は残る(1件の不正で全体を落とさない)" \
  '(.items[] | select(.id == "ok.md") | .ageDays) == 6'
expect "日数不明は末尾、unknownAgeCount" \
  '.items[0].id == "ok.md" and .unknownAgeCount == 8 and .oldestAgeDays == 6'
chmod 644 "$queue/unreadable.md"

reset_queue
write_item only-bad.md "壊れている"
run_case "$repo"
expect "壊れた項目だけ: oldestAgeDays null" \
  '.total == 1 and .oldestAgeDays == null and .unknownAgeCount == 1'

# --- キューを列挙できない・git の外 -------------------------------------------
reset_queue
mkdir -p "$queue"
chmod 000 "$queue"
run_case "$repo"
expect_status 0 "キューを列挙できなくても 0"
expect "キューを列挙できない → unavailable、counts null" \
  '.complete == false and .sources.reportQueue.status == "unavailable"
   and (.sources.reportQueue.reason | test("列挙できない")) and .counts.reportQueue == null
   and .sources.github.status == "ok"'
chmod 755 "$queue"

mkdir -p "$work/outside/local/agent-artifacts/report-queue"
printf '%s' "$(item P1 2026-12-15T00:00:00+0000 pending)" \
  >"$work/outside/local/agent-artifacts/report-queue/x.md"
run_case "$work/outside" GIT_CEILING_DIRECTORIES="$work"
expect "git の外 → unavailable、カレントディレクトリのキューを読まない" \
  '.sources.reportQueue.status == "unavailable" and .counts.reportQueue == null
   and ([.items[] | select(.kind == "report-queue")] | length) == 0'

# --- GitHub -------------------------------------------------------------------
reset_queue
cat >"$work/prs.json" <<'EOF'
[
  {"number": 10, "title": "通常", "url": "u10", "createdAt": "2026-12-01T00:00:00Z", "isDraft": false, "headRefName": "feat/1-x", "labels": [], "author": {"login": "a"}},
  {"number": 11, "title": "draft", "url": "u11", "createdAt": "2026-12-01T00:00:00Z", "isDraft": true, "headRefName": "feat/2-x", "labels": [{"name": "type:enhancement"}], "author": {"login": "a"}},
  {"number": 12, "title": "draft+人待ち", "url": "u12", "createdAt": "2026-12-11T12:00:00Z", "isDraft": true, "headRefName": "feat/3-x", "labels": [{"name": "needs-human"}], "author": {"login": "a"}},
  {"number": 85, "title": "release", "url": "u85", "createdAt": "2026-07-28T00:00:00Z", "isDraft": false, "headRefName": "release-please--branches--main", "labels": [{"name": "needs-human"}], "author": {"login": "app/github-actions"}}
]
EOF
cat >"$work/issues.json" <<'EOF'
[{"number": 7, "title": "人待ち", "url": "u7", "createdAt": "2026-11-16T00:00:00Z"}]
EOF
run_case "$repo" STUB_PRS="$work/prs.json" STUB_ISSUES="$work/issues.json"
expect_status 0 "GitHub あり"
expect "PR: 通常と draft+needs-human を数え、draft と release-please は数えない" \
  '[.items[] | select(.kind == "pull-request") | .id] == ["#10", "#12"] and .counts.pullRequest == 2'
expect "release-please は needs-human 付きでも releasePending だけ" '.releasePending == [85]'
expect "Issue を数える" '.counts.issue == 1 and (.items[] | select(.kind == "issue") | .id) == "#7"'
expect "PR の detail と日数" \
  '(.items[] | select(.id == "#12")) == {kind: "pull-request", id: "#12", title: "draft+人待ち", createdAt: "2026-12-11T12:00:00Z", ageDays: 4, url: "u12", detail: {draft: true, author: "a"}}'
expect "全体の並び順と oldestAgeDays" \
  '[.items[].id] == ["#7", "#10", "#12"] and .oldestAgeDays == 30 and .total == 3'
cases=$((cases + 1))
grep -Fqx -- "issue list --state open --label needs-human --limit 1000 --json number,title,url,createdAt" "$work/gh.log" ||
  fail "gh issue list に needs-human ラベルと上限を渡す: $(cat "$work/gh.log")"

echo '[{"number": 85, "title": "release", "url": "u85", "createdAt": "2026-07-28T00:00:00Z", "isDraft": false, "headRefName": "release-please--branches--main", "labels": [], "author": {"login": "b"}}]' >"$work/release-only.json"
run_case "$repo" STUB_PRS="$work/release-only.json"
expect "判断待ち 0件で release-please だけ" '.total == 0 and .complete == true and .releasePending == [85]'

reset_queue
write_item q.md "$(item P2 2026-12-15T00:00:00+0000 pending)"
run_case "$repo" STUB_ISSUE_STATUS=1 STUB_PRS="$work/prs.json"
expect_status 0 "gh issue list が失敗しても 0"
expect "gh issue list 失敗 → github unavailable、GitHub 由来は null・0件" \
  '.complete == false and .sources.github.status == "unavailable"
   and (.sources.github.reason | test("gh issue list が失敗: stub: issue list failed"))
   and .counts == {reportQueue: 1, pullRequest: null, issue: null}
   and .releasePending == null and .total == 1'

run_case "$repo" STUB_PR_STATUS=1
expect_status 0 "gh pr list が失敗しても 0"
expect "gh pr list 失敗 → github unavailable" \
  '.sources.github.status == "unavailable" and (.sources.github.reason | test("gh pr list が失敗"))
   and .counts.pullRequest == null and .counts.issue == null'

echo 'not json' >"$work/bad.json"
run_case "$repo" STUB_PRS="$work/bad.json"
expect "gh の出力が JSON 配列でない → unavailable" \
  '.sources.github.status == "unavailable" and (.sources.github.reason | test("形が想定外"))'

echo '[{"number": 3, "title": "x", "url": "u"}]' >"$work/no-created.json"
run_case "$repo" STUB_ISSUES="$work/no-created.json"
expect_status 0 "gh の出力に createdAt が無くても 0"
expect "gh の出力の要素の形が想定外 → unavailable、JSON は出る" \
  '.sources.github.status == "unavailable" and (.sources.github.reason | test("形が想定外"))
   and .counts.issue == null'

echo '[{"number": 4, "title": "x", "url": "u", "createdAt": "2026-12-01T00:00:00Z", "isDraft": false, "headRefName": null, "labels": [], "author": {"login": "a"}}]' >"$work/no-head.json"
run_case "$repo" STUB_PRS="$work/no-head.json"
expect "PR の headRefName が無い → unavailable" \
  '.sources.github.status == "unavailable" and .counts.pullRequest == null'

echo '[{"number": 5, "title": "x", "url": "u", "createdAt": "2026-12-01T00:00:00Z", "headRefName": "feat/x", "labels": [], "author": {"login": "a"}}]' >"$work/no-draft.json"
run_case "$repo" STUB_PRS="$work/no-draft.json"
expect "PR の isDraft が無い → unavailable(draft か分からないまま数えない)" \
  '.sources.github.status == "unavailable" and .counts.pullRequest == null'

# gh の無い PATH(スクリプトが使うコマンドだけを置く)
mkdir -p "$work/nogh"
for tool in jq git mktemp rm find cat basename dirname grep date; do
  ln -s "$(command -v "$tool")" "$work/nogh/$tool"
done
cases=$((cases + 1))
set +e
out=$(cd "$repo" && env PATH="$work/nogh" PENDING_DECISIONS_NOW="$now" "$bash_bin" "$target" 2>"$work/stderr")
status=$?
set -e
[[ $status -eq 0 ]] || fail "gh が無くても 0: status=${status} stderr=$(cat "$work/stderr")"
expect "gh が無い → github unavailable" \
  '.sources.github.status == "unavailable" and (.sources.github.reason | test("gh が見つからない"))
   and .counts.pullRequest == null and .counts.issue == null and .complete == false'

# 同じ日数の Issue と PR は kind の辞書順(issue < pull-request)
echo '[{"number": 1, "title": "t", "url": "u", "createdAt": "2026-12-01T00:00:00Z", "isDraft": false, "headRefName": "feat/x", "labels": [], "author": {"login": "a"}}]' >"$work/tie-pr.json"
echo '[{"number": 9, "title": "t", "url": "u", "createdAt": "2026-12-01T00:00:00Z"}]' >"$work/tie-issue.json"
run_case "$repo" STUB_PRS="$work/tie-pr.json" STUB_ISSUES="$work/tie-issue.json"
expect "同じ日数は kind・id の辞書順" '[.items[] | select(.kind != "report-queue") | .id] == ["#9", "#1"]'

jq -n '[range(1000) | {number: ., title: "t", url: "u", createdAt: "2026-12-01T00:00:00Z", isDraft: true, headRefName: "x", labels: [], author: {login: "a"}}]' >"$work/limit.json"
run_case "$repo" STUB_PRS="$work/limit.json"
expect "取得上限に達した → unavailable" \
  '.sources.github.status == "unavailable" and (.sources.github.reason | test("取得上限"))
   and .counts.pullRequest == null and .complete == false'

if [[ $failures -ne 0 ]]; then
  echo "pending-decisions: ${failures}/${cases} 件失敗" >&2
  exit 1
fi
echo "pending-decisions: ${cases} 件すべて成功"
