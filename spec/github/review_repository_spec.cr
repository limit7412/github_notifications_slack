require "../spec_helper"
require "http/server"
require "../../src/github/repository"

Log.setup(:none)

# GitHub API を模したローカルの HTTP サーバー。受け取ったリクエストを記録し、
# ブロックが返す {ステータス, 本文} を応答にする。
private class FakeApi
  getter requests = [] of HTTP::Request

  def initialize(&handler : HTTP::Request -> {Int32, String})
    @server = HTTP::Server.new do |context|
      @requests << context.request
      status, body = handler.call context.request
      context.response.status_code = status
      context.response.content_type = "application/json"
      context.response.print body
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

private def with_api(handler : HTTP::Request -> {Int32, String}, &)
  api = FakeApi.new(&handler)
  begin
    yield api, Github::NotificationRepository.new("secret", api.uri)
  ensure
    api.close
  end
end

# total 件のリポジトリを、per_page と page に従って返す。
private def paged_repos(total : Int32)
  ->(request : HTTP::Request) do
    params = request.query_params
    per_page = params["per_page"].to_i
    offset = (params["page"].to_i - 1) * per_page
    count = (total - offset).clamp(0, per_page)
    {200, Array.new(count) { |i| {name: "repo#{offset + i}", full_name: "octo/repo#{offset + i}", owner: {login: "octo"}} }.to_json}
  end
end

describe Github::NotificationRepository do
  it "sends the token and reads the authenticated user" do
    handler = ->(_request : HTTP::Request) { {200, %({"login": "alice"})} }

    with_api(handler) do |api, repo|
      repo.find_authenticated_user.login.should eq "alice"

      api.requests.first.path.should eq "/user"
      api.requests.first.headers["Authorization"].should eq "token secret"
    end
  end

  it "follows pages until a page is shorter than per_page" do
    with_api(paged_repos(250)) do |api, repo|
      repos = repo.find_team_repositories "octo", "backend"

      repos.size.should eq 250
      repos.last.full_name.should eq "octo/repo249"
      api.requests.map(&.path).uniq!.should eq ["/orgs/octo/teams/backend/repos"]
      api.requests.map(&.query_params["page"]).should eq ["1", "2", "3"]
      api.requests.map(&.query_params["per_page"]).uniq!.should eq ["100"]
    end
  end

  # 件数がちょうど per_page の倍数のときは、次の空ページで取得が終わる。
  it "requests one more page when the total is a multiple of per_page" do
    with_api(paged_repos(100)) do |api, repo|
      repo.find_team_repositories("octo", "backend").size.should eq 100
      api.requests.size.should eq 2
    end
  end

  it "keeps affiliation=owner when paging the owned repositories" do
    with_api(paged_repos(1)) do |api, repo|
      repo.find_owned_repositories.size.should eq 1

      params = api.requests.first.query_params
      api.requests.first.path.should eq "/user/repos"
      params["affiliation"].should eq "owner"
      params["page"].should eq "1"
    end
  end

  it "requests the pulls of a repository" do
    handler = ->(_request : HTTP::Request) { {200, %([{"title": "t", "head": {"sha": "abc"}}])} }

    with_api(handler) do |api, repo|
      repo.find_pull_requests("octo", "repo").map(&.title).should eq ["t"]
      api.requests.first.path.should eq "/repos/octo/repo/pulls"
    end
  end

  it "requests a single team" do
    handler = ->(_request : HTTP::Request) { {200, %({"slug": "parent", "parent": {"slug": "root"}})} }

    with_api(handler) do |api, repo|
      repo.find_team("octo", "parent").parent.try(&.slug).should eq "root"
      api.requests.first.path.should eq "/orgs/octo/teams/parent"
    end
  end

  # 一部の取得に失敗したまま通知すると「レビュー依頼は無い」と誤って伝えるため、例外にする。
  it "raises with the status when the api returns an error" do
    handler = ->(_request : HTTP::Request) { {403, %({"message": "forbidden"})} }

    with_api(handler) do |_, repo|
      expect_raises(Exception, "authenticated user teams data not found: 403") do
        repo.find_teams
      end
    end
  end

  it "truncates a long error body" do
    handler = ->(_request : HTTP::Request) { {500, "x" * 2000} }

    with_api(handler) do |_, repo|
      error = expect_raises(Exception) { repo.find_teams }
      error.message.to_s.size.should be < 600
    end
  end

  it "raises with the reason when the response cannot be parsed" do
    handler = ->(_request : HTTP::Request) { {200, %({"login": 1})} }

    with_api(handler) do |_, repo|
      error = expect_raises(Exception, "failed to parse authenticated user data: ") do
        repo.find_authenticated_user
      end
      error.cause.should be_a JSON::ParseException
    end
  end
end
