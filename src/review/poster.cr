require "./models"
require "../slack/models"
require "../discord/models"
require "../webhook/client"

module Review
  # 未レビュー PR の通知の送信先。中立のモデル Message を送信先の表記に変換して送る。
  #
  # 通知側の Notify::PostRepository を使わないのは、投稿の形が違うためである。
  # 通知側は通知 1 件を attachment / embed 1 つにし、長い本文を切り詰める。
  # こちらは 1 区分の PR 一覧を 1 つの本文にまとめ、Discord では上限を超えた
  # 一覧を切り捨てずに複数の embed へ分ける。
  abstract class Poster
    # 送信に失敗したら例外にする。
    abstract def post(message : Message)

    # 1 件の PR を 1 行にする。リンクの記法だけが送信先で違う。
    private def pull_line(item : PullItem) : String
      from = item.from.try { |link| " (from #{link_text link})" } || ""
      "[#{item.repo}] #{link_text item.pull}#{from}"
    end

    private abstract def link_text(link : Link) : String
  end

  # Slack の legacy attachment 形式で送る。
  class SlackPoster < Poster
    def initialize(@webhook : Webhook::Client)
    end

    def post(message : Message)
      @webhook.post Slack::Post.new(attachments message).to_json
    end

    private def attachments(message : Message) : Array(Slack::Attachment)
      mention = message.mention ? "#{Slack::Attachment::CHANNEL_MENTION} " : ""

      # 先頭は本文だけの attachment にする。色もタイトルも持たない。
      header = Slack::Attachment.new(
        fallback: message.text,
        pretext: mention + message.text,
      )

      [header] + message.sections.map do |section|
        Slack::Attachment.new(
          title: section.title,
          color: section.color,
          text: section.pulls.join('\n') { |item| pull_line item },
        )
      end
    end

    private def link_text(link : Link) : String
      "<#{link.url}|#{link.text}>"
    end
  end

  # Discord の webhook（content + embeds）で送る。
  class DiscordPoster < Poster
    def initialize(@webhook : Webhook::Client)
    end

    def post(message : Message)
      # メンションは embed の中では働かないので、本文と一緒に content に置く。
      mention = message.mention ? "#{Discord::EVERYONE_MENTION} " : ""
      content = mention + message.text

      chunks = pack message.sections.flat_map { |section| embeds section }
      # PR が 1 件も無い日は区分が無く embed も無い。その日も content を送るため、
      # embed の無い投稿を 1 つ用意する。
      chunks = [[] of Discord::Embed] if chunks.empty?

      # content は先頭の投稿にだけ付ける。
      chunks.each_with_index do |chunk, index|
        @webhook.post Discord::Post.new(chunk, index.zero? ? content : nil).to_json
      end
    end

    # 区分を embed にする。description が上限を超える場合は行単位で複数の embed に
    # 分け、PR を切り捨てない。タイトルは先頭の embed にだけ付ける。
    private def embeds(section : Section) : Array(Discord::Embed)
      color = Discord::Embed.color_from_hex section.color
      descriptions = split_lines section.pulls.map { |item| pull_line item }
      # PR が無い区分もタイトルだけの embed にして、Slack と表示を揃える。
      return [Discord::Embed.new(title: section.title, color: color)] if descriptions.empty?

      descriptions.map_with_index do |description, index|
        Discord::Embed.new(
          title: index.zero? ? section.title : nil,
          description: description,
          color: color,
        )
      end
    end

    # 行を改行でつないだときに description の上限を超えないよう、複数にまとめる。
    # 1 行だけで上限を超える場合は、その行を切り詰める。
    private def split_lines(lines : Array(String)) : Array(String)
      chunks = [] of String
      current = ""

      lines.each do |raw|
        line = Discord.truncate raw, Discord::DESCRIPTION_LIMIT
        if current.empty?
          current = line
        elsif current.size + 1 + line.size <= Discord::DESCRIPTION_LIMIT
          current = "#{current}\n#{line}"
        else
          chunks << current
          current = line
        end
      end

      chunks << current unless current.empty?
      chunks
    end

    # embed を、1 投稿あたりの件数と合計文字数の上限に収まるよう投稿単位にまとめる。
    private def pack(embeds : Array(Discord::Embed)) : Array(Array(Discord::Embed))
      posts = [] of Array(Discord::Embed)
      current = [] of Discord::Embed
      chars = 0

      embeds.each do |embed|
        size = embed.char_count
        over_count = current.size >= Discord::EMBEDS_PER_MESSAGE
        over_chars = !current.empty? && chars + size > Discord::TOTAL_CHARS_LIMIT
        if over_count || over_chars
          posts << current
          current = [] of Discord::Embed
          chars = 0
        end
        current << embed
        chars += size
      end

      posts << current unless current.empty?
      posts
    end

    private def link_text(link : Link) : String
      "[#{link.text}](#{link.url})"
    end
  end
end
