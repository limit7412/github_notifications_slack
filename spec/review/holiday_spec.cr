require "../spec_helper"
require "../../src/review/holiday"

Log.setup(:none)

private def weekday
  Review::JstDate.new "2026-12-14", false
end

describe Review::JstDate do
  describe ".from" do
    it "converts UTC to the JST date" do
      # UTC の 14:59 は JST の 23:59、15:00 は翌日の 0:00。
      Review::JstDate.from(Time.utc(2026, 12, 14, 14, 59, 59)).date.should eq "2026-12-14"
      Review::JstDate.from(Time.utc(2026, 12, 14, 15, 0, 0)).date.should eq "2026-12-15"
    end

    it "crosses the year boundary in JST" do
      Review::JstDate.from(Time.utc(2026, 12, 31, 15, 0, 0)).date.should eq "2027-01-01"
    end

    it "pads the month and the day" do
      Review::JstDate.from(Time.utc(2026, 3, 4, 0, 0, 0)).date.should eq "2026-03-04"
    end

    it "treats Saturday and Sunday in JST as the weekend" do
      # 2026-12-18 は金曜日。UTC の金曜 15:00 は JST の土曜 0:00。
      Review::JstDate.from(Time.utc(2026, 12, 18, 14, 59, 59)).weekend.should be_false
      Review::JstDate.from(Time.utc(2026, 12, 18, 15, 0, 0)).weekend.should be_true
      # UTC の日曜 15:00 は JST の月曜 0:00。
      Review::JstDate.from(Time.utc(2026, 12, 20, 14, 59, 59)).weekend.should be_true
      Review::JstDate.from(Time.utc(2026, 12, 20, 15, 0, 0)).weekend.should be_false
    end
  end
end

describe Review::HolidayRepository do
  describe ".parse" do
    it "returns the dates of the holidays" do
      body = %({"2026-01-01": "元日", "2026-01-12": "成人の日"})
      Review::HolidayRepository.parse(body).should eq Set{"2026-01-01", "2026-01-12"}
    end

    it "raises when the body is not the expected JSON" do
      expect_raises(JSON::ParseException) do
        Review::HolidayRepository.parse "<html></html>"
      end
    end
  end
end

describe Review::Holiday do
  describe ".holiday?" do
    it "is a holiday on the weekend without fetching the holidays" do
      fetched = false
      result = Review::Holiday.holiday?(Review::JstDate.new("2026-12-19", true)) do
        fetched = true
        Set(String).new
      end

      result.should be_true
      fetched.should be_false
    end

    it "is a holiday when the date is in the fetched holidays" do
      Review::Holiday.holiday?(weekday) { Set{"2026-12-14"} }.should be_true
    end

    it "is a weekday when the date is not in the fetched holidays" do
      Review::Holiday.holiday?(weekday) { Set{"2026-01-01"} }.should be_false
    end

    # 祝日の取得に失敗しても通知は止めず、メンションが付く平日側に倒す。
    it "is a weekday when fetching the holidays fails" do
      Review::Holiday.holiday?(weekday) { raise "connection refused" }.should be_false
    end

    it "is a weekday when the fetched holidays do not cover this year" do
      Review::Holiday.holiday?(weekday) { Set{"2025-12-14"} }.should be_false
    end
  end
end
