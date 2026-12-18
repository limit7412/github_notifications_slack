require "json"
require "uri"
require "http/client"
require "../runtime/lambda"

module Review
  # 日本時間（JST）での 1 日。date は祝日データのキーと同じ "YYYY-MM-DD" 形式。
  record JstDate, date : String, weekend : Bool do
    # JST は UTC+9 固定で夏時間が無いので、タイムゾーンデータを使わず固定の
    # オフセットで求める。
    LOCATION = Time::Location.fixed("JST", 9 * 60 * 60)

    def self.from(time : Time) : JstDate
      local = time.in LOCATION
      new local.to_s("%Y-%m-%d"), local.saturday? || local.sunday?
    end

    def year : String
      date[0, 4]
    end
  end

  # Holidays JP API から国民の祝日の一覧を取得する。
  # https://holidays-jp.github.io/
  # 内閣府が公開する祝日データをもとにした静的な JSON で、キーが "YYYY-MM-DD" の
  # 日付、値が祝日名である。date.json には前年から翌年までの 3 年分が入っている。
  class HolidayRepository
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

      HolidayRepository.parse res.body
    end

    def self.parse(body : String) : Set(String)
      Hash(String, String).from_json(body).keys.to_set
    end
  end

  class Holiday
    def initialize(@repo : HolidayRepository = HolidayRepository.new)
    end

    # 今日（JST）が休日（土日または国民の祝日）か。
    def today? : Bool
      Holiday.holiday?(JstDate.from(Time.utc)) { @repo.find_dates }
    end

    # 休日判定の本体。祝日データの取得はブロックで受け、通信なしで試せるようにする。
    #
    # 祝日データを取得できなかった場合は、例外にせず平日として扱う。
    # 休日判定はメンションの有無を決めるだけで、その失敗で通知そのものを止める
    # わけにはいかないためである（以前の取得先が 403 を返すようになったとき、
    # 通知が毎日届かなくなった）。平日側に倒すのは、祝日にメンションが付く害より、
    # 平日のレビュー依頼にメンションが付かない害のほうが大きいためである。
    #
    # 土日は曜日だけで確定するので、祝日データを取得しない。
    def self.holiday?(today : JstDate, & : -> Set(String)) : Bool
      return true if today.weekend

      begin
        dates = yield
        # データの更新が止まって今日の年が範囲から外れると、どの日も「祝日ではない」と
        # 判定され、取得の失敗と区別できなくなる。年の欠落を失敗として扱い、ログに残す。
        unless dates.any?(&.starts_with?("#{today.year}-"))
          raise "holidays-jp api has no data for #{today.year}"
        end

        dates.includes? today.date
      rescue ex
        Serverless::Lambda.print_log "[warn] holiday check failed, treating today as a weekday: #{ex.message}"
        false
      end
    end
  end
end
