require "./runtime/lambda"
require "./github/owner_filter"
require "./github/repository"
require "./github/usecase"
require "./notify/usecase"
require "./notify/repository"
require "./slack/repository"
require "./discord/repository"
require "./error/usecase"
require "./holiday/usecase"
require "./review/usecase"

# 環境変数は起動時に解決し、必須のものが欠如していればこの時点で失敗させる。
GITHUB_TOKEN      = ENV["GITHUB_TOKEN"]
WEBHOOK_URL       = ENV["WEBHOOK_URL"]
ALERT_WEBHOOK_URL = ENV["ALERT_WEBHOOK_URL"]
NOTIFY_MODE       = ENV["NOTIFY_MODE"]? || "slack"
APP_ENV           = ENV["ENV"]
# メンションの対象から外すラベル名（カンマ区切り）。未設定なら何も外さない。
EXCLUDE_LABELS = Github::Usecase.parse_labels ENV["EXCLUDE_LABELS"]?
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

# 空文字の環境変数を未設定として読む。env.yml にキーだけ残した場合に、
# 空の URL やトークンを使わないようにする。
def env_presence(key : String) : String?
  ENV[key]?.try(&.strip.presence)
end

# 未レビュー PR の集計のトークンと投稿先は、REVIEW_ で始まる変数があればそちらを使う。
# 通知の転送とは別のトークンや別のチャンネルを使えるようにするためである。
REVIEW_GITHUB_TOKEN = env_presence("REVIEW_GITHUB_TOKEN") || GITHUB_TOKEN
REVIEW_WEBHOOK_URL  = env_presence("REVIEW_WEBHOOK_URL") || WEBHOOK_URL
# 集計の通知から外す PR のラベル名（カンマ区切り）。EXCLUDE_LABELS とは意味が違う
# （あちらはメンションの対象から外すだけで、通知は届く）ので、別の変数にする。
REVIEW_EXCLUDE_LABELS = Github::Usecase.parse_labels ENV["REVIEW_EXCLUDE_LABELS"]?

# 1 つのバイナリを 2 つの関数で使う。依存は関数を問わずコールドスタート時に一度だけ
# 生成し、ウォームスタート間で使い回すことで HTTP::Client のコネクション（TCP/SSL）を
# 再利用する。生成するだけでは接続しないので、動かない側の関数の分は使われずに残る。
# ただし GitHub への接続は、古いレプリカへの固定で未読通知が長時間取得できなく
# なる事象があったため、実行ごとに張り直す（issue #102 /
# Github::NotificationRepository#find_notifications_unread 参照）。
github_repo = Github::NotificationRepository.new GITHUB_TOKEN
notify_uc = Notify::Usecase.new(
  github_repo,
  Github::Usecase.new(github_repo, EXCLUDE_LABELS),
  build_poster(WEBHOOK_URL),
  OWNER_FILTER,
)
review_uc = Review::Usecase.new(
  Github::NotificationRepository.new(REVIEW_GITHUB_TOKEN),
  Holiday::Usecase.new,
  build_poster(REVIEW_WEBHOOK_URL),
  OWNER_FILTER,
  REVIEW_EXCLUDE_LABELS,
)
# エラー通知の footer に関数名を出すので、関数ごとに分ける。投稿先は共有する。
alert_poster = build_poster ALERT_WEBHOOK_URL
notify_error_uc = Error::Usecase.new alert_poster, APP_ENV, "github_notifications_slack"
review_error_uc = Error::Usecase.new alert_poster, APP_ENV, "no_review_notifications_slack"

# 関数ごとの処理。Serverless::Lambda.handler は名前が serverless.yml の handler
# （_HANDLER）と一致したときだけ処理を始め、一致しなければ何もせずに戻る。

# 未読通知の転送（毎分）
Serverless::Lambda.handler "github_notifications_slack" do |_|
  notify_uc.check_notifications
rescue error
  notify_error_uc.alert error
  raise error
end

# 未レビュー PR の集計（1 日 1 回）
Serverless::Lambda.handler "no_review_notifications_slack" do |_|
  review_uc.check
rescue error
  review_error_uc.alert error
  raise error
end

# 一致した handler は戻らないので、ここに来るのはどの名前とも一致しなかったときである。
raise "Unknown handler: #{ENV["_HANDLER"]?.inspect}"
