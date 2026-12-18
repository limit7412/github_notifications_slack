require "../spec_helper"
require "../../src/review/usecase"

Log.setup(:none)

private def user(login : String)
  Review::User.new login, "https://github.com/#{login}"
end

private def repo(full_name : String)
  owner, name = full_name.split('/')
  Review::Repo.new name, full_name, user(owner)
end

private def team(slug : String, org : String? = nil, parent : String? = nil)
  Review::Team.new(
    slug,
    org.try { |login| Review::Organization.new login },
    parent.try { |parent_slug| Review::Team.new parent_slug },
  )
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
  Review::Pull.new(
    html_url: "https://github.com/#{repo_name}/pull/#{title}",
    title: title,
    draft: draft,
    user: author.try { |login| user login },
    assignees: assignees.map { |login| user login },
    requested_reviewers: reviewers.map { |login| user login },
    requested_teams: teams.map { |slug| Review::Team.new slug },
    labels: labels.map { |name| Review::Label.new name },
    base: Review::PullBase.new(repo(repo_name)),
  )
end

private def pulls(assign = [] of Review::Pull, reviewer = [] of Review::Pull, team_reviewer = [] of Review::Pull)
  Review::Pulls.new assign, reviewer, team_reviewer
end

# HTTP を張らずに済むよう取得を差し替え、呼び出しを記録するリポジトリ。
private class FakeGithub < Review::GithubRepository
  getter team_lookups = [] of String
  getter team_repo_lookups = [] of String
  getter pull_lookups = [] of String

  def initialize(
    @login : String = "me",
    @owned = [] of Review::Repo,
    @teams = [] of Review::Team,
    # "org/slug" から、取得したチームの情報を引く。
    @team_details = {} of String => Review::Team,
    # "org/slug" から、チームのリポジトリを引く。
    @team_repos = {} of String => Array(Review::Repo),
    # リポジトリの full_name から PR を引く。
    @repo_pulls = {} of String => Array(Review::Pull),
  )
    super("token")
  end

  def find_authenticated_user : Review::User
    Review::User.new @login
  end

  def find_owned_repos : Array(Review::Repo)
    @owned
  end

  def find_teams : Array(Review::Team)
    @teams
  end

  def find_team(org : String, slug : String) : Review::Team
    @team_lookups << "#{org}/#{slug}"
    @team_details["#{org}/#{slug}"]
  end

  def find_team_repos(org : String, slug : String) : Array(Review::Repo)
    @team_repo_lookups << "#{org}/#{slug}"
    @team_repos["#{org}/#{slug}"]? || [] of Review::Repo
  end

  def find_pulls(owner : String, name : String) : Array(Review::Pull)
    @pull_lookups << "#{owner}/#{name}"
    @repo_pulls["#{owner}/#{name}"]? || [] of Review::Pull
  end
end

private class FakeHoliday < Review::Holiday
  def initialize(@holiday : Bool = false)
    super()
  end

  def today? : Bool
    @holiday
  end
end

private class RecordingPoster < Review::Poster
  getter messages = [] of Review::Message

  def post(message : Review::Message)
    @messages << message
  end

  private def link_text(link : Review::Link) : String
    link.text
  end
end

private def check(github : FakeGithub, holiday = false, owner_filter = Github::OwnerFilter.new, exclude_labels = Set(String).new)
  poster = RecordingPoster.new
  Review::Usecase.new(github, FakeHoliday.new(holiday), poster, owner_filter, exclude_labels).check
  poster.messages.first
end

private def titles(section : Review::Section)
  section.pulls.map(&.pull.text)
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

    # owner が分からないリポジトリは PR を取得できない。
    it "drops a repository without an owner" do
      repos = [Review::Repo.new("a", "unknown/a")]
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

      result = Review::Usecase.classify all, "me", ["backend"], Set(String).new

      result.assign.map(&.title).should eq ["assigned"]
      result.reviewer.map(&.title).should eq ["requested"]
      result.team_reviewer.map(&.title).should eq ["team"]
    end

    it "puts a pull in every section it matches" do
      all = [pull("both", assignees: ["me"], reviewers: ["me"])]

      result = Review::Usecase.classify all, "me", ([] of String), Set(String).new

      result.assign.size.should eq 1
      result.reviewer.size.should eq 1
    end

    it "drops drafts from every section" do
      all = [pull("draft", assignees: ["me"], reviewers: ["me"], teams: ["backend"], draft: true)]

      Review::Usecase.classify(all, "me", ["backend"], Set(String).new).empty?.should be_true
    end

    it "drops pulls with an excluded label from every section" do
      all = [
        pull("auto", assignees: ["me"], reviewers: ["me"], teams: ["backend"], labels: ["Automerge"]),
        pull("manual", reviewers: ["me"], labels: ["bug"]),
      ]

      result = Review::Usecase.classify all, "me", ["backend"], Set{"automerge"}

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

  describe ".build_message" do
    it "tells that there is nothing, without sections or mention" do
      message = Review::Usecase.build_message "me", false, pulls

      message.mention.should be_false
      message.text.should eq "現在アサインされているレビューはありません！"
      message.sections.should be_empty
    end

    it "mentions on a weekday when a review request remains" do
      message = Review::Usecase.build_message "me", false, pulls(reviewer: [pull("a", author: "you")])

      message.mention.should be_true
      message.text.should eq "レビュー依頼が残っているみたいです！至急確認しましょう！"
    end

    it "does not mention on a holiday" do
      message = Review::Usecase.build_message "me", true, pulls(reviewer: [pull("a", author: "you")])

      message.mention.should be_false
      message.text.should eq "レビュー依頼が残っているみたいです！至急確認しましょう！"
    end

    it "does not mention when only assigned pulls remain" do
      message = Review::Usecase.build_message "me", false, pulls(assign: [pull("a")])

      message.mention.should be_false
      message.text.should eq "現在アサインされているレビューをお知らせします！"
    end

    it "lists reviewer, team reviewer and assign in this order, graying out empty sections" do
      message = Review::Usecase.build_message "me", false, pulls(
        assign: [pull("a")],
        reviewer: [pull("r", author: "you")],
      )

      message.sections.map(&.title).should eq ["reviewer", "reviewer(team)", "assign"]
      message.sections.map(&.color).should eq ["#dc143c", "#d8d8d8", "#1e90ff"]
      message.sections.map { |section| titles section }.should eq [["r"], ([] of String), ["a"]]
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

      message = check github

      github.pull_lookups.should eq ["me/own", "octo/api", "octo/shared"]
      message.mention.should be_true
      message.sections.map { |section| titles section }.should eq [["api"], ["shared"], ["own"]]
      message.sections[0].pulls.first.repo.should eq "octo/api"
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

      message = check github

      github.team_lookups.should eq ["octo/middle", "octo/root"]
      github.team_repo_lookups.should eq ["octo/child", "octo/middle", "octo/root"]
      titles(message.sections[1]).should eq ["core"]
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

      message = check github, owner_filter: Github::OwnerFilter.parse(nil, "work")

      github.team_repo_lookups.should eq ["octo/oss"]
      github.pull_lookups.should eq ["me/own", "octo/lib"]
      titles(message.sections[1]).should eq ["lib"]
    end

    it "does not match a team review request for a team of an excluded owner" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        teams: [team("backend", org: "work")],
        repo_pulls: {"me/own" => [pull("p", teams: ["backend"], repo_name: "me/own")]},
      )

      message = check github, owner_filter: Github::OwnerFilter.parse(nil, "work")

      message.sections.should be_empty
    end

    it "applies the excluded labels" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        repo_pulls: {"me/own" => [pull("auto", reviewers: ["me"], labels: ["automerge"], repo_name: "me/own")]},
      )

      message = check github, exclude_labels: Set{"automerge"}

      message.text.should eq "現在アサインされているレビューはありません！"
    end

    it "does not mention on a holiday" do
      github = FakeGithub.new(
        owned: [repo("me/own")],
        repo_pulls: {"me/own" => [pull("p", reviewers: ["me"], repo_name: "me/own")]},
      )

      check(github, holiday: true).mention.should be_false
    end

    it "raises when the authenticated user has no login" do
      expect_raises(Exception, "authenticated user has no login") do
        check FakeGithub.new(login: "")
      end
    end
  end
end
