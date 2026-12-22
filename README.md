# github_notifications_slack
[![serverless](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml/badge.svg?branch=master)](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml)

  - githubのアカウントの通知をslack / discordで流したい
  - 未レビューのPRを1日1回まとめてslack / discordに流したい（旧 no_review_notifications_slack）
  - crystal
  - aws lambda
  - serverless framework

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

## メンション

メンション対象の通知（mention 系 reason）とアラートは、チャンネル全体に通知する。
Slack では `@channel`（`<!channel>`）、Discord では `@everyone` を使うため、
ユーザー ID の設定は不要。

ただし PR の通知は、CI などの自動チェックが失敗中・実行中のあいだメンションしない。
レビューできる状態になっていない PR でチャンネル全体を叩かないため。
通知そのものは従来どおり届く。

## ラベルによるメンションの除外

`EXCLUDE_LABELS` に指定したラベルが 1 つでも付いている PR / Issue の通知は、メンションの対象にしない。
自動マージされる PR のように、人が確認しなくてよい通知でチャンネル全体を叩かないための設定。
通知そのものは届く。

```
EXCLUDE_LABELS: automerge,dependencies
```

ラベル名はカンマ区切りで複数指定でき、大文字小文字は区別しない（GitHub のラベル名と同じ扱い）。
省略した場合はラベルを見ない。

該当した通知は、投稿の分割でもメンション対象以外の側に入る。

通知の payload にラベルは含まれないので、指定した場合は mention 系 reason の PR / Issue の通知
1 件につき API 呼び出しが 1 回増える。
ラベルを取得できなかった通知は、メンションの対象から外さない。

## owner による通知の絞り込み

`INCLUDE_OWNERS` と `EXCLUDE_OWNERS` で、通知するリポジトリを owner 単位で絞り込める。
owner は Organization またはユーザーの login で、個人のリポジトリも所有者の login で判定する。
業務用の Organization だけを通知する関数と、それ以外を通知する関数とに分けて運用するための設定。

```
# 業務用: この Organization の通知だけを送る
INCLUDE_OWNERS: my-company

# 個人用: この Organization の通知を送らない
EXCLUDE_OWNERS: my-company
```

- `INCLUDE_OWNERS` を指定すると、挙げた owner の通知だけを送る。
- `EXCLUDE_OWNERS` に挙げた owner の通知は送らない。
- 両方に同じ owner を書いた場合は除外を優先する。
- カンマ区切りで複数指定でき、大文字小文字は区別しない。
- どちらも省略した場合は絞り込まず、挙動は従来と変わらない。

対象外にした通知は既読にせず、未読のまま残す。
同じ GitHub アカウントの通知を複数の関数で分け合えるようにするため。
対象外の通知をどの関数も送らない場合は、GitHub 上で未読が溜まり続ける。

未読の取得は owner で絞れないため、対象外の通知も含めて全件を取得してから絞り込む。
取得できるのは 2,000 件（50 件 × 40 ページ）までで、未読がそれ以上あると、その実行は何も送らない。
したがって対象外の未読が 2,000 件に達すると、対象の owner の通知も届かなくなる。
このときアラートは出ず、ログに `reached MAX_PAGES` が残るだけである。
対象外の通知を別の関数で送るか GitHub 上で既読にして、未読を 2,000 件未満に保つ必要がある。

どちらかを指定すると、既読化はアカウント全体（`PUT /notifications`）ではなく、
送信した通知のあるリポジトリごと（`PUT /repos/{owner}/{repo}/notifications`）に行う。
1 回の実行での API 呼び出しは、投稿の数とリポジトリの数に応じて増える。

## 投稿の分割

メンション対象の通知とそれ以外は、別々の投稿に分けて送る。
同じ投稿に混ざると、`@channel` が付いていても、どれが自分宛てなのかは投稿を開くまで
分からないため。

分けるのは投稿の区切りだけで、並べ替えはしない。
通知は更新時刻の昇順のまま届き、メンション対象が無ければ投稿は 1 つになる。

CI の状態でメンションが抑止された PR も、メンション対象の投稿に入る。
`EXCLUDE_LABELS` のラベルが付いた通知は、メンション対象以外の投稿に入る。

## 未読通知が多いとき

未読通知は 1 回の実行で 2,000 件（50 件 × 40 ページ）まで読む。
未読がそれ以上あると、その実行は何も送らず、ログに `reached MAX_PAGES` を残す。

未読が 50 件以上あるときは、全ページを 2 回読む。
ページを読む間にスレッドが更新されると、後ろの通知が前のページに詰まって読まれず、
送信されないまま既読になるためである。
2 回目に、1 回目に無かった通知が見つかった実行は、何も送らずに終える。
通知は未読のまま残り、次の実行で送られる。ログには `missed by the first read` が残る。

2 回目を読む間にも同じことが起き、読み落とした通知が 2 回とも読まれなかった場合は検出できない。

## 未レビュー PR の集計

`no_review_notifications_slack` は、トークンの持ち主に関係する open な PR を集めて 1 つの通知にまとめる。
調べるリポジトリは、本人が所有するもの（private を含む）と、所属するチームがアクセスできるものである。
チームは親チームも根まで辿る。親チーム宛てのレビュー依頼は子チームのメンバーにも届くため。

PR は次の 3 区分に分けて載せる。

| 区分 | 条件 |
| --- | --- |
| reviewer | 本人が個人としてレビュアーに指名されている |
| reviewer(team) | 本人の所属チームがレビュアーに指名されている |
| assign | 本人が assignee に指定されている |

draft の PR と、`REVIEW_EXCLUDE_LABELS` のラベルが付いた PR は載せない。
`INCLUDE_OWNERS` / `EXCLUDE_OWNERS` は、通知の転送と同じ規則でリポジトリの owner に適用する。
対象外の owner には、PR を取得する API も呼ばない。

メンション（Slack は `@channel`、Discord は `@everyone`）は、他人が作成した PR のレビュー依頼が残っていて、かつ休日でないときだけ付ける。
休日は土日と国民の祝日で、祝日は [Holidays JP API](https://holidays-jp.github.io/) から取得する。
祝日を取得できなかった日は平日として扱い、通知は止めない。

載せる PR が 1 件も無い日は、無いことだけを伝える通知を送る。

### トークンの権限

集計に使う token（classic）には `repo` スコープを付ける。
`repo` が無いと private リポジトリは一覧に含まれず、その PR は通知に載らない（エラーにはならない）。
通知の転送と同じ token を使う場合は、`notifications` と合わせて 1 つの token に付ける。
別の token にする場合は `REVIEW_GITHUB_TOKEN` に設定する。

### スケジュールの有効化

スケジュールは `serverless.yml` の `custom.reviewScheduleEnabled` に `true` と書いたステージでだけ有効になる。
無効なステージでも関数はデプロイされるので、手動で実行して投稿を確認できる。

```shell
aws lambda invoke --function-name github-notifications-slack-<stage>-no_review_notifications_slack /dev/stdout
```
