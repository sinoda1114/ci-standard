#!/usr/bin/env bash
# リポジトリ設定の収束エンジン（sweeper）
#
# 全リポジトリを走査し、repo-policy.yml が宣言する「あるべき状態」へ毎日収束させる。
# 人間・エージェントの記憶に依存しない。何度実行しても同じ結果になる（冪等）。
#
# A. 全リポジトリ共通の運用設定
#   1. type:* ラベル（種別分類）の作成・説明/色の是正
#   2. origin/HEAD 相当（既定ブランチ）の確認 ※GitHub側は常に設定済みのため報告のみ
#   3. Secret scanning / push protection の有効化（public は無料）
#   4. Dependabot 設定ファイルの配布
#   5. PR Bot コメント仕分け（pr-triage 呼び出しワークフロー）の配布と TYPESAFE_API_KEY の配布
#   6. 骨格ファイル（AGENTS.md / CLAUDE.md / Issue テンプレ）が無ければ置く（templates/skeleton/）。
#      置いたら以後触らない（人が埋めた内容を雛形で上書きしないため、収束させない）。人が消したもの（コミット履歴があるのに無い）は置き直さない。
#      手動保護・ruleset で直接置けないリポジトリには PR を作らず見送る（sweeper 管理の保護は他の配布と同じく一時解除して置く）
#
# 保護の復旧（reprotect_pending）: 一時解除したら REPROTECT_* に積み、各リポジトリの末尾・次のリポジトリの先頭・
#   スクリプトの EXIT / シグナルで protect() を掛け直す。戻せなければ末尾で非ゼロ終了する
#
# ファイル配布と保護ブランチ（deliver_file）:
#   既定ブランチへの直接 PUT が保護で拒否（HTTP 409）されたら、
#   - sweeper 自身が掛けた保護（必須チェック "ci / build"）なら一時解除して PUT し、末尾の protect() で再保護する
#   - それ以外（手動の保護・ルールセット）なら sweeper/<name> ブランチに置いて PR を作る（冪等。PR があれば再利用）
#   （2026-09-20 までの sweeper は dependabot.yml の配布が保護リポジトリ全てで 409 のまま放置されていた）
#
# 既定ブランチへの直接配布は 1 リポジトリ 1 コミットにまとめる（commit_batch）:
#   A 節（dependabot / pr-triage / 骨格）が既定ブランチへ置くファイルは put_file が BATCH_* に積むだけにし、
#   最後に Git Data API で 1 コミットにして ref を進める。Vercel 等の git 連携は push ごとに本番デプロイを作るため、
#   1 ファイル 1 コミットだと配布 1 回で数件のデプロイを消費する（ci-standard #49。Hobby は 1 日 100 件まで）。
#   保護で拒否されたら（sweeper 管理の保護なら）一時解除してやり直し、それでも置けなければ従来どおり 1 ファイルずつ配る。
#   標準CIの初回導入（ci.yml / ci.yml.bak）はリポジトリに 1 度きりなので、まとめずに従来の経路で置く
#
# 試験: ONLY="repo1 repo2" bash scripts/sweep.sh で対象を絞れる。
#
# B. Node/Python リポジトリの CI/CD
#   5. 標準CI呼び出し（ci.yml）が無ければ自動配置（既存の独自CIは .github/ci.yml.bak へ退避）
#   6. 標準CI導入「済み」を検証できたリポジトリだけにブランチ保護を適用
#      ※ CI無しで保護だけ効くと push/マージ不能に陥るため、順序を厳守する
#   7. 「保護あり・標準CI無し」の矛盾状態は、保護を一時解除して導入→再保護で自動復旧
#
# GitHub Actions（.github/workflows/sweeper.yml）から日次実行される想定。
# ローカルでも `GH_TOKEN=... bash scripts/sweep.sh` で実行可能。
#
# 必要権限（fine-grained PAT）: All repositories /
#   Contents: RW / Administration: RW / Workflows: RW / Issues: RW（ラベル用）/
#   Pull requests: RW（保護ブランチへの配布を PR で届け、却下の記録を読むため。読めないとその日は全ファイルの配布を見送り「PR状態の取得に失敗」と報告）/
#   Secrets: RW（TYPESAFE_API_KEY 配布用。無ければ「権限なし」と報告）
set -uo pipefail

OWNER="sinoda1114"
STANDARD_REPO="${OWNER}/ci-standard"
SUPERSEDED_MARK="[sweeper-superseded]"   # sweeper 自身が置き換えで閉じた PR の印（本文。人の却下と区別する）
SUPERSEDED_LABEL="sweeper-superseded"    # 同じ印のラベル版（本文は Bot が書き換えうるので、ラベルも付ける）
# 印の仕組みを入れた日時（ci-standard #8 のマージ）。これより前に閉じた sweeper PR は、sweeper 自身の置き換えでも
# 印が無く人の却下と区別できないので、却下として数えない
REJECT_SINCE="2026-09-21T11:02:07Z"
# 除外: 標準リポ自身 / チーム開発 / 空チュートリアル / /ai-review の台帳（Issue だけの Private。CI を配ると分数を消費する） / ベンチ一式（Private・Actions 停止。ワークフローを置かない決まり）
EXCLUDE="ci-standard teamdev-2023-apr-team1 desktop-tutorial flue-test2 ai-review-ledger ai-review-benchmark-v2"
ERRLOG=$(mktemp)
REPROTECT_FAILED_FLAG=$(mktemp)   # 再保護に失敗したリポジトリ名を書く（末尾で非ゼロ終了させる）
GH_STDERR=$(mktemp)               # gh の stderr を JSON と混ぜないための受け皿

# 保護を一時解除したまま中断（キャンセル・タイムアウト）しないための保険。
# deliver_file / CI 導入で unprotect したら REPROTECT_* に積み、末尾か終了シグナルで protect() を掛け直す
REPROTECT_REPO=""; REPROTECT_BRANCH=""; REPROTECT_CONTEXTS=""
reprotect_pending() {
  local TRY TRIES=${1:-3}   # 引数 1 でリトライ無し（シグナル経路: ランナーのキャンセル猶予内に収める）
  if [ -n "$REPROTECT_REPO" ]; then
    for TRY in $(seq 1 "$TRIES"); do   # 一時的な API 失敗に備えて既定 3 回（その場で粘る。次のリポジトリの解除で上書きされる前に決着させる）
      if protect "$REPROTECT_REPO" "$REPROTECT_BRANCH" "$REPROTECT_CONTEXTS"; then
        echo "::notice::${REPROTECT_REPO}: 保護を再適用（末尾の protect が走らなかった経路）"
        REPROTECT_REPO=""; return 0
      fi
      [ "$TRY" -lt "$TRIES" ] && sleep $((TRY * 2))
    done
    echo "::error::${REPROTECT_REPO}: 保護の再適用に 3 回失敗。手で確認すること"
    echo "$REPROTECT_REPO" >>"$REPROTECT_FAILED_FLAG"     # 末尾で非ゼロ終了させる（緑のまま未保護で残さない）
    REPROTECT_REPO=""
  fi
  return 0
}
on_signal() { # TERM/INT: 復旧してから終了する（終了しないと bash はループを再開し、次のリポジトリを解除しにいく）
  echo "::warning::シグナルで中断。保護を復旧して終了する"
  reprotect_pending 1
  if [ -s "$REPROTECT_FAILED_FLAG" ]; then
    echo "::error::保護を戻せなかったリポジトリ: $(tr '\n' ' ' <"$REPROTECT_FAILED_FLAG")。手で確認すること"
  fi
  rm -f "$ERRLOG" "$REPROTECT_FAILED_FLAG" "${LIST_FILE:-}" "${GH_STDERR:-}"
  trap - EXIT
  exit 130
}

exists() { # exists <repo> <path> → 0 ある / 1 無い（404） / 2 取得失敗（障害・レート制限。呼び出し側は判定を保留する）
  : > "$GH_STDERR"
  if gh api "/repos/${OWNER}/$1/contents/$2" -q .sha >/dev/null 2>"$GH_STDERR"; then return 0; fi
  grep -q 'HTTP 404' "$GH_STDERR" && return 1
  return 2
}

is_protection_rejection() { # is_protection_rejection <gh の stderr> → 0 なら保護による拒否
  # 保護による拒否は HTTP 409（クラシック保護）または 422（ruleset の GH013 系）で、本文に保護の種類が入る
  printf '%s' "$1" | grep -Eq 'HTTP (409|422)' && printf '%s' "$1" | grep -Eqi 'status check|pull request|protected branch|repository rule|GH013'
}

# 一括コミットの積み荷（commit_batch が 1 コミットにする）。BATCH_TARGET が "<repo>/<branch>" の間、その宛先への put_file は積むだけ
BATCH_TARGET=""; BATCH_PATHS=(); BATCH_CONTENTS=(); BATCH_MSGS=()

put_file() { # put_file <repo> <branch> <path> <message> <content> [sha] → 0 成功（または積んだ） / 2 保護ブランチで拒否 / 1 その他
  local R=$1 B=$2 P=$3 M=$4 C=$5 S=${6:-} ERR
  if [ -n "$BATCH_TARGET" ] && [ "${R}/${B}" = "$BATCH_TARGET" ]; then
    BATCH_PATHS+=("$P"); BATCH_CONTENTS+=("$C"); BATCH_MSGS+=("$M"); return 0
  fi
  local ARGS=(-X PUT "/repos/${OWNER}/${R}/contents/${P}" -f message="$M" -f branch="$B" -f content="$(printf '%s\n' "$C" | base64 | tr -d '\n')")
  [ -n "$S" ] && ARGS+=(-f sha="$S")
  if ! ERR=$(gh api "${ARGS[@]}" 2>&1 >/dev/null); then
    if is_protection_rejection "$ERR"; then
      return 2   # 想定内（deliver_file が別経路へ回す）。ERRLOG には残さない
    fi
    printf '%s\n' "$ERR" >>"$ERRLOG"
    echo "::warning::put_file 失敗 ${R}/${P}: $(printf '%s' "$ERR" | tail -1)"
    return 1
  fi
}

branch_head() { # branch_head <repo> <branch> → 先頭のコミット SHA を出力（取れなければ空）
  gh api "/repos/${OWNER}/$1/git/ref/heads/$2" -q .object.sha 2>>"$ERRLOG"
}

flush_batch() { # flush_batch <repo> <branch> <親SHA> → 0 成功（積み荷なしを含む） / 2 保護で拒否 / 1 その他。積み荷は消さない
  # 親は配布判定の「前」に取った先頭（commit_batch が渡す）。判定の後に人が push していれば force=false の更新が
  # 早送りでなくなって失敗するので、判定に使っていない変更を上書きしない
  local R=$1 B=$2 HEAD=$3 BASE TREE COMMIT MSG ERR i ENTRIES=""
  [ ${#BATCH_PATHS[@]} -eq 0 ] && return 0
  [ -n "$HEAD" ] || return 1
  BASE=$(gh api "/repos/${OWNER}/${R}/git/commits/${HEAD}" -q .tree.sha 2>>"$ERRLOG")
  [ -n "$BASE" ] || return 1
  for i in "${!BATCH_PATHS[@]}"; do   # 末尾の改行は put_file（printf '%s\n'）と同じバイト列にそろえる
    ENTRIES+=$(jq -n --arg p "${BATCH_PATHS[$i]}" --arg c "${BATCH_CONTENTS[$i]}" '{path:$p, mode:"100644", type:"blob", content:($c + "\n")}')
  done
  TREE=$(printf '%s' "$ENTRIES" | jq -s --arg base "$BASE" '{base_tree:$base, tree:.}' |
    gh api -X POST "/repos/${OWNER}/${R}/git/trees" --input - -q .sha 2>>"$ERRLOG")
  [ -n "$TREE" ] || return 1
  if [ ${#BATCH_MSGS[@]} -eq 1 ]; then MSG="${BATCH_MSGS[0]}"
  else MSG="chore: 標準設定を配布（${#BATCH_MSGS[@]} 件） [sweeper]"$'\n'; for i in "${!BATCH_MSGS[@]}"; do MSG+=$'\n'"- ${BATCH_MSGS[$i]}"; done; fi
  COMMIT=$(jq -n --arg m "$MSG" --arg t "$TREE" --arg p "$HEAD" '{message:$m, tree:$t, parents:[$p]}' |
    gh api -X POST "/repos/${OWNER}/${R}/git/commits" --input - -q .sha 2>>"$ERRLOG")
  [ -n "$COMMIT" ] || return 1
  # force=false: 親を取ってから誰かが push していたら 422（早送りでない）で失敗させ、個別配布に回す
  if ! ERR=$(jq -n --arg s "$COMMIT" '{sha:$s, force:false}' |
       gh api -X PATCH "/repos/${OWNER}/${R}/git/refs/heads/${B}" --input - 2>&1 >/dev/null); then
    is_protection_rejection "$ERR" && return 2
    printf '%s\n' "$ERR" >>"$ERRLOG"
    echo "::warning::一括コミット失敗のため個別の経路で配る ${R}: $(printf '%s' "$ERR" | tail -1)"
    return 1
  fi
}

sweeper_managed_protection() { # sweeper_managed_protection <repo> <branch> → 0 なら sweeper が掛けた保護（必須チェック "ci / build"）
  gh api "/repos/${OWNER}/$1/branches/$2/protection" -q '.required_status_checks.contexts[]?' 2>/dev/null | grep -qx 'ci / build'
}

# deliver_file <repo> <branch> <path> <message> <content> [sha] → DELIVER に結果文字列。0 成功 / 1 失敗
#   直接 PUT → 保護で拒否なら（sweeper 管理の保護）一時解除して PUT / （それ以外）PR を作る
pr_prefix() { # pr_prefix <path> → sweeper/<basename 拡張子なし>-
  printf 'sweeper/%s-' "$(basename "$1" | sed 's/\.[^.]*$//')"
}

pr_slug() { # pr_slug <path> <content> → sweeper/<basename>-<内容ハッシュ8桁>（その内容の PR のブランチ名）
  printf '%s%s' "$(pr_prefix "$1")" "$(printf '%s\n' "$2" | shasum | cut -c1-8)"
}

rejected_count() { # rejected_count <repo> <base> <prefix> [<slug>] → 件数を出力。取得失敗は非ゼロ終了
  # 却下 = マージされずに閉じた sweeper PR のうち、REJECT_SINCE 以降に閉じられ、置き換えの印（本文 or ラベル）が無いもの。
  # slug を渡せばその内容の PR だけ、渡さなければ prefix（= そのファイル）の PR 全部を見る。全ページを見る
  local R=$1 B=$2 PFX=$3 SLUG=${4:-} J
  J=$(gh api --paginate "/repos/${OWNER}/${R}/pulls?state=closed&base=${B}&per_page=100" 2>>"$ERRLOG") || return 1
  printf '%s' "$J" | jq -s --arg pfx "$PFX" --arg slug "$SLUG" --arg mark "$SUPERSEDED_MARK" --arg label "$SUPERSEDED_LABEL" --arg since "$REJECT_SINCE" --arg repo "${OWNER}/${R}" '
    [ .[][]
      | select(.head.repo.full_name? == $repo)   # sweeper が作るのは同じリポジトリのブランチだけ。フォークからの同名 PR は数えない（第三者が配布を止められないように）
      | select(if $slug != "" then .head.ref == $slug else (.head.ref | startswith($pfx)) end)
      | select(.merged_at == null)
      | select((.closed_at // "") >= $since)
      | select(((.body // "") | contains($mark)) | not)
      | select(([.labels[]?.name] | index($label)) | not)
    ] | length' 2>>"$ERRLOG"
}

deliver_file() {
  local R=$1 B=$2 P=$3 M=$4 C=$5 S=${6:-} rc N
  # 新規導入（既定ブランチにまだ無いファイル）で、人が過去にそのファイルの sweeper PR を断っていれば、
  # 保護の有無に関係なく置かない（保護を外したリポジトリで直接置いて、断られた機能を入れてしまうのを防ぐ）
  # 既にあるファイルの更新でも、その内容の PR が断られていれば直接も置かない（後から保護を外したリポジトリで、断られた更新を入れない）
  if [ "${NO_PR:-false}" != true ]; then
    if [ -z "$S" ]; then
      N=$(rejected_count "$R" "$B" "$(pr_prefix "$P")") || { DELIVER="PR状態の取得に失敗"; return 1; }
    else
      N=$(rejected_count "$R" "$B" "" "$(pr_slug "$P" "$C")") || { DELIVER="PR状態の取得に失敗"; return 1; }
    fi
    [ "${N:-0}" -gt 0 ] && { DELIVER="PR却下済み"; return 0; }
  fi
  put_file "$R" "$B" "$P" "$M" "$C" "$S"; rc=$?
  if [ $rc -eq 0 ]; then DELIVER="配布"; return 0; fi
  if [ $rc -ne 2 ]; then DELIVER="失敗"; return 1; fi
  # sweeper 自身が掛けた保護で、かつ標準CIが導入済み（= ループ末尾の protect() が必ず走る）ときだけ一時解除する。
  # それ以外で解除すると再保護の保証がないので PR 経路に回す
  if [ -n "${KIND:-}" ] && [ "${CI_INSTALLED_NOW:-false}" = true ] && sweeper_managed_protection "$R" "$B"; then
    # 復旧情報は解除の「前」に積む（解除 API が通った直後にキャンセルされてもシグナルハンドラが戻せるように）。失敗したら下ろす
    REPROTECT_REPO="$R"; REPROTECT_BRANCH="$B"; REPROTECT_CONTEXTS="$CONTEXTS"
    if unprotect "$R" "$B"; then
      UNPROTECTED_FOR_FIX=true
      put_file "$R" "$B" "$P" "$M" "$C" "$S"; rc=$?
      if [ $rc -eq 0 ]; then DELIVER="配布(保護を一時解除)"; return 0; fi
      # 2 回目も保護で拒否 = ruleset 等の別の保護が併用されている → PR 経路へ
      [ $rc -ne 2 ] && { DELIVER="失敗"; return 1; }
    fi
    # unprotect が非ゼロでも予約は残す（DELETE がサーバー側で通った後に応答が落ちることがある。protect は冪等なので掛け直して害はない）
  fi
  # NO_PR=true の呼び出し（骨格ファイル）は PR を作らない。価値の低いファイルのために人の手を煩わせない
  if [ "${NO_PR:-false}" = true ]; then DELIVER="保護のため見送り"; return 0; fi
  open_pr_with_file "$R" "$B" "$P" "$M" "$C"
}

open_pr_with_file() { # open_pr_with_file <repo> <base> <path> <message> <content> → DELIVER="PR作成" / "PR済み" / "失敗"
  local R=$1 B=$2 P=$3 M=$4 C=$5 SLUG HEAD BJ BS BC OPEN
  # ブランチ名に内容ハッシュを含める: 人が閉じた PR は「その内容」の却下として翌日作り直さないが、
  # 雛形を直して内容が変われば別ブランチで新しい PR が出る
  SLUG="$(pr_slug "$P" "$C")"
  # 先に PR の状態を見る（ブランチを作ってから却下に気づくと、毎日「作成→削除」を往復し配布先の on: push CI を起動してしまう）。
  # 取得に失敗した日は配布を見送る（0 件と区別しないと、却下済み PR を作り直してしまう）
  OPEN=$(gh pr list -R "${OWNER}/${R}" --head "$SLUG" --base "$B" --state open --json number -q 'length' 2>>"$ERRLOG") || { DELIVER="PR状態の取得に失敗"; return 1; }
  if [ "${OPEN:-0}" -gt 0 ]; then supersede_old_prs "$R" "$B" "$P" "$SLUG"; DELIVER="PR済み"; return 0; fi   # 前回閉じ損ねた旧 PR があれば再試行
  # 却下の確認は deliver_file の冒頭で済んでいる（新規導入はそのファイル全体、更新はその内容の PR）
  local CREATED=false
  if ! gh api "/repos/${OWNER}/${R}/git/ref/heads/${SLUG}" >/dev/null 2>&1; then
    HEAD=$(gh api "/repos/${OWNER}/${R}/git/ref/heads/${B}" -q .object.sha 2>>"$ERRLOG") || { DELIVER="失敗"; return 1; }
    gh api -X POST "/repos/${OWNER}/${R}/git/refs" -f ref="refs/heads/${SLUG}" -f sha="$HEAD" >/dev/null 2>>"$ERRLOG" || { DELIVER="失敗"; return 1; }
    CREATED=true
  fi
  BJ=$(gh api "/repos/${OWNER}/${R}/contents/${P}?ref=${SLUG}" 2>/dev/null || true)
  BS=$(printf '%s' "$BJ" | jq -r '.sha // empty' 2>/dev/null)
  BC=$(printf '%s' "$BJ" | jq -r '.content // empty' 2>/dev/null | base64 -d 2>/dev/null || true)
  if [ "$BC" != "$C" ]; then
    if ! put_file "$R" "$SLUG" "$P" "$M" "$C" "$BS"; then
      # この実行で作ったブランチなら消す（PR の無いブランチは掃除対象外なので、残すと孤児になる）
      $CREATED && gh api -X DELETE "/repos/${OWNER}/${R}/git/refs/heads/${SLUG}" >/dev/null 2>&1
      DELIVER="失敗"; return 1
    fi
  fi
  local PRERR
  if PRERR=$(gh pr create -R "${OWNER}/${R}" --head "$SLUG" --base "$B" --title "$M" \
       --body "sweeper（${STANDARD_REPO}）が配布する標準設定です。既定ブランチが保護されているため PR で届けます。CI が緑なら squash マージしてください。" \
       2>&1 >/dev/null); then
    # 新 PR ができてから、同じファイルの古い内容の sweeper PR（別ハッシュ）を置き換えとして閉じる
    # （先に閉じると、作成が一時失敗した日に配布 PR が 1 本も無くなる）
    supersede_old_prs "$R" "$B" "$P" "$SLUG"
    DELIVER="PR作成"; return 0
  fi
  printf '%s\n' "$PRERR" >>"$ERRLOG"
  if printf '%s' "$PRERR" | grep -Eqi 'HTTP 403|Resource not accessible|not permitted'; then
    DELIVER="PR作成不可(PAT に Pull requests: RW が必要)"; return 1   # ブランチは残す（掃除対象外）。権限を足せば翌日 PR が出る
  fi
  DELIVER="失敗"; return 1
}

supersede_old_prs() { # supersede_old_prs <repo> <base> <path> <現行slug>: 同じファイルの別ハッシュの sweeper PR を置き換えとして閉じる
  # 本文に印を付けてから閉じる（却下判定から除外するため）。印付けに失敗したら閉じない（印無しで閉じると「人の却下」と誤判定される）。
  # 失敗分は翌日の PR済み 経路で再試行される
  local R=$1 B=$2 P=$3 SLUG=$4 PREFIX OLD L BD
  PREFIX="$(pr_prefix "$P")"
  gh label create "$SUPERSEDED_LABEL" -R "${OWNER}/${R}" --color ededed --description "sweeper が置き換えで閉じた PR（人の却下ではない）" >/dev/null 2>&1 < /dev/null || true
  gh pr list -R "${OWNER}/${R}" --base "$B" --state open --limit 100 --json number,headRefName \
    -q ".[] | select(.headRefName | startswith(\"${PREFIX}\")) | select(.headRefName != \"${SLUG}\") | .number" 2>/dev/null < /dev/null |
  while IFS= read -r OLD; do
    # 印はラベルと本文の両方に付ける（本文は Bot が書き換えうる）。どちらも付けられなければ閉じない
    { gh pr edit "$OLD" -R "${OWNER}/${R}" --add-label "$SUPERSEDED_LABEL" >/dev/null 2>>"$ERRLOG"; L=$?; } || true
    { gh pr edit "$OLD" -R "${OWNER}/${R}" --body "${SUPERSEDED_MARK} 内容を更新した新しい PR に置き換えました（sweeper）。" >/dev/null 2>>"$ERRLOG"; BD=$?; } || true
    [ "$L" -eq 0 ] || [ "$BD" -eq 0 ] || continue
    gh pr close "$OLD" -R "${OWNER}/${R}" --delete-branch --comment "内容を更新した新しい PR に置き換えます（sweeper）。" >/dev/null 2>>"$ERRLOG" || true
  done
  return 0
}

cleanup_sweeper_branches() { # cleanup_sweeper_branches <repo>: sweeper が作った名前（sweeper/<name>-<hash8>）で、
  # PR が閉じられた/マージされたブランチだけ消す（雛形更新のたびに増えるため）。PR が無いブランチ（作成失敗直後）や人のブランチは触らない
  local R=$1 BR OPEN CLOSED
  gh api --paginate "/repos/${OWNER}/${R}/branches?per_page=100" -q '.[].name | select(test("^sweeper/(dependabot|pr-triage)-[0-9a-f]{8}$"))' 2>/dev/null |
  while IFS= read -r BR; do
    OPEN=$(gh pr list -R "${OWNER}/${R}" --head "$BR" --state open --json number -q length 2>/dev/null || echo 1)
    [ "${OPEN:-1}" = 0 ] || continue
    CLOSED=$(gh pr list -R "${OWNER}/${R}" --head "$BR" --state closed --json number -q length 2>/dev/null || echo 0)
    [ "${CLOSED:-0}" -gt 0 ] && gh api -X DELETE "/repos/${OWNER}/${R}/git/refs/heads/${BR}" >/dev/null 2>&1
  done
  return 0
}

is_protected() { # is_protected <repo> <branch>
  gh api "/repos/${OWNER}/$1/branches/$2/protection" >/dev/null 2>&1
}

unprotect() { # unprotect <repo> <branch>
  gh api -X DELETE "/repos/${OWNER}/$1/branches/$2/protection" >/dev/null 2>&1
}

protect() { # protect <repo> <branch> <contexts-json>
  gh api -X PUT "/repos/${OWNER}/$1/branches/$2/protection" --input - >/dev/null 2>>"$ERRLOG" <<EOF
{
  "required_status_checks": { "strict": false, "contexts": $3 },
  "enforce_admins": true,
  "required_pull_request_reviews": null,
  "restrictions": null,
  "required_conversation_resolution": true,
  "allow_force_pushes": false,
  "allow_deletions": false
}
EOF
}

# ---- 運用設定の収束（全リポジトリ共通） ----

# repo-policy.yml のラベル定義（sweep.sh 単体でも動くようここに展開する。
# 変更時は repo-policy.yml と両方を更新すること）
LABELS="type:feat|0e8a16|新機能
type:fix|d73a4a|バグ修正
type:refactor|fbca04|リファクタリング（挙動不変）
type:perf|1d76db|パフォーマンス改善
type:test|c5def5|テストの追加・修正
type:docs|0075ca|ドキュメント
type:chore|ededed|雑務・依存更新・CI設定など"

sync_labels() { # sync_labels <repo> → "N件是正" / "OK" / "失敗N件"
  local R=$1 CHANGED=0 FAILED=0 REASON="" LN LC LD CUR CC CDESC ERR
  while IFS='|' read -r LN LC LD; do
    [ -z "$LN" ] && continue
    # 存在確認。gh api は失敗時もエラーJSONを stdout に出すため、空判定ではなく
    # 終了コードで判定する（空判定だと 404 の本文が入って「存在する」と誤判定し、
    # 作成がスキップされていた。実測で確認）
    if CUR=$(gh api "/repos/${OWNER}/${R}/labels/${LN}" 2>/dev/null); then :; else CUR=""; fi
    if [ -z "$CUR" ]; then
      # 作成。エラーはその場で捕捉する（ERRLOG の末尾を後から読むと、
      # 直前の存在確認の 404 を誤って理由に拾ってしまうため）
      if ERR=$(gh api -X POST "/repos/${OWNER}/${R}/labels" \
                 -f name="$LN" -f color="$LC" -f description="$LD" 2>&1 >/dev/null); then
        CHANGED=$((CHANGED+1))
      else
        FAILED=$((FAILED+1)); REASON="$ERR"
      fi
    else
      # 色/説明がポリシーと違えば是正（冪等）
      CC=$(printf '%s' "$CUR" | jq -r '.color // empty')
      CDESC=$(printf '%s' "$CUR" | jq -r '.description // empty')
      if [ "$CC" != "$LC" ] || [ "$CDESC" != "$LD" ]; then
        if ERR=$(gh api -X PATCH "/repos/${OWNER}/${R}/labels/${LN}" \
                   -f new_name="$LN" -f color="$LC" -f description="$LD" 2>&1 >/dev/null); then
          CHANGED=$((CHANGED+1))
        else
          FAILED=$((FAILED+1)); REASON="$ERR"
        fi
      fi
    fi
  done <<< "$LABELS"
  # 失敗を黙って握り潰さない（0件是正に見えて実は権限不足、という事故を防ぐ）
  if [ "$FAILED" -gt 0 ]; then
    echo "::warning::${R} ラベル同期に失敗 ${FAILED}件: ${REASON}" >&2
    echo "失敗${FAILED}件"
  elif [ "$CHANGED" -gt 0 ]; then
    echo "${CHANGED}件是正"
  else
    echo "OK"
  fi
}

sync_secret_scanning() { # sync_secret_scanning <repo> → "on" / "既on" / "不可"
  local R=$1 CUR
  CUR=$(gh api "/repos/${OWNER}/${R}" -q '.security_and_analysis.secret_scanning.status // "unknown"' 2>/dev/null)
  if [ "$CUR" = "enabled" ]; then echo "既on"; return; fi
  if gh api -X PATCH "/repos/${OWNER}/${R}" --input - >/dev/null 2>>"$ERRLOG" <<EOF
{"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}
EOF
  then echo "on"; else echo "不可"; fi
}

sync_code_scanning() { # sync_code_scanning <repo> → "on" / "既on" / "対象外" / "不可"
  # CodeQL default setup（GitHub 純正 SAST）。差分ではなくリポジトリ全体と依存を見る唯一の網。
  # 必須チェックにはしない（protect() の CONTEXTS に足さない）。検知は Security タブと Actions に出る。
  # public は無料。private は GitHub Advanced Security が要るため 403 で「不可」になる。
  local R=$1 J CUR LANGS
  : > "$GH_STDERR"
  J=$(gh api "/repos/${OWNER}/${R}/code-scanning/default-setup" 2>"$GH_STDERR") || {
    # private で Advanced Security が無いと "Code scanning is not enabled for this repository" の 403（想定内）。
    # それ以外（PAT の権限不足 "Resource not accessible"、障害）は黙らず警告する。
    # 黙ると PAT の権限を足し忘れても全リポジトリに「不可」が並ぶだけで、誰も気付けない
    grep -qiE 'not enabled for this repository|advanced security' "$GH_STDERR" \
      || echo "::warning::${R}: CodeQL 設定の取得に失敗: $(tail -1 "$GH_STDERR" | cut -c1-120)" >&2
    echo "不可"; return; }
  CUR=$(printf '%s' "$J" | jq -r '.state // "unknown"' 2>/dev/null)
  [ "$CUR" = "configured" ] && { echo "既on"; return; }
  # CodeQL が解析できる言語が 1 つも無いリポジトリ（素の HTML/Markdown 等）では PATCH が 400 を返す。
  # 事前に languages を見て切り分ける（失敗として ERRLOG を汚さないため）
  LANGS=$(printf '%s' "$J" | jq -r '(.languages // []) | length' 2>/dev/null)
  [ "${LANGS:-0}" = 0 ] && { echo "対象外"; return; }
  # ここまで来たリポジトリは有効化できるはず。失敗は PAT が Read のみ等の設定ミスなので警告する
  : > "$GH_STDERR"
  if gh api -X PATCH "/repos/${OWNER}/${R}/code-scanning/default-setup" \
       -f state=configured >/dev/null 2>"$GH_STDERR"; then echo "on"; return; fi
  cat "$GH_STDERR" >> "$ERRLOG"
  echo "::warning::${R}: CodeQL の有効化に失敗: $(tail -1 "$GH_STDERR" | cut -c1-120)" >&2
  echo "不可"
}

dependabot_body() { # dependabot_body <kind> : node → npm + github-actions / python → pip + github-actions / それ以外 → github-actions のみ
  local ECO=""
  case "$1" in node) ECO=npm;; python) ECO=pip;; esac
  printf '%s\n' '# 依存更新の自動PR（sweeper が配布。編集は ci-standard 側で）' 'version: 2' 'updates:'
  if [ -n "$ECO" ]; then
    printf '%s\n' "  - package-ecosystem: \"$ECO\"" '    directory: "/"' '    schedule:' '      interval: "weekly"' '    open-pull-requests-limit: 5'
  fi
  printf '%s\n' '  - package-ecosystem: "github-actions"' '    directory: "/"' '    schedule:' '      interval: "weekly"'
}

sync_dependabot() { # sync_dependabot <repo> <branch> → DEP="既存" / "配布" / "PR作成" / "PR済み" / "失敗" / "取得失敗"
  local R=$1 B=$2
  local J SHA BODY WANT
  WANT="$(dependabot_body "${KIND:-}")"
  : > "$GH_STDERR"
  if J=$(gh api "/repos/${OWNER}/${R}/contents/.github/dependabot.yml?ref=${B}" 2>"$GH_STDERR"); then
    SHA=$(printf '%s' "$J" | jq -r '.sha // empty' 2>/dev/null)
    BODY=$(printf '%s' "$J" | jq -r '.content // empty' 2>/dev/null | base64 -d 2>/dev/null || true)
    # sweeper が配布したファイル（ヘッダーの印で判定）は言語別の内容へ収束させる。人が書いたものは触らない
    if [ "$BODY" = "$WANT" ] || ! printf '%s' "$BODY" | grep -q 'sweeper が配布'; then DEP="既存"; return; fi
    $KIND_ERR && { DEP="保留"; return; }   # 言語判定が保留の日は更新しない
    deliver_file "$R" "$B" ".github/dependabot.yml" "chore: Dependabot 設定を言語に合わせて更新 [sweeper]" "$WANT" "$SHA"
    DEP="$DELIVER"; [ "$DEP" = "配布" ] && DEP="更新"; return
  fi
  grep -q 'HTTP 404' "$GH_STDERR" || { DEP="取得失敗"; return; }   # 障害日に sha 無し PUT で 422 を量産しない
  $KIND_ERR && { DEP="保留"; return; }
  deliver_file "$R" "$B" ".github/dependabot.yml" "chore: Dependabot 設定を配布 [sweeper]" "$WANT"
  DEP="$DELIVER"
}

PR_TRIAGE_BODY="$(cat "$(dirname "$0")/../templates/pr-triage-caller.yml" 2>/dev/null || true)"

sync_pr_triage() { # sync_pr_triage <repo> <branch> → PRT="既存" / "配布" / "更新" / "PR作成" / "PR済み" / "独自(未変更)" / "失敗" / "雛形なし"
  local R=$1 B=$2 J SHA BODY MSG
  PRT_PRESENT=false   # 既定ブランチに標準の呼び出しが既にあるか（secret の同期可否に使う。配布結果とは別）
  [ -n "$PR_TRIAGE_BODY" ] || { PRT="雛形なし"; return; }
  : > "$GH_STDERR"
  if ! J=$(gh api "/repos/${OWNER}/${R}/contents/.github/workflows/pr-triage.yml?ref=${B}" 2>"$GH_STDERR"); then
    J=""
    grep -q 'HTTP 404' "$GH_STDERR" || { PRT="取得失敗"; return; }   # 障害日は触らない（404 = 未配布のときだけ進む）
  fi
  SHA=$(printf '%s' "$J" | jq -r '.sha // empty' 2>/dev/null)
  BODY=$(printf '%s' "$J" | jq -r '.content // empty' 2>/dev/null | base64 -d 2>/dev/null || true)
  printf '%s' "$BODY" | grep -q "$STANDARD_REPO" && PRT_PRESENT=true
  # 雛形と完全一致なら何もしない。雛形（trigger / 権限 / Bot 判定）を直したら翌日全リポジトリに届く
  if [ "$BODY" = "$PR_TRIAGE_BODY" ]; then PRT="既存"; return; fi
  # 標準を参照しない独自ファイルは上書きしない
  if [ -n "$BODY" ] && ! printf '%s' "$BODY" | grep -q "$STANDARD_REPO"; then PRT="独自(未変更)"; return; fi
  if [ -n "$SHA" ]; then MSG="ci: PR Bot コメント仕分け（${STANDARD_REPO}/pr-triage）の呼び出しを更新 [sweeper]"
  else MSG="ci: PR Bot コメント仕分け（${STANDARD_REPO}/pr-triage）を配布 [sweeper]"; fi
  deliver_file "$R" "$B" ".github/workflows/pr-triage.yml" "$MSG" "$PR_TRIAGE_BODY" "$SHA"
  PRT="$DELIVER"
  [ -n "$SHA" ] && [ "$PRT" = "配布" ] && PRT="更新"
  return 0
}

sync_pr_triage_secret() { # sync_pr_triage_secret <repo> → PRS="同期" / "キー未設定" / "権限なし"
  # 名前の有無では飛ばさない（GitHub は値を返さないので、中央の鍵をローテーションしても古い値が残り続ける）。毎回 set する（冪等）
  local R=$1
  [ -n "${TYPESAFE_API_KEY:-}" ] || { PRS="キー未設定"; return; }
  if printf '%s' "$TYPESAFE_API_KEY" | gh secret set TYPESAFE_API_KEY -R "${OWNER}/${R}" 2>>"$ERRLOG"; then
    PRS="同期"
  else
    PRS="権限なし"
  fi
}

SKEL_DIR="$(dirname "$0")/../templates/skeleton"

sync_skeleton() { # sync_skeleton <repo> <branch> <path> <雛形ファイル> [<存在確認パス>] → SKEL_RES="既存" / "配布" / "配布(保護を一時解除)" / "保護のため見送り" / "削除済みのため見送り" / "取得失敗" / "失敗" / "雛形なし"
  # 無ければ置くだけ。あれば中身に関係なく触らない（人が埋めた固有値を雛形で上書きする事故を構造的に無くす）。
  # 存在確認パスにディレクトリを渡すと、その中に何かあれば置かない（既に Issue テンプレを整えたリポジトリに選択肢を足さない）
  local R=$1 B=$2 P=$3 T=$4 CHK=${5:-$3} WANT
  WANT="$(cat "$T" 2>/dev/null || true)"
  [ -n "$WANT" ] || { SKEL_RES="雛形なし"; return 0; }
  : > "$GH_STDERR"
  if gh api "/repos/${OWNER}/${R}/contents/${CHK}?ref=${B}" -q 'type' >/dev/null 2>"$GH_STDERR"; then SKEL_RES="既存"; return 0; fi
  grep -q 'HTTP 404' "$GH_STDERR" || { SKEL_RES="取得失敗"; return 0; }
  # 過去にこのパスのコミットがあるのに今は無い = 人が消した。「要らない」の意思表示として置き直さない
  # 存在確認にディレクトリを使う場合（Issue テンプレ）は、ディレクトリごと消したケースも見る
  local HIST
  HIST=$(gh api "/repos/${OWNER}/${R}/commits?sha=${B}&path=${P}&per_page=1" -q 'length' 2>>"$ERRLOG") || { SKEL_RES="取得失敗"; return 0; }
  if [ "${HIST:-0}" -eq 0 ] && [ "$CHK" != "$P" ]; then
    HIST=$(gh api "/repos/${OWNER}/${R}/commits?sha=${B}&path=${CHK}&per_page=1" -q 'length' 2>>"$ERRLOG") || { SKEL_RES="取得失敗"; return 0; }
  fi
  [ "${HIST:-0}" -gt 0 ] && { SKEL_RES="削除済みのため見送り"; return 0; }
  NO_PR=true deliver_file "$R" "$B" "$P" "chore: ${P} の骨格を配布 [sweeper]" "$WANT"
  SKEL_RES="$DELIVER"; return 0
}

sync_skeletons() { # sync_skeletons <repo> <branch> → SKL="AGENTS:配布 CLAUDE:既存 issue:配布" の形
  local R=$1 B=$2
  sync_skeleton "$R" "$B" "AGENTS.md" "$SKEL_DIR/AGENTS.md"; local A="$SKEL_RES"
  # 骨格の CLAUDE.md は AGENTS.md を指すだけなので、AGENTS.md がある（置けた）ときだけ置く（参照先の無い入口を作らない）
  local C
  case "$A" in
    既存|配布|"配布(保護を一時解除)") sync_skeleton "$R" "$B" "CLAUDE.md" "$SKEL_DIR/CLAUDE.md"; C="$SKEL_RES";;
    *) C="AGENTS なしのため見送り";;
  esac
  sync_skeleton "$R" "$B" ".github/ISSUE_TEMPLATE/task.yml" "$SKEL_DIR/task.yml" ".github/ISSUE_TEMPLATE"; local I="$SKEL_RES"
  SKL="AGENTS:${A} CLAUDE:${C} issue:${I}"
}

standard_ci_body() { # standard_ci_body <kind> <branch>
  cat <<EOF
# 標準CI呼び出し（実体: https://github.com/${STANDARD_REPO}）
name: CI

on:
  pull_request:
  push:
    branches: [$2]

concurrency:
  group: ci-\${{ github.ref }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  ci:
    # secrets: inherit は付けない（最小権限。必要なリポだけ呼び出し側で secrets 明示マップ）
    uses: ${STANDARD_REPO}/.github/workflows/$1-ci.yml@main
EOF
}

sync_files() { # sync_files <repo> <branch> → DEP / PRT / SKL（既定ブランチへ置くファイルの配布。BATCH_TARGET の間は積むだけ）
  sync_dependabot "$1" "$2"        # → DEP（サブシェルにしない: UNPROTECTED_FOR_FIX と積み荷を親へ伝えるため）
  sync_pr_triage "$1" "$2"         # → PRT
  sync_skeletons "$1" "$2"         # → SKL
}

# commit_batch <repo> <branch> → 既定ブランチ向けの配布を 1 コミットで置く。BATCH_NOTE に結果（積み荷なしは空）
#   保護で拒否 → sweeper 管理の保護（deliver_file と同じ条件）なら一時解除してやり直す
#   それでも置けない → 積み荷を捨て、sync_files を 1 ファイルずつの経路でやり直す（PR・見送り・失敗の判定は従来どおり）
commit_batch() {
  local R=$1 B=$2 N rc HEAD
  BATCH_NOTE=""
  HEAD=$(branch_head "$R" "$B")   # 配布判定の前に親を固定する（flush_batch の注記）
  [ -n "$HEAD" ] || { sync_files "$R" "$B"; BATCH_NOTE="先頭が取れず個別"; return 0; }
  BATCH_TARGET="${R}/${B}"; BATCH_PATHS=(); BATCH_CONTENTS=(); BATCH_MSGS=()
  sync_files "$R" "$B"
  BATCH_TARGET=""; N=${#BATCH_PATHS[@]}
  [ "$N" -eq 0 ] && return 0
  flush_batch "$R" "$B" "$HEAD"; rc=$?
  if [ $rc -eq 2 ] && [ -n "${KIND:-}" ] && [ "${CI_INSTALLED_NOW:-false}" = true ] && sweeper_managed_protection "$R" "$B"; then
    REPROTECT_REPO="$R"; REPROTECT_BRANCH="$B"; REPROTECT_CONTEXTS="$CONTEXTS"   # 解除の前に積む（deliver_file と同じ）
    if unprotect "$R" "$B"; then
      UNPROTECTED_FOR_FIX=true
      flush_batch "$R" "$B" "$HEAD"; rc=$?
      [ $rc -eq 0 ] && { BATCH_NOTE="一括:${N}件(保護を一時解除)"; BATCH_PATHS=(); BATCH_CONTENTS=(); BATCH_MSGS=(); return 0; }
    fi
  fi
  BATCH_PATHS=(); BATCH_CONTENTS=(); BATCH_MSGS=()
  if [ $rc -eq 0 ]; then BATCH_NOTE="一括:${N}件"; return 0; fi
  sync_files "$R" "$B"
  BATCH_NOTE="一括不可のため個別"
}

echo "| repo | 結果 |"
echo "|---|---|"

# affiliation=owner と owner.login の二重で自分のリポジトリに絞る（既定は collaborator / organization_member も含み、
# 他オーナーのリポジトリを sinoda1114/<name> として叩いて 404 を量産する）
# 一覧は先にファイルへ取り、ループは親シェルで回す（`gh | while` だとループがパイプのサブシェルになり、
# 中で設定した EXIT トラップは正常終了時に発火しない = 最後のリポジトリの再保護が漏れる。PIPESTATUS も不要になる）
LIST_FILE=$(mktemp)
if ! gh api --paginate "/user/repos?per_page=100&affiliation=owner" \
     -q ".[] | select(.archived==false and .fork==false and .owner.login==\"$OWNER\") | \"\\(.name)\\t\\(.default_branch)\"" \
     > "$LIST_FILE" 2>>"$ERRLOG"; then
  echo "::error::リポジトリ一覧の取得に失敗（収束は走っていない）: $(tail -1 "$ERRLOG")"
  rm -f "$LIST_FILE" "$ERRLOG" "$REPROTECT_FAILED_FLAG" "$GH_STDERR"; exit 1
fi
trap reprotect_pending EXIT
trap on_signal INT TERM
while IFS=$'\t' read -r NAME BRANCH <&3; do   # 一覧は fd 3 から読む（ループ内の gh が stdin を読んでも行を食わない）
  case " $EXCLUDE " in *" $NAME "*) continue;; esac
  if [ -n "${ONLY:-}" ]; then case " $ONLY " in *" $NAME "*) ;; *) continue;; esac; fi

  # 言語判定を先に行う（Contents API のみ、clone不要）。deliver_file が「sweeper 管理の保護か」の判断に KIND を使う。
  # 取得失敗（404 以外）が 1 つでもあれば判定を保留し、そのリポジトリの CI/保護は触らない
  # （障害日に playwright の有無を誤判定して e2e 必須を外す、といった事故を防ぐ）
  KIND=""; CONTEXTS=""; UNPROTECTED_FOR_FIX=false; KIND_ERR=false; KIND_ERR_MSG=""
  probe() { exists "$NAME" "$1"; local rc=$?; [ $rc -eq 2 ] && { KIND_ERR=true; KIND_ERR_MSG=$(tail -1 "$GH_STDERR"); }; return $rc; }   # 真因はその場で退避（GH_STDERR は後続が上書きする）
  if probe package.json; then
    KIND="node"
    # e2e必須はplaywright設定のあるリポジトリのみ（未導入リポジトリをマージ不能にしないため）
    if probe playwright.config.ts || probe playwright.config.js || probe playwright.config.mjs; then
      CONTEXTS='["ci / build", "ci / e2e"]'
    else
      CONTEXTS='["ci / build"]'
    fi
  elif probe pyproject.toml || probe requirements.txt; then
    KIND="python"; CONTEXTS='["ci / build"]'
  fi
  if $KIND_ERR; then KIND=""; fi   # 保留: deliver_file は PR 経路に回り、CI 節は下で飛ばす

  # 標準CIが既に入っているか（deliver_file が「保護を一時解除してよいか」の判断に使う。末尾の protect() が走る保証になる）
  CI_INSTALLED_NOW=false
  if [ -n "$KIND" ] && gh api "/repos/${OWNER}/${NAME}/contents/.github/workflows/ci.yml?ref=${BRANCH}" -q .content 2>/dev/null | base64 -d 2>/dev/null | grep -q "$STANDARD_REPO"; then
    CI_INSTALLED_NOW=true
  fi
  reprotect_pending          # 前のリポジトリで protect が失敗・スキップされていたらここで戻す（値を捨てない）

  # ---- A. 運用設定の収束（言語を問わず全リポジトリ） ----
  LBL=$(sync_labels "$NAME")
  SS=$(sync_secret_scanning "$NAME")
  CQ=$(sync_code_scanning "$NAME")
  cleanup_sweeper_branches "$NAME"         # 閉じた/マージ済み sweeper PR のブランチを掃除（却下の記録は閉じた PR 自体に残る）
  commit_batch "$NAME" "$BRANCH"           # → DEP / PRT / SKL / BATCH_NOTE（既定ブランチへの直接配布は 1 コミット）
  # 鍵は「標準の呼び出しが既定ブランチにある」リポジトリだけに同期する（今回置いた直後も含む）。
  # PR で届ける途中のリポジトリには置かない（マージされれば翌日 PRT_PRESENT で同期される）
  if $PRT_PRESENT; then sync_pr_triage_secret "$NAME"; else
    case "$PRT" in
      配布|"配布(保護を一時解除)"|更新) sync_pr_triage_secret "$NAME";;   # → PRS
      *) PRS="対象外";;   # 独自 / 失敗 / 雛形なし / PR で配布中 / 却下済み / 作成不可 / 取得失敗
    esac
  fi
  OPS="ラベル:${LBL} / scanning:${SS} / codeql:${CQ} / dependabot:${DEP} / pr-triage:${PRT}(secret:${PRS}) / 骨格:${SKL}"
  [ -n "$BATCH_NOTE" ] && OPS="${OPS} / コミット:${BATCH_NOTE}"

  # ---- B. CI/CD（Node/Python のみ） ----
  if $KIND_ERR; then
    echo "| $NAME | $OPS / CI:言語判定の取得に失敗のためスキップ（$(printf '%s' "$KIND_ERR_MSG" | cut -c1-80)） |"
    reprotect_pending; continue
  fi
  if [ -z "$KIND" ]; then
    # CI対象外の言語でも運用設定は収束済みなので結果を出す
    echo "| $NAME | $OPS / CI:対象外 |"
    reprotect_pending; continue
  fi

  # 404（未導入）と API 障害を区別する。障害を「CI なし」と扱うと、導入済みリポジトリの保護を外して sha 無し PUT に失敗し、未保護で終わる
  # stderr は JSON と混ぜない（gh が成功しつつ stderr に更新通知などを出すと jq が壊れ「未導入」と誤判定する）
  : > "$GH_STDERR"
  if ! CI_JSON=$(gh api "/repos/${OWNER}/${NAME}/contents/.github/workflows/ci.yml?ref=${BRANCH}" 2>"$GH_STDERR"); then
    CI_JSON=""
    if ! grep -q 'HTTP 404' "$GH_STDERR"; then
      echo "| $NAME | $OPS / CI:状態取得に失敗のためスキップ（$(tail -1 "$GH_STDERR" | cut -c1-80)） |"
      reprotect_pending; continue
    fi
  fi
  CI_SHA=$(printf '%s' "$CI_JSON" | jq -r '.sha // empty' 2>/dev/null)
  CI_BODY=$(printf '%s' "$CI_JSON" | jq -r '.content // empty' 2>/dev/null | base64 -d 2>/dev/null || true)

  INSTALLED=false
  if printf '%s' "$CI_BODY" | grep -q "$STANDARD_REPO"; then
    INSTALLED=true
    STATUS="導入済み"
  else
    # 「保護あり・標準CI無し」の矛盾状態なら保護を一時解除して復旧する（deliver_file が既に解除済みならそのまま）
    if ! $UNPROTECTED_FOR_FIX && is_protected "$NAME" "$BRANCH"; then
      REPROTECT_REPO="$NAME"; REPROTECT_BRANCH="$BRANCH"; REPROTECT_CONTEXTS="$CONTEXTS"   # 解除の前に積む（失敗しても残す。protect は冪等）
      if unprotect "$NAME" "$BRANCH"; then
        UNPROTECTED_FOR_FIX=true
      fi
    fi

    # 既存の独自CIを退避（workflows/ 外へ: .ymlのままだとワークフローとして解釈されるため）
    BAK_NOTE=""
    if [ -n "$CI_SHA" ]; then
      OLD_BAK_SHA=$(gh api "/repos/${OWNER}/${NAME}/contents/.github/ci.yml.bak?ref=${BRANCH}" -q .sha 2>/dev/null || true)
      BAK_NOTE=""
      put_file "$NAME" "$BRANCH" ".github/ci.yml.bak" \
        "ci: 標準CI導入に伴い旧ci.ymlを退避 [sweeper]" "$CI_BODY" "$OLD_BAK_SHA" || BAK_NOTE="（旧 ci.yml の退避に失敗。git 履歴から復元可）"
    fi

    put_file "$NAME" "$BRANCH" ".github/workflows/ci.yml" \
      "ci: 標準CI（${STANDARD_REPO}）を自動導入 [sweeper]" "$(standard_ci_body "$KIND" "$BRANCH")" "$CI_SHA"; CI_PUT_RC=$?
    if [ $CI_PUT_RC -eq 0 ]; then
      INSTALLED=true
      STATUS="導入 ($KIND)${BAK_NOTE:-}"
    elif [ $CI_PUT_RC -eq 2 ]; then
      # ruleset 等、sweeper が解除できない保護で拒否された（is_protected はクラシック保護しか見ない）。ERRLOG には残らない。
      # CI が無いのに「ci / build 必須」で再保護すると push/マージ不能に詰むので、保険の対象からも外す
      STATUS="導入不可（ruleset 等の保護で直接 push 不可。ci.yml は手で PR すること）"
      REPROTECT_REPO=""
      if $UNPROTECTED_FOR_FIX; then
        STATUS="$STATUS ※クラシック保護は解除したまま"
        echo "::warning::${NAME}: 標準CIを置けなかったためクラシック保護を解除したまま。ci.yml を手で PR すれば翌日再保護される"
      fi
    else
      STATUS="導入失敗（ログ参照）"
      # CI 無しで保護すると push/マージ不能に詰むため、保険（reprotect_pending）の対象からも外す
      REPROTECT_REPO=""
      if $UNPROTECTED_FOR_FIX; then
        STATUS="$STATUS ※保護は解除したまま（CI無しで保護すると詰むため）"
        echo "::warning::${NAME}: 標準CIの導入に失敗したため保護を解除したまま。翌日の sweep で再試行される"
      fi
    fi
  fi

  # 保護は「標準CIが存在する」ことを検証できた場合のみ適用する
  if $INSTALLED; then
    if protect "$NAME" "$BRANCH" "$CONTEXTS"; then
      STATUS="$STATUS / 保護OK"; REPROTECT_REPO=""
    else
      STATUS="$STATUS / 保護不可(private+Free?)"
    fi
  fi
  echo "| $NAME | $OPS / CI:$STATUS |"
  reprotect_pending          # 末尾の protect が失敗したときの再試行。最後のリポジトリでもここで戻る
done 3< "$LIST_FILE"
rm -f "$LIST_FILE"
echo ""
echo "sweep 完了: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
# 失敗の詳細（「ログ参照」の参照先）。Actions ならジョブサマリーにも出す
if [ -s "$ERRLOG" ]; then
  echo ""; echo "<details><summary>エラー詳細（$(wc -l < "$ERRLOG" | tr -d ' ') 行）</summary>"; echo ""; echo '```'; cat "$ERRLOG"; echo '```'; echo "</details>"
fi
rm -f "$ERRLOG" "$GH_STDERR"
trap - EXIT
if [ -s "$REPROTECT_FAILED_FLAG" ]; then
  echo "::error::保護を戻せなかったリポジトリ: $(tr '\n' ' ' <"$REPROTECT_FAILED_FLAG")。手で確認すること"; rm -f "$REPROTECT_FAILED_FLAG"; exit 1
fi
rm -f "$REPROTECT_FAILED_FLAG"
exit 0
