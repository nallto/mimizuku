#!/usr/bin/env bash
# scripts/setup-labels.sh(G-0014)と、ラベル名を持つファイルどうしの一致を、gh のスタブで検証する。
# 実 GitHub へは触れない。macOS 標準の /bin/bash 3.2 で対象を実行する。
set -euo pipefail

root=$(git rev-parse --show-toplevel)
target="$root/scripts/setup-labels.sh"
bash_bin=${SETUP_LABELS_TEST_BASH:-/bin/bash}

work=$(mktemp -d)
case "$work" in
  /tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/*) ;;
  *)
    echo "unsafe temporary directory: $work" >&2
    exit 1
    ;;
esac
trap 'rm -rf -- "$work"' EXIT

failures=0
cases=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# --- gh のスタブ -------------------------------------------------------------
# STUB_GH_LIST: label list が返す名前(改行区切り)。STUB_GH_FAIL: 失敗させる操作(list / create)。
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_GH_LOG:?}"
case "${1:-} ${2:-}" in
  "label list")
    [[ ${STUB_GH_FAIL:-} == "list" ]] && exit 1
    printf '%s' "${STUB_GH_LIST:-}"
    ;;
  "label create")
    [[ ${STUB_GH_FAIL:-} == "create" ]] && exit 1
    exit 0
    ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$work/bin/gh"

run() {
  : >"$work/gh.log"
  set +e
  PATH="$work/bin:$PATH" STUB_GH_LOG="$work/gh.log" "$bash_bin" "$target" "$@" >"$work/out" 2>"$work/err"
  status=$?
  set -e
}

defined=$("$bash_bin" "$target" --list)
count=$(printf '%s\n' "$defined" | grep -c .)

# --- 定義そのもの ------------------------------------------------------------
cases=$((cases + 1))
[[ $(printf '%s\n' "$defined" | sort | uniq -d | grep -c . || true) -eq 0 ]] || fail "定義に同じ名前が2回ある"
cases=$((cases + 1))
for required in type:feature type:bug type:enhancement type:docs type:decision type:research type:question type:task \
  needs-human closed:dropped closed:duplicate slice; do
  printf '%s\n' "$defined" | grep -Fqx -- "$required" || fail "定義に $required が無い"
done
cases=$((cases + 1))
# 色は6桁の16進、説明文は空でない。
while IFS='|' read -r name color description; do
  [[ $color =~ ^[0-9a-f]{6}$ ]] || fail "色の形式が不正: $name ($color)"
  [[ -n $description ]] || fail "説明文が空: $name"
done < <(sed -n "/^definitions() {/,/^DEFS$/p" "$target" | sed '1,2d;$d')

# --- 本実行: 定義の全ラベルを --force 付きで1回ずつ作る ---------------------------
cases=$((cases + 1))
STUB_GH_LIST=$'bug\ninvalid\n' run
[[ $status -eq 0 ]] || fail "本実行が失敗した: $(cat "$work/err")"
[[ $(grep -c '^label create ' "$work/gh.log") -eq $count ]] ||
  fail "label create の回数が定義の数と違う: $(grep -c '^label create ' "$work/gh.log") / $count"
while IFS= read -r name; do
  [[ $(grep -c -F -- "label create $name --color " "$work/gh.log") -eq 1 ]] || fail "$name が1回だけ作られていない"
done <<<"$defined"
[[ $(grep '^label create ' "$work/gh.log" | grep -c -v -- ' --force$' || true) -eq 0 ]] || fail "--force の無い label create がある"
grep -Fq "label create type:task --color 14d9a9 --description " "$work/gh.log" || fail "type:task の色が渡っていない"

# --- 定義外のラベルは出すだけで触らない -----------------------------------------
cases=$((cases + 1))
grep -Fqx "定義外(触らない): bug" "$work/out" || fail "定義外の bug を出していない"
grep -Fqx "定義外(触らない): invalid" "$work/out" || fail "定義外の invalid を出していない"
[[ $(grep -c -E '^label (edit|delete) ' "$work/gh.log" || true) -eq 0 ]] || fail "改名または削除を呼んだ"

# --- --dry-run は変更しない ---------------------------------------------------
cases=$((cases + 1))
STUB_GH_LIST=$'type:bug\nquestion\n' run --dry-run
[[ $status -eq 0 ]] || fail "--dry-run が失敗した: $(cat "$work/err")"
[[ $(grep -c '^label create ' "$work/gh.log" || true) -eq 0 ]] || fail "--dry-run が label create を呼んだ"
grep -Fqx "更新予定: type:bug (e80770)" "$work/out" || fail "--dry-run: 既存のラベルを更新予定として出していない"
grep -Fqx "新設予定: type:feature (0077e6)" "$work/out" || fail "--dry-run: 無いラベルを新設予定として出していない"
grep -Fqx "定義外(触らない): question" "$work/out" || fail "--dry-run: 定義外を出していない"

# --- gh の失敗は非0(fail-closed) ---------------------------------------------
cases=$((cases + 1))
STUB_GH_FAIL=list run
[[ $status -ne 0 ]] || fail "一覧の取得失敗で 0 を返した"
[[ $(grep -c '^label create ' "$work/gh.log" || true) -eq 0 ]] || fail "一覧の取得失敗の後に label create を呼んだ"
cases=$((cases + 1))
STUB_GH_FAIL=create run
[[ $status -ne 0 ]] || fail "label create の失敗で 0 を返した"
[[ $(grep -c '^label create ' "$work/gh.log") -eq 1 ]] || fail "label create の失敗の後も続行した"

# --- 引数 --------------------------------------------------------------------
cases=$((cases + 1))
run --unknown
[[ $status -eq 64 ]] || fail "不明な引数で 64 を返さない: $status"
[[ ! -s "$work/gh.log" ]] || fail "不明な引数で gh を呼んだ"

# --- Issue フォームとタイプの対応 ---------------------------------------------
# フォームのラベル名を打ち間違えると、GitHub は黙ってラベルなしの Issue を作る。
# config.yml はフォームではないので対象外。
templates="$root/.github/ISSUE_TEMPLATE"
for pair in bug:type:bug feature:type:feature enhancement:type:enhancement docs:type:docs \
  decision:type:decision research:type:research question:type:question task:type:task; do
  cases=$((cases + 1))
  file="$templates/${pair%%:*}.yml"
  expected=${pair#*:}
  if [[ ! -f $file ]]; then
    fail "Issue フォームが無い: ${file#"$root"/}"
    continue
  fi
  actual=$(sed -n 's/^labels: *//p' "$file")
  [[ $actual == "[\"$expected\"]" ]] || fail "${file#"$root"/} の labels が [\"$expected\"] でない: $actual"
  # フォームの名前は、付けるタイプのラベル名から接頭辞 type: を除いたもの(ファイル名と同じ)にする。
  # 名前が2文字のフォーム(「改善」など)は GitHub の新規作成画面に出なかった(#177 の実測。原因の
  # 公式な記載は確かめていない)。タイプ名と同じにすれば、短い名前にならない。
  form_name=$(sed -n 's/^name: *//p' "$file")
  [[ $form_name == "${expected#type:}" ]] || fail "${file#"$root"/} の name が ${expected#type:} でない: $form_name"
done
cases=$((cases + 1))
extra=$(find "$templates" -name '*.yml' ! -name config.yml | wc -l | tr -d ' ')
[[ $extra -eq 8 ]] || fail "Issue フォームが8つでない: $extra"

# --- 文書の一覧と定義の一致 ---------------------------------------------------
# docs/development.md「Issueのラベルとタイトル」の表の1列目にあるラベル名が、定義と過不足なく一致する。
cases=$((cases + 1))
documented=$(awk '
  /^## Issueのラベルとタイトル$/ { inside = 1; next }
  /^## / { inside = 0 }
  inside && /^\| `[^`]+` +\|/ { sub(/^\| `/, ""); sub(/` +\|.*/, ""); print }
' "$root/docs/development.md" | sort)
[[ -n $documented ]] || fail "docs/development.md の節にラベルの表が無い"
[[ $documented == "$(printf '%s\n' "$defined" | sort)" ]] ||
  fail "docs/development.md のラベル一覧が定義と違う: $(diff <(printf '%s\n' "$documented") <(printf '%s\n' "$defined" | sort) | tr '\n' ' ')"

if [[ $failures -gt 0 ]]; then
  echo "setup-labels: $failures 件失敗($cases 件中)" >&2
  exit 1
fi
echo "setup-labels: $cases 件すべて成功"
