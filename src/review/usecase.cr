require "../github/owner_filter"
require "../runtime/lambda"
require "./models"
require "./repository"
require "./holiday"
require "./poster"

module Review
  # 認証ユーザーに関係する open な PR を、区分ごとに持つ。
  record Pulls,
    # 本人が assignee に指定されている PR。
    assign : Array(Pull),
    # 本人が個人としてレビュアーに指名されている PR。
    reviewer : Array(Pull),
    # 本人の所属チームがレビュアーに指名されている PR。
    team_reviewer : Array(Pull) do
    def empty? : Bool
      assign.empty? && reviewer.empty? && team_reviewer.empty?
    end
  end

  # 未レビューの PR を集計して通知する。
  class Usecase
    # exclude_labels は通知から外す PR のラベル名（小文字に揃えた集合）。
    def initialize(
      @github : GithubRepository,
      @holiday : Holiday,
      @poster : Poster,
      @owner_filter : Github::OwnerFilter = Github::OwnerFilter.new,
      @exclude_labels : Set(String) = Set(String).new,
    )
    end

    def check
      holiday = @holiday.today?

      # チームもリポジトリもトークンの持ち主を基準に取得するので、PR の照合に使う
      # ユーザー名もトークンから求める。別に設定した名前と食い違う余地を残さない。
      user_name = @github.find_authenticated_user.login
      raise "authenticated user has no login" if user_name.empty?

      repos, team_slugs = find_repos
      pulls = Usecase.classify find_pulls(repos), user_name, team_slugs, @exclude_labels
      Serverless::Lambda.print_log "review pulls: repos=#{repos.size} assign=#{pulls.assign.size} reviewer=#{pulls.reviewer.size} team_reviewer=#{pulls.team_reviewer.size}"

      @poster.post Usecase.build_message(user_name, holiday, pulls)

      {msg: "ok"}
    end

    # PR を調べるリポジトリと、本人が所属するチームの slug を返す。
    private def find_repos : {Array(Repo), Array(String)}
      user_repos = @github.find_owned_repos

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

      team_repos = teams.flat_map { |(org, team)| @github.find_team_repos org, team.slug }

      # 本人のリポジトリとチームのリポジトリ、または複数のチームのあいだで同じ
      # リポジトリが重なるので、full_name で一意にする。
      repos = Usecase.filter_by_owner (user_repos + team_repos).uniq(&.full_name), @owner_filter

      {repos, teams.map { |(_, team)| team.slug }.uniq!}
    end

    # チームとその祖先を、所属 Organization の login と組にして返す。
    # Organization が分からないチームは親を辿れず、リポジトリも取得できないので落とす。
    #
    # /user/teams の parent は 1 階層分しか含まないので、さらに上の親は 1 つずつ取得する。
    # API を呼ぶ回数はネストの深さに比例する。
    private def with_ancestors(team : Team) : Array({String, Team})
      return [] of {String, Team} unless org = team.organization.try(&.login.presence)

      chain = [{org, team}]
      current = team
      while parent = current.parent
        current = @github.find_team org, parent.slug
        chain << {org, current}
      end
      chain
    end

    private def find_pulls(repos : Array(Repo)) : Array(Pull)
      repos.flat_map do |repo|
        # filter_by_owner を通ったリポジトリには owner がある。
        owner = repo.owner.try(&.login) || next [] of Pull
        @github.find_pulls owner, repo.name
      end
    end

    # owner が絞り込みの条件を満たすリポジトリだけを残す。
    # owner が分からないリポジトリは PR を取得できないので落とす。
    def self.filter_by_owner(repos : Array(Repo), filter : Github::OwnerFilter) : Array(Repo)
      repos.select do |repo|
        owner = repo.owner.try(&.login.presence)
        !owner.nil? && filter.allows?(owner)
      end
    end

    # PR を区分に振り分ける。
    #
    # draft の PR はレビューを依頼する段階にないので外す。除外ラベルの付いた PR も
    # 同じ位置で外す。自動マージされる PR のように、人のレビューを待っていないものを
    # 通知に載せないためである。振り分ける前に外すので、どの区分にも適用される。
    def self.classify(pulls : Array(Pull), user_name : String, team_slugs : Array(String), exclude_labels : Set(String)) : Pulls
      targets = pulls.reject { |pull| pull.draft? || pull.any_label?(exclude_labels) }

      Pulls.new(
        assign: targets.select(&.assignees.any? { |user| user.login == user_name }),
        reviewer: targets.select(&.requested_reviewers.any? { |user| user.login == user_name }),
        team_reviewer: targets.select(&.requested_teams.any? { |team| team_slugs.includes? team.slug }),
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

    # 通知メッセージを組み立てる。
    def self.build_message(user_name : String, holiday : Bool, pulls : Pulls) : Message
      # PR が 1 件も無い日は、無いことだけを本文で伝える。空の区分を 3 つ並べても
      # 伝わる情報は増えない。メンションも付けない。
      if pulls.empty?
        return Message.new(
          mention: false,
          text: "現在アサインされているレビューはありません！",
          sections: [] of Section,
        )
      end

      reviewer = review_request? user_name, pulls

      Message.new(
        # メンションは、他人からのレビュー依頼があり、かつ休日でないときだけ付ける。
        # 自分の PR しか無い日にチャンネル全体を呼ばないためである。
        mention: reviewer && !holiday,
        text: reviewer ? "レビュー依頼が残っているみたいです！至急確認しましょう！" : "現在アサインされているレビューをお知らせします！",
        # PR が無い区分もタイトルだけを灰色で出し、どの区分に PR が無いかを示す。
        sections: [
          section("reviewer", Color::CRIMSON, pulls.reviewer),
          section("reviewer(team)", Color::DARK_ORANGE, pulls.team_reviewer),
          section("assign", Color::DODGER_BLUE, pulls.assign),
        ],
      )
    end

    private def self.section(title : String, color : String, pulls : Array(Pull)) : Section
      Section.new title, Color.select(!pulls.empty?, color), pulls.map(&.to_pull_item)
    end
  end
end
