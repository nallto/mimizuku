#!/usr/bin/env bash
# Issue・PR のラベル定義(名前・色・GitHub 上の説明文)を GitHub へ反映する(G-0014)。
# 名前と色の正典はこのファイル。意味と付け方の正典は docs/development.md の
# 「Issueのラベルとタイトル」。説明文は GitHub の画面に出す1行で、意味の正典ではない。
#
# 使い方:
#   setup-labels.sh            定義にあるラベルを作る。既にあれば色と説明文を更新する
#   setup-labels.sh --dry-run  実行予定と「定義外」のラベルを出すだけで、変更しない
#   setup-labels.sh --list     定義にあるラベル名を1行ずつ出す(gh を呼ばない)
#
# 冪等。改名と削除はしない。定義に無いラベルは「定義外」として出すだけで触らない。
# gh の失敗はその場で非0で止める(fail-closed)。
set -euo pipefail

# 名前|色|説明文
definitions() {
  cat <<'DEFS'
type:feature|0077e6|タイプ: 製品に新しい振る舞いを足す
type:bug|e80770|タイプ: 意図と違う動きを直す。障害の調査を含む
type:enhancement|008299|タイプ: 既にあるものを良くする(機能・品質・性能・開発の仕組み)
type:docs|1d8c21|タイプ: 文書だけを変える
type:decision|5606e0|タイプ: 選択肢を比べて決め、ADR にする
type:research|ffd400|タイプ: 障害以外の調査
type:question|9bd500|タイプ: 質問。答えをもらえば終わるもの
type:task|14d9a9|タイプ: リポジトリを変えずにこなす仕事
needs-human|e25100|状態: 人の介在なしに進められない。AI は到達可能な限界まで進めてある
closed:dropped|666666|状態: 取りやめて閉じた。実績の集計から外す
closed:duplicate|666666|状態: 重複で閉じた。実績の集計から外す
slice|b3d7ff|実装計画のスライス(1 スライス = 1 Issue = 1 PR)
help wanted|c4f3c6|手助けを求めている
good first issue|fbc9e3|初めての人が取り組みやすい
dependencies|e6e6e6|依存の更新(Dependabot が付ける)
github_actions|e6e6e6|GitHub Actions の更新(Dependabot が付ける)
autorelease: pending|e6e6e6|リリース待ち(release-please が付ける)
DEFS
}

mode="apply"
case "${1:-}" in
  "") ;;
  --dry-run) mode="dry-run" ;;
  --list) mode="list" ;;
  *)
    echo "setup-labels.sh: 不明な引数: $1" >&2
    exit 64
    ;;
esac
[[ $# -le 1 ]] || { echo "setup-labels.sh: 引数が多い" >&2; exit 64; }

if [[ $mode == "list" ]]; then
  definitions | cut -d'|' -f1
  exit 0
fi

cd "$(dirname "$0")/.."

if ! command -v gh >/dev/null 2>&1; then
  echo "gh CLI がありません。" >&2
  exit 1
fi
if ! existing=$(gh label list --limit 1000 --json name --jq '.[].name'); then
  echo "ラベルの一覧を取得できません(gh が未認証、またはリポジトリ外)。" >&2
  exit 1
fi

while IFS='|' read -r name color description; do
  if [[ $mode == "dry-run" ]]; then
    if printf '%s\n' "$existing" | grep -Fqx -- "$name"; then
      echo "更新予定: $name ($color)"
    else
      echo "新設予定: $name ($color)"
    fi
  else
    gh label create "$name" --color "$color" --description "$description" --force >/dev/null
    echo "反映: $name ($color)"
  fi
done < <(definitions)

defined=$(definitions | cut -d'|' -f1)
while IFS= read -r name; do
  [[ -n $name ]] || continue
  if ! printf '%s\n' "$defined" | grep -Fqx -- "$name"; then
    echo "定義外(触らない): $name"
  fi
done <<<"$existing"
