#!/usr/bin/env bash
# 判断待ち(利用者の判断を待つ項目)を集めて JSON で標準出力へ出す(#173)。
#
# 判断待ちの定義の正典は docs/development.md「判断待ちの一覧」。報告キュー項目の形式の正典は
# .agents/skills/report-queue/SKILL.md「2. キューへ積む」であり、形式を変えるときは本スクリプトも
# 追従させる(追従しないと新形式の項目がすべて invalid になる)。
#
# 読み取りだけを行う。データ源の取得に失敗しても exit 0 で続け、不完全であることを
# sources / complete / counts(未取得は null)で示す。取得できなかったデータ源を 0件として見せない。
# 終了コード: 0 = JSON を出した、64 = 引数不正、1 = 実行そのものが不能(jq が無いなど)。
# macOS 標準の /bin/bash 3.2 で動かす(連想配列・wait -n・${var,,} を使わない)。
#
# 出力の形(schemaVersion 1):
#   generatedAt      ISO 8601(UTC)
#   complete         全データ源を取得できたら true
#   sources          {reportQueue, github} それぞれ {status: "ok"|"unavailable", reason}
#   counts           {reportQueue, pullRequest, issue}。未取得のデータ源は null
#   total            取得できた項目の数(complete が false なら下限)
#   oldestAgeDays    経過日数が分かる項目の最大(無ければ null)
#   unknownAgeCount  経過日数が分からない項目(壊れたキュー項目)の数
#   releasePending   release-please の open PR の番号の配列(GitHub 未取得なら null)
#   items[]          {kind: "report-queue"|"pull-request"|"issue", id, title, createdAt, ageDays, url, detail}
#                    report-queue の detail は {priority, status}、壊れた項目は {invalid: true, reason}。
#                    pull-request の detail は {draft, author}、issue は {}。
#                    並びは経過日数の降順(null は末尾)、同値は kind・id の辞書順。
set -euo pipefail

if [[ $# -ne 0 ]]; then
  echo "usage: pending-decisions.sh(引数は取らない)" >&2
  exit 64
fi
command -v jq >/dev/null 2>&1 || {
  echo "pending-decisions: jq が見つからない" >&2
  exit 1
}

# テスト用に「今」を epoch 秒で固定できる。
now=${PENDING_DECISIONS_NOW:-$(date +%s)}
if [[ ! $now =~ ^[0-9]+$ ]]; then
  echo "pending-decisions: PENDING_DECISIONS_NOW は epoch 秒で指定する" >&2
  exit 64
fi

gh_limit=1000
release_prefix=release-please--branches--

work_dir=$(mktemp -d)
cleanup() {
  rm -rf -- "$work_dir"
}
trap cleanup EXIT

# --- 報告キュー --------------------------------------------------------------
# パスはメインチェックアウトのルート基準(G-0010 決定10)。git の解決に失敗したら
# カレントディレクトリ基準へ落とさず unavailable にする。

queue_status=ok
queue_reason=
queue_items=$work_dir/queue.ndjson
: >"$queue_items"

# 1項目を解釈して JSON 1行を出す。frontmatter の欠落・値の形式外・暦として不正な created は
# invalid として出す(数から落とさない)。日付の変換失敗は項目ごとに受け止める。
parse_queue_item_jq='
def invalid($reason): {invalid: true, reason: $reason};
def parse_created($s):
  ($s
    | capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2})T(?<hm>[0-9]{2}:[0-9]{2})(?<sec>:[0-9]{2})?(?<sign>[+-])(?<oh>[0-9]{2})(?<om>[0-9]{2})$")
    | . as $c
    | ($c.d + "T" + $c.hm + ($c.sec // ":00") + "Z") as $iso
    | (try ($iso | fromdateiso8601) catch null) as $t
    | if $t == null or ($t | todateiso8601) != $iso
        or ($c.oh | tonumber) > 14 or ($c.om | tonumber) > 59 then
        null
      else
        # jq 1.7 の strptime("%z")|mktime は時差を無視するため、UTC として解釈した値から手で引く。
        $t - ((($c.oh | tonumber) * 3600 + ($c.om | tonumber) * 60)
          * (if $c.sign == "+" then 1 else -1 end))
      end) // null;

($content | split("\n") | map(rtrimstr("\r"))) as $lines
| (if ($lines | length) > 0 and $lines[0] == "---" then
     ([range(1; $lines | length) | select($lines[.] == "---")] | .[0])
   else null end) as $end
| (if $end == null then {} else
     reduce ($lines[1:$end][]
       | capture("^(?<k>[A-Za-z_]+):[ \t]*(?<v>.*?)[ \t]*$")) as $f
       ({}; .[$f.k] = $f.v)
   end) as $fm
| (if $end == null then null else
     ([$lines[($end + 1):][] | select(test("\\S"))] | .[0])
   end) as $title
| (if $fm.created == null then null else parse_created($fm.created) end) as $created
| (if $end == null then invalid("frontmatter が無い")
   elif ($fm.priority // "" | test("^P[123]$") | not) then invalid("priority が無いか形式外")
   elif ($fm.status // "" | test("^(pending|reported)$") | not) then invalid("status が無いか形式外")
   elif $created == null then invalid("created が無いか形式外(暦として不正を含む)")
   else {priority: $fm.priority, status: $fm.status}
   end) as $detail
| {
    kind: "report-queue",
    id: $name,
    title: $title,
    createdAt: (if $detail.invalid then null else ($created | todateiso8601) end),
    ageDays: (if $detail.invalid then null
              else ([0, ((($now - $created) / 86400) | floor)] | max) end),
    url: null,
    detail: $detail
  }
'

if common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
  [[ -n $common_dir ]]; then
  queue_dir="$(dirname "$common_dir")/local/agent-artifacts/report-queue"
  if [[ ! -e $queue_dir ]]; then
    : # ディレクトリが無い = 空のキュー
  elif [[ ! -d $queue_dir ]] ||
    ! find "$queue_dir" -mindepth 1 -maxdepth 1 -type f -name '*.md' \
      >"$work_dir/queue-files" 2>/dev/null; then
    queue_status=unavailable
    queue_reason="報告キューのディレクトリを列挙できない: ${queue_dir}"
  else
    while IFS= read -r queue_file; do
      [[ -n $queue_file ]] || continue
      queue_name=$(basename "$queue_file")
      if content=$(cat -- "$queue_file" 2>/dev/null); then
        jq -cn --arg name "$queue_name" --arg content "$content" \
          --argjson now "$now" "$parse_queue_item_jq" >>"$queue_items"
      else
        jq -cn --arg name "$queue_name" '{
          kind: "report-queue", id: $name, title: null, createdAt: null,
          ageDays: null, url: null,
          detail: {invalid: true, reason: "ファイルを読めない"}
        }' >>"$queue_items"
      fi
    done <"$work_dir/queue-files"
  fi
else
  queue_status=unavailable
  queue_reason="git でメインチェックアウトのルートを解決できない"
fi

# --- GitHub ------------------------------------------------------------------

github_status=ok
github_reason=
issues_json=$work_dir/issues.json
prs_json=$work_dir/prs.json

# 失敗理由として stderr の最初の空でない行を使う。
first_line() {
  grep -m 1 '[^[:space:]]' "$1" 2>/dev/null || true
}

if ! command -v gh >/dev/null 2>&1; then
  github_status=unavailable
  github_reason="gh が見つからない"
else
  gh issue list --state open --label needs-human --limit "$gh_limit" \
    --json number,title,url,createdAt >"$issues_json" 2>"$work_dir/issues.err" &
  issues_pid=$!
  gh pr list --state open --limit "$gh_limit" \
    --json number,title,url,createdAt,isDraft,headRefName,labels,author \
    >"$prs_json" 2>"$work_dir/prs.err" &
  prs_pid=$!

  issues_ok=true
  prs_ok=true
  wait "$issues_pid" || issues_ok=false
  wait "$prs_pid" || prs_ok=false

  if [[ $issues_ok != true ]]; then
    github_status=unavailable
    github_reason="gh issue list が失敗: $(first_line "$work_dir/issues.err")"
  elif [[ $prs_ok != true ]]; then
    github_status=unavailable
    github_reason="gh pr list が失敗: $(first_line "$work_dir/prs.err")"
  elif ! jq -e '
      type == "array" and
      all(.[]; (.number | type == "number") and (.createdAt | type == "string"))
    ' "$issues_json" >/dev/null 2>&1 ||
    ! jq -e '
      type == "array" and
      all(.[]; (.number | type == "number") and (.createdAt | type == "string")
        and (.headRefName | type == "string") and (.isDraft | type == "boolean"))
    ' "$prs_json" >/dev/null 2>&1; then
    # 形が想定と違うまま組み立てると jq が落ちて JSON 全体を失うため、ここで止める。
    github_status=unavailable
    github_reason="gh の出力の形が想定外"
  elif [[ $(jq length "$issues_json") -ge $gh_limit ||
    $(jq length "$prs_json") -ge $gh_limit ]]; then
    github_status=unavailable
    github_reason="取得上限(${gh_limit}件)に達したため取り残しがありうる"
  fi
fi

if [[ $github_status != ok ]]; then
  echo '[]' >"$issues_json"
  echo '[]' >"$prs_json"
fi

# --- 組み立て ----------------------------------------------------------------

jq -n \
  --argjson now "$now" \
  --arg queue_status "$queue_status" \
  --arg queue_reason "$queue_reason" \
  --arg github_status "$github_status" \
  --arg github_reason "$github_reason" \
  --arg release_prefix "$release_prefix" \
  --slurpfile queue "$queue_items" \
  --slurpfile issues "$issues_json" \
  --slurpfile prs "$prs_json" '
def age($t): [0, ((($now - $t) / 86400) | floor)] | max;
def gh_item($kind; $detail): {
  kind: $kind,
  id: ("#" + (.number | tostring)),
  title: .title,
  createdAt: .createdAt,
  ageDays: age(.createdAt | fromdateiso8601),
  url: .url,
  detail: $detail
};
def source($status; $reason):
  {status: $status, reason: (if $reason == "" then null else $reason end)};

($queue_status == "ok") as $queue_ok
| ($github_status == "ok") as $github_ok
| $prs[0] as $all_prs
| [$all_prs[] | select(.headRefName | startswith($release_prefix))] as $release_prs
| [$all_prs[]
   | select(.headRefName | startswith($release_prefix) | not)
   | select((.isDraft | not) or any(.labels[]?; .name == "needs-human"))
   | gh_item("pull-request"; {draft: .isDraft, author: .author.login})] as $pr_items
| [$issues[0][] | gh_item("issue"; {})] as $issue_items
| ($queue + $pr_items + $issue_items
   | sort_by([(if .ageDays == null then 1 else 0 end), -(.ageDays // 0), .kind, .id])) as $items
| {
    schemaVersion: 1,
    generatedAt: ($now | todateiso8601),
    complete: ($queue_ok and $github_ok),
    sources: {
      reportQueue: source($queue_status; $queue_reason),
      github: source($github_status; $github_reason)
    },
    counts: {
      reportQueue: (if $queue_ok then ($queue | length) else null end),
      pullRequest: (if $github_ok then ($pr_items | length) else null end),
      issue: (if $github_ok then ($issue_items | length) else null end)
    },
    total: ($items | length),
    oldestAgeDays: ([$items[].ageDays | select(. != null)] | max),
    unknownAgeCount: ([$items[] | select(.ageDays == null)] | length),
    releasePending: (if $github_ok then [$release_prs[].number] else null end),
    items: $items
  }
'
