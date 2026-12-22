module Holiday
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
end
