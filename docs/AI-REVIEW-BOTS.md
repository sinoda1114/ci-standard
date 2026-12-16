# AIレビューボットの状況と導入手順

PR を自動でレビューする GitHub App の一覧と、それぞれが今動いているかの記録。
いずれも GitHub App のため **導入は各サービスの管理画面での操作が必要**（Actions と違い sweeper では配れない）。
指摘の裁定ポリシーは各リポジトリの CLAUDE.md「AIレビューボット指摘の裁定ポリシー」節を参照。

## 稼働状況（2026-12-16 時点）

チェックが pass でも、中身をレビューしていないボットがある。表の「根拠」は実際の PR で確かめた記録。

| ボット | 状況 | 根拠 |
|---|---|---|
| **OpenAI Codex**（chatgpt-codex-connector） | ✅ 動いている | 2026-12-09 以降の PR 238 件中 222 件にレビュー |
| **GitHub Copilot**（copilot-pull-request-reviewer） | ⚠️ 利用枠切れで止まることがある | 同 222 件。ただし 2026-12-16 の PR はほとんどが「insufficient remaining quota」でレビューなし（pj-pilot#173、nisa-binbo-shindan#54、taishokukin-simulator#38、freee-auto-entry#110、ci-standard#47）。lockfile だけの PR は GitHub の既定の除外で対象外（正常） |
| **Socket Security** | ✅ 動いている | 依存が変わる PR にだけレポートを出す（同 24 件） |
| **Amazon Q Developer** | ⚠️ 2027-01-30 にサポート終了 | 2026-11-18 から新規インストール不可。後継は入れない（下記） |
| **Devin Review** | ⛔ 試用期間切れで停止中（使い続ける。2026-12-16 決定） | 状態表示は success だが説明が「Full review skipped: trial expired and no credits remaining」。2026-12-15 の PR まではレビューしていた |
| **Cursor Bugbot** | ⏸️ 手動のみ（2026-12-16 設定） | 自動では動かない。PR に `bugbot run` か `@cursor review` とコメントしたときだけレビューする。労力レベルは「スマート」（危ない変更だけ高エフォート）。設定は https://cursor.com/automations/from-cursor/bugbot 。GitHub アプリは Approval Agent / Security Agent と共通なので外さない |
| **Cursor Approval Agent / Security Agent** | ⛔ 停止中（設定ではなくプランの問題） | 状態表示は neutral で、説明が「Free trial usage limit reached. Please upgrade to Pro to continue.」。2026-12-06 の PR までは success |

確かめた PR: village2017-bbs#14、pj-pilot#173、claude-env-copy#26、taishokukin-simulator#35、stack-summary#33、freee-auto-entry#105。

### 状況の確かめ方

```bash
# PR の head に付いたボットの状態と説明（Devin は commit status、Cursor は check run）
SHA=$(gh pr view <番号> -R sinoda1114/<リポ> --json headRefOid -q .headRefOid)
gh api repos/sinoda1114/<リポ>/commits/$SHA/statuses --jq '.[] | "\(.context) \(.state) \(.description)"'
gh api "repos/sinoda1114/<リポ>/commits/$SHA/check-runs" --jq '.check_runs[] | "\(.name) \(.conclusion) \(.output.summary[0:120])"'
```

## Amazon Q Developer の後継は入れない（2026-12-16 決定）

AWS は後継として Kiro を案内しているが、PR を自動でレビューするのは **Kiro Reviewer**（GitHub Action、プレビュー）だけで、
Kiro の GitHub アプリ（Kiro Agent）は issue のラベルや `/kiro` コメントで動く作業エージェントでありレビューはしない。
Kiro Reviewer は次の理由で導入しない。

- 有料プラン限定（Kiro Pro $20/月〜。無料プランでは使えない）。1 回のレビューで使うクレジットは非公開
- VS Code 版には「1 人 1 日 10 レビューまで」の上限がある。Action に同じ上限が掛かるかは書かれていない
- プレビューで仕様が変わり得る。各リポジトリにワークフローと `KIRO_API_KEY` が要る

見直すのは、無料になる・料金や上限が公開される・残りのボットで足りなくなった、のいずれかのとき。
出典: [Kiro Reviewer の告知](https://kiro.dev/changelog/extensions/introducing-kiro-reviewer-preview-vscode/)、
[kiro-reviewer-action](https://github.com/kirodotdev/kiro-reviewer-action)、[料金](https://kiro.dev/pricing/)。

Q のアプリは 2027-01-30 に止まるのでそのままでよい。先に外すなら https://github.com/settings/installations →
Amazon Q Developer の Configure → Uninstall。`pr-triage` のボット一覧にある `amazon-q-developer` は、Q が止まれば使われなくなるだけなので残している。

## 導入手順（動いているボット）

Codex と Copilot は導入済み。設定は各サービスの管理画面で行う（手順はこの文書では管理していない）。

### Socket Security（全リポジトリ）
1. https://github.com/apps/socket-security → Configure → **All repositories** → Save

## 運用ルール

- ボットのステータスチェックは**ブランチ保護の必須に含めない**（success に解決しないことや、レビューせずに success を返すことがある。必須は `ci / build` / `ci / e2e` のみ）
- 指摘は鵜呑みにせず一次情報で裁定。見送りは理由をスレッドに返信して resolve（会話解決必須化がゲートとして効く）
- 動いていないボットに気付いたら、この表を直す。チェックの色ではなく、説明文とコメントの中身で判断する
