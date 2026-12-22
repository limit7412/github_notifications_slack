require "../github/owner_filter"
require "../github/repository"
require "../holiday/usecase"
require "../notify/models"
require "../notify/repository"
require "../runtime/lambda"

module Review
  # 認証ユーザーに関係する open な PR を、区分ごとに持つ。
  record Pulls,
    # 本人が assignee に指定されている PR。
    assign : Array(Github::PullRequest),
    # 本人が個人としてレビュアーに指名されている PR。
    reviewer : Array(Github::PullRequest),
    # 本人の所属チームがレビュアーに指名されている PR。
    team_reviewer : Array(Github::PullRequest) do
    def empty? : Bool
      assign.empty? && reviewer.empty? && team_reviewer.empty?
    end
  end

  # 未レビューの PR を集計して通知する。
  #
  # GitHub の取得と投稿は、通知の転送と同じ Github::NotificationRepository と
  # Notify::PostRepository を使う。
  class Usecase
    # 区分の色（"#RRGGBB"）。PR が無い区分は灰色にする。
    REVIEWER_COLOR      = "#dc143c"
    TEAM_REVIEWER_COLOR = "#ff8c00"
    ASSIGN_COLOR        = "#1e90ff"
    INACTIVE_COLOR      = "#d8d8d8"

    # exclude_labels は通知から外す PR のラベル名（小文字に揃えた集合）。
    def initialize(
      @github : Github::NotificationRepository,
      @holiday : Holiday::Usecase,
      @poster : Notify::PostRepository,
      @owner_filter : Github::OwnerFilter = Github::OwnerFilter.new,
      @exclude_labels : Set(String) = Set(String).new,
    )
    end

    def check
      holiday = @holiday.today?

      # チームもリポジトリもトークンの持ち主を基準に取得するので、PR の照合に使う
      # ユーザー名もトークンから求める。別に設定した名前と食い違う余地を残さない。
      user_name = @github.find_authenticated_user.login.try(&.presence)
      raise "authenticated user has no login" unless user_name

      repos, team_keys = find_repos
      pulls = Usecase.classify find_pulls(repos), user_name, team_keys, @exclude_labels
      Serverless::Lambda.print_log "review pulls: repos=#{repos.size} assign=#{pulls.assign.size} reviewer=#{pulls.reviewer.size} team_reviewer=#{pulls.team_reviewer.size}"

      @poster.send_messages Usecase.build_messages(user_name, holiday, pulls, @poster)

      {msg: "ok"}
    end

    # PR を調べるリポジトリと、本人が所属するチームのキー（team_key）を返す。
    private def find_repos : {Array(Github::Repository), Set(String)}
      user_repos = @github.find_owned_repositories

      # 直接所属するチームに加えて、親チームも対象にする。親チーム宛てのレビュー依頼は
      # 子チームのメンバーにも届くが、/user/teams は直接所属するチームしか返さない。
      # 複数のチームが同じ親を持つことがあるので、Organization と slug で一意にする。
      teams = @github.find_teams
        .flat_map { |team| with_ancestors team }
        .uniq! { |(org, team)| {org, team.slug} }
        # 対象外の owner（INCLUDE_OWNERS / EXCLUDE_OWNERS）のチームは、リポジトリを
        # 取得する前に外す。チームのリポジトリは同じ Organization が所有するので、
        # ここで外しても結果は変わらず、API の呼び出しだけが減る。
        .select { |(org, _)| @owner_filter.allows? org }

      team_repos = teams.flat_map { |(org, team)| @github.find_team_repositories org, team.slug }

      # 本人のリポジトリとチームのリポジトリ、または複数のチームのあいだで同じ
      # リポジトリが重なるので、full_name で一意にする。
      repos = Usecase.filter_by_owner (user_repos + team_repos).uniq(&.full_name), @owner_filter

      {repos, teams.map { |(org, team)| Usecase.team_key org, team.slug }.to_set}
    end

    # チームとその祖先を、所属 Organization の login と組にして返す。
    # Organization が分からないチームは親を辿れず、リポジトリも取得できないので落とす。
    #
    # /user/teams の parent は 1 階層分しか含まないので、さらに上の親は 1 つずつ取得する。
    # API を呼ぶ回数はネストの深さに比例する。
    private def with_ancestors(team : Github::Team) : Array({String, Github::Team})
      return [] of {String, Github::Team} unless org = team.organization.try(&.login.presence)

      chain = [{org, team}]
      current = team
      while parent = current.parent
        current = @github.find_team org, parent.slug
        chain << {org, current}
      end
      chain
    end

    private def find_pulls(repos : Array(Github::Repository)) : Array(Github::PullRequest)
      repos.flat_map do |repo|
        # filter_by_owner を通ったリポジトリには owner の login がある。
        # name は GitHub の応答に必ず含まれるが、無ければ API のパスを作れないので飛ばす。
        owner = repo.owner.login.try(&.presence)
        name = repo.name.try(&.presence)
        next [] of Github::PullRequest unless owner && name

        @github.find_pull_requests owner, name
      end
    end

    # owner が絞り込みの条件を満たすリポジトリだけを残す。
    # owner の login が分からないリポジトリは PR を取得できないので落とす。
    def self.filter_by_owner(repos : Array(Github::Repository), filter : Github::OwnerFilter) : Array(Github::Repository)
      repos.select do |repo|
        owner = repo.owner.login.try(&.presence)
        !owner.nil? && filter.allows?(owner)
      end
    end

    # チームを Organization と slug の組で識別するキー。
    #
    # slug は Organization の中でしか一意でない。slug だけで照合すると、別の
    # Organization にある同名のチームへの依頼まで本人宛てとして拾ってしまう。
    # login と slug は大文字と小文字を区別しないので、小文字に揃える。
    def self.team_key(org : String, slug : String) : String
      "#{org.downcase}/#{slug.downcase}"
    end

    # PR を区分に振り分ける。
    #
    # team_keys は本人が所属するチームの team_key の集合。レビューを依頼された
    # チームは PR のリポジトリと同じ Organization に属するので、リポジトリの owner と
    # 組にして照合する。owner が分からない PR はチーム宛ての区分に入れない。
    #
    # draft の PR はレビューを依頼する段階にないので外す。除外ラベルの付いた PR も
    # 同じ位置で外す。自動マージされる PR のように、人のレビューを待っていないものを
    # 通知に載せないためである。振り分ける前に外すので、どの区分にも適用される。
    def self.classify(pulls : Array(Github::PullRequest), user_name : String, team_keys : Set(String), exclude_labels : Set(String)) : Pulls
      targets = pulls.reject { |pull| pull.draft? || pull.any_label?(exclude_labels) }

      Pulls.new(
        assign: targets.select(&.assignees.any? { |user| user.login == user_name }),
        reviewer: targets.select(&.requested_reviewers.any? { |user| user.login == user_name }),
        team_reviewer: targets.select do |pull|
          owner = pull.repository_owner
          !owner.empty? && pull.requested_teams.any? { |team| team_keys.includes? team_key(owner, team.slug) }
        end,
      )
    end

    # 自分がレビューすべき依頼が残っているか。
    #
    # レビュアー指名のうち自分が作成した PR は、自分のレビュー待ちではないので除く。
    # 個人宛ての依頼に自分の PR が入ることは無いが、チーム宛ての依頼では自分の PR に
    # 自分の所属チームを指名できるので入りうる。
    # 作成者が分からない PR は他人が作成したものとみなし、メンションする側に倒す。
    def self.review_request?(user_name : String, pulls : Pulls) : Bool
      (pulls.reviewer + pulls.team_reviewer).any? do |pull|
        pull.user.try(&.login) != user_name
      end
    end

    # 通知メッセージを組み立てる。先頭が本文（セリフ）だけのメッセージで、
    # PR があるときは区分ごとのメッセージが続く。
    #
    # poster は本文に埋め込むリンクの記法を決めるために受ける。
    def self.build_messages(user_name : String, holiday : Bool, pulls : Pulls, poster : Notify::PostRepository) : Array(Notify::Message)
      # PR が 1 件も無い日は、無いことだけを伝える。空の区分を 3 つ並べても
      # 伝わる情報は増えない。メンションも付けない。
      if pulls.empty?
        return [Notify::Message.new(pretext: "現在アサインされているレビューはありません！")]
      end

      reviewer = review_request? user_name, pulls

      [
        Notify::Message.new(
          # メンションは、他人からのレビュー依頼があり、かつ休日でないときだけ付ける。
          # 自分の PR しか無い日にチャンネル全体を呼ばないためである。
          mention: reviewer && !holiday,
          pretext: reviewer ? "レビュー依頼が残っているみたいです！至急確認しましょう！" : "現在アサインされているレビューをお知らせします！",
        ),
        # PR が無い区分もタイトルだけを灰色で出し、どの区分に PR が無いかを示す。
        section("reviewer", REVIEWER_COLOR, pulls.reviewer, poster),
        section("reviewer(team)", TEAM_REVIEWER_COLOR, pulls.team_reviewer, poster),
        section("assign", ASSIGN_COLOR, pulls.assign, poster),
      ]
    end

    private def self.section(title : String, color : String, pulls : Array(Github::PullRequest), poster : Notify::PostRepository) : Notify::Message
      Notify::Message.new(
        color: pulls.empty? ? INACTIVE_COLOR : color,
        title: title,
        text: pulls.join('\n') { |pull| pull_line pull, poster }.presence,
      )
    end

    # PR 1 件を 1 行にする。
    private def self.pull_line(pull : Github::PullRequest, poster : Notify::PostRepository) : String
      line = "[#{pull.repository_name}] #{poster.link pull.html_url, pull.title}"
      return line unless author = pull.user
      return line unless login = author.login.try(&.presence)

      "#{line} (from #{poster.link author.html_url || "", login})"
    end
  end
end
