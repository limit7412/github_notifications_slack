# 未レビュー PR の集計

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
`INCLUDE_OWNERS` / `EXCLUDE_OWNERS` は、[通知の転送と同じ規則](notifications.md#owner-による通知の絞り込み)でリポジトリの owner に適用する。
対象外の owner には、PR を取得する API も呼ばない。

メンション（Slack は `@channel`、Discord は `@everyone`）は、他人が作成した PR のレビュー依頼が残っていて、かつ休日でないときだけ付ける。
休日は土日と国民の祝日で、祝日は [Holidays JP API](https://holidays-jp.github.io/) から取得する。
祝日を取得できなかった日は平日として扱い、通知は止めない。

載せる PR が 1 件も無い日は、無いことだけを伝える通知を送る。

## トークンの権限

集計に使う token（classic）には `repo` スコープを付ける。
`repo` が無いと private リポジトリは一覧に含まれず、その PR は通知に載らない（エラーにはならない）。
通知の転送と同じ token を使う場合は、`notifications` と合わせて 1 つの token に付ける。
別の token にする場合は `REVIEW_GITHUB_TOKEN` に設定する。

## スケジュールの有効化

スケジュールは `serverless.yml` の `custom.reviewScheduleEnabled` に `true` と書いたステージでだけ有効になる。
無効なステージでも関数はデプロイされるので、手動で実行して投稿を確認できる。

```shell
aws lambda invoke --function-name github-notifications-slack-<stage>-no_review_notifications_slack /dev/stdout
```
