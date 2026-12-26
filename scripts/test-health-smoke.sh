#!/usr/bin/env bash
# health-watch.sh のスモークテスト: gh をスタブに差し替えて実行し、判定と出力を確認する。
# 見張りは「見えていない」を「問題なし」と報告すると、誰も気付けないまま Issue が閉じる。
# 正しい状態を OK と言うことより、異常や確認不能を OK と言わないことを重点的に見る。
# 使い方: bash scripts/test-health-smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.."
STUB=$(mktemp -d); trap 'rm -rf "$STUB"' EXIT

# mk_stub <一覧> <runs の応答> <alerts の応答> [<例外リストの中身>]
#   一覧:    "name<TAB>branch<TAB>private" の行（そのまま出す）。"FAIL" なら取得失敗
#   runs:    -q 適用後の 1 行（"結論<TAB>日付<TAB>URL<TAB>sha"）。"E404" / "E403" / "E500" ならその HTTP エラー
#   alerts:  -q 適用後の出力（パッケージ名を 1 行 1 件）。空なら 0 件。"E404" / "E403" / "EDISABLED" ならエラー
#   例外リスト: .github/audit-allowlist の中身。省略・空なら 404（ファイルなし）。"E403" / "E500" ならその HTTP エラー
#   SELF（変数）: ci-standard 自身のワークフローの runs の応答（結論<TAB>日付<TAB>URL）。省略なら緑。"E500" ならエラー
#   既定ブランチの先頭 sha は常に HEADSHA
mk_stub() {
  cat > "$STUB/gh" <<EOF
#!/usr/bin/env bash
A="\$*"
err() { case "\$1" in
  E404)      echo "gh: Not Found (HTTP 404)" >&2;;
  E403)      echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2;;
  E500)      echo "gh: Internal Server Error (HTTP 500)" >&2;;
  EDISABLED) echo "gh: Dependabot alerts are disabled for this repository. (HTTP 403)" >&2;;
esac; exit 1; }
case "\$A" in
  *"/user/repos"*)       [ "$1" = FAIL ] && { echo "gh: HTTP 401" >&2; exit 1; }; printf '%b' "$1"; exit 0;;
  *"/branches/"*)        echo HEADSHA; exit 0;;
  *"/actions/workflows/ci.yml/runs"*)
    case "$2" in E*) err "$2";; esac; printf '%b\n' "$2"; exit 0;;
  *"/ci-standard/actions/workflows/self-test.yml/runs?branch=main&status=completed&per_page"*)
    printf 'failure\t2026-09-22\thttps://example/fork-pr\n'; exit 0;;   # push に絞らないとフォークの PR が混ざる
  *"/ci-standard/actions/workflows/"*)
    case "${SELF:-}" in E*) err "${SELF:-}";; esac; printf '%b\n' "${SELF:-success\t2026-09-22\thttps://example/self}"; exit 0;;
  *"/dependabot/alerts"*)
    case "$3" in E*) err "$3";; esac; printf '%b' "$3"; exit 0;;
  *"/contents/.github/audit-allowlist"*)
    case "${4:-}" in ""|E404) err E404;; E*) err "${4:-}";; esac; printf '%b' "${4:-}"; exit 0;;
esac
exit 1
EOF
  chmod +x "$STUB/gh"
}
run() { PATH="$STUB:$PATH" bash scripts/health-watch.sh > "$STUB/out" 2>&1; echo $?; }

fail=0
ok()   { echo "ok   $1"; }
ng()   { echo "FAIL $1"; sed -n '1,30p' "$STUB/out"; fail=1; }
first_is_ok() { [ "$(head -1 "$STUB/out")" = OK ]; }
has()  { grep -qF -- "$1" "$STUB/out"; }

GREEN='success\t2026-09-22\thttps://example/run/1\tHEADSHA'
PUB='pub-repo\tmain\tfalse\n'
PRIV='priv-repo\tmain\ttrue\n'

mk_stub FAIL "$GREEN" ''
[ "$(run)" = 1 ] && ok "一覧取得失敗で非ゼロ終了" || ng "一覧取得失敗で非ゼロ終了"

# 一覧の取得は成功しても対象が 0 件（PAT の対象リポジトリが絞られた等）なら、1 件も見ていない。
# OK を出すと health.yml が既存 Issue を閉じてしまう
mk_stub '' "$GREEN" ''
[ "$(run)" = 1 ] && ! first_is_ok && ok "対象 0 件で非ゼロ終了" || ng "対象 0 件で非ゼロ終了"

mk_stub "$PUB" "$GREEN" ''
[ "$(run)" = 0 ] && first_is_ok && ok "全部緑なら OK" || ng "全部緑なら OK"

mk_stub "$PUB" 'startup_failure\t2026-09-21\thttps://example/run/2\tHEADSHA' ''
run >/dev/null; ! first_is_ok && has "pub-repo" && ok "startup_failure を赤として拾う" || ng "startup_failure を赤として拾う"

mk_stub "$PUB" 'timed_out\t2026-09-21\thttps://example/run/3\tHEADSHA' ''
run >/dev/null; ! first_is_ok && ok "timed_out を赤として拾う" || ng "timed_out を赤として拾う"

mk_stub "$PUB" 'skipped\t2026-09-21\thttps://example/run/4\tHEADSHA' ''
run >/dev/null; first_is_ok && ok "skipped は問題にしない" || ng "skipped は問題にしない"

mk_stub "$PUB" E404 ''
run >/dev/null; first_is_ok && ok "ci.yml が無い（404）なら対象外" || ng "ci.yml が無い（404）なら対象外"

mk_stub "$PUB" E403 ''
run >/dev/null; ! first_is_ok && has "確認できなかった" && has "pub-repo" && ok "CI 取得の 403 は OK にしない" || ng "CI 取得の 403 は OK にしない"

mk_stub "$PUB" E500 ''
run >/dev/null; ! first_is_ok && has "確認できなかった" && ok "CI 取得の 500 は OK にしない" || ng "CI 取得の 500 は OK にしない"

mk_stub "$PUB" "$GREEN" E403
run >/dev/null; ! first_is_ok && has "確認できなかった" && ok "アラート取得の 403 は OK にしない" || ng "アラート取得の 403 は OK にしない"

mk_stub "$PUB" "$GREEN" EDISABLED
run >/dev/null; first_is_ok && ok "Dependabot 無効のリポジトリは対象外" || ng "Dependabot 無効のリポジトリは対象外"

mk_stub "$PUB" "$GREEN" 'next\nnext\nundici\n'
run >/dev/null; ! first_is_ok && has "next×2" && has "| 3 |" && ok "public はパッケージ名を出す" || ng "public はパッケージ名を出す"

# 出力は public リポジトリ ci-standard の Issue に載る。private の中身を出さない
mk_stub "$PRIV" "$GREEN" 'next\nnext\nundici\n'
run >/dev/null
if ! first_is_ok && has "priv-repo" && has "(private)" && ! has "next" && ! has "github.com/sinoda1114/priv-repo"; then
  ok "private は名前と件数だけ（パッケージ名・リンクなし）"
else ng "private は名前と件数だけ（パッケージ名・リンクなし）"; fi

mk_stub "$PRIV" 'failure\t2026-09-21\thttps://github.com/sinoda1114/priv-repo/actions/runs/5\tHEADSHA' ''
run >/dev/null
! first_is_ok && has "priv-repo" && ! has "actions/runs/5" && ok "private の赤い CI もリンクを出さない" || ng "private の赤い CI もリンクを出さない"

# ci.yml が PR でしか走らないリポジトリでは、main 上の最新 run が何週間も前の古い失敗のまま残る。
# 今の main を検証した結果ではないので拾わない（拾うと Issue が永久に閉じない。shinoda-dev-lp で実際に起きた）
mk_stub "$PUB" 'failure\t2026-08-08\thttps://example/run/7\tOLDSHA' ''
run >/dev/null; first_is_ok && ok "先頭コミット以外の古い失敗は拾わない" || ng "先頭コミット以外の古い失敗は拾わない"
has "検証した CI の結果が無いリポジトリ: 1 件" && has "pub-repo" && ok "結論が不明なリポジトリの名前は残す" || ng "結論が不明なリポジトリの名前は残す"

mk_stub "$PUB" '' ''
run >/dev/null; first_is_ok && has "結果が無いリポジトリ: 1 件" && ok "main で一度も走っていない CI も不明として残す" || ng "main で一度も走っていない CI も不明として残す"

# 見回り・配布の仕組み自身の失敗
SELF='failure\t2026-09-21\thttps://example/self/9' mk_stub "$PUB" "$GREEN" ''
run >/dev/null; ! first_is_ok && has "ci-standard の sweeper" && has "example/self/9" && ok "sweeper などの失敗を拾う" || ng "sweeper などの失敗を拾う"
SELF=E500 mk_stub "$PUB" "$GREEN" ''
run >/dev/null; ! first_is_ok && has "確認できなかった" && has "ci-standard の sweeper" && ok "sweeper などを確認できなければ OK にしない" || ng "sweeper などを確認できなければ OK にしない"

# sweeper が直さないリポジトリを載せると Issue が永久に閉じない
# （対象 0 件は別の失敗になるので、除外されない正常なリポジトリを 1 件混ぜる。スタブは全リポジトリに同じ run を返す）
mk_stub 'ci-standard\tmain\tfalse\npub-repo\tmain\tfalse\n' "$GREEN" ''
run >/dev/null; first_is_ok && has "1 リポジトリ" && ok "除外したリポジトリは見ない" || ng "除外したリポジトリは見ない"
[ "$(sed -n 's/^EXCLUDE="\(.*\)"$/\1/p' scripts/sweep.sh)" = "$(sed -n 's/^EXCLUDE="${EXCLUDE:-\(.*\)}"$/\1/p' scripts/health-watch.sh)" ] \
  && ok "既定の除外は sweep.sh と同じ" || ng "既定の除外は sweep.sh と同じ"

# 例外リスト（.github/audit-allowlist）の期限が 14 日以内に迫ったら知らせる。期限の日に突然 CI が落ちるのを防ぐ
# 本体と同じ UTC の日付で作る（JST の午前 0〜9 時に回すと 1 日ずれるため）
day() { python3 -c "import datetime,sys;print((datetime.datetime.now(datetime.timezone.utc).date()+datetime.timedelta(days=int(sys.argv[1]))).isoformat())" "$1"; }
SOON=$(day 10); FAR=$(day 60); PAST=$(day -1)
mk_stub "$PUB" "$GREEN" '' "# コメント\nGHSA-vfj7-8cjw-p6xm  ${SOON}  braces 修正版なし\n"
run >/dev/null; ! first_is_ok && has "例外リストの期限" && has "GHSA-vfj7-8cjw-p6xm" && has "${SOON}" \
  && ok "期限が 14 日以内の例外を拾う" || ng "期限が 14 日以内の例外を拾う"

mk_stub "$PUB" "$GREEN" '' "GHSA-vfj7-8cjw-p6xm  ${FAR}  braces 修正版なし\n"
run >/dev/null; first_is_ok && ok "期限が先の例外は問題にしない" || ng "期限が先の例外は問題にしない"

mk_stub "$PUB" "$GREEN" '' "GHSA-vfj7-8cjw-p6xm  ${PAST}  braces 修正版なし\n"
run >/dev/null; ! first_is_ok && has "期限切れ" && ok "期限切れの例外も拾う" || ng "期限切れの例外も拾う"

mk_stub "$PRIV" "$GREEN" '' "GHSA-vfj7-8cjw-p6xm  ${SOON}  braces 修正版なし\n"
run >/dev/null
if ! first_is_ok && has "priv-repo" && ! has "GHSA-vfj7-8cjw-p6xm" && ! has "braces"; then
  ok "private の例外は名前と件数だけ（GHSA・理由を出さない）"
else ng "private の例外は名前と件数だけ（GHSA・理由を出さない）"; fi

mk_stub "$PUB" "$GREEN" '' E403
run >/dev/null; ! first_is_ok && has "確認できなかった" && has "例外リスト" && ok "例外リスト取得の 403 は OK にしない" || ng "例外リスト取得の 403 は OK にしない"

# BOM 付きの例外リストでも先頭行を読む（audit-gate.py は utf-8-sig で受け付けている）
mk_stub "$PUB" "$GREEN" '' "\xef\xbb\xbfGHSA-vfj7-8cjw-p6xm  ${SOON}  braces 修正版なし\n"
run >/dev/null; ! first_is_ok && has "GHSA-vfj7-8cjw-p6xm" && ok "BOM 付きの先頭行も拾う" || ng "BOM 付きの先頭行も拾う"

# 行の分け方は audit-gate.py（\n・\r・\r\n だけ）に合わせる。日付と理由の間が改ページでも CI では有効な例外なので拾う
mk_stub "$PUB" "$GREEN" '' "GHSA-vfj7-8cjw-p6xm  ${SOON}\\fbraces 修正版なし\n"
run >/dev/null; ! first_is_ok && has "GHSA-vfj7-8cjw-p6xm" && ok "区切りが改ページの行も拾う（CI と同じ分け方）" || ng "区切りが改ページの行も拾う（CI と同じ分け方）"

# 例外リストを解析できない（UTF-8 でない）ときは「問題なし」にしない
mk_stub "$PUB" "$GREEN" '' "\x82\xa0GHSA-vfj7-8cjw-p6xm  ${SOON}  \x83\x65\n"
run >/dev/null; ! first_is_ok && has "確認できなかった" && ok "解析できない例外リストは OK にしない" || ng "解析できない例外リストは OK にしない"
run >/dev/null; has "UTF-8 でない" && ok "解析できない理由を応答欄に出す" || ng "解析できない理由を応答欄に出す"

# 理由のない行は CI では書式エラーになる。health も同じ書式でだけ読む
mk_stub "$PUB" "$GREEN" '' "GHSA-vfj7-8cjw-p6xm  ${SOON}\n"
run >/dev/null; first_is_ok && ok "理由のない行は例外として数えない（CI 側で書式エラー）" || ng "理由のない行は例外として数えない（CI 側で書式エラー）"

exit $fail
