require "json"
require "./models"
require "../notify/models"
require "../notify/repository"
require "../runtime/lambda"
require "../webhook/client"

module Discord
  class PostRepository < Notify::PostRepository
    def initialize(url : String)
      @webhook = Webhook::Client.new "discord", url
    end

    def initialize(@webhook : Webhook::Client)
    end

    def send_messages(messages : Array(Notify::Message), & : Int32 ->)
      # 通知は複数の webhook 投稿（チャンク）に分割されうる。投稿成功ごとに、
      # そこまでに送り終えたメッセージの累計件数を yield し、呼び出し側が
      # 送信済み分だけを既読化できるようにする（issue #94）。
      # メッセージと embed は 1 対 1 とは限らないので、件数は embed の数ではなく
      # Post#message_count で数える。
      sent = 0
      Post.build(messages).each do |post|
        send_post post
        sent += post.message_count
        yield sent
      end
    end

    def link(url : String, text : String) : String
      "[#{text}](#{url})"
    end

    private def send_post(post : Post)
      body = post.to_json
      # 送信ペイロードを記録し、content（セリフ）や description / footer が意図通りか
      # CloudWatch で確認できるようにする（issue #95 の切り分け用）。
      Serverless::Lambda.print_log "discord payload: #{body}"
      @webhook.post body
    end
  end
end
