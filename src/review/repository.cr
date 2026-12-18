require "uri"
require "http/client"
require "./models"

module Review
  # 未レビュー PR の集計に使う GitHub API の取得。
  #
  # 通知側（Github::NotificationRepository）は取得の失敗をログに残して実行を
  # 見送るが、こちらは失敗を例外にする。実行は 1 日 1 回で、一部の取得に失敗した
  # まま投稿すると「レビュー依頼は無い」という誤った通知になるためである。
  class GithubRepository
    # 1 ページあたりの取得件数。GitHub API の per_page の上限。
    PER_PAGE = 100
    # 暴走防止のページ数上限。届いた場合は不完全な一覧で通知せず、例外にする。
    MAX_PAGES = 100
    # 例外のメッセージに載せる応答本文の上限。メッセージはそのままエラー通知に
    # 載るので、HTML のエラーページのような長い本文で通知が埋まらないようにする。
    ERROR_BODY_LIMIT = 500

    # base_uri は spec でローカルの HTTP サーバーへ向けるための引数。
    def initialize(@token : String, base_uri : URI = URI.parse("https://api.github.com"))
      @github = HTTP::Client.new base_uri

      @github.before_request do |request|
        request.headers["Authorization"] = "token #{@token}"
      end
    end

    # トークンの持ち主（認証ユーザー）。
    def find_authenticated_user : User
      get_one User, "/user", "authenticated user data"
    end

    # 認証ユーザーが所有するリポジトリ。private も含む。
    #
    # affiliation の既定値は collaborator と organization_member も含むので、
    # owner を指定して所有するものだけに絞る。private リポジトリを返すには、
    # トークン（classic）に repo スコープが要る。
    def find_owned_repos : Array(Repo)
      get_all Repo, "/user/repos?affiliation=owner", "authenticated user repos data"
    end

    # 認証ユーザーが直接所属するチーム。各チームは所属 Organization を含む。
    def find_teams : Array(Team)
      get_all Team, "/user/teams", "authenticated user teams data"
    end

    # チーム 1 つの情報。/user/teams の parent は 1 階層分しか含まないため、
    # さらに上の親を辿るときに使う。
    def find_team(org : String, slug : String) : Team
      get_one Team, "/orgs/#{segment org}/teams/#{segment slug}", "team(#{org}, #{slug}) data"
    end

    # チームがアクセスできるリポジトリ。
    def find_team_repos(org : String, slug : String) : Array(Repo)
      get_all Repo, "/orgs/#{segment org}/teams/#{segment slug}/repos", "team(#{org}, #{slug}) repos data"
    end

    # リポジトリの open な PR。
    def find_pulls(owner : String, name : String) : Array(Pull)
      get_all Pull, "/repos/#{segment owner}/#{segment name}/pulls", "target(#{owner}, #{name}) pulls data"
    end

    private def segment(value : String) : String
      URI.encode_path_segment value
    end

    private def get_one(type : T.class, path : String, label : String) : T forall T
      parse type, get(path, label), label
    end

    # ページを最後まで辿って全件を取得する。
    # 取得件数が PER_PAGE 未満のページを最終ページとみなす。
    private def get_all(type : T.class, path : String, label : String) : Array(T) forall T
      items = [] of T
      separator = path.includes?('?') ? '&' : '?'

      (1..MAX_PAGES).each do |page|
        body = get "#{path}#{separator}per_page=#{PER_PAGE}&page=#{page}", label
        page_items = parse Array(T), body, label
        items.concat page_items
        return items if page_items.size < PER_PAGE
      end

      raise "#{label}: reached MAX_PAGES(#{MAX_PAGES}) without exhausting pages"
    end

    private def get(path : String, label : String) : String
      res = @github.get path
      raise "#{label} not found: #{res.status_code} #{res.body[0, ERROR_BODY_LIMIT]}" unless res.success?

      res.body
    end

    private def parse(type : T.class, body : String, label : String) : T forall T
      type.from_json body
    rescue ex : JSON::ParseException
      # エラー通知には例外のメッセージだけが載るので、原因のメッセージもここに含める。
      raise Exception.new("failed to parse #{label}: #{ex.message}", cause: ex)
    end
  end
end
