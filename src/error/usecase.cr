require "../notify/models"
require "../notify/repository"

module Error
  class Usecase
    # name はアラートの footer に出す関数名。1 つのバイナリを複数の関数で使うので、
    # どの関数で起きたエラーかを区別できるようにする。
    def initialize(@poster : Notify::PostRepository, @env : String, @name : String = "github_notifications_slack")
    end

    def alert(err)
      message = "エラーみたい…確認してみよっか"
      @poster.send_message Notify::Message.new(
        mention: true,
        pretext: message,
        color: "#EB4646",
        title: err.message,
        text: err.backtrace?.try(&.join('\n')),
        footer: "#{@name} (#{@env})",
        footer_icon: "",
      )

      {msg: "ng"}
    end
  end
end
