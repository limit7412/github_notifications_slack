# github_notifications_slack
[![serverless](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml/badge.svg?branch=master)](https://github.com/limit7412/github_notifications_slack/actions/workflows/serverless-prod.yml)

[日本語](README.md) | English

  - Forwards the notifications of a GitHub account to Slack / Discord
  - Posts a daily summary of pull requests waiting for review to Slack / Discord (formerly no_review_notifications_slack)
  - crystal
  - aws lambda
  - serverless framework

The detailed documents under `docs/` are written in Japanese.

## Environment variables

```
WEBHOOK_URL: <webhook for notifications>
ALERT_WEBHOOK_URL: <webhook for alerts>
GITHUB_TOKEN: <token>
NOTIFY_MODE: <slack | discord (default: slack)>
EXCLUDE_LABELS: <label names excluded from mentions (comma-separated; nothing is excluded when omitted)>
INCLUDE_OWNERS: <owners whose notifications are sent (comma-separated; all owners when omitted)>
EXCLUDE_OWNERS: <owners whose notifications are not sent (comma-separated; nothing is excluded when omitted)>
ENV: <environment name>
REVIEW_GITHUB_TOKEN: <token used for the review summary (default: GITHUB_TOKEN)>
REVIEW_WEBHOOK_URL: <webhook for the review summary (default: WEBHOOK_URL)>
REVIEW_EXCLUDE_LABELS: <label names excluded from the review summary (comma-separated; nothing is excluded when omitted)>
```

What each variable does is described in [Forwarding unread notifications](docs/notifications.md) and [Summary of pull requests waiting for review](docs/no-review.md).

## Functions

One binary is used by two Lambda functions. The `handler` in `serverless.yml` decides which process runs.

| Function | Process | Schedule |
| --- | --- | --- |
| `github_notifications_slack` | Forwards unread notifications and marks them as read | Every minute |
| `no_review_notifications_slack` | Collects pull requests waiting for review and posts a summary | Every day at 17:00 (JST) |

Variables that start with `REVIEW_` are read only by `no_review_notifications_slack`.
`EXCLUDE_LABELS` is read only by `github_notifications_slack`.
The other variables are read by both functions.

## Switching the destination

`NOTIFY_MODE` switches where notifications and alerts are posted.

- `slack` (default): set Slack Incoming Webhook URLs in `WEBHOOK_URL` / `ALERT_WEBHOOK_URL`
- `discord`: set Discord Webhook URLs in the same variables

## Documents

- [Forwarding unread notifications](docs/notifications.md): mentions, excluding mentions by label, filtering notifications by owner, how posts are split, and the behavior when there are many unread notifications
- [Summary of pull requests waiting for review](docs/no-review.md): which pull requests are collected and how they are grouped, token scopes, and enabling the schedule
