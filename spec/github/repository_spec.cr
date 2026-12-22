require "../spec_helper"
require "http/server"
require "../../src/github/repository"

# 取得した通知の本文をログへ出す処理が spec の出力を埋めないよう、ログを止める。
Log.setup(:none)

# GET /notifications を模したローカルの HTTP サーバー。
# 未読 unread 件を、1 ページあたり最大 server_max 件で返す。per_page が
# server_max を超えていれば server_max に丸める（公式ドキュメントが記載する
# 「max 50」の挙動を再現する）。受け取ったクエリは requests に記録する。
#
# 未読の並びは ids が持つ。after_request には、応答を返すたびに呼ぶ処理を置ける。
# 引数はそれまでに受けたリクエストの数で、ページを読む間に ids を書き換えて
# 対象の増減を再現するのに使う。
private class FakeNotificationsApi
  getter requests = [] of URI::Params
  property ids : Array(Int32)
  # 設定すると、以後のリクエストにこのステータスを返す。
  property fail_with : Int32?
  property after_request : Proc(Int32, Nil)?

  def initialize(unread : Int32, @server_max : Int32 = 50)
    @ids = (0...unread).to_a
    @server = HTTP::Server.new do |context|
      params = context.request.query_params
      @requests << params
      if status = @fail_with
        context.response.status_code = status
        next
      end
      per_page = Math.min(params["per_page"].to_i, @server_max)
      offset = (params["page"].to_i - 1) * per_page
      items = @ids[offset, per_page]? || [] of Int32
      context.response.content_type = "application/json"
      context.response.print items.map { |id| notification(id) }.to_json
      @after_request.try &.call(@requests.size)
    end
    @address = @server.bind_tcp "127.0.0.1", 0
    spawn { @server.listen }
    Fiber.yield
  end

  def uri : URI
    URI.parse "http://#{@address}"
  end

  def close
    @server.close
  end

  private def notification(index : Int32)
    {
      id:         index.to_s,
      reason:     "subscribed",
      subject:    {type: "Issue", title: "title #{index}", url: ""},
      repository: {full_name: "octocat/Hello-World", owner: {login: "octocat"}},
      updated_at: "2026-07-14T00:00:00Z",
    }
  end
end

private def with_api(unread : Int32, server_max : Int32 = 50, &)
  api = FakeNotificationsApi.new(unread, server_max)
  begin
    yield api, Github::NotificationRepository.new("token", api.uri)
  ensure
    api.close
  end
end

private BEFORE = Time.utc(2026, 7, 15)

# 既読化 API を模したローカルの HTTP サーバー。受け取ったリクエストを記録し、
# 指定したステータスを返す。
private class FakeReadApi
  getter requests = [] of {String, String, String?, String}

  def initialize(status : Int32)
    @server = HTTP::Server.new do |context|
      request = context.request
      body = request.body.try(&.gets_to_end) || ""
      @requests << {request.method, request.path, request.headers["Content-Type"]?, body}
      context.response.status_code = status
    end
    @address = @server.bind_tcp "127.0.0.1", 0
    spawn { @server.listen }
    Fiber.yield
  end

  def uri : URI
    URI.parse "http://#{@address}"
  end

  def close
    @server.close
  end
end

private def with_read_api(status : Int32, &)
  api = FakeReadApi.new(status)
  begin
    yield api, Github::NotificationRepository.new("token", api.uri)
  ensure
    api.close
  end
end

describe Github::NotificationRepository do
  describe "#find_notifications_unread" do
    it "requests the documented maximum page size" do
      with_api(unread: 3) do |api, repo|
        repo.find_notifications_unread(BEFORE).size.should eq 3

        api.requests.size.should eq 1
        api.requests.first["per_page"].should eq "50"
        api.requests.first["before"].should eq BEFORE.to_rfc3339
      end
    end

    # issue #140: per_page に 100 を指定していた頃は、API が 50 件に丸めると
    # 1 ページ目の 50 件を最終ページと判定し、残りを取得しなかった。
    it "fetches every page when the API caps a page at 50 items" do
      with_api(unread: 120) do |api, repo|
        notifications = repo.find_notifications_unread(BEFORE)

        notifications.size.should eq 120
        notifications.map(&.subject.title).to_set.size.should eq 120
        api.requests.map { |params| params["page"] }.should eq ["1", "2", "3", "1", "2", "3"]
      end
    end

    it "confirms the end with an empty page when unread count is a multiple of the page size" do
      with_api(unread: 100) do |api, repo|
        repo.find_notifications_unread(BEFORE).size.should eq 100

        api.requests.map { |params| params["page"] }.should eq ["1", "2", "3", "1", "2", "3"]
      end
    end

    # issue #147: 1 ページ目にあったスレッドが更新されて対象から外れると、
    # 51 件目が 1 ページ目に詰まり、2 ページ目は空で返る。
    it "returns nothing when a notification slips into a page that was already read" do
      with_api(unread: 51) do |api, repo|
        api.after_request = ->(count : Int32) { api.ids.delete(0) if count == 1 }

        repo.find_notifications_unread(BEFORE).should be_empty

        api.requests.map { |params| params["page"] }.should eq ["1", "2", "1", "2"]
      end
    end

    # 対象から外れた通知は、次の実行で before より前に入り直す。2 度目に
    # 無くなっているだけなら読み落としではないので、1 度目の結果を返す。
    it "returns the first read when notifications only disappear during the second read" do
      with_api(unread: 60) do |api, repo|
        api.after_request = ->(count : Int32) { api.ids.delete(59) if count == 2 }

        notifications = repo.find_notifications_unread(BEFORE)

        notifications.size.should eq 60
        api.requests.map { |params| params["page"] }.should eq ["1", "2", "1", "2"]
      end
    end

    it "returns nothing when the second read cannot be completed" do
      with_api(unread: 60) do |api, repo|
        api.after_request = ->(count : Int32) { api.fail_with = 500 if count == 2 }

        repo.find_notifications_unread(BEFORE).should be_empty
      end
    end

    # 取得しきれないまま既読化すると未取得の通知が Slack に送られずに消えるため、
    # ページ数の上限に達した実行は 1 件も返さない。
    it "returns nothing when unread notifications exceed the page limit" do
      limit = Github::NotificationRepository::PER_PAGE * Github::NotificationRepository::MAX_PAGES
      with_api(unread: limit) do |api, repo|
        repo.find_notifications_unread(BEFORE).should be_empty

        # 1 度目で読み切れないと分かるので、2 度目は読まない。
        api.requests.size.should eq Github::NotificationRepository::MAX_PAGES
      end
    end

    it "returns everything just below the page limit" do
      limit = Github::NotificationRepository::PER_PAGE * Github::NotificationRepository::MAX_PAGES
      with_api(unread: limit - 1) do |_api, repo|
        repo.find_notifications_unread(BEFORE).size.should eq limit - 1
      end
    end
  end

  describe "#repository_notifications_to_read" do
    it "リポジトリ単位のエンドポイントへ last_read_at を送る" do
      with_read_api(status: 202) do |api, repo|
        repo.repository_notifications_to_read "octo-org/hello", Time.utc(2026, 7, 14, 1, 2, 3)

        api.requests.should eq [{
          "PUT",
          "/repos/octo-org/hello/notifications",
          "application/json",
          %({"last_read_at":"2026-07-14T01:02:03Z"}),
        }]
      end
    end

    it "失敗の応答なら例外にする" do
      with_read_api(status: 500) do |_api, repo|
        expect_raises(Exception, "repository notifications read api returned 500 for octo-org/hello") do
          repo.repository_notifications_to_read "octo-org/hello", BEFORE
        end
      end
    end
  end
end
