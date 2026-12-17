#!/usr/bin/env bash
# sweep.sh のスモークテスト: gh をスタブに差し替えて実行し、実行時エラーなく終わることを確認する。
#   1) 一覧が空 → 正常終了（exit 0）し「sweep 完了」が出る
#   2) 一覧取得が失敗 → 非ゼロ終了
#   3) 一覧に 1 件（CI 対象外）→ 行が出て正常終了
#   4) 保護を一時解除して配布した直後に CI 状態の取得が失敗（HTTP 500）しても、保護が戻る
#   5) 手動保護（PR 必須）で PUT が 409 → ブランチ + PR を作る。2 回目は PR済み（作り直さない）
#   7) 既定ブランチへの配布は 1 コミット（Git Data API）にまとめる。保護で拒否されたら一時解除してやり直す
#   6) CodeQL: private の想定内の 403 は黙って「不可」、PAT の権限不足は警告を出して「不可」、
#      解析できる言語が無ければ「対象外」、未設定なら有効化して「on」
# 使い方: bash scripts/test-sweep-smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.."
STUB=$(mktemp -d); trap 'rm -rf "$STUB"' EXIT
mk_stub() { # mk_stub <mode>
  cat > "$STUB/gh" <<EOF
#!/usr/bin/env bash
# gh スタブ（mode=$1）。STATE ファイルで保護の状態（PROTECTED / UNPROTECTED）を追跡する
STATE="$STUB/state"; A="\$*"; echo "\$A" >> "$STUB/calls"
case "$1" in
  empty) case "\$A" in *"/user/repos"*) exit 0;; esac; exit 1;;
  fail)  case "\$A" in *"/user/repos"*) echo "gh: HTTP 401" >&2; exit 1;; esac; exit 1;;
  one)   case "\$A" in *"/user/repos"*) printf 'smoke-repo\tmain\n'; exit 0;; *"pulls?state=closed"*) echo '[]'; exit 0;; *"commits?sha="*) echo 0; exit 0;; *"code-scanning/default-setup"*) echo "gh: Code scanning is not enabled for this repository. Please enable code scanning in the repository settings. (HTTP 403)" >&2; exit 1;; *"contents/"*) echo "gh: HTTP 404 Not Found" >&2; exit 1;; esac; exit 1;;   # private で Advanced Security 無し（実応答の文面）
  cqperm) case "\$A" in *"/user/repos"*) printf 'smoke-repo\tmain\n'; exit 0;; *"pulls?state=closed"*) echo '[]'; exit 0;; *"commits?sha="*) echo 0; exit 0;; *"code-scanning/default-setup"*) echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2; exit 1;; *"contents/"*) echo "gh: HTTP 404 Not Found" >&2; exit 1;; esac; exit 1;;   # PAT の権限足し忘れ
  cqpatch) case "\$A" in *"/user/repos"*) printf 'smoke-repo\tmain\n'; exit 0;; *"pulls?state=closed"*) echo '[]'; exit 0;; *"commits?sha="*) echo 0; exit 0;; *"-X PATCH"*"code-scanning"*) echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2; exit 1;; *"code-scanning/default-setup"*) echo '{"state":"not-configured","languages":["javascript-typescript"]}'; exit 0;; *"contents/"*) echo "gh: HTTP 404 Not Found" >&2; exit 1;; esac; exit 1;;   # PAT が Read のみ（GET は通り PATCH が 403）
  cqnolang) case "\$A" in *"/user/repos"*) printf 'smoke-repo\tmain\n'; exit 0;; *"pulls?state=closed"*) echo '[]'; exit 0;; *"commits?sha="*) echo 0; exit 0;; *"-X PATCH"*"code-scanning"*) echo "gh: HTTP 400" >&2; exit 1;; *"code-scanning/default-setup"*) echo '{"state":"not-configured","languages":[]}'; exit 0;; *"contents/"*) echo "gh: HTTP 404 Not Found" >&2; exit 1;; esac; exit 1;;   # 解析できる言語が無い
  prpath)   # CI 対象外リポジトリ。既定ブランチは PR 必須の手動保護。PR の有無を STATE で追跡
    case "\$A" in
      *"/user/repos"*)                       printf 'manual\tmain\n'; exit 0;;
      *"code-scanning/default-setup"*)       echo '{"state":"configured","languages":[]}'; exit 0;;
      *"/protection"*)                       exit 1;;                       # sweeper 管理の保護ではない
      *"-X PUT"*"contents/"*"branch=main"*)  echo 'gh: Could not create file: Changes must be made through a pull request. (HTTP 409)' >&2; exit 1;;
      *"-X PUT"*"contents/"*)                exit 0;;                       # sweeper/* ブランチへの PUT
      *"git/ref/heads/main"*)                echo deadbeef; exit 0;;
      *"git/ref/heads/sweeper/"*)            exit 1;;                       # ブランチ未作成
      *"git/commits/deadbeef"*)              echo basetree; exit 0;;
      *"-X POST"*"git/trees"*)               cat >/dev/null; echo newtree; exit 0;;
      *"-X POST"*"git/commits"*)             cat >/dev/null; echo newcommit; exit 0;;
      *"-X PATCH"*"git/refs/heads/main"*)    cat >/dev/null; echo 'gh: Protected branch update failed for refs/heads/main. (HTTP 422)' >&2; exit 1;;
      *"-X POST"*"git/refs"*)                exit 0;;
      *"contents/"*)                         echo "gh: HTTP 404 Not Found" >&2; exit 1;;   # 未配布
      *"/branches?"*)                        exit 1;;
      *"/labels/"*)                          echo '{"color":"x","description":"y"}'; exit 0;;
      *"-X PATCH"*|*"-X POST"*)              exit 0;;
      "pr list"*"--head "*"--state open"*)    # そのブランチの open PR 数（pr create で記録した head 名を数える）
        H=\$(printf '%s' "\$A" | sed -E 's/.*--head ([^ ]+).*/\\1/'); n=\$(grep -cx "PR \$H" "\$STATE" 2>/dev/null); echo "\${n:-0}"; exit 0;;
      *"pulls?state=closed"*)                cat "$STUB/closed.json" 2>/dev/null || echo '[]'; exit 0;;   # 閉じた PR の一覧（テストごとに差し替え）
      *"commits?sha="*)                      [ -f "$STUB/deleted" ] && echo 1 || echo 0; exit 0;;   # そのパスのコミット履歴（-q length の結果）
      "pr list"*)                            echo 0; exit 0;;
      "pr create"*)                          H=\$(printf '%s' "\$A" | sed -E 's/.*--head ([^ ]+).*/\\1/'); echo "PR \$H" >> "\$STATE"; exit 0;;
      *)                                     exit 0;;
    esac;;
  reprotect)
    case "\$A" in
      *"/user/repos"*)                       printf 'smoke\tmain\n'; exit 0;;
      *"git/ref/heads/main"*)                echo deadbeef; exit 0;;
      *"git/commits/deadbeef"*)              echo basetree; exit 0;;
      *"-X POST"*"git/trees"*)               cat > "$STUB/tree.json"; echo newtree; exit 0;;
      *"-X POST"*"git/commits"*)             cat > "$STUB/commit.json"; echo newcommit; exit 0;;
      *"-X PATCH"*"git/refs/heads/main"*)    # 一括コミットで既定ブランチを進める: 保護中は 422、解除後は成功
        cat >/dev/null
        [ -f "$STUB/moved" ] && { echo 'gh: Update is not a fast forward (HTTP 422)' >&2; exit 1; }   # 判定の後に人が push した
        if [ "\$(tail -1 "\$STATE" 2>/dev/null)" = UNPROTECTED ]; then echo REF >> "$STUB/refs"; exit 0; fi
        echo 'gh: Protected branch update failed for refs/heads/main. (HTTP 422)' >&2; exit 1;;
      *"-X PATCH"*"code-scanning/default-setup"*) echo '{"run_id":1}'; exit 0;;
      *"code-scanning/default-setup"*)       echo '{"state":"not-configured","languages":["javascript-typescript"]}'; exit 0;;
      *"contents/package.json"*)             exit 0;;                       # Node リポジトリ
      *"contents/playwright.config"*)        echo "gh: HTTP 404 Not Found" >&2; exit 1;;
      *"workflows/ci.yml"*" -q .content"*)   printf 'uses: sinoda1114/ci-standard/.github/workflows/node-ci.yml@main\n' | base64; exit 0;;  # 標準CI導入済み
      *"workflows/ci.yml"*)                  echo "gh: HTTP 500 Internal Server Error" >&2; exit 1;;   # CI 状態の取得だけ障害
      *"pulls?state=closed"*)                cat "$STUB/closed.json" 2>/dev/null || echo '[]'; exit 0;;
      *"commits?sha="*)                      [ -f "$STUB/deleted" ] && echo 1 || echo 0; exit 0;;
      *"-X DELETE"*"/protection"*)           echo UNPROTECTED >> "\$STATE"; exit 0;;
      *"-X PUT"*"/protection"*)              echo PROTECTED >> "\$STATE"; exit 0;;
      *"/protection"*)                       echo "ci / build"; exit 0;;     # sweeper 管理の保護あり
      *"-X PUT"*"contents/"*)                # ファイル配布: 保護中は 409、解除後は成功
        if [ "\$(tail -1 "\$STATE" 2>/dev/null)" = UNPROTECTED ]; then exit 0; fi
        echo 'gh: Could not create file: Required status check "ci / build" is expected. (HTTP 409)' >&2; exit 1;;
      *"contents/AGENTS.md"*)                [ -f "$STUB/has-agents" ] && { echo sha1; exit 0; }; echo "gh: HTTP 404 Not Found" >&2; exit 1;;
      *"contents/"*)                         echo "gh: HTTP 404 Not Found" >&2; exit 1;;   # dependabot.yml / pr-triage.yml は未配布
      *"/labels/"*)                          echo '{"color":"x","description":"y"}'; exit 0;;
      *"-X PATCH"*|*"-X POST"*)              exit 0;;
      "secret set"*)                         exit 0;;
      "pr list"*)                            echo 0; exit 0;;
      *)                                     exit 0;;
    esac;;
esac
EOF
  chmod +x "$STUB/gh"; : > "$STUB/state"; : > "$STUB/calls"; : > "$STUB/refs"; rm -f "$STUB/tree.json" "$STUB/commit.json"
}
fail=0
check() { # check <名前> <期待rc> <実rc> <出力に含むべき語>
  if [ "$2" = "$3" ] && grep -q -- "$4" "$STUB/out"; then echo "ok   $1"; else echo "FAIL $1 (rc=$3 期待 $2)"; sed -n '1,30p' "$STUB/out"; fail=1; fi
}
mk_stub empty; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; check "一覧が空で正常終了" 0 $? "sweep 完了"
mk_stub fail;  PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; check "一覧取得失敗で非ゼロ終了" 1 $? "一覧の取得に失敗"
mk_stub one;   PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "1 件処理して正常終了" 0 $rc "| smoke-repo |"
check "CodeQL が使えない private は不可と記録して続行" 0 $rc "codeql:不可"
if grep -q '::warning::.*CodeQL' "$STUB/out"; then echo "FAIL private の想定内の 403 で警告を出した"; sed -n '1,30p' "$STUB/out"; fail=1; else echo "ok   private の想定内の 403 では警告しない"; fi
mk_stub cqperm; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "PAT の権限不足でも不可と記録して続行" 0 $rc "codeql:不可"
check "PAT の権限不足は警告で知らせる（黙って不可を並べない）" 0 $rc "::warning::smoke-repo: CodeQL"
mk_stub cqpatch; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "有効化の失敗は警告で知らせる（PAT が Read のみ）" 0 $rc "::warning::smoke-repo: CodeQL の有効化に失敗"
mk_stub cqnolang; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "解析できる言語が無ければ対象外（PATCH しない）" 0 $rc "codeql:対象外"
mk_stub reprotect; PATH="$STUB:$PATH" TYPESAFE_API_KEY=dummy bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "解除して配布し CI 取得失敗でも正常終了" 0 $rc "コミット:一括:5件(保護を一時解除)"
check "一括コミットでも各ファイルの結果は配布" 0 $rc "dependabot:配布 / pr-triage:配布(secret:同期)"
if [ "$(wc -l < "$STUB/refs" | tr -d ' ')" = 1 ] && ! grep -q -- '-X PUT.*contents/.*branch=main' "$STUB/calls"; then echo "ok   既定ブランチへの push は 1 回だけ（ファイルごとの PUT なし）"; else echo "FAIL 既定ブランチへの push 回数: refs=$(wc -l < "$STUB/refs") PUT=$(grep -c -- '-X PUT.*contents/.*branch=main' "$STUB/calls")"; fail=1; fi
if [ "$(jq -r '[.tree[].path] | sort | join(" ")' "$STUB/tree.json" 2>/dev/null)" = ".github/ISSUE_TEMPLATE/task.yml .github/dependabot.yml .github/workflows/pr-triage.yml AGENTS.md CLAUDE.md" ] && [ "$(jq -r .base_tree "$STUB/tree.json")" = basetree ]; then echo "ok   1 コミットに 5 ファイルが入り、既定ブランチの tree を土台にする"; else echo "FAIL tree の中身: $(cat "$STUB/tree.json" 2>/dev/null)"; fail=1; fi
if [ "$(jq -r '.tree[] | select(.path == "AGENTS.md") | .content' "$STUB/tree.json")" = "$(cat templates/skeleton/AGENTS.md)" ] && jq -e '.tree[] | select(.path == "AGENTS.md") | .content | endswith("\n")' "$STUB/tree.json" >/dev/null && jq -e '.parents == ["deadbeef"]' "$STUB/commit.json" >/dev/null; then echo "ok   中身は雛形どおり（末尾改行あり）で、親は既定ブランチの先頭"; else echo "FAIL コミットの中身が違う"; fail=1; fi
first() { grep -n -m1 -- "$1" "$STUB/calls" | cut -d: -f1; }
if [ "$(first 'git/ref/heads/main')" -lt "$(first 'contents/.github/dependabot.yml')" ]; then echo "ok   親の先頭は配布判定の前に取る"; else echo "FAIL 先頭を配布判定の後に取った"; fail=1; fi
check "骨格ファイルも配布される" 0 $rc "骨格:AGENTS:配布 CLAUDE:配布 issue:配布"
check "CodeQL が未設定なら有効化する" 0 $rc "codeql:on"
if [ "$(tail -1 "$STUB/state")" = PROTECTED ] && grep -q "保護を再適用" "$STUB/out"; then echo "ok   CI 状態取得失敗の後に保護が戻る"; else echo "FAIL 保護が戻らない: state=$(tr '\n' ' ' < "$STUB/state")"; sed -n '1,30p' "$STUB/out"; fail=1; fi
mk_stub prpath; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "手動保護では PR を作る" 0 $rc "dependabot:PR作成 / pr-triage:PR作成"
check "一括コミットが保護で拒否されたら 1 ファイルずつの経路に戻る" 0 $rc "コミット:一括不可のため個別"
if grep -q '一括コミット失敗' "$STUB/out"; then echo "FAIL 保護による拒否を保護以外の失敗と判定した"; fail=1; else echo "ok   PATCH ref の 422 を保護による拒否と判定した"; fi
PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "2 回目は PR済み（作り直さない）" 0 $rc "dependabot:PR済み / pr-triage:PR済み"
check "手動保護では骨格は PR にせず見送る" 0 $rc "骨格:AGENTS:保護のため見送り CLAUDE:AGENTS なしのため見送り issue:保護のため見送り"
if [ "$(grep -c '^PR ' "$STUB/state")" = 2 ]; then echo "ok   PR は 2 本（dependabot / pr-triage）だけ作られた"; else echo "FAIL PR 作成回数=$(grep -c '^PR ' "$STUB/state")"; cat "$STUB/state"; fail=1; fi
closed_pr() { # closed_pr <head> <closed_at> <本文> <ラベル名 or 空>
  local lab=""; [ -n "$4" ] && lab="{\"name\":\"$4\"}"
  printf '{"head":{"ref":"%s","repo":{"full_name":"%s"}},"merged_at":null,"closed_at":"%s","body":"%s","labels":[%s]}' "$1" "${5:-sinoda1114/manual}" "$2" "$3" "$lab"
}
# 人が断った（印無し・印導入後に閉じた）旧内容の PR
printf '[%s,%s]' "$(closed_pr sweeper/pr-triage-00000000 2026-09-22T00:00:00Z '' '')" "$(closed_pr sweeper/dependabot-00000000 2026-09-22T00:00:00Z '' '')" > "$STUB/closed.json"
mk_stub prpath; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "人が断った新規導入は内容が変わっても再提案しない" 0 $? "dependabot:PR却下済み / pr-triage:PR却下済み"
printf '[%s,%s]' "$(closed_pr sweeper/pr-triage-00000000 2026-09-22T00:00:00Z '' '' sinoda1114/smoke)" "$(closed_pr sweeper/dependabot-00000000 2026-09-22T00:00:00Z '' '' sinoda1114/smoke)" > "$STUB/closed.json"
mk_stub reprotect; PATH="$STUB:$PATH" TYPESAFE_API_KEY=dummy bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "保護を外せるリポジトリでも、断られた新規導入は直接置かない" 0 $? "dependabot:PR却下済み / pr-triage:PR却下済み"
# sweeper 自身が閉じた PR（印の導入前・印無し / ラベル付き / 本文に印）は却下として数えない
printf '[%s,%s,%s]' "$(closed_pr sweeper/pr-triage-00000000 2026-09-21T07:41:00Z '' '')" \
  "$(closed_pr sweeper/dependabot-00000000 2026-09-22T00:00:00Z 'x' sweeper-superseded)" \
  "$(closed_pr sweeper/dependabot-11111111 2026-09-22T00:00:00Z '[sweeper-superseded] 置き換え' '')" > "$STUB/closed.json"
mk_stub prpath; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "sweeper 自身の置き換え（印の導入前・ラベル・本文の印）は却下と数えない" 0 $? "dependabot:PR作成 / pr-triage:PR作成"
# フォークからの同名 PR（第三者が開いて閉じた）は却下として数えない
printf '[%s,%s]' "$(closed_pr sweeper/pr-triage-00000000 2026-09-22T00:00:00Z '' '' someone/manual)" "$(closed_pr sweeper/dependabot-00000000 2026-09-22T00:00:00Z '' '' someone/manual)" > "$STUB/closed.json"
mk_stub prpath; PATH="$STUB:$PATH" bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "フォークからの同名 PR は却下と数えない" 0 $? "dependabot:PR作成 / pr-triage:PR作成"
rm -f "$STUB/closed.json"
mk_stub reprotect; touch "$STUB/has-agents"; PATH="$STUB:$PATH" TYPESAFE_API_KEY=dummy bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "既にある AGENTS.md は中身に関係なく触らない" 0 $? "骨格:AGENTS:既存 CLAUDE:"
if grep -q 'PUT.*contents/AGENTS.md' "$STUB/calls" 2>/dev/null || grep -q '"AGENTS.md"' "$STUB/tree.json" 2>/dev/null; then echo "FAIL 既存 AGENTS.md を書き換えた"; fail=1; else echo "ok   既存 AGENTS.md を書き換えていない"; fi
rm -f "$STUB/has-agents"
mk_stub reprotect; touch "$STUB/deleted"; PATH="$STUB:$PATH" TYPESAFE_API_KEY=dummy bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1
check "人が消した骨格ファイルは置き直さない（AGENTS が無ければ CLAUDE も置かない）" 0 $? "骨格:AGENTS:削除済みのため見送り CLAUDE:AGENTS なしのため見送り issue:削除済みのため見送り"
rm -f "$STUB/deleted"
mk_stub reprotect; touch "$STUB/moved"; PATH="$STUB:$PATH" TYPESAFE_API_KEY=dummy bash scripts/sweep.sh < /dev/null > "$STUB/out" 2>&1; rc=$?
check "判定の後に既定ブランチが進んでいたら一括コミットを捨てて個別に配る" 0 $rc "コミット:一括不可のため個別"
check "個別の経路では従来どおり保護を一時解除して置く" 0 $rc "dependabot:配布(保護を一時解除)"
if [ ! -s "$STUB/refs" ]; then echo "ok   進んだ先頭を一括コミットで上書きしていない"; else echo "FAIL 進んだ先頭を上書きした"; fail=1; fi
rm -f "$STUB/moved"
exit $fail
