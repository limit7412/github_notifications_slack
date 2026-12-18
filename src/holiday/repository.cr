require "json"
require "uri"
require "http/client"

module Holiday
  # Holidays JP API から国民の祝日の一覧を取得する。
  # https://holidays-jp.github.io/
  # 内閣府が公開する祝日データをもとにした静的な JSON で、キーが "YYYY-MM-DD" の
  # 日付、値が祝日名である。date.json には前年から翌年までの 3 年分が入っている。
  class Repository
    URL     = "https://holidays-jp.github.io/api/v1/date.json"
    TIMEOUT = 10.seconds

    # 祝日の日付の集合を返す。振替休日と国民の休日も含まれる。
    # 取得や解析に失敗したら例外にする。
    def find_dates : Set(String)
      uri = URI.parse URL
      client = HTTP::Client.new uri
      client.connect_timeout = TIMEOUT
      client.read_timeout = TIMEOUT
      begin
        res = client.get uri.request_target
      ensure
        client.close
      end
      raise "failed to get holidays-jp api: #{res.status_code}" unless res.success?

      Repository.parse res.body
    end

    def self.parse(body : String) : Set(String)
      Hash(String, String).from_json(body).keys.to_set
    end
  end
end
