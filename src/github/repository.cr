require "uri"
require "http/client"
require "./models"
require "../runtime/lambda"

module Github
  class NotificationRepository
    # GET /notifications の per_page 上限。公式ドキュメントは「max 50」と
    # 記載している（リポジトリ単位の /repos/{owner}/{repo}/notifications は
    # 「max 100」で、エンドポイントによって上限が違う）。
    # 上限を超える値を指定して API 側で 50 件に丸められると、未読が 50 件
    # 以上あっても「取得件数が PER_PAGE 未満」の判定が 1 ページ目で真になり、
    # 2 ページ目以降を取得しないまま既読化してしまう。そのため、ドキュメント
    # の上限をそのまま指定する（issue #140）。
    PER_PAGE = 50
    # 暴走防止の取得ページ数上限（＝最大 2000 件）。
    MAX_PAGES = 40

    # base_uri は spec でローカルの HTTP サーバーへ向けるための引数で、
    # 本番では既定値のまま使う。
    def initialize(@token : String, base_uri : URI = URI.parse("https://api.github.com"))
      @github = HTTP::Client.new base_uri

      @github.before_request do |request|
        request.headers["Authorization"] = "token #{@token}"
      end
    end

    # 未読通知を全ページ取得する。
    #
    # /notifications はページングされ既定では 1 ページ分（最新側）しか返さない。
    # 一部ページだけを取得した状態で last_read_at 既読化を行うと、未取得の
    # 古い通知（＝更新時刻が小さくチャンク送信対象外）まで last_read_at 以前と
    # して既読化され、未送信のまま消えてしまう。これを防ぐため全ページを
    # 取得してから境界を決める必要がある（issue #94 / PR #97 レビュー指摘）。
    #
    # ページング中に新着通知が入るとオフセットがずれ前ページ末尾の取りこぼしが
    # 起きるため、スナップショット時刻を上限（before）に固定してページ集合を
    # 安定させる。上限より新しい通知は取得対象から外れるが、次回実行で取得される。
    # before は呼び出し側から受け取る。全件送信後の既読化境界（last_read_at）に
    # 同じ値を使うことで、取得フィルタ（updated < before）と既読化（updated <
    # last_read_at）が同じ排他的比較になり、「取得して送信した集合」と「既読化される
    # 集合」を一致させられる（issue #100）。
    #
    # 取得しきれない場合（途中ページの一時失敗 5xx/401、またはページ数上限到達）は、
    # 不完全な取得状態で既読化して取りこぼすのを避けるため、その実行を丸ごと
    # スキップして次回に委ねる。ページを読む間に対象が減って通知を読み落とした
    # 場合も同じ扱いにする（issue #147）。
    def find_notifications_unread(before : Time) : Array(Notification)
      # ウォームスタート間で使い回した keep-alive 接続が GitHub 側の古い
      # レプリカに固定され、未読があるのに空応答が約 47 分続く事象を観測した
      # （issue #102）。実行のたびに接続を張り直して固定を解き、古い応答を
      # 読み続ける時間を最長でも 1 実行間隔（1 分）に抑える。同一実行内の
      # ページングやコメント取得、既読化ではそのまま再利用される
      # （close 後の接続は次のリクエストで自動的に張り直される）。
      # TLS ハンドシェイクが毎実行 1 回増えるが、毎分の実行が数百 ms で済む
      # 処理なので、通知が長時間届かないリスクより軽いと判断した。
      @github.close

      return [] of Notification unless first = fetch_all_pages(before)

      # 1 回のリクエストで読み切った場合、ページの間で対象が動く余地は無い。
      return first[:items] if first[:pages] < 2

      # before が防ぐのは対象が増えることだけで、減ることは防げない。
      # 読み終えたページにあったスレッドが更新されると、そのスレッドは before
      # より新しくなって対象から外れ、後ろの通知が 1 件ずつ前のページへ詰まる。
      # 詰まった通知は次のページを読んでも現れず、last_read_at による既読化で
      # 送信されないまま既読になる（issue #147）。
      #
      # そこで 2 ページ以上を読んだ実行では全ページをもう 1 度読み、1 度目に
      # 無かった通知が見つかったら、この実行を丸ごとスキップする。2 度目の
      # 結果を足して送る方法は採らない。2 度目を読む間にも同じずれが起こり得るので、
      # 足しても全件が揃った保証にならないためである。
      #
      # 検出できないのは、2 度目を読む間にもずれが起き、読み落とした通知が
      # 2 度とも読まれなかった場合に限る。
      return [] of Notification unless second = fetch_all_pages(before)

      seen = first[:items].map(&.id).to_set
      missed = second[:items].count { |item| !seen.includes?(item.id) }
      if missed.positive?
        Serverless::Lambda.print_log "found #{missed} notifications missed by the first read; skip this run to avoid marking them as read without sending"
        return [] of Notification
      end

      first[:items]
    end

    # before より前に更新された未読通知を、1 ページ目から最終ページまで読む。
    # 戻り値の pages は送ったリクエストの数。
    #
    # 読み切れなかった場合（5xx / 401、またはページ数上限到達）は nil を返す。
    private def fetch_all_pages(before : Time) : NamedTuple(items: Array(Notification), pages: Int32)?
      notifications = [] of Notification

      (1..MAX_PAGES).each do |page|
        params = URI::Params.build do |form|
          form.add "per_page", PER_PAGE.to_s
          form.add "page", page.to_s
          form.add "before", before.to_rfc3339
        end
        res = @github.get "/notifications?#{params}"
        if res.status.server_error?
          Serverless::Lambda.print_log "return 5xx error from notifications api"
          return
        elsif res.status.unauthorized?
          # GitHub が断続的に 401 を返すことがあるため、毎分の次回実行に任せてスキップする。
          # トークン失効などの恒久的な 401 までサイレントに握りつぶす点は本来リトライや
          # 連続失敗の監視で区別すべきだが、個人用途の通知ツールであり実装コストに
          # 見合わないため割り切る。
          Serverless::Lambda.print_log "return 401 error from notifications api, skip"
          return
        elsif res.status.client_error?
          Serverless::Lambda.print_log "return 4xx error from notifications api"
          err = Error.from_json res.body
          raise "notifications api return client error: #{err.message}"
        end

        Serverless::Lambda.print_log "notifications body (page #{page}): #{res.body}"
        page_items = Array(Notification).from_json(res.body)
        notifications.concat page_items

        # 最終ページ（取得件数が PER_PAGE 未満）に達したら取得完了。
        # 未読がちょうど PER_PAGE の倍数のときは、次の空ページで完了になる。
        return {items: notifications, pages: page} if page_items.size < PER_PAGE
      end

      # 全ページを取得しきる前に上限に達した場合、未取得の古い通知を
      # last_read_at で巻き込み既読化しないよう、この実行はスキップする。
      Serverless::Lambda.print_log "reached MAX_PAGES(#{MAX_PAGES}) without exhausting notifications; skip this run to avoid marking unfetched older notifications as read"
      nil
    end

    # コメント取得に失敗した場合に本文へ出す表示用文言。内部エラー文字列を
    # 通知に晒さず、詳細はログのみに残す（issue #96）。
    COMMENT_FETCH_FAILED = "（本文を取得できませんでした）"

    def find_comment_by_url(url : String) : Comment
      Serverless::Lambda.print_log "comment url: #{url}"
      # コメントが無い通知（CI 完了など）。本文は付けず title / リンクで対象を示す。
      if url.blank?
        return Comment.new nil
      end

      res =
        begin
          @github.get url
        rescue ex
          # ネットワークエラー等で 1 件のコメント取得に失敗しても、他の通知の
          # 送信まで巻き添えにしないよう、例外にせず表示用文言で握りつぶす。
          Serverless::Lambda.print_log "failed to get comment from api: #{ex.message}"
          return Comment.new COMMENT_FETCH_FAILED
        end

      if res.status.server_error?
        Serverless::Lambda.print_log "return 5xx error from comments api"
        return Comment.new COMMENT_FETCH_FAILED
      elsif res.status.client_error?
        Serverless::Lambda.print_log "return 4xx error from comments api: #{res.body}"
        return Comment.new COMMENT_FETCH_FAILED
      end

      begin
        Serverless::Lambda.print_log "comment body: #{res.body}"
        Comment.from_json res.body
      rescue
        Serverless::Lambda.print_log "failed parse comment data"
        Comment.new COMMENT_FETCH_FAILED
      end
    end

    # チェック状態を見るときに一度に取得する check runs の件数。
    # これを超える数のチェックがある PR は一部しか見えないが、GitHub の上限
    # 100 を超えるチェックは想定しにくいためページングはしない（issue #105）。
    CHECKS_PER_PAGE = 100

    # PR の CI などの自動チェックの集計状態を返す（issue #105）。
    #
    # check runs（GitHub Actions 等）と commit status（外部 CI 等）は別系統で、
    # 片方にしか結果が出ないことがあるため両方を見て厳しい方を採る。
    #
    # 取得できなかった場合は Unknown を返し、呼び出し側でメンションを維持させる。
    # 通知の見逃しより誤メンションの方が軽い、という判断（安全側に倒す）。
    def find_checks_state(notify : Notification) : ChecksState
      return ChecksState::Unknown unless repo = notify.repository.full_name.try(&.presence)
      return ChecksState::Unknown unless number = notify.subject.number
      return ChecksState::Unknown unless sha = find_head_sha "/repos/#{repo}/pulls/#{number}"

      runs = find_check_runs_state "/repos/#{repo}/commits/#{sha}/check-runs?per_page=#{CHECKS_PER_PAGE}"
      runs.merge find_combined_status_state("/repos/#{repo}/commits/#{sha}/status?per_page=#{CHECKS_PER_PAGE}")
    end

    # 通知対象（PR / Issue）に付いているラベル名を小文字で返す。
    #
    # 通知の payload にラベルは含まれないため、subject 本体を取得して調べる。
    # 本文表示用に取得するオブジェクト（find_comment_by_url）は、スレッドにコメントが
    # あるとコメント側になりラベルを持たないので、それとは別に取得する。
    #
    # ラベルを持たない type と取得できなかった場合は空集合を返す。空集合なら
    # 呼び出し側はメンションの対象から外さないので、取得の失敗でメンションが
    # 消えることはない。
    def find_labels(notify : Notification) : Set(String)
      empty = Set(String).new
      return empty unless notify.subject.labeled?
      return empty unless url = notify.subject.url.presence
      return empty unless body = get_body url

      begin
        Labeled.from_json(body).label_names
      rescue
        Serverless::Lambda.print_log "failed parse labels data"
        empty
      end
    end

    private def find_head_sha(path : String) : String?
      return unless body = get_body path

      begin
        PullRequest.from_json(body).head.sha.presence
      rescue
        Serverless::Lambda.print_log "failed parse pull request data"
        nil
      end
    end

    private def find_check_runs_state(path : String) : ChecksState
      return ChecksState::Unknown unless body = get_body path

      begin
        CheckRuns.from_json(body).checks_state
      rescue
        Serverless::Lambda.print_log "failed parse check runs data"
        ChecksState::Unknown
      end
    end

    private def find_combined_status_state(path : String) : ChecksState
      return ChecksState::Unknown unless body = get_body path

      begin
        CombinedStatus.from_json(body).checks_state
      rescue
        Serverless::Lambda.print_log "failed parse combined status data"
        ChecksState::Unknown
      end
    end

    # チェック状態の取得用 GET。1 件の取得失敗で通知全体を巻き添えにしないよう、
    # 例外もエラー応答もログだけ残して nil を返す（issue #105）。
    private def get_body(path : String) : String?
      res =
        begin
          @github.get path
        rescue ex
          Serverless::Lambda.print_log "failed to get #{path}: #{ex.message}"
          return
        end

      unless res.success?
        Serverless::Lambda.print_log "return #{res.status_code} from #{path}"
        return
      end

      res.body
    end

    # 通知を既読化する。last_read_at は排他的境界で、その時刻より前
    # （updated_at < last_read_at）に更新された通知だけが既読化される。
    # 等値（updated_at == last_read_at）は未読のまま残るため、送信済み通知を
    # 含めたい場合は境界をその updated_at より大きく取ること（issue #100 で
    # 実 API 検証済み）。分割送信で送信済みチャンクまでを都度既読化し、
    # 途中失敗時の重複投稿を防ぐのに使う。省略時は現在時刻までの全通知を
    # 既読化する。
    def notification_to_read(last_read_at : Time? = nil)
      res =
        if last_read_at
          # JSON ボディを送るため Content-Type を明示する。無いと GitHub 側で
          # ボディが解析されず last_read_at が無視される恐れがある。
          headers = HTTP::Headers{"Content-Type" => "application/json"}
          body = {last_read_at: last_read_at.to_utc}.to_json
          @github.put "/notifications", headers: headers, body: body
        else
          @github.put "/notifications"
        end

      # 分割送信の重複防止は「送信済みチャンクまでが既読化されている」ことに
      # 依存する。既読化が失敗したまま後続チャンクの送信を続けると、送信済み
      # なのに未既読のチャンクができ、その後の送信失敗時にそれだけが次回重複
      # 投稿される。失敗時は例外にして送信を止め、次回実行に委ねる。
      unless res.success?
        raise "notifications read api returned #{res.status_code}: #{res.body}"
      end
    end

    # 1 つのリポジトリの通知だけを既読化する。owner で通知を絞り込むときに使う。
    #
    # PUT /notifications はアカウントの全通知が対象なので、絞り込みで対象外にした
    # owner の通知まで既読になる。同じアカウントの通知を別の関数が受け持つ運用では、
    # その関数が送る前に通知が消えてしまう。リポジトリ単位の API なら、送信した
    # 通知のあるリポジトリだけを既読にできる。
    #
    # last_read_at は notification_to_read と同じく排他的境界として扱う。公式
    # ドキュメントの説明は両エンドポイントで同じ文面だが、このエンドポイントの
    # 境界は実 API では未検証である。
    def repository_notifications_to_read(full_name : String, last_read_at : Time)
      headers = HTTP::Headers{"Content-Type" => "application/json"}
      body = {last_read_at: last_read_at.to_utc}.to_json
      res = @github.put "/repos/#{full_name}/notifications", headers: headers, body: body

      # 失敗時に例外で送信を止める理由は notification_to_read と同じ。
      unless res.success?
        raise "repository notifications read api returned #{res.status_code} for #{full_name}: #{res.body}"
      end
    end

    # ここから下は未レビュー PR の集計（Review::Usecase）が使う取得。
    #
    # 通知の取得は失敗をログに残して実行を見送るが、こちらは失敗を例外にする。
    # 集計は 1 日 1 回で、一部の取得に失敗したまま投稿すると「レビュー依頼は無い」
    # という誤った通知になるためである。

    # 一覧を取得するときの 1 ページあたりの件数。GitHub API の per_page の上限。
    # 通知の取得（PER_PAGE）とは上限が違う。
    LIST_PER_PAGE = 100
    # 一覧の取得の、暴走防止のページ数上限。届いた場合は不完全な一覧で通知せず、
    # 例外にする。
    LIST_MAX_PAGES = 100
    # 例外のメッセージに載せる応答本文の上限。メッセージはそのままエラー通知に
    # 載るので、HTML のエラーページのような長い本文で通知が埋まらないようにする。
    ERROR_BODY_LIMIT = 500

    # トークンの持ち主（認証ユーザー）。
    def find_authenticated_user : User
      fetch_one User, "/user", "authenticated user data"
    end

    # 認証ユーザーが所有するリポジトリ。private も含む。
    #
    # affiliation の既定値は collaborator と organization_member も含むので、
    # owner を指定して所有するものだけに絞る。private リポジトリを返すには、
    # トークン（classic）に repo スコープが要る。
    def find_owned_repositories : Array(Repository)
      fetch_all Repository, "/user/repos?affiliation=owner", "authenticated user repos data"
    end

    # 認証ユーザーが直接所属するチーム。各チームは所属 Organization を含む。
    def find_teams : Array(Team)
      fetch_all Team, "/user/teams", "authenticated user teams data"
    end

    # チーム 1 つの情報。/user/teams の parent は 1 階層分しか含まないため、
    # さらに上の親を辿るときに使う。
    def find_team(org : String, slug : String) : Team
      fetch_one Team, "/orgs/#{path_segment org}/teams/#{path_segment slug}", "team(#{org}, #{slug}) data"
    end

    # チームがアクセスできるリポジトリ。
    def find_team_repositories(org : String, slug : String) : Array(Repository)
      fetch_all Repository, "/orgs/#{path_segment org}/teams/#{path_segment slug}/repos", "team(#{org}, #{slug}) repos data"
    end

    # リポジトリの open な PR。
    def find_pull_requests(owner : String, name : String) : Array(PullRequest)
      fetch_all PullRequest, "/repos/#{path_segment owner}/#{path_segment name}/pulls", "target(#{owner}, #{name}) pulls data"
    end

    private def path_segment(value : String) : String
      URI.encode_path_segment value
    end

    private def fetch_one(type : T.class, path : String, label : String) : T forall T
      parse_response type, fetch(path, label), label
    end

    # ページを最後まで辿って全件を取得する。
    # 取得件数が LIST_PER_PAGE 未満のページを最終ページとみなす。
    private def fetch_all(type : T.class, path : String, label : String) : Array(T) forall T
      items = [] of T
      separator = path.includes?('?') ? '&' : '?'

      (1..LIST_MAX_PAGES).each do |page|
        body = fetch "#{path}#{separator}per_page=#{LIST_PER_PAGE}&page=#{page}", label
        page_items = parse_response Array(T), body, label
        items.concat page_items
        return items if page_items.size < LIST_PER_PAGE
      end

      raise "#{label}: reached LIST_MAX_PAGES(#{LIST_MAX_PAGES}) without exhausting pages"
    end

    # get_body と違い、エラー応答を例外にする。
    private def fetch(path : String, label : String) : String
      res = @github.get path
      raise "#{label} not found: #{res.status_code} #{res.body[0, ERROR_BODY_LIMIT]}" unless res.success?

      res.body
    end

    private def parse_response(type : T.class, body : String, label : String) : T forall T
      type.from_json body
    rescue ex : JSON::ParseException
      # エラー通知には例外のメッセージだけが載るので、原因のメッセージもここに含める。
      raise Exception.new("failed to parse #{label}: #{ex.message}", cause: ex)
    end
  end
end
