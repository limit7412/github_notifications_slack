# github_notifications_slack
[![serverless](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml/badge.svg?branch=master)](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml)

日本語 | [English](README.en.md)

  - githubのアカウントの通知をslack / discordで流したい
  - 未レビューのPRを1日1回まとめてslack / discordに流したい（旧 no_review_notifications_slack）
  - crystal
  - aws lambda
  - serverless framework

## 環境変数

```
WEBHOOK_URL: <通知用webhook>
ALERT_WEBHOOK_URL: <アラート用webhook>
GITHUB_TOKEN: <token>
NOTIFY_MODE: <slack | discord（省略時 slack）>
EXCLUDE_LABELS: <メンションの対象から外すラベル名（カンマ区切り。省略時は外さない）>
INCLUDE_OWNERS: <通知の対象にする owner（カンマ区切り。省略時はすべて対象）>
EXCLUDE_OWNERS: <通知の対象から外す owner（カンマ区切り。省略時は外さない）>
ENV: <環境名>
REVIEW_GITHUB_TOKEN: <未レビュー PR の集計に使う token（省略時は GITHUB_TOKEN）>
REVIEW_WEBHOOK_URL: <未レビュー PR の通知用webhook（省略時は WEBHOOK_URL）>
REVIEW_EXCLUDE_LABELS: <未レビュー PR の通知から外すラベル名（カンマ区切り。省略時は外さない）>
```

各変数の働きは、[未読通知の転送](docs/notifications.md) と [未レビュー PR の集計](docs/no-review.md) に書いてある。

## 関数

1 つのバイナリを 2 つの Lambda 関数で使う。どちらの処理を動かすかは `serverless.yml` の `handler` で決まる。

| 関数 | 処理 | スケジュール |
| --- | --- | --- |
| `github_notifications_slack` | 未読の通知を転送し、既読にする | 毎分 |
| `no_review_notifications_slack` | 未レビューの PR を集計して通知する | 毎日 17:00（日本時間） |

`REVIEW_` で始まる変数は `no_review_notifications_slack` だけが読む。
`EXCLUDE_LABELS` は `github_notifications_slack` だけが読む。
それ以外の変数は両方の関数が読む。

## 通知先の切り替え

`NOTIFY_MODE` で通知・アラートの投稿先を切り替える。

- `slack`（既定）: `WEBHOOK_URL` / `ALERT_WEBHOOK_URL` に Slack Incoming Webhook を設定
- `discord`: 同変数に Discord Webhook URL を設定

## ドキュメント

- [未読通知の転送](docs/notifications.md): メンション、ラベルによるメンションの除外、owner による通知の絞り込み、投稿の分割、未読通知が多いときの挙動
- [未レビュー PR の集計](docs/no-review.md): 集計の対象と区分、トークンの権限、スケジュールの有効化
