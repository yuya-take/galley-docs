#!/usr/bin/env bash
# /orchestrate --auto-merge で、PR をマージする条件のうち、GitHub の状態で決まるものを確かめる。
# CI の実行中やマージ可否の計算中は、終わるまで待つ。モデルを使わない。
# マージはしない。スクリプトの中に隠すと auto モードの判定が働かないので、`gh pr merge` はオーケストレータが直接実行する。
#
#   merge-check.sh <PR 番号> <ベースブランチ> <作業ブランチ> <コミット>
#
# 1 行目に「満たす」か「満たさない」を出す。「満たす」なら、続けて成功したチェックと省略されたチェックの名前を出す
# （テストに当たるチェックが含まれるかは、呼んだ側が見る）。「満たさない」なら、理由を 1 行に 1 つ出す（確かめられなかったものも含む）。
# 終了コードは、満たすときは 0、満たさないときは 1、引数の誤りは 2。
set -u

if [ $# -ne 4 ]; then
  echo "使い方: merge-check.sh <PR 番号> <ベースブランチ> <作業ブランチ> <コミット>" >&2
  exit 2
fi
num=$1 base=$2 head=$3 sha=$4
interval=${MERGE_CHECK_INTERVAL:-30} # 調べ直す間隔（秒）
limit=${MERGE_CHECK_LIMIT:-3600}     # CI などを待つ上限（秒）
grace=${MERGE_CHECK_GRACE:-180}      # CI が 1 つも無いとき、始まるのを待つ秒数

reject() {
  printf '満たさない\n%s\n' "$1"
  exit 1
}

command -v jq >/dev/null 2>&1 || reject "jq が無いので確かめられない"
err=$(mktemp) || reject "一時ファイルを作れないので確かめられない"
trap 'rm -f "$err"' EXIT

# 出力の 1 行目は、確定した不一致（待っても変わらない）なら fixed、待つものがあれば wait、CI が無ければ none、
# 満たしていれば ok、それ以外は settled。2 行目からは理由（ok ならチェックの名前）
judge='
  def names($b): [$checks[] | select(.bucket == $b) | .name] | unique | join(", ");
  def fixed: [
    (select(.state != "OPEN") | "PR が開いていない（\(.state)）"),
    (select(.isDraft) | "下書きの PR"),
    (select(.isCrossRepository) | "フォークからの PR"),
    (select(.baseRefName != $base) | "マージ先が \($base) ではない（\(.baseRefName)）"),
    (select(.headRefName != $head) | "作業セッションのブランチではない（\(.headRefName)）"),
    (select(.headRefOid != $sha) | "作業セッションの完了後にコミットが変わった（\(.headRefOid[0:7])）"),
    (select(.mergeable == "CONFLICTING") | "ベースブランチと衝突している"),
    (select(.reviewDecision == "REVIEW_REQUIRED") | "レビューの承認が要る"),
    (select(.reviewDecision == "CHANGES_REQUESTED") | "レビューで変更を求められている"),
    (names("fail") | select(. != "") | "CI が失敗: \(.)"),
    (names("cancel") | select(. != "") | "CI が取り消された: \(.)")
  ];
  def settled: [
    (select(all($checks[]; .bucket != "pass")) | "成功した CI が無い（すべて省略された）"),
    (select(.mergeStateStatus == "BEHIND") | "ブランチがベースブランチより古い"),
    (select(.mergeStateStatus == "BLOCKED") | "ブランチ保護の条件を満たしていない"),
    (select(.mergeStateStatus | IN("CLEAN", "HAS_HOOKS", "BEHIND", "BLOCKED") | not)
      | "GitHub がマージできる状態と判定していない（\(.mergeStateStatus)）")
  ];
  if (fixed | length) > 0 then "fixed", fixed[]
  elif ($checks | length) == 0 then "none", "CI が無い"
  elif names("pending") != "" then "wait", "CI が終わらない: \(names("pending"))"
  elif .mergeable != "MERGEABLE" or .mergeStateStatus == "UNKNOWN" then "wait", "マージできるかの計算が終わらない"
  elif (settled | length) > 0 then "settled", settled[]
  else "ok", "成功: \(names("pass"))", (names("skipping") | select(. != "") | "省略: \(.)") end'

# PR と CI の状態を取り、judge にかける。取れなければ失敗を返す
look() {
  local pr checks='[]'
  pr=$(gh pr view "$num" --json state,isDraft,isCrossRepository,baseRefName,headRefName,headRefOid,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup 2>"$err") || return 1
  # `gh pr checks` は CI が 1 つも無いとエラーになるので、あるときだけ呼ぶ。終了コードは CI の結果でも変わるので見ない
  if [ "$(printf '%s' "$pr" | jq '.statusCheckRollup | length' 2>>"$err")" != 0 ]; then
    checks=$(gh pr checks "$num" --json name,bucket 2>"$err")
    [ -n "$checks" ] || return 1
  fi
  printf '%s' "$pr" | jq -r --argjson checks "$checks" --arg base "$base" --arg head "$head" --arg sha "$sha" "$judge" 2>"$err"
}

start=$(date +%s)
prev="" failures=0
while :; do
  waited=$(($(date +%s) - start))
  if now=$(look) && [ -n "$now" ]; then
    failures=0 kind=${now%%$'\n'*}
    why=${now#*$'\n'}
    case "$kind" in
      fixed) reject "$why" ;;
      none) [ "$waited" -ge "$grace" ] && reject "$why" ;;
      ok | settled)
        # 後続のジョブの登録や、マージ可否の更新は少し遅れるので、2 回続けて同じ結果になってから決める
        if [ "$now" = "$prev" ]; then
          [ "$kind" = ok ] || reject "$why"
          printf '満たす\n%s\n' "$why"
          exit 0
        fi ;;
    esac
    prev=$now
  else
    failures=$((failures + 1)) kind="" prev=""
    why="gh で状態を取れない: $(grep -v '^hint:\|^ ' "$err" | head -n 1)" # gh の案内（hint:）は除く
    [ "$failures" -ge 3 ] && reject "$why"
  fi
  case "$kind" in
    ok | settled) ;; # もう一度調べて決める
    *) [ "$waited" -ge "$limit" ] && reject "$why" ;;
  esac
  sleep "$interval"
done
