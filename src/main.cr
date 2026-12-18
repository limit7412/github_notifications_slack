require "./runtime/lambda"
require "./github/owner_filter"
require "./github/repository"
require "./github/usecase"
require "./notify/usecase"
require "./notify/repository"
require "./slack/repository"
require "./discord/repository"
require "./error/usecase"
require "./review/usecase"
require "./webhook/client"

# 1 つのバイナリを 2 つの関数で使う。serverless.yml の handler（_HANDLER）で
# どちらの処理を動かすかが決まる。
NOTIFICATIONS_HANDLER = "github_notifications_slack"    # 未読通知の転送（毎分）
REVIEW_HANDLER        = "no_review_notifications_slack" # 未レビュー PR の集計（1 日 1 回）

# 両方の関数が使う環境変数は起動時に解決し、欠如していればこの時点で失敗させる。
# 片方の関数だけが使う変数は、その関数の分岐の中で読む。もう片方の関数が、
# 自分の使わない変数の欠如で起動に失敗しないようにするためである。
GITHUB_TOKEN      = ENV["GITHUB_TOKEN"]
WEBHOOK_URL       = ENV["WEBHOOK_URL"]
ALERT_WEBHOOK_URL = ENV["ALERT_WEBHOOK_URL"]
NOTIFY_MODE       = ENV["NOTIFY_MODE"]? || "slack"
APP_ENV           = ENV["ENV"]
# 対象にする owner / 対象から外す owner（カンマ区切り）。未設定なら絞り込まない。
OWNER_FILTER = Github::OwnerFilter.parse ENV["INCLUDE_OWNERS"]?, ENV["EXCLUDE_OWNERS"]?

# NOTIFY_MODE に応じて送信先アダプタを生成する。
# 未設定時は既定の slack だが、想定外の値（typo 等）は起動時に例外にして
# 設定ミスに気づけるようにする（Slack 形式を Discord webhook へ誤送しない）。
def build_poster(url : String) : Notify::PostRepository
  case NOTIFY_MODE
  when "slack"
    Slack::PostRepository.new(url)
  when "discord"
    Discord::PostRepository.new(url)
  else
    raise %(Unknown NOTIFY_MODE: #{NOTIFY_MODE.inspect} (expected "slack" or "discord"))
  end
end

# 未レビュー PR の通知の送信先。NOTIFY_MODE の扱いは build_poster と同じ。
def build_review_poster(url : String) : Review::Poster
  case NOTIFY_MODE
  when "slack"
    Review::SlackPoster.new Webhook::Client.new("slack", url)
  when "discord"
    Review::DiscordPoster.new Webhook::Client.new("discord", url)
  else
    raise %(Unknown NOTIFY_MODE: #{NOTIFY_MODE.inspect} (expected "slack" or "discord"))
  end
end

# 空文字の環境変数を未設定として読む。env.yml にキーだけ残した場合に、
# 空の URL やトークンを使わないようにする。
def env_presence(key : String) : String?
  ENV[key]?.try(&.strip.presence)
end

# 依存はコールドスタート時に一度だけ生成し、ウォームスタート間で使い回すことで
# HTTP::Client のコネクション（TCP/SSL）を再利用する。
case handler = ENV["_HANDLER"]
when NOTIFICATIONS_HANDLER
  # メンションの対象から外すラベル名（カンマ区切り）。未設定なら何も外さない。
  exclude_labels = Github::Usecase.parse_labels ENV["EXCLUDE_LABELS"]?

  # GitHub への接続は、古いレプリカへの固定で未読通知が長時間取得できなく
  # なる事象があったため、実行ごとに張り直す（issue #102 /
  # Github::NotificationRepository#find_notifications_unread 参照）。
  github_repo = Github::NotificationRepository.new GITHUB_TOKEN
  notify_uc = Notify::Usecase.new(
    github_repo,
    Github::Usecase.new(github_repo, exclude_labels),
    build_poster(WEBHOOK_URL),
    OWNER_FILTER,
  )
  error_uc = Error::Usecase.new(
    build_poster(ALERT_WEBHOOK_URL),
    APP_ENV,
  )

  Serverless::Lambda.handler NOTIFICATIONS_HANDLER do |_|
    notify_uc.check_notifications
  rescue error
    error_uc.alert error
    raise error
  end
when REVIEW_HANDLER
  # トークンと投稿先は、REVIEW_ で始まる変数があればそちらを使う。
  # 通知の転送とは別のトークンや別のチャンネルを使えるようにするためである。
  review_token = env_presence("REVIEW_GITHUB_TOKEN") || GITHUB_TOKEN
  review_webhook_url = env_presence("REVIEW_WEBHOOK_URL") || WEBHOOK_URL
  # 通知から外す PR のラベル名（カンマ区切り）。EXCLUDE_LABELS とは意味が違う
  # （あちらはメンションの対象から外すだけで、通知は届く）ので、別の変数にする。
  review_exclude_labels = Github::Usecase.parse_labels ENV["REVIEW_EXCLUDE_LABELS"]?

  review_uc = Review::Usecase.new(
    Review::GithubRepository.new(review_token),
    Review::Holiday.new,
    build_review_poster(review_webhook_url),
    OWNER_FILTER,
    review_exclude_labels,
  )
  error_uc = Error::Usecase.new(
    build_poster(ALERT_WEBHOOK_URL),
    APP_ENV,
    REVIEW_HANDLER,
  )

  Serverless::Lambda.handler REVIEW_HANDLER do |_|
    review_uc.check
  rescue error
    error_uc.alert error
    raise error
  end
else
  raise "Unknown handler: #{handler.inspect} (expected #{NOTIFICATIONS_HANDLER.inspect} or #{REVIEW_HANDLER.inspect})"
end
