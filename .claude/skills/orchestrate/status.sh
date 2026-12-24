#!/usr/bin/env bash
# /orchestrate の実装状況を、1 Issue 1 行で表示する。
# 状態ファイル・`claude agents --json`・各 Worktree の git から作り、モデルを使わない。
# 何度実行してもトークンを使わないので、ステータスラインや別のペインから定期的に呼ぶ。
# 状態ファイル（.orchestrate/state.md）が無ければ何も出さない。
#
#   status.sh [プロジェクトのルート]
set -u

root=${1:-}
if [ -z "$root" ]; then
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
  root=${common%/.git}
fi
state="$root/.orchestrate/state.md"
[ -f "$state" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

base=$(sed -n 's/^- 分岐元: *//p' "$state" | head -n 1 | sed 's| / .*||; s/ *$//')

# 古い Claude Code は .state を返さず、.status（busy / waiting / idle）だけを返す
agents=$(claude agents --json --cwd "$root" 2>/dev/null | jq -r '
  .[] | select(.kind == "background" and .id != null)
  | [.id, (.state // ({busy: "working", waiting: "blocked", idle: "done"}[.status // ""]) // .status), .cwd] | @tsv' 2>/dev/null)
ids=" $(printf '%s\n' "$agents" | cut -f1 | tr '\n' ' ')"

# 見込み・起動・実績の列は、見出しの名前で探す（これらの列が無い、前の版の状態ファイルでも動くように）
rows=$(awk -F'|' '
  function cell(i) { return (i && $i != "") ? $i : "—" }
  /^## Issue/ { f = 1; next }
  /^## / { f = 0 }
  f && /^\|/ { for (i = 2; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i) }
  f && $2 == "Issue" { for (i = 2; i <= NF; i++) col[$i] = i }
  f && $2 ~ /#[0-9]/ {
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, cell(3), cell(4), cell(5), cell(6), cell(7), cell(8),
      cell(col["見込み"]), cell(col["起動"]), cell(col["実績"])
  }' "$state")

# 「- なし」「- なし（補足）」の行は数えない
count() { awk -v h="## $1" 'index($0, h) == 1 { f = 1; next } /^## / { f = 0 } f && /^- / && !/^- *なし *(（.*)?$/' "$state" | wc -l | tr -d ' '; }
pending=$(count 未回答の連絡)
assumed=$(count 仮に決めたこと)

YEL=$'\033[38;5;221m' RED=$'\033[38;5;203m' DIM=$'\033[2m' R=$'\033[0m'
n_work=0 n_block=0 n_idle=0 n_done=0 n_todo=0 n_held=0
detail="" finished=""

while IFS=$'\t' read -r issue sess model job branch label pr est start took; do
  [ -n "$issue" ] || continue
  live="" wt=""
  case "$ids" in
    *" $job "*)
      hit=$(printf '%s\n' "$agents" | awk -F'\t' -v id="$job" '$1 == id { print $2 "\t" $3; exit }')
      live=${hit%%$'\t'*}
      wt=${hit#*$'\t'} ;;
  esac

  if [ -z "$live" ] || [ "$live" = "stopped" ]; then
    case "$label" in
      *保留*) n_held=$((n_held + 1)) ;;
      *完了*|*マージ*) n_done=$((n_done + 1)) ;;
      *)
        if [ "$pr" != "—" ] && [ -n "$pr" ]; then n_done=$((n_done + 1))
        elif [ "$sess" = "—" ] || [ -z "$sess" ]; then n_todo=$((n_todo + 1))
        else detail="$detail$issue ${model// /} $label${DIM}（セッション無し）${R}"$'\n'
        fi ;;
    esac
    continue
  fi

  case "$live" in
    working) n_work=$((n_work + 1)); shown="作業中" ;;
    blocked) n_block=$((n_block + 1)); shown="${YEL}入力待ち${R}" ;;
    done) n_idle=$((n_idle + 1)); shown="待機中" ;;
    failed) shown="${RED}失敗${R}" ;;
    *) shown=$live ;;
  esac

  phase=""
  pfile="$root/.orchestrate/progress/${issue#\#}"
  [ -f "$pfile" ] && phase=" · $(head -n 1 "$pfile")"

  # 経過は、起動の時刻（UTC）から数える
  time=""
  if [ "$took" != "—" ]; then
    time=" · 実績 ${took}"
  elif [ "$start" != "—" ]; then
    m=$(jq -rn --arg t "$start" '(now - ($t[0:16] + ":00Z" | fromdateiso8601)) / 60 | floor' 2>/dev/null)
    [ -n "$m" ] && time=" · 経過 ${m} 分"
  fi
  if [ "$est" != "—" ]; then
    [ -n "$time" ] && time="${time} / 見込み ${est}" || time=" · 見込み ${est}"
  fi

  stat=""
  if [ -n "$wt" ] && [ "$wt" != "$root" ] && [ -d "$wt" ] && [ -n "$base" ]; then
    mb=$(git -C "$wt" merge-base "origin/$base" HEAD 2>/dev/null)
    if [ -n "$mb" ]; then
      s=$(git -C "$wt" diff --shortstat "$mb" 2>/dev/null |
        sed -E 's/^ *([0-9]+) files? changed/\1 files/; s/, ([0-9]+) insertions?\(\+\)/ +\1/; s/, ([0-9]+) deletions?\(-\)/ -\1/')
      c=$(git -C "$wt" rev-list --count "origin/$base..HEAD" 2>/dev/null)
      [ -n "$s" ] && stat=" · $s"
      case "$c" in ""|0) ;; 1) stat="$stat · 1 commit" ;; *) stat="$stat · $c commits" ;; esac
    fi
  fi

  prs=""
  [ -n "$pr" ] && [ "$pr" != "—" ] && prs=" · PR $pr"
  row="$issue ${model// /} $shown$phase${DIM}$time$stat$prs${R}"$'\n'
  # 完了して確認を待っているものは、作業中の行が隠れないように後ろへ回す
  if [ "$took" != "—" ]; then finished="$finished$row"; else detail="$detail$row"; fi
done <<EOF
$rows
EOF

summary=""
add() { [ "$2" -gt 0 ] && summary="$summary · $1 $2"; }
add 作業中 "$n_work"; add 入力待ち "$n_block"; add 待機中 "$n_idle"; add 回答待ち "$pending"
add 仮決め "$assumed"
add 完了 "$n_done"; add 未着手 "$n_todo"; add 保留 "$n_held"

printf '%sorchestrate %s%s%s\n' "$DIM" "$(date +%H:%M)" "$R" "$summary"
printf '%s' "$detail$finished" | head -n 8
