require "../spec_helper"
require "../../src/review/usecase"
require "../../src/slack/repository"
require "../../src/discord/repository"

Log.setup(:none)

private def user_json(login : String)
  {login: login, html_url: "https://github.com/#{login}"}
end

private def repo_json(full_name : String)
  owner, name = full_name.split('/')
  {name: name, full_name: full_name, owner: user_json(owner)}
end

private def repo(full_name : String)
  Github::Repository.from_json repo_json(full_name).to_json
end

private def team(slug : String, org : String? = nil, parent : String? = nil)
  Github::Team.from_json({
    slug:         slug,
    organization: org.try { |login| {login: login} },
    parent:       parent.try { |parent_slug| {slug: parent_slug} },
  }.to_json)
end

private def pull(
  title : String,
  author : String? = "someone",
  assignees = [] of String,
  reviewers = [] of String,
  teams = [] of String,
  labels = [] of String,
  draft = false,
  repo_name = "octo/repo",
)
  Github::PullRequest.from_json({
    head:                {sha: "abc"},
    html_url:            "https://github.com/#{repo_name}/pull/#{title}",
    title:               title,
    draft:               draft,
    user:                author.try { |login| user_json login },
    assignees:           assignees.map { |login| user_json login },
    requested_reviewers: reviewers.map { |login| user_json login },
    requested_teams:     teams.map { |slug| {slug: slug} },
    labels:              labels.map { |name| {name: name} },
    base:                {repo: repo_json(repo_name)},
  }.to_json)
end

private def pulls(assign = [] of Github::PullRequest, reviewer = [] of Github::PullRequest, team_reviewer = [] of Github::PullRequest)
  Review::Pulls.new assign, reviewer, team_reviewer
end

# HTTP を張らずに済むよう取得を差し替え、呼び出しを記録するリポジトリ。
private class FakeGithub < Github::NotificationRepository
  getter team_lookups = [] of String
  getter team_repo_lookups = [] of String
  getter pull_lookups = [] of String

  def initialize(
    @login : String = "me",
    @owned = [] of Github::Repository,
    @teams = [] of Github::Team,
    # "org/slug" から、取得したチームの情報を引く。
    @team_details = {} of String => Github::Team,
    # "org/slug" から、チームのリポジトリを引く。
    @team_repos = {} of String => Array(Github::Repository),
    # リポジトリの full_name から PR を引く。
    @repo_pulls = {} of String => Array(Github::PullRequest),
  )
    super("token")
  end

  def find_authenticated_user : Github::User
    Github::User.from_json({login: @login}.to_json)
  end

  def find_owned_repositories : Array(Github::Repository)
    @owned
  end

  def find_teams : Array(Github::Team)
    @teams
  end

  def find_team(org : String, slug : String) : Github::Team
    @team_lookups << "#{org}/#{slug}"
    @team_details["#{org}/#{slug}"]
  end

  def find_team_repositories(org : String, slug : String) : Array(Github::Repository)
    @team_repo_lookups << "#{org}/#{slug}"
    @team_repos["#{org}/#{slug}"]? || [] of Github::Repository
  end

  def find_pull_requests(owner : String, name : String) : Array(Github::PullRequest)
    @pull_lookups << "#{owner}/#{name}"
    @repo_pulls["#{owner}/#{name}"]? || [] of Github::PullRequest
  end
end

private class FakeHoliday < Holiday::Usecase
  def initialize(@holiday : Bool = false)
    super()
  end

  def today? : Bool
    @holiday
  end
end

# 受け取ったメッセージを記録するだけの送信先。リンクは表示テキストだけにして、
# 本文の行を PR のタイトルで確かめられるようにする。
private class RecordingPoster < Notify::PostRepository
  getter posts = [] of Array(Notify::Message)

  def send_messages(messages : Array(Notify::Message), & : Int32 ->)
    @posts << messages
    yield messages.size
  end

  def link(url : String, text : String) : String
    text
  end
end

private def check(github : FakeGithub, holiday = false, owner_filter = Github::OwnerFilter.new, exclude_labels = Set(String).new)
  poster = RecordingPoster.new
  Review::Usecase.new(github, FakeHoliday.new(holiday), poster, owner_filter, exclude_labels).check
  poster.posts.size.should eq 1
  poster.posts.first
end

private def build(holiday : Bool, pulls : Review::Pulls, poster = RecordingPoster.new)
  Review::Usecase.build_messages "me", holiday, pulls, poster
end

# 区分のメッセージに載った PR のタイトル。RecordingPoster の行は
# "[repo] title (from author)" の形になる。
private def titles(section : Notify::Message)
  (section.text || "").lines.map { |line| line.split(' ')[1] }
end

describe Review::Usecase do
  describe ".filter_by_owner" do
    it "keeps every repository with an owner when no filter is set" do
      repos = [repo("me/a"), repo("octo/b")]
      Review::Usecase.filter_by_owner(repos, Github::OwnerFilter.new).should eq repos
    end

    it "drops the repositories of excluded owners" do
      filter = Github::OwnerFilter.parse nil, "Octo"
      kept = Review::Usecase.filter_by_owner [repo("me/a"), repo("octo/b")], filter
      kept.map(&.full_name).should eq ["me/a"]
    end

    it "keeps only the repositories of included owners" do
      filter = Github::OwnerFilter.parse "octo", nil
      kept = Review::Usecase.filter_by_owner [repo("me/a"), repo("octo/b")], filter
      kept.map(&.full_name).should eq ["octo/b"]
    end

    # owner の login が分からないリポジトリは PR を取得できない。
    it "drops a repository without an owner login" do
      repos = [Github::Repository.from_json %({"name": "a", "full_name": "unknown/a", "owner": {}})]
      Review::Usecase.filter_by_owner(repos, Github::OwnerFilter.new).should be_empty
    end
  end

  describe ".classify" do
    it "sorts pulls into assign, reviewer and team reviewer" do
      all = [
        pull("assigned", assignees: ["me"]),
        pull("requested", reviewers: ["me"]),
        pull("team", teams: ["backend"]),
        pull("other", assignees: ["you"], reviewers: ["you"], teams: ["frontend"]),
      ]

      result = Review::Usecase.classify all, "me", Set{"octo/backend"}, Set(String).new

      result.assign.map(&.title).should eq ["assigned"]
      result.reviewer.map(&.title).should eq ["requested"]
      result.team_reviewer.map(&.title).should eq ["team"]
    end

    it "puts a pull in every section it matches" do
      all = [pull("both", assignees: ["me"], reviewers: ["me"])]

      result = Review::Usecase.classify all, "me", Set(String).new, Set(String).new

      result.assign.size.should eq 1
      result.reviewer.size.should eq 1
    end

    it "does not match a team with the same slug in another organization" do
      all = [
        pull("mine", teams: ["backend"], repo_name: "org-a/repo"),
        pull("theirs", teams: ["backend"], repo_name: "org-b/repo"),
      ]

      result = Review::Usecase.classify all, "me", Set{Review::Usecase.team_key("org-a", "backend")}, Set(String).new

      result.team_reviewer.map(&.title).should eq ["mine"]
    end

    it "matches the organization and slug case-insensitively" do
      all = [pull("team", teams: ["Backend"], repo_name: "Org-A/repo")]

      result = Review::Usecase.classify all, "me", Set{Review::Usecase.team_key("org-a", "backend")}, Set(String).new

      result.team_reviewer.map(&.title).should eq ["team"]
    end

    it "drops drafts from every section" do
      all = [pull("draft", assignees: ["me"], reviewers: ["me"], teams: ["backend"], draft: true)]

      Review::Usecase.classify(all, "me", Set{"octo/backend"}, Set(String).new).empty?.should be_true
    end

    it "drops pulls with an excluded label from every section" do
      all = [
        pull("auto", assignees: ["me"], reviewers: ["me"], teams: ["backend"], labels: ["Automerge"]),
        pull("manual", reviewers: ["me"], labels: ["bug"]),
      ]

      result = Review::Usecase.classify all, "me", Set{"octo/backend"}, Set{"automerge"}

      result.assign.should be_empty
      result.reviewer.map(&.title).should eq ["manual"]
      result.team_reviewer.should be_empty
    end
  end

  describe ".review_request?" do
    it "is true when someone else's pull requests my review" do
      Review::Usecase.review_request?("me", pulls(reviewer: [pull("a", author: "you")])).should be_true
    end

    # チーム宛ての依頼では、自分の PR に自分の所属チームを指名できる。
    it "is false when the only team review request is on my own pull" do
      Review::Usecase.review_request?("me", pulls(team_reviewer: [pull("a", author: "me")])).should be_false
    end

    it "is true when the author is unknown" do
      Review::Usecase.review_request?("me", pulls(team_reviewer: [pull("a", author: nil)])).should be_true
    end

    it "is false when only assigned pulls remain" do
      Review::Usecase.review_request?("me", pulls(assign: [pull("a", author: "you")])).should be_false
    end
  end

  describe ".build_messages" do
    it "tells that there is nothing, without sections or mention" do
      messages = build false, pulls

      messages.size.should eq 1
      messages[0].mention?.should be_false
      messages[0].pretext.should eq "現在アサインされているレビューはありません！"
    end

    it "mentions on a weekday when a review request remains" do
      messages = build false, pulls(reviewer: [pull("a", author: "you")])

      messages[0].mention?.should be_true
      messages[0].pretext.should eq "レビュー依頼が残っているみたいです！至急確認しましょう！"
    end

    it "does not mention on a holiday" do
      messages = build true, pulls(reviewer: [pull("a", author: "you")])

      messages[0].mention?.should be_false
      messages[0].pretext.should eq "レビュー依頼が残っているみたいです！至急確認しましょう！"
    end

    it "does not mention when only assigned pulls remain" do
      messages = build false, pulls(assign: [pull("a")])

      messages[0].mention?.should be_false
      messages[0].pretext.should eq "現在アサインされているレビューをお知らせします！"
    end

    it "lists reviewer, team reviewer and assign in this order, graying out empty sections" do
      messages = build false, pulls(
        assign: [pull("a")],
        reviewer: [pull("r", author: "you")],
      )
      sections = messages[1..]

      sections.map(&.title).should eq ["reviewer", "reviewer(team)", "assign"]
      sections.map(&.color).should eq ["#dc143c", "#d8d8d8", "#1e90ff"]
      sections.map { |section| titles section }.should eq [["r"], ([] of String), ["a"]]
      sections[1].text.should be_nil
      # 区分のメッセージにはセリフもメンションも付けない。
      sections.compact_map(&.pretext).should be_empty
      sections.any?(&.mention?).should be_false
    end

    it "writes one pull per line with the repository, the pull link and the author link" do
      list = [pull("first", author: "alice"), pull("second", author: nil)]

      slack = build false, pulls(reviewer: list), Slack::PostRepository.new("https://example.com/webhook")
      slack[1].text.should eq(
        "[octo/repo] <https://github.com/octo/repo/pull/first|first> (from <https://github.com/alice|alice>)\n" \
        "[octo/repo] <https://github.com/octo/repo/pull/second|second>"
      )

      discord = build false, pulls(reviewer: list), Discord::PostRepository.new("https://example.com/webhook")
      discord[1].text.should eq(
        "[octo/repo] [first](https://github.com/octo/repo/pull/first) (from [alice](https://github.com/alice))\n" \
        "[octo/repo] [second](https://github.com/octo/repo/pull/second)"
      )
    end
  end

  describe "#check" do
    it "collects pulls from owned and team repositories without duplicates" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        teams: [team("backend", org: "octo"), team("infra", org: "octo")],
        team_repos: {
          "octo/backend" => [repo("octo/api"), repo("octo/shared")],
          "octo/infra"   => [repo("octo/shared")],
        },
        repo_pulls: {
          "me/own"      => [pull("own", author: "me", assignees: ["me"], repo_name: "me/own")],
          "octo/api"    => [pull("api", reviewers: ["me"], repo_name: "octo/api")],
          "octo/shared" => [pull("shared", teams: ["infra"], repo_name: "octo/shared")],
        },
      )

      messages = check github

      github.pull_lookups.should eq ["me/own", "octo/api", "octo/shared"]
      messages[0].mention?.should be_true
      messages[1..].map { |section| titles section }.should eq [["api"], ["shared"], ["own"]]
      messages[1].text.should eq "[octo/api] api (from someone)"
    end

    # 親チーム宛てのレビュー依頼は子チームのメンバーにも届く。
    it "follows parent teams up to the root" do
      github = FakeGithub.new(
        teams: [team("child", org: "octo", parent: "middle")],
        team_details: {
          "octo/middle" => team("middle", parent: "root"),
          "octo/root"   => team("root"),
        },
        team_repos: {"octo/root" => [repo("octo/core")]},
        repo_pulls: {"octo/core" => [pull("core", teams: ["root"], repo_name: "octo/core")]},
      )

      messages = check github

      github.team_lookups.should eq ["octo/middle", "octo/root"]
      github.team_repo_lookups.should eq ["octo/child", "octo/middle", "octo/root"]
      titles(messages[2]).should eq ["core"]
    end

    it "looks up a parent shared by several teams only for its repositories once" do
      github = FakeGithub.new(
        teams: [team("a", org: "octo", parent: "parent"), team("b", org: "octo", parent: "parent")],
        team_details: {"octo/parent" => team("parent")},
      )

      check github

      github.team_repo_lookups.should eq ["octo/a", "octo/parent", "octo/b"]
    end

    it "skips a team without an organization" do
      github = FakeGithub.new(teams: [team("orphan")])

      check github

      github.team_repo_lookups.should be_empty
    end

    # 対象外の owner には、チームのリポジトリも PR も取得しない。
    it "does not call the api for excluded owners" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        teams: [team("backend", org: "work"), team("oss", org: "octo")],
        team_repos: {
          "work/backend" => [repo("work/api")],
          "octo/oss"     => [repo("octo/lib")],
        },
        repo_pulls: {
          "work/api" => [pull("work", teams: ["backend"], repo_name: "work/api")],
          "octo/lib" => [pull("lib", teams: ["oss"], repo_name: "octo/lib")],
        },
      )

      messages = check github, owner_filter: Github::OwnerFilter.parse(nil, "work")

      github.team_repo_lookups.should eq ["octo/oss"]
      github.pull_lookups.should eq ["me/own", "octo/lib"]
      titles(messages[2]).should eq ["lib"]
    end

    it "does not match a team review request for a team of an excluded owner" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        teams: [team("backend", org: "work")],
        repo_pulls: {"me/own" => [pull("p", teams: ["backend"], repo_name: "me/own")]},
      )

      messages = check github, owner_filter: Github::OwnerFilter.parse(nil, "work")

      messages.size.should eq 1
    end

    it "applies the excluded labels" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        repo_pulls: {"me/own" => [pull("auto", reviewers: ["me"], labels: ["automerge"], repo_name: "me/own")]},
      )

      messages = check github, exclude_labels: Set{"automerge"}

      messages.map(&.pretext).should eq ["現在アサインされているレビューはありません！"]
    end

    it "does not mention on a holiday" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        repo_pulls: {"me/own" => [pull("p", reviewers: ["me"], repo_name: "me/own")]},
      )

      check(github, holiday: true)[0].mention?.should be_false
    end

    it "raises when the authenticated user has no login" do
      expect_raises(Exception, "authenticated user has no login") do
        check FakeGithub.new(login: "")
      end
    end
  end
end
