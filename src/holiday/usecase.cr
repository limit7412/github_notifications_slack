require "../runtime/lambda"
require "./models"
require "./repository"

module Holiday
  # 休日（土日または国民の祝日）の判定。
  class Usecase
    def initialize(@repo : Repository = Repository.new)
    end

    # 今日（JST）が休日（土日または国民の祝日）か。
    def today? : Bool
      Usecase.holiday?(JstDate.from(Time.utc)) { @repo.find_dates }
    end

    # 休日判定の本体。祝日データの取得はブロックで受け、通信なしで試せるようにする。
    #
    # 祝日データを取得できなかった場合は、例外にせず平日として扱う。
    # 休日かどうかは通知の出し方（メンションの有無など）を変えるために使うもので、
    # その失敗で通知そのものを止めるわけにはいかないためである（以前の取得先が
    # 403 を返すようになったとき、未レビュー PR の通知が毎日届かなくなった）。
    # 平日側に倒すのは、祝日にメンションが付く害より、平日の通知にメンションが
    # 付かない害のほうが大きいためである。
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
