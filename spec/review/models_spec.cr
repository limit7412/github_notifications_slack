require "../spec_helper"
require "../../src/review/models"

describe Review::Pull do
  it "parses the fields used for the review summary" do
    pull = Review::Pull.from_json({
      html_url:            "https://github.com/octo/repo/pull/1",
      title:               "Add feature",
      draft:               true,
      user:                {login: "alice", html_url: "https://github.com/alice"},
      assignees:           [{login: "bob"}],
      requested_reviewers: [{login: "carol"}],
      requested_teams:     [{slug: "backend"}],
      labels:              [{name: "Automerge"}],
      base:                {repo: {name: "repo", full_name: "octo/repo", owner: {login: "octo"}}},
      unknown_field:       1,
    }.to_json)

    pull.draft?.should be_true
    pull.assignees.map(&.login).should eq ["bob"]
    pull.requested_reviewers.map(&.login).should eq ["carol"]
    pull.requested_teams.map(&.slug).should eq ["backend"]
    pull.any_label?(Set{"automerge"}).should be_true
  end

  it "falls back to defaults when optional fields are missing" do
    pull = Review::Pull.from_json %({"title": "t", "user": null})

    pull.draft?.should be_false
    pull.user.should be_nil
    pull.assignees.should be_empty
    pull.labels.should be_empty
    pull.to_pull_item.repo.should eq ""
    pull.to_pull_item.from.should be_nil
  end

  describe "#any_label?" do
    it "ignores case and surrounding spaces of the label name" do
      pull = Review::Pull.new(labels: [Review::Label.new(" Dependencies ")])

      pull.any_label?(Set{"dependencies"}).should be_true
      pull.any_label?(Set{"automerge"}).should be_false
      pull.any_label?(Set(String).new).should be_false
    end
  end

  describe "#to_pull_item" do
    it "keeps the repository name, the pull link and the author link apart" do
      pull = Review::Pull.new(
        html_url: "https://github.com/octo/repo/pull/1",
        title: "Add feature",
        user: Review::User.new("alice", "https://github.com/alice"),
        base: Review::PullBase.new(Review::Repo.new("repo", "octo/repo")),
      )

      item = pull.to_pull_item
      item.repo.should eq "octo/repo"
      item.pull.should eq Review::Link.new("https://github.com/octo/repo/pull/1", "Add feature")
      item.from.should eq Review::Link.new("https://github.com/alice", "alice")
    end
  end
end

describe Review::Team do
  it "parses the organization and one level of parent" do
    team = Review::Team.from_json({
      slug:         "child",
      organization: {login: "octo"},
      parent:       {slug: "parent"},
    }.to_json)

    team.organization.try(&.login).should eq "octo"
    team.parent.try(&.slug).should eq "parent"
    team.parent.try(&.parent).should be_nil
  end
end

describe Review::Color do
  it "uses gray for a section without pulls" do
    Review::Color.select(true, Review::Color::CRIMSON).should eq "#dc143c"
    Review::Color.select(false, Review::Color::CRIMSON).should eq "#d8d8d8"
  end
end
